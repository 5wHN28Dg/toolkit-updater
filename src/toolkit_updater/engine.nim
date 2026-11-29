## The update engine: for each item, ask its source what is newest, and if it
## differs from what is installed, download into the cache, verify, and move it
## into place. A file is only ever replaced by a fully downloaded, verified one.

import std/[os, strutils, tables]
import manifest, state, adapters, util, archive

type
  Action* = enum
    aUpToDate = "up to date"
    aSkipped = "checked recently"
    aWouldUpdate = "update available"
    aUpdated = "updated"
    aFailed = "failed"

  Outcome* = object
    name*: string
    action*: Action
    fromVersion*, toVersion*: string
    message*: string

  Options* = object
    force*: bool   ## ignore check_every_hours
    dryRun*: bool  ## report what would change, touch nothing
    only*: string  ## run a single item by name

proc dataDir*(root: string): string = root / dataDirName
proc manifestPath*(root: string): string = dataDir(root) / "manifest.json"
proc statePath*(root: string): string = dataDir(root) / "state.json"
proc cacheDir*(root: string): string = dataDir(root) / "cache"

proc cacheBase(name: string): string =
  ## Item names are free text; make a safe base name for cache files.
  for c in name:
    if result.len >= 64: break
    result.add(if c in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.'}: c else: '_')
  result.add "-" & sha256Of(name)[0 ..< 8]

proc existsAt(p: string): bool = fileExists(p) or dirExists(p)

proc isContentTracked(item: Item): bool =
  ## A url item without a version: each update downloads it and installs it
  ## when the bytes changed.
  item.kind == skUrl and item.version.len == 0

proc targetFile(item: Item, r: Resolved): string =
  ## Install location relative to the root, with '/' separators. "" when it
  ## is only known after unpacking (extracting one file from an archive).
  if item.path.len > 0: normRel(item.path)
  elif item.extract == "all": normRel(item.dir)
  elif item.extract.len > 0: ""
  else: normRel(item.dir & "/" & r.fileName)

proc isSameFile(a, b: string): bool =
  try: sameFile(a, b) except OSError: false

proc ownerOf(root: string, st: State, m: Manifest, rel, exceptName: string,
             installing: bool): string =
  ## Name of another current item that owns `rel`, or "". Every item owns its
  ## manifest `path` or unpacked folder, and the file or folder it has
  ## installed; owning a folder means owning everything in it. Items no
  ## longer in the manifest don't count, so renaming an item frees its file.
  ## Besides comparing names, ask the filesystem whether `rel` already *is*
  ## the owned file: exFAT folds names in ways a string compare can't match.
  ## When installing, an item that already holds `rel` keeps it.
  let target = root / rel
  let targetExists = existsAt(target)
  proc hits(owned: string): bool =
    owned.len > 0 and (overlaps(owned, rel) or
      (targetExists and isSameFile(target, root / owned)))
  if installing and hits(st.getOrDefault(exceptName).file):
    return ""
  var current: Table[string, Item]
  for it in m.items:
    if it.name == exceptName: continue
    current[it.name] = it
    if hits(ownedPath(it)):
      return it.name
  for name, s in st.pairs:
    if name in current and hits(s.file):
      return name
  ""

proc specOf(item: Item): string =
  ## Fingerprint of a manifest entry; when it changes, check again right away.
  sha256Of($item.kind & "\0" & item.repo & "\0" & item.asset & "\0" &
           item.checksumAsset & "\0" & item.url & "\0" & item.version & "\0" &
           item.sha256 & "\0" & item.checksumUrl & "\0" & pathKey(item.path) & "\0" &
           pathKey(item.dir) & "\0" & $item.allowUnverified & "\0" &
           item.checksumName & "\0" & item.extract)

proc checkOwner(root: string, st: State, m: Manifest, item: Item, rel: string) =
  let owner = ownerOf(root, st, m, rel, item.name, installing = true)
  if owner.len > 0:
    raise newException(SourceError, rel & " belongs to item \"" & owner &
      "\" (to move a file between items, give the other item a new path first " &
      "and run update, then this one)")

proc installedHash(path: string): string =
  if dirExists(path): treeHash(path) else: sha256File(path)

proc placeFile(root: string, m: Manifest, item: Item, st: var State, src, rel,
               version, sourceHash: string, now: int64, notes: var seq[string]) =
  ## Moves a verified file from the cache to `rel`, records it, then removes
  ## the item's previous version if that is safe.
  checkOwner(root, st, m, item, rel)
  let dest = root / rel
  let hash = sha256File(src)
  createDir(dest.parentDir)
  moveFile(src, dest)
  syncDir(dest.parentDir)
  let old = st.getOrDefault(item.name)
  # Record the new install first: it is in place whatever happens next.
  st[item.name] = ItemState(version: version, sha256: hash, sourceSha256: sourceHash,
                            file: rel, spec: specOf(item), lastChecked: now)
  # Remove the previous file only if this tool installed it, it sits in
  # the same folder under a different name (tool-1.2.iso -> tool-1.3.iso),
  # it is still exactly what was installed, and no other item claims it.
  let oldPath = root / old.file
  if old.file.len > 0 and not samePath(old.file, rel) and isSafeRelative(old.file) and
      samePath(parentDir(normRel(old.file)), parentDir(rel)) and
      ownerOf(root, st, m, old.file, item.name, installing = false).len == 0 and
      fileExists(oldPath) and not isSameFile(oldPath, dest) and
      sha256File(oldPath) == old.sha256:
    try:
      removeFile(oldPath)
    except OSError as e:
      notes.add "could not remove previous version " & old.file & ": " & e.msg

proc placeFolder(root: string, m: Manifest, item: Item, st: var State, zipPath,
                 version, sourceHash: string, now: int64, notes: var seq[string]) =
  ## Unpacks a verified archive into a staging folder, then swaps it in for
  ## the item's folder. The folder must be new, empty, or this item's own.
  let rel = normRel(item.dir)
  let dest = root / rel
  checkOwner(root, st, m, item, rel)
  let cur = st.getOrDefault(item.name)
  if fileExists(dest):
    raise newException(SourceError, rel & " is a file, not a folder")
  if dirExists(dest) and not samePath(cur.file, rel):
    for _ in walkDir(dest):
      raise newException(SourceError, rel & " already has files that this item didn't " &
        "install; empty or move that folder first")
  let base = cacheDir(root) / cacheBase(item.name)
  let stage = base & ".new"
  let previous = base & ".old"
  removeDir(stage)
  removeDir(previous)
  try:
    extractAllTo(zipPath, stage)
    syncDir(stage)
    createDir(dest.parentDir)
    if dirExists(dest):
      moveDir(dest, previous)
      try:
        moveDir(stage, dest)
      except OSError:
        moveDir(previous, dest) # put the old version back
        raise
    else:
      moveDir(stage, dest)
    syncDir(dest.parentDir)
    st[item.name] = ItemState(version: version, sha256: treeHash(dest),
                              sourceSha256: sourceHash, file: rel, spec: specOf(item),
                              lastChecked: now)
    try:
      removeDir(previous)
    except OSError as e:
      notes.add "could not remove the previous version's files: " & e.msg
  finally:
    removeDir(stage)

proc install(root: string, m: Manifest, item: Item, r: Resolved, st: var State,
             http: Http, now: int64): Outcome =
  let rel = targetFile(item, r)
  if rel.len > 0: checkOwner(root, st, m, item, rel)
  let base = cacheDir(root) / cacheBase(item.name)
  let part = base & ".part"
  let single = base & ".one"
  createDir(cacheDir(root))
  if fileExists(part): removeFile(part)
  removeDir(single)
  try:
    http.download(r.url, part)
    let got = sha256File(part)
    if r.sha256.len > 0 and got != r.sha256:
      raise newException(SourceError,
        "checksum mismatch for " & r.fileName & ": expected " & r.sha256 & ", got " & got)
    let cur = st.getOrDefault(item.name)
    let version = if isContentTracked(item): got[0 ..< 12] else: r.version
    if isContentTracked(item) and cur.file.len > 0 and existsAt(root / cur.file) and
        cur.sourceSha256 == got and cur.spec == specOf(item):
      st[item.name].lastChecked = now
      return Outcome(name: item.name, action: aUpToDate, fromVersion: cur.version,
                     toVersion: cur.version)
    syncFile(part)
    var notes: seq[string]
    if r.sha256.len == 0:
      notes.add "installed WITHOUT checksum verification"
    case item.extract
    of "":
      placeFile(root, m, item, st, part, rel, version, got, now, notes)
    of "all":
      placeFolder(root, m, item, st, part, version, got, now, notes)
    else:
      let name = extractOneTo(part, item.extract, single)
      placeFile(root, m, item, st, single / name, normRel(item.dir & "/" & name),
                version, got, now, notes)
    result = Outcome(name: item.name, action: aUpdated, fromVersion: cur.version,
                     toVersion: version, message: notes.join("; "))
  finally:
    if fileExists(part): removeFile(part)
    removeDir(single)

proc processItem(root: string, m: Manifest, item: Item, st: var State, http: Http,
                 now: int64, opts: Options): Outcome =
  let cur = st.getOrDefault(item.name)
  let installed = cur.file.len > 0 and existsAt(root / cur.file)
  # A last check in the future (wrong clock) or before 1970 counts as stale.
  let age = if cur.lastChecked <= 0 or cur.lastChecked > now: high(int64)
            else: now - cur.lastChecked
  # Skip only if the manifest entry is unchanged since the last check.
  if not opts.force and item.checkEveryHours > 0 and installed and
      cur.spec == specOf(item) and age < int64(item.checkEveryHours) * 3600:
    return Outcome(name: item.name, action: aSkipped, fromVersion: cur.version)

  let r = resolve(item, http)
  if isContentTracked(item):
    if not opts.dryRun:
      return install(root, m, item, r, st, http, now)
    if installed and cur.spec == specOf(item):
      return Outcome(name: item.name, action: aUpToDate, fromVersion: cur.version,
                     toVersion: cur.version,
                     message: "no version to compare; only update can tell if it changed")
    return Outcome(name: item.name, action: aWouldUpdate, fromVersion: cur.version,
                   toVersion: "(latest)")

  let sameTarget =
    case item.extract
    of "", "all": samePath(cur.file, targetFile(item, r))
    else: samePath(parentDir(normRel(cur.file)), item.dir)
  let installedFrom = if cur.sourceSha256.len > 0: cur.sourceSha256 else: cur.sha256
  let sameBytes = r.sha256.len == 0 or r.sha256 == installedFrom
  if installed and sameTarget and sameBytes and cur.version == r.version:
    if not opts.dryRun:
      st[item.name].lastChecked = now
      st[item.name].spec = specOf(item)
    return Outcome(name: item.name, action: aUpToDate, fromVersion: cur.version,
                   toVersion: r.version)
  if opts.dryRun:
    let rel = targetFile(item, r)
    if rel.len > 0:
      checkOwner(root, st, m, item, rel)
      # Track the simulated install so later items see what update would see.
      st.mgetOrPut(item.name, ItemState()).file = rel
    return Outcome(name: item.name, action: aWouldUpdate, fromVersion: cur.version,
                   toVersion: r.version)
  install(root, m, item, r, st, http, now)

proc runUpdate*(root: string, m: Manifest, http: Http, now: int64,
                opts: Options): seq[Outcome] =
  var st = loadState(statePath(root))
  var found = opts.only.len == 0
  for item in m.items:
    if opts.only.len > 0 and item.name != opts.only: continue
    found = true
    let o =
      try: processItem(root, m, item, st, http, now, opts)
      except CatchableError as e:
        Outcome(name: item.name, action: aFailed,
                fromVersion: st.getOrDefault(item.name).version, message: e.msg)
    result.add o
    # Save after every item so an interrupted run keeps finished work.
    if not opts.dryRun:
      try:
        saveState(statePath(root), st)
      except CatchableError as e:
        result.add Outcome(name: "(state file)", action: aFailed,
                           message: "could not save state, stopping: " & e.msg)
        return
  if not found:
    result.add Outcome(name: opts.only, action: aFailed, message: "no such item in the manifest")

type
  VerifyResult* = object
    name*, file*: string
    ok*: bool
    message*: string

proc verifyInstalled*(root: string, m: Manifest, only = ""): seq[VerifyResult] =
  ## Re-hashes installed files and compares them with the recorded hashes.
  let st = loadState(statePath(root))
  for item in m.items:
    if only.len > 0 and item.name != only: continue
    let s = st.getOrDefault(item.name)
    if s.file.len == 0:
      result.add VerifyResult(name: item.name, ok: false, message: "not installed")
    elif not existsAt(root / s.file):
      result.add VerifyResult(name: item.name, file: s.file, ok: false, message: "file missing")
    else:
      let got =
        try: installedHash(root / s.file)
        except CatchableError as e:
          result.add VerifyResult(name: item.name, file: s.file, ok: false,
                                  message: "cannot read: " & e.msg)
          continue
      if got != s.sha256:
        result.add VerifyResult(name: item.name, file: s.file, ok: false,
                                message: "hash differs from when it was installed")
      else:
        result.add VerifyResult(name: item.name, file: s.file, ok: true)
