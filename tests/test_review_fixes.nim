# SPDX-License-Identifier: GPL-3.0-or-later
## Regression tests for problems found in review of the first version.

import std/[unittest, os, tables, json, strutils, httpclient]
import toolkit_updater/[manifest, engine, adapters, state, util, nethttp]
import toolkit_updater as cli

type FakeNet = ref object
  texts: Table[string, string]
  files: Table[string, string]

proc http(n: FakeNet): Http =
  result.getText = proc (url: string): string =
    if url notin n.texts: raise newException(IOError, "404 " & url)
    n.texts[url]
  result.download = proc (url, dest: string) =
    if url notin n.files: raise newException(IOError, "404 " & url)
    writeFile(dest, n.files[url])

proc urlItem(name, target, content: string, version = "1", key = "path"): string =
  "{\"name\":\"" & name & "\",\"type\":\"url\",\"url\":\"https://e.com/" & name &
    ".iso\",\"version\":\"" & version & "\",\"" & key & "\":\"" & target &
    "\",\"sha256\":\"" & sha256Of(content) & "\"}"

proc manifestOf(items: varargs[string]): Manifest =
  parseManifest("{\"items\":[" & items.join(",") & "]}")

proc expectManifestError(text, fragment: string): bool =
  try:
    discard parseManifest(text)
    checkpoint "expected an error containing: " & fragment
    return false
  except ManifestError as e:
    if fragment notin e.msg:
      checkpoint "got: " & e.msg
      return false
    return true

