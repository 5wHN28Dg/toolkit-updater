## The update engine: for each item, ask its source what is newest, and if it
## differs from what is installed, download into the cache, verify, and move it
## into place. A file is only ever replaced by a fully downloaded, verified one.

import std/[json, os, sequtils, sets, strutils, tables]
import manifest, state, adapters, util, archive

type
  Action* = enum
    aUpToDate = "up to date"
    aUnknown = "can't tell without downloading"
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

proc throughSymlink(root, rel: string): bool =
  ## True when any part of root/rel below the root is a symbolic link.
  var p = root
  for part in normRel(rel).split('/'):
    p = p / part
    if symlinkExists(p): return true
  false

proc moveAside(path, dest: string, reserved: HashSet[string]): string =
  ## Renames a file or folder of yours that is in the way to
  ## NAME.before-update (or NAME.before-update-2, ...) and returns the new path.
  ## Never picks a name the new version ships (`reserved`, relative to dest).
  proc taken(p: string): bool =
    existsAt(p) or symlinkExists(p) or pathKey(p.relativePath(dest)) in reserved
  result = path & ".before-update"
  var n = 2
  while taken(result):
    result = path & ".before-update-" & $n
    inc n
  if dirExists(path): moveDir(path, result) else: moveFile(path, result)

proc pruneEmpty(dir, stopAt: string) =
  ## Removes `dir` and its parents up to `stopAt` while they are empty.
  var d = dir
  while d.startsWith(stopAt & "/") and dirExists(d) and
      not symlinkExists(d):
    for _ in walkDir(d): return
    removeDir(d)
    d = d.parentDir

