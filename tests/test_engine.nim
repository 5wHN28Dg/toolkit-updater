# SPDX-License-Identifier: GPL-3.0-or-later
import std/[unittest, os, tables, json, strutils, sequtils]
import toolkit_updater/[manifest, engine, adapters, state, util]

type FakeNet = ref object
  texts: Table[string, string]
  files: Table[string, string]
  downloads: seq[string]

proc http(n: FakeNet): Http =
  result.getText = proc (url: string): string =
    if url notin n.texts: raise newException(IOError, "404 " & url)
    n.texts[url]
  result.download = proc (url, dest: string) =
    n.downloads.add url
    if url notin n.files: raise newException(IOError, "404 " & url)
    writeFile(dest, n.files[url])

proc release(tag: string, assets: openArray[(string, string, bool)]): string =
  ## assets: (name, content, include GitHub digest)
  var arr = newJArray()
  for (name, content, withDigest) in assets:
    var a = %*{"name": name, "browser_download_url": "https://dl/" & tag & "/" & name}
    if withDigest: a["digest"] = %("sha256:" & sha256Of(content))
    arr.add a
  $(%*{"tag_name": tag, "assets": arr})

proc freshRoot(): string =
  result = getTempDir() / "toolkit-updater-test-" & $getCurrentProcessId()
  removeDir(result)
  createDir(result)

const ventoyManifest = """{"items":[{"name":"Ventoy","type":"github_release",
  "repo":"ventoy/Ventoy","asset":"ventoy-*-windows.zip","dir":"ventoy/bin"}]}"""

