## Unpacking verified zip downloads. Every entry path is checked before
## anything is written, so an archive can't place files outside the folder
## it is unpacked into.

import std/[algorithm, os, sets, strutils]
import zippy/ziparchives
import manifest, util

type ArchiveError* = object of CatchableError

const maxUnpackedBytes* = 16'i64 * 1024 * 1024 * 1024 ## refuse zip bombs

proc fail(msg: string) {.noreturn.} =
  raise newException(ArchiveError, msg)

proc isSafeEntry*(p: string): bool =
  ## A relative path whose every part is a file name we are willing to create.
  if not isSafeRelative(p): return false
  for part in normRel(p).split('/'):
    if not isSafeFileName(part): return false
  true

proc listFiles(reader: ZipArchiveReader): seq[string] =
  for f in reader.walkFiles: result.add f
  if result.len == 0: fail("archive has no files")
  for f in result:
    if not isSafeEntry(f): fail("archive entry has an unsafe path: " & f.escape)

proc commonTop(files: seq[string]): string =
  ## The single top-level folder every entry sits in, or "".
  for f in files:
    let parts = normRel(f).split('/')
    if parts.len < 2: return ""
    if result.len == 0: result = parts[0]
    elif parts[0] != result: return ""

proc extractAllTo*(zipPath, destDir: string) =
  ## Unpacks every file into `destDir`. When everything sits in one top-level
  ## folder (app-1.2/...), that folder is dropped.
  let reader = openZipArchive(zipPath)
  defer: reader.close()
  let files = listFiles(reader)
  let top = commonTop(files)
  var seen: HashSet[string]
  var total: int64
  for f in files:
    var rel = normRel(f)
    if top.len > 0: rel = rel[top.len + 1 .. ^1]
    let key = pathKey(rel)
    if key in seen: fail("archive has two entries for " & rel)
    seen.incl key
    let data = reader.extractFile(f)
    total += data.len
    if total > maxUnpackedBytes: fail("archive unpacks to more than 16 GiB")
    let dest = destDir / rel
    createDir(dest.parentDir)
    writeFile(dest, data)
    syncFile(dest)

proc extractOneTo*(zipPath, pattern, destDir: string): string =
  ## Unpacks the one file whose name matches `pattern` into `destDir` and
  ## returns its name.
  let reader = openZipArchive(zipPath)
  defer: reader.close()
  var matches: seq[string]
  for f in listFiles(reader):
    if matchGlob(pattern, extractFilename(normRel(f))): matches.add f
  if matches.len != 1:
    fail("\"" & pattern & "\" must match exactly one file in the archive, matched " &
         $matches.len)
  result = extractFilename(normRel(matches[0]))
  let dest = destDir / result
  createDir(destDir)
  writeFile(dest, reader.extractFile(matches[0]))
  syncFile(dest)

proc treeHash*(dir: string): string =
  ## One SHA-256 for a whole folder: every file's relative path and hash.
  var lines: seq[string]
  for f in walkDirRec(dir, relative = true):
    lines.add f.replace('\\', '/') & "\0" & sha256File(dir / f)
  lines.sort()
  sha256Of(lines.join("\n"))