proc placeFolder(root: string, m: Manifest, item: Item, st: var State, zipPath,
                 version, sourceHash: string, now: int64, notes: var seq[string],
                 unpacker: Unpacker) =
  ## Unpacks a verified archive into a staging folder, then updates the item's
  ## folder in place, file by file. Nothing of yours is deleted: a file you
  ## added or edited that is in the way is renamed to NAME.before-update, and
  ## a file the old version shipped is removed only if it is unchanged and the
  ## new version doesn't ship it. If the run stops halfway, the next run
  ## finishes the job (files already at the new version are skipped).
  let rel = normRel(item.dir)
  let dest = root / rel
  checkOwner(root, st, m, item, rel)
  if throughSymlink(root, rel):
    raise newException(SourceError, rel & " is (or is inside) a symbolic link; refusing to " &
      "update through it")
  if fileExists(dest):
    raise newException(SourceError, rel & " is a file, not a folder")
  let cur = st.getOrDefault(item.name)
  let ownFolder = samePath(cur.file, rel)
  let base = cacheDir(root) / cacheBase(item.name)
  let stage = base & ".new"
  let pendingPath = base & ".pending"
  if symlinkExists(stage): removeFile(stage)
  removeDir(stage)
  try:
    unpacker.all(zipPath, stage)
    let shipped = fileHashes(stage)
    # Names are compared the way exFAT does: ignoring case.
    var newHash: Table[string, string]
    var newDirs: HashSet[string] # folders the new version's files sit in
    for (r, h) in shipped:
      newHash[pathKey(r)] = h
      var d = r
      while '/' in d:
        d = d[0 ..< d.rfind('/')]
        newDirs.incl pathKey(d)
    var newSet: HashSet[string]
    for k in newHash.keys: newSet.incl k
    # Files this item shipped before: the recorded install, plus whatever an
    # interrupted run had started installing (noted in `pendingPath`).
    var before: Table[string, string]
    var beforeNames: seq[(string, string)]
    if ownFolder:
      for (r, h) in cur.files: beforeNames.add (r, h)
    if fileExists(pendingPath):
      try:
        for k, v in parseFile(pendingPath).getFields:
          if isSafeRelative(k) and normRel(k).split('/').allIt(isSafeFileName(it)):
            beforeNames.add (normRel(k), v.getStr)
      except CatchableError: discard
    for (r, h) in beforeNames: before[pathKey(r)] = h
    let plainOld = if not ownFolder and cur.file.len > 0 and isSafeRelative(cur.file) and
                       pathKey(cur.file).startsWith(pathKey(rel) & "/"):
                     normRel(cur.file).relativePath(rel)
                   else: ""
    # A folder this item doesn't own yet may only hold its previous plain
    # download, or files this item shipped or is shipping.
    if dirExists(dest) and not ownFolder:
      for f in walkDirRec(dest, yieldFilter = {pcFile, pcLinkToFile, pcDir, pcLinkToDir},
                          relative = true):
        let k = pathKey(f)
        let full = dest / f
        let isFile = fileExists(full) and not symlinkExists(full)
        let ok =
          (plainOld.len > 0 and (k == pathKey(plainOld) or
                                 pathKey(plainOld).startsWith(k & "/"))) or
          (dirExists(full) and not symlinkExists(full) and
            (k in newDirs or toSeq(before.keys).anyIt(it.startsWith(k & "/")))) or
          (isFile and k in newHash and sha256File(full) == newHash[k]) or
          (isFile and k in before and sha256File(full) == before[k])
        if not ok:
          raise newException(SourceError, rel & " already has files that this item didn't " &
            "install; empty or move that folder first")
    # Check every path before moving anything, so a refusal leaves the
    # folder as it was.
    for (r, _) in shipped:
      if throughSymlink(root, rel & "/" & r):
        raise newException(SourceError, rel & "/" & r & " goes through a symbolic link")
    # Set-aside copies never take a name either version ships.
    var reserved = newSet + newDirs
    for k in before.keys:
      reserved.incl k
    # Note what this run installs, so an interrupted run can be finished.
    var pending = newJObject()
    for (r, h) in beforeNames: pending[r] = %h
    for (r, h) in shipped: pending[r] = %h
    writeFile(pendingPath, $pending)
    syncFile(pendingPath)
    proc ours(path, key: string): bool =
      ## An unchanged file this item shipped (before, or as its plain download).
      fileExists(path) and not symlinkExists(path) and (
        (key in before and sha256File(path) == before[key]) or
        (plainOld.len > 0 and key == pathKey(plainOld) and sha256File(path) == cur.sha256))
    var aside, keptEdited: seq[string]
    createDir(dest)
    # 1. Put each new file in place.
    for (r, h) in shipped:
      var p = dest
      var sub = ""
      let parts = r.split('/')
      for part in parts[0 ..< ^1]:
        p = p / part
        sub = if sub.len == 0: part else: sub & "/" & part
        if fileExists(p):
          if ours(p, pathKey(sub)): removeFile(p)
          else: aside.add moveAside(p, dest, reserved)
        if not dirExists(p): createDir(p)
      let target = dest / r
      if dirExists(target):
        aside.add moveAside(target, dest, reserved)
      elif fileExists(target):
        if sha256File(target) == h: continue # already this version
        if not ours(target, pathKey(r)): # added, edited or damaged
          aside.add moveAside(target, dest, reserved)
      moveFile(stage / r, target)
    # 2. Remove files only an earlier version shipped, if still unchanged.
    let asideKeys = toHashSet(aside.mapIt(pathKey(it.relativePath(dest))))
    for (r, h) in beforeNames:
      let k = pathKey(r)
      if k in newSet or k in asideKeys or not isSafeRelative(r): continue
      let t = dest / r
      if throughSymlink(root, rel & "/" & r) or not fileExists(t): continue
      if sha256File(t) == h:
        removeFile(t)
        pruneEmpty(t.parentDir, dest)
      elif r notin keptEdited:
        keptEdited.add r
    # 3. Turning a plain download into a folder: remove that download if it
    # is still unchanged, not a new file, and nobody else's.
    if plainOld.len > 0 and pathKey(plainOld) notin newSet and
        ownerOf(root, st, m, cur.file, item.name, installing = false).len == 0 and
        fileExists(root / cur.file) and sha256File(root / cur.file) == cur.sha256:
      removeFile(root / cur.file)
      pruneEmpty((root / cur.file).parentDir, dest)
    syncDir(dest)
    st[item.name] = ItemState(version: version, sha256: treeHash(shipped), files: shipped,
                              sourceSha256: sourceHash, file: rel, spec: specOf(item),
                              lastChecked: now)
    if aside.len > 0:
      notes.add "kept your copies as: " & aside.mapIt(it.relativePath(root)).join(", ")
    if keptEdited.len > 0:
      notes.add "left your edited " & keptEdited.join(", ") &
        " (the new version no longer ships them)"
    removeFile(pendingPath)
  finally:
    if symlinkExists(stage): removeFile(stage)
    removeDir(stage)

