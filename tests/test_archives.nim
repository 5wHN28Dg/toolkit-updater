## Archive unpacking, extra checksum-file layouts, and items tracked by content.

import std/[unittest, os, tables, strutils, sequtils]
import zippy/ziparchives
import toolkit_updater/[manifest, engine, adapters, state, util, archive]

type FakeNet = ref object
  texts: Table[string, string]
  files: Table[string, string]
  downloads: int

proc http(n: FakeNet): Http =
  result.getText = proc (url: string): string =
    if url notin n.texts: raise newException(IOError, "404 " & url)
    n.texts[url]
  result.download = proc (url, dest: string) =
    inc n.downloads
    if url notin n.files: raise newException(IOError, "404 " & url)
    writeFile(dest, n.files[url])

proc zipOf(entries: openArray[(string, string)]): string =
  var t: OrderedTable[string, string]
  for (k, v) in entries: t[k] = v
  createZipArchive(t)

proc item(name, url, dir, content: string, extract = "all", version = "1"): string =
  "{\"name\":\"" & name & "\",\"type\":\"url\",\"url\":\"" & url & "\",\"version\":\"" &
    version & "\",\"dir\":\"" & dir & "\",\"extract\":\"" & extract &
    "\",\"sha256\":\"" & sha256Of(content) & "\"}"

proc manifestOf(items: varargs[string]): Manifest =
  parseManifest("{\"items\":[" & items.join(",") & "]}")

proc manifestError(text: string): string =
  try:
    discard parseManifest(text)
    ""
  except ManifestError as e:
    e.msg

suite "extract all":
  setup:
    let root = getTempDir() / "toolkit-updater-archives-" & $getCurrentProcessId()
    removeDir(root)
    createDir(root / dataDirName)
    let net = FakeNet()
  teardown:
    removeDir(root)

  test "unpacks, drops a single top folder, and swaps in upgrades":
    let z1 = zipOf({"app-1/app.exe": "v1", "app-1/docs/readme.txt": "r1", "app-1/old.dll": "x"})
    net.files["https://e.com/app-1.zip"] = z1
    var res = runUpdate(root, manifestOf(item("App", "https://e.com/app-1.zip", "Tools/App", z1)),
                        net.http, 1, Options())
    check res[0].action == aUpdated
    check readFile(root / "Tools/App/app.exe") == "v1"
    check readFile(root / "Tools/App/docs/readme.txt") == "r1"
    check verifyInstalled(root, manifestOf(item("App", "https://e.com/app-1.zip", "Tools/App", z1)))[0].ok

    let z2 = zipOf({"app.exe": "v2", "docs/readme.txt": "r2"})
    net.files["https://e.com/app-2.zip"] = z2
    let m2 = manifestOf(item("App", "https://e.com/app-2.zip", "Tools/App", z2, version = "2"))
    res = runUpdate(root, m2, net.http, 2, Options())
    check res[0].action == aUpdated
    check readFile(root / "Tools/App/app.exe") == "v2"
    check not fileExists(root / "Tools/App/old.dll") # files from the old version are gone
    check toSeq(walkDir(cacheDir(root))).len == 0
    check runUpdate(root, m2, net.http, 3, Options())[0].action == aUpToDate
    # A changed file in the folder shows up in verify.
    writeFile(root / "Tools/App/app.exe", "tampered")
    check not verifyInstalled(root, m2)[0].ok

  test "refuses to unpack into a folder with files it didn't install":
    createDir(root / "Tools/App")
    writeFile(root / "Tools/App/mine.txt", "keep me")
    let z = zipOf({"app.exe": "v1"})
    net.files["https://e.com/app.zip"] = z
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/app.zip", "Tools/App", z)),
                        net.http, 1, Options())
    check res[0].action == aFailed
    check "didn't install" in res[0].message
    check readFile(root / "Tools/App/mine.txt") == "keep me"

  test "archive entries that escape the folder are refused before writing anything":
    for evil in ["../evil.txt", "/abs.txt", "ok/../../evil.txt", ".toolkit-updater/state.json",
                 "a:b.txt", "trail.txt."]:
      # zippy won't write an absolute name, so write a same-length stand-in
      # and patch the bytes.
      let stand = if evil.startsWith("/"): "_" & evil[1 .. ^1] else: evil
      let z = zipOf({"good.txt": "g", stand: "bad"}).replace(stand, evil)
      net.files["https://e.com/evil.zip"] = z
      let res = runUpdate(root, manifestOf(item("E", "https://e.com/evil.zip", "Tools/E", z)),
                          net.http, 1, Options())
      check res[0].action == aFailed
      check "unsafe path" in res[0].message
      check not dirExists(root / "Tools/E")
      check not fileExists(root / "evil.txt")
      check not fileExists(root.parentDir / "evil.txt")

  test "nobody else can write into an unpacked folder":
    check "overlaps" in manifestError("{\"items\":[" &
      item("A", "https://e.com/a.zip", "Tools/A", "a") & "," &
      item("B", "https://e.com/b.zip", "Tools/A/sub", "b") & "]}")
    check "overlaps" in manifestError("{\"items\":[" &
      item("A", "https://e.com/a.zip", "Tools/A", "a") & "," &
      "{\"name\":\"B\",\"type\":\"url\",\"url\":\"https://e.com/b.exe\",\"version\":\"1\"," &
      "\"path\":\"Tools/A/b.exe\",\"sha256\":\"" & sha256Of("b") & "\"}]}")
    check "overlaps" in manifestError("{\"items\":[" &
      item("A", "https://e.com/a.zip", "Tools/A", "a") & "," &
      "{\"name\":\"B\",\"type\":\"url\",\"url\":\"https://e.com/b.exe\",\"version\":\"1\"," &
      "\"dir\":\"Tools/A\",\"sha256\":\"" & sha256Of("b") & "\"}]}")
    # Sharing a parent folder is fine.
    check manifestError("{\"items\":[" &
      item("A", "https://e.com/a.zip", "Tools/A", "a") & "," &
      item("B", "https://e.com/b.zip", "Tools/B", "b") & "]}") == ""

  test "a failed unpack keeps the installed version":
    let z1 = zipOf({"app.exe": "v1"})
    net.files["https://e.com/app-1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/app-1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    let bad = "this is not a zip"
    net.files["https://e.com/app-2.zip"] = bad
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/app-2.zip", "Tools/App", bad,
                                              version = "2")), net.http, 2, Options())
    check res[0].action == aFailed
    check readFile(root / "Tools/App/app.exe") == "v1"
    check loadState(statePath(root))["App"].version == "1"