suite "review fixes":
  setup:
    let root = getTempDir() / "toolkit-updater-fixes-" & $getCurrentProcessId()
    removeDir(root)
    createDir(root / dataDirName)
    let net = FakeNet()
    net.files["https://e.com/X.iso"] = "x"
  teardown:
    removeDir(root)

  test "re-spelling the same path never deletes the installed file":
    discard runUpdate(root, manifestOf(urlItem("X", "isos/x.iso", "x")), net.http, 1, Options())
    for spelling in ["isos/./x.iso", "isos//x.iso", "ISOS/X.iso", "isos\\x.iso"]:
      let res = runUpdate(root, manifestOf(urlItem("X", spelling, "x")), net.http, 2, Options())
      check res[0].action == aUpToDate
      check fileExists(root / "isos/x.iso")

  test "two items may not share a target file":
    check expectManifestError("{\"items\":[" & urlItem("A", "t.iso", "a") & "," &
                        urlItem("B", "./T.iso", "b") & "]}", "same file")

  test "an installed file recorded by another item is never deleted":
    net.files["https://e.com/B.iso"] = "b"
    discard runUpdate(root, manifestOf(urlItem("X", "isos/x.iso", "x"),
                                       urlItem("B", "isos/b.iso", "b")), net.http, 1, Options())
    var st = loadState(statePath(root))
    st["X"].file = "isos/b.iso" # as if X once owned b.iso
    saveState(statePath(root), st)
    discard runUpdate(root, manifestOf(urlItem("X", "isos/x.iso", "x"),
                                       urlItem("B", "isos/b.iso", "b")), net.http, 2, Options())
    check fileExists(root / "isos/b.iso")

  test "old file is only removed from the folder the item installs into":
    createDir(root / "Documents")
    writeFile(root / "Documents/thesis.docx", "precious")
    saveState(statePath(root), {"X": ItemState(version: "0", file: "Documents/thesis.docx")}.toTable)
    let res = runUpdate(root, manifestOf(urlItem("X", "isos", "x", key = "dir")), net.http, 1, Options())
    check res[0].action == aUpdated
    check fileExists(root / "Documents/thesis.docx")

  test "extreme last_checked and check interval values do not crash":
    saveState(statePath(root), {"X": ItemState(version: "0", file: "isos/X.iso",
                                lastChecked: low(int64))}.toTable)
    createDir(root / "isos")
    writeFile(root / "isos/X.iso", "old")
    var m = manifestOf(urlItem("X", "isos", "x", key = "dir"))
    m.items[0].checkEveryHours = 1
    check runUpdate(root, m, net.http, 10, Options())[0].action == aUpdated
    # A clock set far in the future must not make the item skip forever.
    var st = loadState(statePath(root))
    st["X"].lastChecked = high(int64)
    st["X"].version = "0"
    saveState(statePath(root), st)
    check runUpdate(root, m, net.http, 10, Options())[0].action == aUpdated
    check expectManifestError("{\"items\":[{\"name\":\"x\",\"type\":\"url\",\"url\":\"https://e.com/a\"," &
      "\"version\":\"1\",\"path\":\"a\",\"check_every_hours\":9223372036854775807}]}", "check_every_hours")

  test "a changed expected hash triggers a reinstall even at the same version":
    discard runUpdate(root, manifestOf(urlItem("X", "x.iso", "x")), net.http, 1, Options())
    net.files["https://e.com/X.iso"] = "fixed"
    let res = runUpdate(root, manifestOf(urlItem("X", "x.iso", "fixed")), net.http, 2, Options())
    check res[0].action == aUpdated
    check readFile(root / "x.iso") == "fixed"

  test "paths inside the tool's own folder are refused":
    check expectManifestError("{\"items\":[" & urlItem("X", ".toolkit-updater/manifest.json", "x") & "]}",
                        "relative")
    check expectManifestError("{\"items\":[" & urlItem("X", "./.TOOLKIT-UPDATER", "x", key = "dir") & "]}",
                        "relative")

  test "an empty GitHub digest falls back to the checksum asset":
    let m = parseManifest("""{"items":[{"name":"T","type":"github_release","repo":"o/t",
      "asset":"t.iso","checksum_asset":"SUMS","path":"t.iso","allow_unverified":true}]}""")
    net.texts[githubApiUrl("o/t")] = $(%*{"tag_name": "v1", "assets": [
      {"name": "t.iso", "browser_download_url": "https://dl/t.iso", "digest": "sha256:"},
      {"name": "SUMS", "browser_download_url": "https://dl/SUMS"}]})
    net.texts["https://dl/SUMS"] = sha256Of("real") & "  t.iso\n"
    net.files["https://dl/t.iso"] = "tampered"
    let res = runUpdate(root, m, net.http, 1, Options())
    check res[0].action == aFailed
    check "checksum mismatch" in res[0].message

  test "plain http needs a pinned sha256 and never fetches checksums":
    check expectManifestError("""{"items":[{"name":"x","type":"url","url":"http://e.com/a.iso",
      "version":"1","path":"a","allow_unverified":true}]}""", "https")
    check expectManifestError("""{"items":[{"name":"x","type":"url","url":"https://e.com/a.iso",
      "version":"1","path":"a","checksum_url":"http://e.com/SUMS"}]}""", "https")
    discard parseManifest("{\"items\":[{\"name\":\"x\",\"type\":\"url\",\"url\":\"http://e.com/a.iso\"," &
      "\"version\":\"1\",\"path\":\"a\",\"sha256\":\"" & sha256Of("a") & "\"}]}")

  test "very long item names still get a valid cache file name":
    let name = "N".repeat(400)
    net.files["https://e.com/" & name & ".iso"] = "x"
    check runUpdate(root, manifestOf(urlItem(name, "n.iso", "x")), net.http, 1, Options())[0].action == aUpdated

  test "the GitHub token only goes to https://api.github.com":
    check apiHeaders("https://api.github.com/repos/a/b/releases/latest", "T").hasKey("Authorization")
    check not apiHeaders("http://api.github.com/repos/a/b", "T").hasKey("Authorization")
    check not apiHeaders("https://example.com/SUMS", "T").hasKey("Authorization")
    check not apiHeaders("https://api.github.com/x", "").hasKey("Authorization")

  test "CLI: a damaged state file is a clean error, not a crash":
    writeFile(manifestPath(root), "{\"items\":[" & urlItem("X", "x.iso", "x") & "]}")
    writeFile(statePath(root), "[1]")
    for cmd in ["check", "update", "verify"]:
      check cli.run(@[cmd, "--root:" & root]) == 2

  test "CLI: verify --only with an unknown name fails":
    writeFile(manifestPath(root), "{\"items\":[" & urlItem("X", "x.iso", "x") & "]}")
    check cli.run(@["verify", "--root:" & root, "--only:Nope"]) == 2

