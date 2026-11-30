# SPDX-License-Identifier: GPL-3.0-or-later
## What is installed on the drive right now. Lives on the drive itself, so any
## machine the drive is plugged into sees the same state.

import std/[json, os, sequtils, strutils, tables]
import util, manifest

type
  ItemState* = object
    version*: string
    sha256*: string      ## hash of what is installed (a file, or a whole unpacked folder)
    sourceSha256*: string ## hash of the download it came from
    file*: string        ## installed file, relative to the toolkit root
    spec*: string        ## fingerprint of the manifest entry it was installed from
    files*: seq[(string, string)] ## for an unpacked folder: each shipped file and its hash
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
    # Paths in this file are only trusted if they stay inside the root; an
    # entry that doesn't is treated as not installed.
    let file = node{"file"}.getStr
    if file.len > 0 and not isSafeRelative(file):
      result[name] = ItemState()
      continue
    let lc = node{"last_checked"}
    result[name] = ItemState(
      version: node{"version"}.getStr,
      sha256: node{"sha256"}.getStr,
      sourceSha256: node{"source_sha256"}.getStr,
      file: normRel(file),
      spec: node{"spec"}.getStr,
      files: (block:
        var fs: seq[(string, string)]
        for k, v in node{"files"}.getFields:
          if isSafeRelative(k) and normRel(k).split('/').allIt(isSafeFileName(it)):
            fs.add (normRel(k), v.getStr)
        fs),
      lastChecked: (if lc != nil and lc.kind == JInt: lc.getBiggestInt.int64 else: 0))

proc saveState*(path: string, state: State) =
  ## Writes to a temporary file, then renames it over the old one, so an
  ## unplugged drive never leaves a half-written state file.
  var root = newJObject()
  for name, s in state.pairs:
    root[name] = %*{"version": s.version, "sha256": s.sha256, "source_sha256": s.sourceSha256, "file": s.file,
                    "spec": s.spec, "last_checked": s.lastChecked}
    if s.files.len > 0:
      var fs = newJObject()
      for (k, v) in s.files: fs[k] = %v
      root[name]["files"] = fs
  createDir(path.parentDir)
  let tmp = path & ".tmp"
  writeFile(tmp, root.pretty & "\n")
  syncFile(tmp)
  moveFile(tmp, path)
  syncDir(path.parentDir)