suite "extract one file":
  setup:
    let root = getTempDir() / "toolkit-updater-archives1-" & $getCurrentProcessId()
    removeDir(root)
    createDir(root / dataDirName)
    let net = FakeNet()
  teardown:
    removeDir(root)

  test "takes the matching file out and replaces the previous version":
    let z1 = zipOf({"README.txt": "r", "mt86plus_7.20_64.iso": "iso7"})
    net.files["https://e.com/mt-7.zip"] = z1
    let m1 = manifestOf(item("Memtest", "https://e.com/mt-7.zip", "Live", z1, extract = "*.iso"))
    check runUpdate(root, m1, net.http, 1, Options())[0].action == aUpdated
    check readFile(root / "Live/mt86plus_7.20_64.iso") == "iso7"
    check not fileExists(root / "Live/README.txt")
    check runUpdate(root, m1, net.http, 2, Options())[0].action == aUpToDate

    let z2 = zipOf({"mt86plus_9.00_x86_64.iso": "iso9"})
    net.files["https://e.com/mt-9.zip"] = z2
    let m2 = manifestOf(item("Memtest", "https://e.com/mt-9.zip", "Live", z2, extract = "*.iso",
                             version = "9"))
    check runUpdate(root, m2, net.http, 3, Options())[0].action == aUpdated
    check readFile(root / "Live/mt86plus_9.00_x86_64.iso") == "iso9"
    check not fileExists(root / "Live/mt86plus_7.20_64.iso")

  test "the pattern must match exactly one file":
    let z = zipOf({"a.iso": "a", "b.iso": "b"})
    net.files["https://e.com/two.zip"] = z
    let res = runUpdate(root, manifestOf(item("T", "https://e.com/two.zip", "Live", z, extract = "*.iso")),
                        net.http, 1, Options())
    check res[0].action == aFailed
    check "exactly one" in res[0].message

  test "extract needs dir and a plain pattern":
    check "needs \"dir\"" in manifestError("""{"items":[{"name":"x","type":"url","url":"https://e.com/a.zip",
      "version":"1","path":"a","extract":"all","allow_unverified":true}]}""")
    check "without folders" in manifestError("""{"items":[{"name":"x","type":"url","url":"https://e.com/a.zip",
      "version":"1","dir":"a","extract":"sub/*.iso","allow_unverified":true}]}""")