suite "review round 2 fixes":
  setup:
    let root = getTempDir() / "toolkit-updater-fixes2-" & $getCurrentProcessId()
    removeDir(root)
    createDir(root / dataDirName)
    let net = FakeNet()
    net.files["https://e.com/X.iso"] = "x"
  teardown:
    removeDir(root)

  test "control characters in URLs and repos are refused, not a crash":
    check expectManifestError("{\"items\":[{\"name\":\"x\",\"type\":\"url\",\"url\":\"https://e.com/a\\nb.iso\"," &
      "\"version\":\"1\",\"path\":\"a\",\"sha256\":\"" & sha256Of("a") & "\"}]}", "control")
    check expectManifestError("""{"items":[{"name":"x","type":"github_release","repo":"o/t\r",
      "asset":"*","path":"a"}]}""", "control")
    let m = parseManifest("""{"items":[{"name":"T","type":"github_release","repo":"o/t",
      "asset":"t.iso","path":"t.iso"}]}""")
    net.texts[githubApiUrl("o/t")] = $(%*{"tag_name": "v1", "assets": [
      {"name": "t.iso", "browser_download_url": "https://dl/t\n.iso",
       "digest": "sha256:" & sha256Of("t")}]})
    net.files["https://dl/t\n.iso"] = "t"
    let res = runUpdate(root, m, net.http, 1, Options())
    check res[0].action == aFailed
    check "control" in res[0].message

  test "GitHub download URLs must be https":
    let m = parseManifest("""{"items":[{"name":"T","type":"github_release","repo":"o/t",
      "asset":"t.iso","path":"t.iso"}]}""")
    net.texts[githubApiUrl("o/t")] = $(%*{"tag_name": "v1", "assets": [
      {"name": "t.iso", "browser_download_url": "http://dl/t.iso",
       "digest": "sha256:" & sha256Of("t")}]})
    net.files["http://dl/t.iso"] = "t"
    let res = runUpdate(root, m, net.http, 1, Options())
    check res[0].action == aFailed
    check "https" in res[0].message

  test "paths differing only in non-ASCII case are the same file":
    check samePath("isos/Über-1.iso", "isos/über-1.iso")
    check expectManifestError("{\"items\":[" & urlItem("A", "isos/Ä.iso", "a") & "," &
                              urlItem("B", "isos/ä.iso", "b") & "]}", "same file")

  test "trailing dots and spaces in path parts are refused":
    check expectManifestError("{\"items\":[" & urlItem("X", ".toolkit-updater./state.json", "x") & "]}", "relative")
    check expectManifestError("{\"items\":[" & urlItem("X", "isos /x.iso", "x") & "]}", "relative")
    check expectManifestError("{\"items\":[" & urlItem("X", "isos/x.iso.", "x") & "]}", "relative")
    check not isSafeFileName("t.iso.")
    check not isSafeFileName("t.iso ")

  test "an item removed from the manifest does not block its file":
    discard runUpdate(root, manifestOf(urlItem("X", "isos/x.iso", "x")), net.http, 1, Options())
    net.files["https://e.com/Y.iso"] = "x"
    let res = runUpdate(root, manifestOf(urlItem("Y", "isos/x.iso", "x")), net.http, 2, Options())
    check res[0].action == aUpdated

  test "old file is kept when it is another item's manifest path":
    createDir(root / "isos")
    writeFile(root / "isos/y.iso", "y")
    saveState(statePath(root), {"X": ItemState(version: "0", file: "isos/y.iso")}.toTable)
    net.files["https://e.com/Y.iso"] = "y"
    var m = manifestOf(urlItem("X", "isos/x.iso", "x"), urlItem("Y", "isos/y.iso", "y"))
    m.items[1].checkEveryHours = 0
    # Only run X, so Y never (re)installs its file.
    let res = runUpdate(root, m, net.http, 1, Options(only: "X"))
    check res[0].action == aUpdated
    check fileExists(root / "isos/y.iso")

  test "check reports an ownership conflict the same way update would":
    net.files["https://e.com/B.iso"] = "x"
    let ma = manifestOf(urlItem("X", "isos", "x", key = "dir"))
    discard runUpdate(root, ma, net.http, 1, Options())
    # B wants X's file by path.
    let mb = manifestOf(urlItem("X", "isos", "x", key = "dir"), urlItem("B", "isos/X.iso", "x"))
    check runUpdate(root, mb, net.http, 2, Options(dryRun: true))[1].action == aFailed

  test "manifest changes are not hidden by check_every_hours":
    var m = manifestOf(urlItem("X", "x.iso", "x"))
    m.items[0].checkEveryHours = 24
    check runUpdate(root, m, net.http, 1000, Options())[0].action == aUpdated
    net.files["https://e.com/X.iso"] = "x2"
    var m2 = manifestOf(urlItem("X", "x.iso", "x2", version = "2"))
    m2.items[0].checkEveryHours = 24
    let res = runUpdate(root, m2, net.http, 1000 + 3600, Options())
    check res[0].action == aUpdated
    check readFile(root / "x.iso") == "x2"
    # Unchanged manifest within the interval is still skipped.
    check runUpdate(root, m2, net.http, 1000 + 7200, Options())[0].action == aSkipped

  test "verify reports an unreadable file and keeps going":
    net.files["https://e.com/B.iso"] = "b"
    let m = manifestOf(urlItem("X", "x.iso", "x"), urlItem("B", "b.iso", "b"))
    discard runUpdate(root, m, net.http, 1, Options())
    setFilePermissions(root / "x.iso", {}) # unreadable
    let res = verifyInstalled(root, m)
    setFilePermissions(root / "x.iso", {fpUserRead, fpUserWrite})
    check res.len == 2
    check not res[0].ok
    check res[1].ok