proc install(root: string, m: Manifest, item: Item, r: Resolved, st: var State,
             http: Http, unpacker: Unpacker, now: int64): Outcome =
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
      placeFolder(root, m, item, st, part, version, got, now, notes, unpacker)
    else:
      let name = unpacker.one(part, item.extract, single)
      if not isSafeFileName(name) or not fileExists(single / name):
        raise newException(SourceError, "unpacking returned an unexpected file name")
      placeFile(root, m, item, st, single / name, normRel(item.dir & "/" & name),
                version, got, now, notes)
    result = Outcome(name: item.name, action: aUpdated, fromVersion: cur.version,
                     toVersion: version, message: notes.join("; "))
  finally:
    if fileExists(part): removeFile(part)
    removeDir(single)

proc processItem(root: string, m: Manifest, item: Item, st: var State, http: Http,
                 unpacker: Unpacker, now: int64, opts: Options): Outcome =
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
      return install(root, m, item, r, st, http, unpacker, now)
    if installed and cur.spec == specOf(item):
      return Outcome(name: item.name, action: aUnknown, fromVersion: cur.version,
                     message: "it has no version; update downloads it and compares")
    return Outcome(name: item.name, action: aWouldUpdate, fromVersion: cur.version,
                   toVersion: "(latest)")

  let sameTarget =
    case item.extract
    of "", "all": samePath(cur.file, targetFile(item, r))
    else: samePath(parentDir(normRel(cur.file)), item.dir)
  let installedFrom = if cur.sourceSha256.len > 0: cur.sourceSha256 else: cur.sha256
  let sameBytes = r.sha256.len == 0 or r.sha256 == installedFrom
  # A changed manifest entry (e.g. a different `extract`) reinstalls.
  let sameSpec = cur.spec.len == 0 or cur.spec == specOf(item)
  if installed and sameTarget and sameBytes and sameSpec and cur.version == r.version:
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
  install(root, m, item, r, st, http, unpacker, now)

proc runUpdate*(root: string, m: Manifest, http: Http, now: int64, opts: Options,
                unpacker = inProcessUnpacker()): seq[Outcome] =
  ## `unpacker` defaults to unpacking in this process, which is only safe in
  ## tests; the command line passes `isolatedUnpacker`.
  var st = loadState(statePath(root))
  var found = opts.only.len == 0
  for item in m.items:
    if opts.only.len > 0 and item.name != opts.only: continue
    found = true
    let o =
      try: processItem(root, m, item, st, http, unpacker, now, opts)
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
    elif dirExists(root / s.file):
      # An unpacked folder: every shipped file must be intact; files added
      # later (settings) are fine.
      var problem = ""
      for (rel, h) in s.files:
        let f = root / s.file / rel
        if not fileExists(f):
          problem = rel & " is missing"
          break
        let got =
          try: sha256File(f)
          except CatchableError as e: "cannot read: " & e.msg
        if got != h:
          problem = rel & " differs from when it was installed"
          break
      if s.files.len == 0: problem = "no record of the installed files"
      result.add VerifyResult(name: item.name, file: s.file, ok: problem.len == 0,
                              message: problem)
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