suite "engine":
  setup:
    let root = freshRoot()
    let net = FakeNet()
  teardown:
    removeDir(root)

  test "installs, then is up to date, then upgrades and removes the old file":
    let m = parseManifest(ventoyManifest)
    let api = githubApiUrl("ventoy/Ventoy")
    net.texts[api] = release("v1.0.98", [("ventoy-1.0.98-windows.zip", "old", true),
                                        ("ventoy-1.0.98-linux.tar.gz", "lin", true)])
    net.files["https://dl/v1.0.98/ventoy-1.0.98-windows.zip"] = "old"

    var res = runUpdate(root, m, net.http, 1000, Options())
    check res[0].action == aUpdated
    check readFile(root / "ventoy/bin/ventoy-1.0.98-windows.zip") == "old"

    res = runUpdate(root, m, net.http, 2000, Options())
    check res[0].action == aUpToDate
    check net.downloads.len == 1

    net.texts[api] = release("v1.0.99", [("ventoy-1.0.99-windows.zip", "new", true)])
    net.files["https://dl/v1.0.99/ventoy-1.0.99-windows.zip"] = "new"
    res = runUpdate(root, m, net.http, 3000, Options())
    check res[0].action == aUpdated
    check res[0].fromVersion == "v1.0.98"
    check res[0].toVersion == "v1.0.99"
    check readFile(root / "ventoy/bin/ventoy-1.0.99-windows.zip") == "new"
    check not fileExists(root / "ventoy/bin/ventoy-1.0.98-windows.zip")
    check verifyInstalled(root, m)[0].ok

  test "checksum mismatch keeps the old file and leaves no partial download":
    let m = parseManifest("""{"items":[{"name":"SR","type":"url",
      "url":"https://e.com/sr-2.iso","version":"2","path":"Live/sr.iso",
      "sha256":"""" & sha256Of("good") & """"}]}""")
    createDir(root / "Live")
    writeFile(root / "Live/sr.iso", "previous")
    net.files["https://e.com/sr-2.iso"] = "tampered"
    let res = runUpdate(root, m, net.http, 1000, Options())
    check res[0].action == aFailed
    check "checksum mismatch" in res[0].message
    check readFile(root / "Live/sr.iso") == "previous"
    check toSeq(walkDir(cacheDir(root))).len == 0

  test "refuses to install without a checksum unless allowed":
    var m = parseManifest(ventoyManifest)
    let api = githubApiUrl("ventoy/Ventoy")
    net.texts[api] = release("v1", [("ventoy-1-windows.zip", "x", false)])
    net.files["https://dl/v1/ventoy-1-windows.zip"] = "x"
    var res = runUpdate(root, m, net.http, 1000, Options())
    check res[0].action == aFailed
    check net.downloads.len == 0

    m.items[0].allowUnverified = true
    res = runUpdate(root, m, net.http, 1000, Options())
    check res[0].action == aUpdated
    check "WITHOUT" in res[0].message

  test "uses a SHA256SUMS asset when GitHub gives no digest":
    let m = parseManifest("""{"items":[{"name":"T","type":"github_release","repo":"o/t",
      "asset":"t-*.iso","checksum_asset":"SHA256SUMS","path":"t.iso"}]}""")
    net.texts[githubApiUrl("o/t")] = release("v3", [("t-3.iso", "iso", false),
                                                    ("SHA256SUMS", "", false)])
    net.texts["https://dl/v3/SHA256SUMS"] = sha256Of("iso") & "  t-3.iso\n"
    net.files["https://dl/v3/t-3.iso"] = "iso"
    check runUpdate(root, m, net.http, 1000, Options())[0].action == aUpdated

  test "ambiguous asset pattern fails clearly":
    let m = parseManifest("""{"items":[{"name":"T","type":"github_release","repo":"o/t",
      "asset":"t-*","path":"t.bin"}]}""")
    net.texts[githubApiUrl("o/t")] = release("v1", [("t-a", "a", true), ("t-b", "b", true)])
    let res = runUpdate(root, m, net.http, 1000, Options())
    check res[0].action == aFailed
    check "several assets" in res[0].message

  test "dry run changes nothing; check_every_hours skips recent checks":
    var m = parseManifest(ventoyManifest)
    m.items[0].checkEveryHours = 24
    let api = githubApiUrl("ventoy/Ventoy")
    net.texts[api] = release("v1", [("ventoy-1-windows.zip", "x", true)])
    net.files["https://dl/v1/ventoy-1-windows.zip"] = "x"

    var res = runUpdate(root, m, net.http, 1000, Options(dryRun: true))
    check res[0].action == aWouldUpdate
    check not fileExists(statePath(root))
    check net.downloads.len == 0

    check runUpdate(root, m, net.http, 1000, Options())[0].action == aUpdated
    check runUpdate(root, m, net.http, 1000 + 3600, Options())[0].action == aSkipped
    check runUpdate(root, m, net.http, 1000 + 3600, Options(force: true))[0].action == aUpToDate
    check runUpdate(root, m, net.http, 1000 + 25 * 3600, Options())[0].action == aUpToDate

  test "a deleted installed file is reinstalled":
    let m = parseManifest(ventoyManifest)
    net.texts[githubApiUrl("ventoy/Ventoy")] = release("v1", [("ventoy-1-windows.zip", "x", true)])
    net.files["https://dl/v1/ventoy-1-windows.zip"] = "x"
    discard runUpdate(root, m, net.http, 1000, Options())
    removeFile(root / "ventoy/bin/ventoy-1-windows.zip")
    check not verifyInstalled(root, m)[0].ok
    check runUpdate(root, m, net.http, 2000, Options())[0].action == aUpdated

  test "unsafe upstream file names are refused":
    let m = parseManifest("""{"items":[{"name":"E","type":"url",
      "url":"https://e.com/x/..%2F..%2Fevil.iso","version":"1","dir":"isos",
      "allow_unverified":true}]}""")
    net.files["https://e.com/x/..%2F..%2Fevil.iso"] = "x"
    let res = runUpdate(root, m, net.http, 1000, Options())
    check res[0].action == aFailed
    check net.downloads.len == 0

  test "one failing item does not stop the others; state survives":
    let m = parseManifest("""{"items":[
      {"name":"Bad","type":"url","url":"https://e.com/missing.iso","version":"1",
       "path":"bad.iso","allow_unverified":true},
      {"name":"Good","type":"url","url":"https://e.com/good.iso","version":"1",
       "path":"good.iso","sha256":"""" & sha256Of("g") & """"}]}""")
    net.files["https://e.com/good.iso"] = "g"
    let res = runUpdate(root, m, net.http, 1000, Options())
    check res[0].action == aFailed
    check res[1].action == aUpdated
    check loadState(statePath(root))["Good"].version == "1"

  test "--only with an unknown name is an error":
    let m = parseManifest(ventoyManifest)
    check runUpdate(root, m, net.http, 1000, Options(only: "Nope"))[0].action == aFailed