suite "review round 3 fixes":
  setup:
    let root = getTempDir() / "toolkit-updater-fixes3-" & $getCurrentProcessId()
    removeDir(root)
    createDir(root / dataDirName)
    let net = FakeNet()
  teardown:
    for f in walkDirRec(root, yieldFilter = {pcDir}):
      setFilePermissions(f, {fpUserRead, fpUserWrite, fpUserExec})
    removeDir(root)

  test "a failed removal of the old version still records the new install":
    net.files["https://e.com/x-1.iso"] = "1"
    net.files["https://e.com/x-2.iso"] = "2"
    proc m(v: string): Manifest =
      parseManifest("{\"items\":[{\"name\":\"X\",\"type\":\"url\",\"url\":\"https://e.com/x-" & v &
        ".iso\",\"version\":\"" & v & "\",\"dir\":\"ISOS\",\"sha256\":\"" & sha256Of(v) & "\"}]}")
    check runUpdate(root, m("1"), net.http, 1, Options())[0].action == aUpdated
    let m2 = parseManifest("{\"items\":[{\"name\":\"X\",\"type\":\"url\",\"url\":\"https://e.com/x-2.iso\"," &
      "\"version\":\"2\",\"dir\":\"isos\",\"sha256\":\"" & sha256Of("2") & "\"}]}")
    setFilePermissions(root / "ISOS", {fpUserRead, fpUserExec}) # old file can't be removed
    let res = runUpdate(root, m2, net.http, 2, Options())
    check res[0].action == aUpdated
    check "could not remove" in res[0].message
    check loadState(statePath(root))["X"].version == "2"
    check loadState(statePath(root))["X"].file == "isos/x-2.iso"

  test "the filesystem decides aliasing: a name that is the same file is owned":
    # Simulate exFAT folding σ and ς to one file with a hard link.
    net.files["https://e.com/A.iso"] = "a"
    net.files["https://e.com/b/ς.iso"] = "b"
    let mA = """{"name":"A","type":"url","url":"https://e.com/A.iso","version":"1",
      "path":"isos/σ.iso","sha256":"""" & sha256Of("a") & "\"}"
    let mB = """{"name":"B","type":"url","url":"https://e.com/b/ς.iso","version":"1",
      "dir":"isos","sha256":"""" & sha256Of("b") & "\"}"
    check runUpdate(root, parseManifest("{\"items\":[" & mA & "]}"), net.http, 1, Options())[0].action == aUpdated
    createHardlink(root / "isos/σ.iso", root / "isos/ς.iso")
    let res = runUpdate(root, parseManifest("{\"items\":[" & mA & "," & mB & "]}"), net.http, 2, Options())
    check res[1].action == aFailed
    check "belongs to item" in res[1].message
    check readFile(root / "isos/σ.iso") == "a"

  test "check agrees with update when an earlier item frees a file":
    net.files["https://e.com/A.iso"] = "a"
    net.files["https://e.com/B.iso"] = "b"
    discard runUpdate(root, manifestOf(urlItem("A", "x.iso", "a")), net.http, 1, Options())
    var m = manifestOf(urlItem("A", "y.iso", "a"), urlItem("B", "x.iso", "b"))
    let dry = runUpdate(root, m, net.http, 2, Options(dryRun: true))
    check dry[0].action == aWouldUpdate
    check dry[1].action == aWouldUpdate
    let real = runUpdate(root, m, net.http, 2, Options())
    check real[0].action == aUpdated
    check real[1].action == aUpdated

  test "swapping two items' files fails safely and loses nothing":
    net.files["https://e.com/A.iso"] = "a"
    net.files["https://e.com/B.iso"] = "b"
    discard runUpdate(root, manifestOf(urlItem("A", "x.iso", "a"), urlItem("B", "y.iso", "b")),
                      net.http, 1, Options())
    let res = runUpdate(root, manifestOf(urlItem("A", "y.iso", "a"), urlItem("B", "x.iso", "b")),
                        net.http, 2, Options())
    check res[0].action == aFailed
    check res[1].action == aFailed
    check readFile(root / "x.iso") == "a"
    check readFile(root / "y.iso") == "b"

  test "a failed state save is reported and stops the run":
    net.files["https://e.com/A.iso"] = "a"
    net.files["https://e.com/B.iso"] = "b"
    createDir(statePath(root)) # a folder where state.json should be
    let res = runUpdate(root, manifestOf(urlItem("A", "a.iso", "a"), urlItem("B", "b.iso", "b")),
                        net.http, 1, Options())
    check res.len == 2
    check res[0].action == aUpdated
    check res[1].action == aFailed
    check "could not save state" in res[1].message

  test "syncFile reports errors":
    expect OSError:
      syncFile(root / "does-not-exist")

  test "a + in a download URL stays a +":
    check fileNameFromUrl("https://e.com/a+b.iso") == "a+b.iso"

