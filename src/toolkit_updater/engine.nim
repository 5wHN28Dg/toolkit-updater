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

const
  dataDirName* = ".toolkit-updater"

proc dataDir*(root: string): string = root / dataDirName
proc manifestPath*(root: string): string = dataDir(root) / "manifest.json"
proc statePath*(root: string): string = dataDir(root) / "state.json"
proc cacheDir*(root: string): string = dataDir(root) / "cache"

proc cacheName(name: string): string =
  ## Item names are free text; make a safe file name for the partial download.
  for c in name:
    result.add(if c in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.'}: c else: '_')
  result.add "-" & sha256Of(name)[0 ..< 8] & ".part"

proc targetFile(item: Item, r: Resolved): string =
  ## Install location relative to the root, always with '/' separators.
  if item.path.len > 0: item.path.replace('\\', '/')
  else: item.dir.replace('\\', '/').strip(leading = false, chars = {'/'}) & "/" & r.fileName

proc install(root: string, item: Item, r: Resolved, st: var State,
             http: Http, now: int64): Outcome =
  let rel = targetFile(item, r)
  let dest = root / rel
  let part = cacheDir(root) / cacheName(item.name)
  createDir(cacheDir(root))
  if fileExists(part): removeFile(part)
  try:
    http.download(r.url, part)
    let got = sha256File(part)
    if r.sha256.len > 0 and got != r.sha256:
      raise newException(SourceError,
        "checksum mismatch for " & r.fileName & ": expected " & r.sha256 & ", got " & got)
    createDir(dest.parentDir)
    moveFile(part, dest)
    let old = st.getOrDefault(item.name)
    # Remove the previous file only if this tool installed it and it now
    # lives under a different name (e.g. tool-1.2.iso -> tool-1.3.iso).
    if old.file.len > 0 and old.file != rel and isSafeRelative(old.file) and
        fileExists(root / old.file):
      removeFile(root / old.file)
    st[item.name] = ItemState(version: r.version, sha256: got, file: rel, lastChecked: now)
    result = Outcome(name: item.name, action: aUpdated, fromVersion: old.version,
                     toVersion: r.version)
    if r.sha256.len == 0:
      result.message = "installed WITHOUT checksum verification"
  finally:
    if fileExists(part): removeFile(part)

proc processItem(root: string, item: Item, st: var State, http: Http,
                 now: int64, opts: Options): Outcome =
  let cur = st.getOrDefault(item.name)
  let installed = cur.file.len > 0 and fileExists(root / cur.file)
  if not opts.force and item.checkEveryHours > 0 and installed and
      now - cur.lastChecked < int64(item.checkEveryHours) * 3600:
    return Outcome(name: item.name, action: aSkipped, fromVersion: cur.version)

  let r = resolve(item, http)
  let sameTarget = cur.file == targetFile(item, r)
  if installed and sameTarget and cur.version == r.version:
    if not opts.dryRun:
      st[item.name].lastChecked = now
    return Outcome(name: item.name, action: aUpToDate, fromVersion: cur.version,
                   toVersion: r.version)
  if opts.dryRun:
    return Outcome(name: item.name, action: aWouldUpdate, fromVersion: cur.version,
                   toVersion: r.version)
  install(root, item, r, st, http, now)

proc runUpdate*(root: string, m: Manifest, http: Http, now: int64,
                opts: Options): seq[Outcome] =
  var st = loadState(statePath(root))
  var found = opts.only.len == 0
  for item in m.items:
    if opts.only.len > 0 and item.name != opts.only: continue
    found = true
    let o =
      try: processItem(root, item, st, http, now, opts)
      except CatchableError as e:
        Outcome(name: item.name, action: aFailed,
                fromVersion: st.getOrDefault(item.name).version, message: e.msg)
    result.add o
    # Save after every item so an interrupted run keeps finished work.
    if not opts.dryRun:
      saveState(statePath(root), st)
  if not found:
    result.add Outcome(name: opts.only, action: aFailed, message: "no such item in the manifest")

type
  VerifyResult* = object
    name*, file*: string
    ok*: bool
    message*: string

proc verifyInstalled*(root: string, m: Manifest): seq[VerifyResult] =
  ## Re-hashes every installed file and compares it with the recorded hash.
  let st = loadState(statePath(root))
  for item in m.items:
    let s = st.getOrDefault(item.name)
    if s.file.len == 0:
      result.add VerifyResult(name: item.name, ok: false, message: "not installed")
    elif not fileExists(root / s.file):
      result.add VerifyResult(name: item.name, file: s.file, ok: false, message: "file missing")
    elif sha256File(root / s.file) != s.sha256:
      result.add VerifyResult(name: item.name, file: s.file, ok: false,
                              message: "hash differs from when it was installed")
    else:
      result.add VerifyResult(name: item.name, file: s.file, ok: true)
