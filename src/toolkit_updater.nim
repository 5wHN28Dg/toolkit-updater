## toolkit-updater: keeps the tools and ISOs on a USB toolkit drive up to date
## from a manifest stored on the drive itself.

import std/[os, parseopt, strutils, times]
import toolkit_updater/[manifest, engine, nethttp]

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

proc main(): int =
  var command, root, only = ""
  var force = false
  root = getCurrentDir()
  for kind, key, val in getopt():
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

  let m =
    try: loadManifest(manifestPath(root))
    except ManifestError as e:
      stderr.writeLine "error: " & e.msg
      return 2

  if command == "verify":
    var bad = 0
    for r in verifyInstalled(root, m):
      if only.len > 0 and r.name != only: continue
      if not r.ok: inc bad
      echo (if r.ok: "ok      " else: "PROBLEM ") & r.name &
        (if r.file.len > 0: "  (" & r.file & ")" else: "") &
        (if r.message.len > 0: "  " & r.message else: "")
    return (if bad > 0: 1 else: 0)

  let opts = Options(force: force or command == "check",
                     dryRun: command == "check", only: only)
  var failed = 0
  for o in runUpdate(root, m, newHttp(), getTime().toUnix, opts):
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
  quit main()