suite "review round 4 fixes":
  setup:
    let root = getTempDir() / "toolkit-updater-fixes4-" & $getCurrentProcessId()
    removeDir(root)
    createDir(root / dataDirName)
    let net = FakeNet()
  teardown:
    removeDir(root)

  test "a dir item never overwrites or deletes a path item's installed file":
    net.files["https://e.com/A.iso"] = "a"
    net.files["https://e.com/b1/a.iso"] = "b1"
    net.files["https://e.com/b2/a-2.iso"] = "b2"
    let a1 = "{\"name\":\"A\",\"type\":\"url\",\"url\":\"https://e.com/A.iso\",\"version\":\"1\"," &
      "\"path\":\"isos/a.iso\",\"sha256\":\"" & sha256Of("a") & "\"}"
    check runUpdate(root, parseManifest("{\"items\":[" & a1 & "]}"), net.http, 1, Options())[0].action == aUpdated
    # A moves to a new path but its download now fails (404).
    let a2 = "{\"name\":\"A\",\"type\":\"url\",\"url\":\"https://e.com/A2.iso\",\"version\":\"2\"," &
      "\"path\":\"isos/a2.iso\",\"sha256\":\"" & sha256Of("a2") & "\"}"
    proc b(url, content: string): string =
      "{\"name\":\"B\",\"type\":\"url\",\"url\":\"" & url & "\",\"version\":\"" & content &
        "\",\"dir\":\"isos\",\"sha256\":\"" & sha256Of(content) & "\"}"
    var res = runUpdate(root, parseManifest("{\"items\":[" & a2 & "," & b("https://e.com/b1/a.iso", "b1") & "]}"),
                        net.http, 2, Options())
    check res[0].action == aFailed
    check res[1].action == aFailed
    check readFile(root / "isos/a.iso") == "a"
    # Even if B somehow owned an old file there, its upgrade must not delete A's file.
    var st = loadState(statePath(root))
    st["B"] = ItemState(version: "b1", file: "isos/a.iso")
    saveState(statePath(root), st)
    res = runUpdate(root, parseManifest("{\"items\":[" & a2 & "," & b("https://e.com/b2/a-2.iso", "b2") & "]}"),
                    net.http, 3, Options())
    check res[1].action == aUpdated
    check readFile(root / "isos/a.iso") == "a"

  test "an item already installed at a file keeps updating it despite an alias":
    net.files["https://e.com/A.iso"] = "a"
    net.files["https://e.com/B.iso"] = "b"
    discard runUpdate(root, manifestOf(urlItem("A", "x.iso", "a")), net.http, 1, Options())
    createSymlink(root / "x.iso", root / "y.iso") # y.iso is x.iso, as exFAT folding could make it
    var res = runUpdate(root, manifestOf(urlItem("A", "x.iso", "a"), urlItem("B", "y.iso", "b")),
                        net.http, 2, Options())
    check res[1].action == aFailed
    net.files["https://e.com/A.iso"] = "a2"
    res = runUpdate(root, manifestOf(urlItem("A", "x.iso", "a2", version = "2"), urlItem("B", "y.iso", "b")),
                    net.http, 3, Options())
    check res[0].action == aUpdated

  test "an old version that changed since install is not deleted":
    net.files["https://e.com/X.iso"] = "1"
    discard runUpdate(root, manifestOf(urlItem("X", "isos/x-1.iso", "1")), net.http, 1, Options())
    writeFile(root / "isos/x-1.iso", "user edited this")
    net.files["https://e.com/X.iso"] = "2"
    let res = runUpdate(root, manifestOf(urlItem("X", "isos/x-2.iso", "2", version = "2")),
                        net.http, 2, Options())
    check res[0].action == aUpdated
    check readFile(root / "isos/x-1.iso") == "user edited this"

