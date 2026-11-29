## The update engine: for each item, ask its source what is newest, and if it
## differs from what is installed, download into the cache, verify, and move it
## into place. A file is only ever replaced by a fully downloaded, verified one.

import std/[os, strutils, tables]
import manifest, state, adapters, util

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

proc cacheName(name: string): string =
  ## Item names are free text; make a safe file name for the partial download.
  for c in name:
    if result.len >= 64: break
    result.add(if c in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.'}: c else: '_')
  result.add "-" & sha256Of(name)[0 ..< 8] & ".part"

proc targetFile(item: Item, r: Resolved): string =
  ## Install location relative to the root, always with '/' separators.
  if item.path.len > 0: normRel(item.path)
  else: normRel(item.dir & "/" & r.fileName)

proc isSameFile(a, b: string): bool =
  try: sameFile(a, b) except OSError: false

proc ownerOf(root: string, st: State, m: Manifest, rel, exceptName: string,
             installing: bool): string =
  ## Name of another current item that owns `rel`, or "". Every `path` item
  ## owns its manifest path and every item owns the file it has installed.
  ## Items no longer in the manifest don't count, so renaming an item frees
  ## its file. Besides comparing names, ask the filesystem whether `rel`
  ## already *is* the owned file: exFAT folds names in ways a string compare
  ## can't match. When installing, an item that already holds `rel` keeps it.
  let target = root / rel
  let targetExists = fileExists(target)
  proc hits(owned: string): bool =
    owned.len > 0 and (samePath(owned, rel) or
      (targetExists and isSameFile(target, root / owned)))
  if installing and hits(st.getOrDefault(exceptName).file):
    return ""
  var current: Table[string, Item]
  for it in m.items:
    if it.name == exceptName: continue
    current[it.name] = it
    if it.path.len > 0 and hits(it.path):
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
           pathKey(item.dir) & "\0" & $item.allowUnverified)

proc checkOwner(root: string, st: State, m: Manifest, item: Item, rel: string) =
  let owner = ownerOf(root, st, m, rel, item.name, installing = true)
  if owner.len > 0:
    raise newException(SourceError, rel & " belongs to item \"" & owner &
      "\" (to move a file between items, give the other item a new path first " &
      "and run update, then this one)")

proc install(root: string, m: Manifest, item: Item, r: Resolved, st: var State,
             http: Http, now: int64): Outcome =
  let rel = targetFile(item, r)
  let dest = root / rel
  checkOwner(root, st, m, item, rel)
  let part = cacheDir(root) / cacheName(item.name)
  createDir(cacheDir(root))
  if fileExists(part): removeFile(part)
  try:
    http.download(r.url, part)
    let got = sha256File(part)
    if r.sha256.len > 0 and got != r.sha256:
      raise newException(SourceError,
        "checksum mismatch for " & r.fileName & ": expected " & r.sha256 & ", got " & got)
    syncFile(part)
    createDir(dest.parentDir)
    moveFile(part, dest)
    syncDir(dest.parentDir)
    let old = st.getOrDefault(item.name)
    # Record the new install first: it is in place whatever happens next.
    st[item.name] = ItemState(version: r.version, sha256: got, file: rel,
                              spec: specOf(item), lastChecked: now)
    result = Outcome(name: item.name, action: aUpdated, fromVersion: old.version,
                     toVersion: r.version)
    var notes: seq[string]
    if r.sha256.len == 0:
      notes.add "installed WITHOUT checksum verification"
    # Remove the previous file only if this tool installed it, it sits in
    # the same folder under a different name (tool-1.2.iso -> tool-1.3.iso),
    # and no other item claims it.
    let oldPath = root / old.file
    if old.file.len > 0 and not samePath(old.file, rel) and isSafeRelative(old.file) and
        samePath(parentDir(normRel(old.file)), parentDir(rel)) and
        ownerOf(root, st, m, old.file, item.name, installing = false).len == 0 and
        fileExists(oldPath) and not isSameFile(oldPath, dest) and
        sha256File(oldPath) == old.sha256: # still exactly what we installed
      try:
        removeFile(oldPath)
      except OSError as e:
        notes.add "could not remove previous version " & old.file & ": " & e.msg
    result.message = notes.join("; ")
  finally:
    if fileExists(part): removeFile(part)

proc processItem(root: string, m: Manifest, item: Item, st: var State, http: Http,
                 now: int64, opts: Options): Outcome =
  let cur = st.getOrDefault(item.name)
  let installed = cur.file.len > 0 and fileExists(root / cur.file)
  # A last check in the future (wrong clock) or before 1970 counts as stale.
  let age = if cur.lastChecked <= 0 or cur.lastChecked > now: high(int64)
            else: now - cur.lastChecked
  # Skip only if the manifest entry is unchanged since the last check.
  if not opts.force and item.checkEveryHours > 0 and installed and
      cur.spec == specOf(item) and age < int64(item.checkEveryHours) * 3600:
    return Outcome(name: item.name, action: aSkipped, fromVersion: cur.version)

  let r = resolve(item, http)
  let sameTarget = samePath(cur.file, targetFile(item, r))
  let sameBytes = r.sha256.len == 0 or r.sha256 == cur.sha256
  if installed and sameTarget and sameBytes and cur.version == r.version:
    if not opts.dryRun:
      st[item.name].lastChecked = now
      st[item.name].spec = specOf(item)
    return Outcome(name: item.name, action: aUpToDate, fromVersion: cur.version,
                   toVersion: r.version)
  if opts.dryRun:
    let rel = targetFile(item, r)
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
    elif not fileExists(root / s.file):
      result.add VerifyResult(name: item.name, file: s.file, ok: false, message: "file missing")
    else:
      let got =
        try: sha256File(root / s.file)
        except CatchableError as e:
          result.add VerifyResult(name: item.name, file: s.file, ok: false,
                                  message: "cannot read: " & e.msg)
          continue
      if got != s.sha256:
        result.add VerifyResult(name: item.name, file: s.file, ok: false,
                                message: "hash differs from when it was installed")
      else:
        result.add VerifyResult(name: item.name, file: s.file, ok: true)
