# SPDX-License-Identifier: GPL-3.0-or-later
## Unpacking verified zip downloads. Every entry path is checked before
## anything is written, so an archive can't place files outside the folder
## it is unpacked into.
##
## The zip library (zippy) can crash outright on a malformed archive and
## unpacks each file in memory, so the updater never calls it in its own
## process: `isolatedUnpacker` runs a copy of the updater (`__unpack`) as a
## child with a memory cap, and a crash or zip bomb only fails that item.

import std/[algorithm, os, osproc, sets, strutils, streams]
import zippy/ziparchives
import manifest, util
when defined(posix): import std/posix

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

proc fileHashes*(dir: string): seq[(string, string)] =
  ## Every file under `dir` as (relative path with '/', SHA-256), sorted.
  for f in walkDirRec(dir, relative = true):
    result.add (f.replace('\\', '/'), sha256File(dir / f))
  result.sort()

proc treeHash*(files: openArray[(string, string)]): string =
  ## One SHA-256 for a set of files: every file's relative path and hash.
  var lines: seq[string]
  for (rel, h) in files: lines.add rel & "\0" & h
  lines.sort()
  sha256Of(lines.join("\n"))

type
  Unpacker* = object
    all*: proc (zipPath, destDir: string) {.closure.}
    one*: proc (zipPath, pattern, destDir: string): string {.closure.}

const
  helperCommand* = "__unpack"
  helperMemoryLimit* = 4'i64 * 1024 * 1024 * 1024 ## address-space cap for the child

proc inProcessUnpacker*(): Unpacker =
  ## Unpacks in this process. Only for tests and the child itself.
  result.all = proc (zipPath, destDir: string) = extractAllTo(zipPath, destDir)
  result.one = proc (zipPath, pattern, destDir: string): string =
    extractOneTo(zipPath, pattern, destDir)

proc runChild(exe: string, args: seq[string]): string =
  let p = startProcess(exe, args = args, options = {poStdErrToStdOut})
  defer: p.close()
  # Keep only the end of the output, however much the child prints.
  var output = ""
  let s = p.outputStream
  while not s.atEnd:
    output.add s.readStr(65536)
    if output.len > 65536: output = output[^65536 .. ^1]
  let code = p.waitForExit()
  if code != 0:
    let msg = output.strip
    if "out of memory" in msg or "Cannot allocate memory" in msg:
      fail("unpacking needed more memory than its limit: a file in the archive is too " &
           "large, or it is a zip bomb")
    fail(if msg.len > 0: msg.splitLines[^1]
         else: "unpacking crashed (exit code " & $code & "); the archive may be damaged")
  for line in output.splitLines:
    if line.startsWith("OK "): return line[3 .. ^1]
  fail("unpacking gave no result")

proc selfExe*(): string =
  ## This program, for starting the unpacking child. On Linux /proc/self/exe
  ## keeps working even if the file was replaced or deleted during the run.
  when defined(linux):
    if fileExists("/proc/self/exe"): return "/proc/self/exe"
  getAppFilename()

proc isolatedUnpacker*(exe: string): Unpacker =
  ## Unpacks by running `exe __unpack ...` as a child process.
  result.all = proc (zipPath, destDir: string) =
    discard runChild(exe, @[helperCommand, "all", zipPath, destDir])
  result.one = proc (zipPath, pattern, destDir: string): string =
    runChild(exe, @[helperCommand, "one", zipPath, destDir, pattern])

when defined(posix):
  let rlimitAs {.importc: "RLIMIT_AS", header: "<sys/resource.h>", nodecl.}: cint

proc memoryLimit*(zipPath: string): int64 =
  ## The child's address-space cap: the archive's size (it is mapped into
  ## memory) plus 4 GiB. TOOLKIT_UPDATER_UNPACK_MEMORY (bytes) overrides it.
  try:
    let v = parseBiggestInt(getEnv("TOOLKIT_UPDATER_UNPACK_MEMORY", "0"))
    if v > 0: return v
  except ValueError: discard
  let size = try: getFileSize(zipPath) except OSError: 0'i64
  size + helperMemoryLimit

proc limitMemory(zipPath: string): bool =
  ## Caps this process's memory so a zip bomb kills only the child. Never
  ## raises an existing, lower hard limit.
  when defined(posix):
    var lim: RLimit
    if getrlimit(rlimitAs, lim) != 0: return false
    var cap = memoryLimit(zipPath)
    let hard = lim.rlim_max.int64
    if hard > 0 and hard < cap: cap = hard # rlim_max of -1 means unlimited
    lim.rlim_cur = cap.int
    setrlimit(rlimitAs, lim) == 0
  else:
    true

proc helperMain*(args: seq[string]): int =
  ## Entry point of the child process. Prints "OK <result>" on success.
  if args.len < 3 or not limitMemory(args[1]):
    stderr.writeLine "could not limit the unpacking process's memory"
    return 1
  try:
    if args.len == 3 and args[0] == "all":
      extractAllTo(args[1], args[2])
      stdout.writeLine "OK done"
      return 0
    if args.len == 4 and args[0] == "one":
      stdout.writeLine "OK " & extractOneTo(args[1], args[3], args[2])
      return 0
    stderr.writeLine "bad unpack arguments"
  except CatchableError as e:
    stderr.writeLine e.msg
  1