suite "fingerprint format":
  test "fingerprints from before checksum_name/extract don't force a re-download":
    let root = getTempDir() / "toolkit-updater-spec-" & $getCurrentProcessId()
    removeDir(root)
    createDir(root / dataDirName)
    defer: removeDir(root)
    let net = FakeNet()
    net.texts[githubApiUrl("o/r")] = $(%*{"tag_name": "v1", "assets": [
      {"name": "r-1.exe", "browser_download_url": "https://dl/r-1.exe",
       "digest": "sha256:" & sha256Of("r")}]})
    net.files["https://dl/r-1.exe"] = "r"
    let m = parseManifest("""{"items":[{"name":"R","type":"github_release","repo":"o/r",
      "asset":"r-*.exe","dir":"Tools","check_every_hours":24}]}""")
    check runUpdate(root, m, net.http, 1, Options())[0].action == aUpdated
    # Rewrite the recorded fingerprint the way the previous release computed it.
    var st = loadState(statePath(root))
    st["R"].spec = sha256Of("github_release\0o/r\0r-*.exe\0\0\0\0\0\0\0tools\0false")
    saveState(statePath(root), st)
    net.files.del("https://dl/r-1.exe") # a re-download would now fail
    check runUpdate(root, m, net.http, 2, Options(force: true))[0].action == aUpToDate
    check runUpdate(root, m, net.http, 3, Options(dryRun: true, force: true))[0].action == aUpToDate
    # Within check_every_hours, an old-format fingerprint still skips the check.
    st = loadState(statePath(root))
    st["R"].spec = sha256Of("github_release\0o/r\0r-*.exe\0\0\0\0\0\0\0tools\0false")
    st["R"].lastChecked = 10
    saveState(statePath(root), st)
    check runUpdate(root, m, net.http, 20, Options())[0].action == aSkipped

