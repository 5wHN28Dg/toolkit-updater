# SPDX-License-Identifier: GPL-3.0-or-later
## toolkit-updater: keeps the tools and ISOs on a USB toolkit drive up to date
## from a manifest stored on the drive itself.

import std/[os, parseopt, sequtils, strutils, times]
import toolkit_updater/[manifest, state, engine, nethttp, archive]

const usage = """
Usage: toolkit-updater <command> [options]

Commands:
  check     Show which items have updates (downloads nothing)
  update    Download and install updates
  verify    Re-hash installed files and compare with recorded hashes

Options:
  --root:DIR    Toolkit root (default: current folder). The manifest is read
                from DIR/.toolkit-updater/manifest.json
  --only:NAME   Act on one item only
  --force       Ignore check_every_hours and check everything now
  -h, --help    Show this help

Set GITHUB_TOKEN to raise GitHub's API rate limit.
"""

proc runCommand(command, root, only: string, force: bool): int

proc run*(params: seq[string]): int =
  ## The whole command line; returns the exit code.
  var command, root, only = ""
  var force = false
  root = getCurrentDir()
  for kind, key, val in getopt(params):
    case kind
    of cmdArgument:
      if command.len == 0: command = key
      else:
        stderr.writeLine "unexpected argument: " & key
        return 2
    of cmdLongOption, cmdShortOption:
      case key
      of "root": root = val
      of "only": only = val
      of "force": force = true
      of "h", "help":
        echo usage
        return 0
      else:
        stderr.writeLine "unknown option: " & key
        return 2
    of cmdEnd: discard
  if command notin ["check", "update", "verify"]:
    stderr.write usage
    return 2
  root = absolutePath(root)

  try:
    return runCommand(command, root, only, force)
  except ManifestError, StateError, IOError, OSError:
    stderr.writeLine "error: " & getCurrentExceptionMsg()
    if getCurrentException() of StateError:
      stderr.writeLine "Fix or delete " & statePath(root) &
        " (deleting it makes the next update re-download everything)."
    return 2

proc runCommand(command, root, only: string, force: bool): int =
  let m = loadManifest(manifestPath(root))
  if only.len > 0 and not m.items.anyIt(it.name == only):
    raise newException(ManifestError, "no item named \"" & only & "\" in the manifest")

  if command == "verify":
    var bad = 0
    for r in verifyInstalled(root, m, only):
      if not r.ok: inc bad
      echo (if r.ok: "ok      " else: "PROBLEM ") & r.name &
        (if r.file.len > 0: "  (" & r.file & ")" else: "") &
        (if r.message.len > 0: "  " & r.message else: "")
    return (if bad > 0: 1 else: 0)

  let opts = Options(force: force or command == "check",
                     dryRun: command == "check", only: only)
  var failed = 0
  let unpacker = isolatedUnpacker(selfExe())
  for o in runUpdate(root, m, newHttp(), getTime().toUnix, opts, unpacker):
    var line = alignLeft(o.name, 28) & " " & $o.action
    if o.action in {aUpdated, aWouldUpdate}:
      line.add ": " & (if o.fromVersion.len > 0: o.fromVersion else: "(none)") &
        " -> " & o.toVersion
    elif o.fromVersion.len > 0:
      line.add " (" & o.fromVersion & ")"
    if o.message.len > 0: line.add "  " & o.message
    echo line
    if o.action == aFailed: inc failed
  if failed > 0: 1 else: 0

when isMainModule:
  let params = commandLineParams()
  if params.len > 0 and params[0] == helperCommand:
    quit helperMain(params[1 .. ^1]) # the isolated unpacking child
  quit run(params)
