## What is installed on the drive right now. Lives on the drive itself, so any
## machine the drive is plugged into sees the same state.

import std/[json, os, tables]
import util

type
  ItemState* = object
    version*: string
    sha256*: string
    file*: string        ## installed file, relative to the toolkit root
    spec*: string        ## fingerprint of the manifest entry it was installed from
    lastChecked*: int64  ## unix seconds

  State* = Table[string, ItemState]

  StateError* = object of CatchableError

proc loadState*(path: string): State =
  if not fileExists(path): return
  let root =
    try: parseFile(path)
    except JsonParsingError, IOError, OSError:
      raise newException(StateError, "cannot read state file " & path & ": " &
        getCurrentExceptionMsg())
  if root.kind != JObject:
    raise newException(StateError, "state file " & path & " is not a JSON object")
  for name, node in root.pairs:
    if node.kind != JObject: continue
    let lc = node{"last_checked"}
    result[name] = ItemState(
      version: node{"version"}.getStr,
      sha256: node{"sha256"}.getStr,
      file: node{"file"}.getStr,
      spec: node{"spec"}.getStr,
      lastChecked: (if lc != nil and lc.kind == JInt: lc.getBiggestInt.int64 else: 0))

proc saveState*(path: string, state: State) =
  ## Writes to a temporary file, then renames it over the old one, so an
  ## unplugged drive never leaves a half-written state file.
  var root = newJObject()
  for name, s in state.pairs:
    root[name] = %*{"version": s.version, "sha256": s.sha256, "file": s.file,
                    "spec": s.spec, "last_checked": s.lastChecked}
  createDir(path.parentDir)
  let tmp = path & ".tmp"
  writeFile(tmp, root.pretty & "\n")
  syncFile(tmp)
  moveFile(tmp, path)
  syncDir(path.parentDir)