suite "adopting files already in place":
  setup:
    let root = getTempDir() / "toolkit-updater-adopt-" & $getCurrentProcessId()
    removeDir(root)
    createDir(root / dataDirName)
    let net = FakeNet()
  teardown:
    removeDir(root)

  test "a file that already is the verified version is adopted without downloading":
    createDir(root / "isos")
    writeFile(root / "isos/X.iso", "x")
    let res = runUpdate(root, manifestOf(urlItem("X", "isos", "x", key = "dir")), net.http, 1, Options())
    check res[0].action == aUpdated
    check "adopted" in res[0].message
    check readFile(root / "isos/X.iso") == "x"
    check loadState(statePath(root))["X"].file == "isos/X.iso"
    check verifyInstalled(root, manifestOf(urlItem("X", "isos", "x", key = "dir")))[0].ok

  test "a different file at the target is downloaded over as before":
    createDir(root / "isos")
    writeFile(root / "isos/X.iso", "old")
    net.files["https://e.com/X.iso"] = "x"
    let res = runUpdate(root, manifestOf(urlItem("X", "isos", "x", key = "dir")), net.http, 1, Options())
    check res[0].action == aUpdated
    check "adopted" notin res[0].message
    check readFile(root / "isos/X.iso") == "x"

  test "nothing is adopted without a known hash":
    createDir(root / "isos")
    writeFile(root / "isos/X.iso", "x")
    let m = parseManifest("""{"items":[{"name":"X","type":"url","url":"https://e.com/X.iso",
      "version":"1","dir":"isos","allow_unverified":true}]}""")
    net.files["https://e.com/X.iso"] = "x"
    check "adopted" notin runUpdate(root, m, net.http, 1, Options())[0].message

  test "adopting a new version still removes the previous one":
    net.files["https://e.com/tool-1.iso"] = "v1"
    proc m(v: string): Manifest =
      parseManifest("{\"items\":[{\"name\":\"T\",\"type\":\"url\",\"url\":\"https://e.com/tool-" & v &
        ".iso\",\"version\":\"" & v & "\",\"dir\":\"isos\",\"sha256\":\"" & sha256Of("v" & v) & "\"}]}")
    check runUpdate(root, m("1"), net.http, 1, Options())[0].action == aUpdated
    writeFile(root / "isos/tool-2.iso", "v2") # placed by hand
    let res = runUpdate(root, m("2"), net.http, 2, Options())
    check "adopted" in res[0].message
    check not fileExists(root / "isos/tool-1.iso")

  test "items without a version are never adopted, and stay up to date":
    net.texts["https://e.com/SUMS"] = sha256Of("c") & "  C.zip\n"
    net.files["https://e.com/C.zip"] = "c"
    let m = parseManifest("""{"items":[{"name":"C","type":"url","url":"https://e.com/C.zip",
      "checksum_url":"https://e.com/SUMS","dir":"isos"}]}""")
    check runUpdate(root, m, net.http, 1, Options())[0].action == aUpdated
    let v = loadState(statePath(root))["C"].version
    check v.len > 0
    let res = runUpdate(root, m, net.http, 2, Options())
    check res[0].action == aUpToDate
    check loadState(statePath(root))["C"].version == v