suite "checksum files":
  test "names under a folder and OpenSSL lines":
    let h = "c".repeat(64)
    check findInSums(h & "  w64/putty.exe\n" & "d".repeat(64) & "  w64/putty.exe (installer version)\n",
                     "putty.exe") == h
    check findInSums("SHA256(Wireshark-4.6.10.exe)=" & h & "\n", "Wireshark-4.6.10.exe") == h
    check findInSums("SHA256 (x.iso) = " & h & "\n", "x.iso") == h
  test "the same name in two folders with different hashes is ambiguous":
    let text = "a".repeat(64) & "  w32/putty.exe\n" & "b".repeat(64) & "  w64/putty.exe\n"
    check findInSums(text, "putty.exe") == ""
    check findInSums(text, "w64/putty.exe") == "b".repeat(64)
  test "checksum_name picks the entry":
    let root = getTempDir() / "toolkit-updater-sums-" & $getCurrentProcessId()
    removeDir(root)
    createDir(root / dataDirName)
    defer: removeDir(root)
    let net = FakeNet()
    net.texts["https://e.com/sums"] = sha256Of("x32") & "  w32/putty.exe\n" &
                                      sha256Of("x64") & "  w64/putty.exe\n"
    net.files["https://e.com/w64/putty.exe"] = "x64"
    let m = parseManifest("""{"items":[{"name":"PuTTY","type":"url","url":"https://e.com/w64/putty.exe",
      "version":"0.85","checksum_url":"https://e.com/sums","checksum_name":"w64/putty.exe",
      "dir":"Tools/PuTTY"}]}""")
    check runUpdate(root, m, net.http, 1, Options())[0].action == aUpdated

suite "content-tracked items":
  setup:
    let root = getTempDir() / "toolkit-updater-content-" & $getCurrentProcessId()
    removeDir(root)
    createDir(root / dataDirName)
    let net = FakeNet()
  teardown:
    removeDir(root)

  test "installs, stays up to date while unchanged, reinstalls when the bytes change":
    let m = parseManifest("""{"items":[{"name":"Sysinternals","type":"url",
      "url":"https://e.com/SysinternalsSuite.zip","dir":"Tools/Sysinternals","extract":"all",
      "allow_unverified":true}]}""")
    let z1 = zipOf({"procexp.exe": "1"})
    net.files["https://e.com/SysinternalsSuite.zip"] = z1
    check runUpdate(root, m, net.http, 0, Options(dryRun: true))[0].action == aWouldUpdate
    var res = runUpdate(root, m, net.http, 1, Options())
    check res[0].action == aUpdated
    check res[0].toVersion == sha256Of(z1)[0 ..< 12]
    check runUpdate(root, m, net.http, 2, Options())[0].action == aUpToDate
    check runUpdate(root, m, net.http, 2, Options(dryRun: true))[0].action == aUpToDate
    let z2 = zipOf({"procexp.exe": "2"})
    net.files["https://e.com/SysinternalsSuite.zip"] = z2
    res = runUpdate(root, m, net.http, 3, Options())
    check res[0].action == aUpdated
    check readFile(root / "Tools/Sysinternals/procexp.exe") == "2"

  test "a pinned sha256 needs a version":
    check "needs a \"version\"" in manifestError("{\"items\":[{\"name\":\"x\",\"type\":\"url\"," &
      "\"url\":\"https://e.com/a\",\"path\":\"a\",\"sha256\":\"" & sha256Of("a") & "\"}]}")
