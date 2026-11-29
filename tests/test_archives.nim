## Archive unpacking, extra checksum-file layouts, and items tracked by content.

import std/[unittest, os, osproc, tables, strutils, sequtils, json]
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
    check "empty or move" in res[0].message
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
  test "sectioned files: only the SHA-256 section counts":
    let sha = "a".repeat(64)
    let b3 = "b".repeat(64)
    let text = "### MD5SUMS:\n" & "c".repeat(32) & "  x.iso\n\n### B3SUMS:\n" & b3 &
               "  x.iso\n\n### SHA256SUMS:\n" & sha & "  x.iso\n"
    check findInSums(text, "x.iso") == sha
    check findInSums("### B3SUMS:\n" & b3 & "  y.iso\n", "y.iso") == ""
    check findInSums("# a comment\n" & sha & "  z.iso\n", "z.iso") == sha
    # Plain comments never hide entries.
    for c in ["# SHA256 checksums", "# Checksums", "# file: SHA256SUMS", "# see also MD5SUMS",
              "#SUMS", "## SHA-256 sums", "# Generated SUMS",
              "# MD5 and SHA1 are deprecated; use these SHA-256 sums",
              "# SHA1 sums were dropped in 2024", "# md5: see md5sums.txt"]:
      check findInSums(c & "\n" & sha & "  z.iso\n", "z.iso") == sha
    # Other spellings of headings are recognised, in both directions.
    for h in ["### SHA256 SUMS", "### SHA-256SUMS", "### SHA256SUM", "### SHA256SUMS.txt",
              "# SHA256", "SHA256SUMS:", "## sha256sums", "### SHA2-256SUMS:"]:
      check findInSums("### B3SUMS:\n" & b3 & "  x.iso\n" & h & "\n" & sha & "  x.iso\n",
                       "x.iso") == sha
    for h in ["# BLAKE3", "# SHA3-256", "### BLAKE3 checksums:", "B3SUMS:", "### B3SUMS.txt"]:
      check findInSums("### SHA256SUMS:\n" & sha & "  y.iso\n" & h & "\n" & b3 & "  x.iso\n",
                       "x.iso") == ""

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
    check runUpdate(root, m, net.http, 2, Options(dryRun: true))[0].action == aUnknown
    let z2 = zipOf({"procexp.exe": "2"})
    net.files["https://e.com/SysinternalsSuite.zip"] = z2
    res = runUpdate(root, m, net.http, 3, Options())
    check res[0].action == aUpdated
    check readFile(root / "Tools/Sysinternals/procexp.exe") == "2"

  test "a pinned sha256 needs a version":
    check "needs a \"version\"" in manifestError("{\"items\":[{\"name\":\"x\",\"type\":\"url\"," &
      "\"url\":\"https://e.com/a\",\"path\":\"a\",\"sha256\":\"" & sha256Of("a") & "\"}]}")

suite "review fixes (PR 3)":
  setup:
    let root = getTempDir() / "toolkit-updater-pr3-" & $getCurrentProcessId()
    removeDir(root)
    createDir(root / dataDirName)
    let net = FakeNet()
  teardown:
    removeDir(root)

  test "upgrades never delete your files: added or edited ones in the way are kept aside":
    let z1 = zipOf({"app.exe": "v1", "lang/en.txt": "en1", "settings.ini": "defaults"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    writeFile(root / "Tools/App/user.ini", "mine")          # the app saved settings
    createDir(root / "Tools/App/plugins")
    writeFile(root / "Tools/App/plugins/p.dll", "plugin")
    createDir(root / "Tools/App/empty")                     # an empty folder of yours
    writeFile(root / "Tools/App/app.exe", "patched")        # a shipped file you edited
    writeFile(root / "Tools/App/settings.ini", "tuned")     # edited, and v2 drops it
    writeFile(root / "Tools/App/readme.txt", "my notes")    # added, but v2 ships one
    let m1 = manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1))
    check verifyInstalled(root, m1)[0].ok == false
    let z2 = zipOf({"app.exe": "v2", "readme.txt": "upstream"})
    net.files["https://e.com/a2.zip"] = z2
    let m2 = manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2, version = "2"))
    let res = runUpdate(root, m2, net.http, 2, Options())
    check res[0].action == aUpdated
    check "app.exe.before-update" in res[0].message
    check "readme.txt.before-update" in res[0].message
    check "settings.ini" in res[0].message
    check readFile(root / "Tools/App/app.exe") == "v2"
    check readFile(root / "Tools/App/app.exe.before-update") == "patched"
    check readFile(root / "Tools/App/readme.txt") == "upstream"
    check readFile(root / "Tools/App/readme.txt.before-update") == "my notes"
    check readFile(root / "Tools/App/settings.ini") == "tuned"
    check readFile(root / "Tools/App/user.ini") == "mine"
    check readFile(root / "Tools/App/plugins/p.dll") == "plugin"
    check dirExists(root / "Tools/App/empty")
    check not fileExists(root / "Tools/App/lang/en.txt")     # unchanged and dropped upstream
    check not dirExists(root / "Tools/App/lang")
    check verifyInstalled(root, m2)[0].ok

  test "file/folder name clashes move your thing aside":
    let z1 = zipOf({"app.exe": "v1"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    writeFile(root / "Tools/App/plugins", "a file of yours")
    createDir(root / "Tools/App/notes")
    writeFile(root / "Tools/App/notes/n.txt", "n")
    let z2 = zipOf({"app.exe": "v2", "plugins/a.dll": "a", "notes": "now a file"})
    net.files["https://e.com/a2.zip"] = z2
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                              version = "2")), net.http, 2, Options())
    check res[0].action == aUpdated
    check readFile(root / "Tools/App/plugins.before-update") == "a file of yours"
    check readFile(root / "Tools/App/plugins/a.dll") == "a"
    check readFile(root / "Tools/App/notes.before-update/n.txt") == "n"
    check readFile(root / "Tools/App/notes") == "now a file"

  test "an interrupted upgrade is finished by the next run":
    let z1 = zipOf({"app.exe": "v1", "old.dll": "o"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    let z2 = zipOf({"app.exe": "v2", "new.dll": "n"})
    # As if the previous run had placed some new files and then stopped.
    writeFile(root / "Tools/App/app.exe", "v2")
    net.files["https://e.com/a2.zip"] = z2
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                              version = "2")), net.http, 2, Options())
    check res[0].action == aUpdated
    check "before-update" notin res[0].message
    check readFile(root / "Tools/App/new.dll") == "n"
    check not fileExists(root / "Tools/App/old.dll")

  test "an item folder behind a symbolic link is refused and its target untouched":
    let z1 = zipOf({"app.exe": "v1"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    let outside = root / "external-apps"
    moveDir(root / "Tools/App", outside)
    writeFile(outside / "work.txt", "precious")
    createSymlink(outside, root / "Tools/App")
    let z2 = zipOf({"app.exe": "v2"})
    net.files["https://e.com/a2.zip"] = z2
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                              version = "2")), net.http, 2, Options())
    check res[0].action == aFailed
    check "symbolic link" in res[0].message
    check readFile(outside / "work.txt") == "precious"
    check readFile(outside / "app.exe") == "v1"

  test "odd names of your files are never used as paths":
    let z1 = zipOf({"app.exe": "v1"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    createDir(root / "x")
    writeFile(root / "x/y", "outside")
    writeFile(root / "Tools/App/..\\..\\x\\y", "odd") # a file literally named ..\..\x\y
    let z2 = zipOf({"app.exe": "v2"})
    net.files["https://e.com/a2.zip"] = z2
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                              version = "2")), net.http, 2, Options())
    check res[0].action == aUpdated
    check readFile(root / "Tools/App/..\\..\\x\\y") == "odd"
    check readFile(root / "x/y") == "outside"
    check not fileExists(root / dataDirName / "x/y")

  test "changing extract reinstalls without a new version":
    let z = zipOf({"tool.exe": "exe", "tool.txt": "txt"})
    net.files["https://e.com/t.zip"] = z
    discard runUpdate(root, manifestOf(item("T", "https://e.com/t.zip", "Tools/T", z, extract = "*.exe")),
                      net.http, 1, Options())
    let res = runUpdate(root, manifestOf(item("T", "https://e.com/t.zip", "Tools/T", z, extract = "*.txt")),
                        net.http, 2, Options())
    check res[0].action == aUpdated
    check readFile(root / "Tools/T/tool.txt") == "txt"
    check not fileExists(root / "Tools/T/tool.exe")

  test "switching a plain download to a folder needs the folder emptied first":
    let z = zipOf({"app.exe": "v1"})
    net.files["https://e.com/app.zip"] = z
    let plain = "{\"name\":\"App\",\"type\":\"url\",\"url\":\"https://e.com/app.zip\"," &
      "\"version\":\"1\",\"dir\":\"Tools/App\",\"sha256\":\"" & sha256Of(z) & "\"}"
    check runUpdate(root, manifestOf(plain), net.http, 1, Options())[0].action == aUpdated
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/app.zip", "Tools/App", z)),
                        net.http, 2, Options())
    check res[0].action == aFailed
    check "old download Tools/App/app.zip" in res[0].message
    check fileExists(root / "Tools/App/app.zip")
  test "OpenSSL 3 checksum lines":
    let h = "e".repeat(64)
    check findInSums("SHA2-256(x.zip)= " & h & "\n", "x.zip") == h

  test "a zip that crashes the zip library only fails its own item":
    # Build the real binary: the isolated unpacker runs it as a child.
    let exe = root / "toolkit-updater-test-bin"
    let src = currentSourcePath().parentDir.parentDir / "src" / "toolkit_updater.nim"
    let (output, code) = execCmdEx("nim c --hints:off -d:ssl -o:" & quoteShell(exe) & " " & quoteShell(src))
    check code == 0
    if code != 0: echo output
    # A central-directory entry with an empty name makes zippy raise a Defect.
    var crash = zipOf({"A": "a"})
    let cd = crash.find("PK\x01\x02")
    crash[cd + 28] = '\0'
    crash[cd + 29] = '\0'
    let good = zipOf({"ok.exe": "ok"})
    net.files["https://e.com/crash.zip"] = crash
    net.files["https://e.com/good.zip"] = good
    let m = manifestOf(item("Crash", "https://e.com/crash.zip", "Tools/Crash", crash),
                       item("Good", "https://e.com/good.zip", "Tools/Good", good))
    let res = runUpdate(root, m, net.http, 1, Options(), isolatedUnpacker(exe))
    check res[0].action == aFailed
    check res[1].action == aUpdated
    check readFile(root / "Tools/Good/ok.exe") == "ok"
    check not dirExists(root / "Tools/Crash")

  test "a zip bomb only kills the isolated unpacker":
    let exe = root / "toolkit-updater-test-bin"
    let src = currentSourcePath().parentDir.parentDir / "src" / "toolkit_updater.nim"
    check execCmdEx("nim c --hints:off -d:ssl -o:" & quoteShell(exe) & " " & quoteShell(src)).exitCode == 0
    let bomb = zipOf({"big.bin": newString(300 * 1024 * 1024)}) # 300 MiB of zeros
    check bomb.len < 2 * 1024 * 1024
    net.files["https://e.com/bomb.zip"] = bomb
    putEnv("TOOLKIT_UPDATER_UNPACK_MEMORY", $(128 * 1024 * 1024))
    defer: delEnv("TOOLKIT_UPDATER_UNPACK_MEMORY")
    let res = runUpdate(root, manifestOf(item("Bomb", "https://e.com/bomb.zip", "Tools/Bomb", bomb)),
                        net.http, 1, Options(), isolatedUnpacker(exe))
    check res[0].action == aFailed
    check "more memory than its limit" in res[0].message
    check not dirExists(root / "Tools/Bomb")

suite "review fixes (PR 3, round 3)":
  setup:
    let root = getTempDir() / "toolkit-updater-pr3r3-" & $getCurrentProcessId()
    removeDir(root)
    createDir(root / dataDirName)
    let net = FakeNet()
    let outside = getTempDir() / "toolkit-updater-outside-" & $getCurrentProcessId()
    removeDir(outside)
    createDir(outside)
  teardown:
    removeDir(root)
    removeDir(outside)

  test "paths in state.json can't make it delete anything outside the folder":
    writeFile(outside / "victim.txt", "secret")
    createDir(root / "Tools/App2")
    writeFile(root / "Tools/App2/x", "secret")
    writeFile(root / "sibling.txt", "secret")
    let z1 = zipOf({"app.exe": "v1"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    # Tamper with the recorded file list.
    let rel = outside.relativePath(root / "Tools/App")
    var j = parseFile(statePath(root))
    for p in [rel & "/victim.txt", "../../sibling.txt", "../App2/x"]:
      j["App"]["files"][p] = %sha256Of("secret")
    writeFile(statePath(root), $j)
    let z2 = zipOf({"app.exe": "v2"})
    net.files["https://e.com/a2.zip"] = z2
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                            version = "2")), net.http, 2, Options())
    check fileExists(outside / "victim.txt")
    check fileExists(root / "sibling.txt")
    check fileExists(root / "Tools/App2/x")

  test "a recorded plain download outside the folder is never deleted":
    writeFile(outside / "victim2.txt", "secret")
    let rel = outside.relativePath(root)
    writeFile(statePath(root), $(%*{"App": {"file": rel & "/victim2.txt",
                                            "sha256": sha256Of("secret")}}))
    let z = zipOf({"app.exe": "v1"})
    net.files["https://e.com/a.zip"] = z
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a.zip", "Tools/App", z)),
                      net.http, 1, Options())
    check fileExists(outside / "victim2.txt")

  test "a file renamed only in case between versions is not deleted":
    let z1 = zipOf({"Readme.txt": "same", "app.exe": "v1"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    let z2 = zipOf({"README.txt": "same", "app.exe": "v2"})
    net.files["https://e.com/a2.zip"] = z2
    check runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                          version = "2")), net.http, 2, Options())[0].action == aUpdated
    # On exFAT both names are one file; it must survive.
    check fileExists(root / "Tools/App/Readme.txt")
    check fileExists(root / "Tools/App/README.txt")

  test "an interrupted first install is finished by the next run":
    let z = zipOf({"a.txt": "a", "b/c.txt": "c"})
    createDir(root / "Tools/App/b")
    writeFile(root / "Tools/App/a.txt", "a") # placed before the run stopped
    net.files["https://e.com/a.zip"] = z
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/a.zip", "Tools/App", z)),
                        net.http, 1, Options())
    check res[0].action == aUpdated
    check readFile(root / "Tools/App/b/c.txt") == "c"

  test "a symbolic link inside the folder is refused before anything changes":
    let z1 = zipOf({"a.txt": "1", "b.txt": "1"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    removeFile(root / "Tools/App/b.txt")
    writeFile(outside / "b.txt", "outside")
    createSymlink(outside / "b.txt", root / "Tools/App/b.txt")
    let z2 = zipOf({"a.txt": "2", "b.txt": "2"})
    net.files["https://e.com/a2.zip"] = z2
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                              version = "2")), net.http, 2, Options())
    check res[0].action == aFailed
    check readFile(root / "Tools/App/a.txt") == "1"
    check readFile(outside / "b.txt") == "outside"

  test "a moved-aside copy never takes a name the new version ships":
    let z1 = zipOf({"x": "A", "x.before-update": "B"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    removeFile(root / "Tools/App/x.before-update")
    writeFile(root / "Tools/App/x", "B") # your edit
    let z2 = zipOf({"x": "A2", "x.before-update": "B"})
    net.files["https://e.com/a2.zip"] = z2
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                              version = "2")), net.http, 2, Options())
    check res[0].action == aUpdated
    check readFile(root / "Tools/App/x.before-update-2") == "B"
    check "x.before-update-2" in res[0].message

  test "a damaged or edited shipped file is repaired; your copy is set aside":
    let z1 = zipOf({"app.exe": "v1", "lib.dll": "good"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    writeFile(root / "Tools/App/lib.dll", "rotted")
    let z2 = zipOf({"app.exe": "v2", "lib.dll": "good"})
    net.files["https://e.com/a2.zip"] = z2
    let m2 = manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2, version = "2"))
    check runUpdate(root, m2, net.http, 2, Options())[0].action == aUpdated
    check readFile(root / "Tools/App/lib.dll") == "good"
    check readFile(root / "Tools/App/lib.dll.before-update") == "rotted"
    check verifyInstalled(root, m2)[0].ok

suite "review fixes (PR 3, round 4)":
  setup:
    let root = getTempDir() / "toolkit-updater-pr3r4-" & $getCurrentProcessId()
    removeDir(root)
    createDir(root / dataDirName)
    let net = FakeNet()
  teardown:
    removeDir(root)

  test "a set-aside copy never takes a name the old version shipped":
    let z1 = zipOf({"cfg": "C1", "cfg.before-update": "Z"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    removeFile(root / "Tools/App/cfg.before-update")
    writeFile(root / "Tools/App/cfg", "Z") # your edit, identical to an old shipped file
    let z2 = zipOf({"cfg": "C2"})
    net.files["https://e.com/a2.zip"] = z2
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                              version = "2")), net.http, 2, Options())
    check res[0].action == aUpdated
    check readFile(root / "Tools/App/cfg") == "C2"
    check readFile(root / "Tools/App/cfg.before-update-2") == "Z"
    check "cfg.before-update-2" in res[0].message

  test "a set-aside copy never takes a folder name the new version ships":
    let z1 = zipOf({"x/a": "a", "z": "z"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    writeFile(root / "Tools/App/x/mine", "mine")
    let z2 = zipOf({"x": "now a file", "x.before-update/y": "y", "z": "z"})
    net.files["https://e.com/a2.zip"] = z2
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                              version = "2")), net.http, 2, Options())
    check res[0].action == aUpdated
    check readFile(root / "Tools/App/x.before-update-2/mine") == "mine"
    check readFile(root / "Tools/App/x.before-update/y") == "y"

  test "an interrupted install finishes for the same version, and stops clearly for another":
    # The disk as an interrupted v2 first install leaves it: one file moved
    # in, the in-progress marker in the cache, nothing recorded in state.
    let z2 = zipOf({"a.txt": "a2", "b.txt": "b2"})
    net.files["https://e.com/v2.zip"] = z2
    let marker = cacheDir(root) / ("App-" & sha256Of("App")[0 ..< 8] & ".inprogress")
    createDir(root / "Tools/App")
    writeFile(root / "Tools/App/a.txt", "a2")
    createDir(cacheDir(root))
    writeFile(marker, $(%*{"dir": "Tools/App", "version": "2"}))
    # A newer version is due: stop, touch nothing.
    let z3 = zipOf({"a.txt": "a3"})
    net.files["https://e.com/v3.zip"] = z3
    var res = runUpdate(root, manifestOf(item("App", "https://e.com/v3.zip", "Tools/App", z3,
                                              version = "3")), net.http, 2, Options())
    check res[0].action == aFailed
    check "stopped halfway" in res[0].message
    check readFile(root / "Tools/App/a.txt") == "a2"
    # The same version: finish it, and clear the marker once recorded.
    res = runUpdate(root, manifestOf(item("App", "https://e.com/v2.zip", "Tools/App", z2,
                                          version = "2")), net.http, 3, Options())
    check res[0].action == aUpdated
    check readFile(root / "Tools/App/b.txt") == "b2"
    check not fileExists(marker)
  test "an unchanged old file where a folder is now needed is removed, not set aside":
    let z1 = zipOf({"plugins": "old file", "app.exe": "v1"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    let z2 = zipOf({"plugins/x.dll": "x", "app.exe": "v2"})
    net.files["https://e.com/a2.zip"] = z2
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                              version = "2")), net.http, 2, Options())
    check res[0].action == aUpdated
    check "before-update" notin res[0].message
    check readFile(root / "Tools/App/plugins/x.dll") == "x"

  test "an unchanged old folder where a file is now needed is removed, not set aside":
    let z1 = zipOf({"plugins/x.dll": "x", "app.exe": "v1"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    let z2 = zipOf({"plugins": "now a file", "app.exe": "v2"})
    net.files["https://e.com/a2.zip"] = z2
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                              version = "2")), net.http, 2, Options())
    check res[0].action == aUpdated
    check "before-update" notin res[0].message
    check readFile(root / "Tools/App/plugins") == "now a file"

  test "the in-progress marker stays until the install is recorded in state":
    let z1 = zipOf({"a.dll": "v1"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    createDir(statePath(root) & ".tmp") # makes saving state fail
    let z2 = zipOf({"a.dll": "v2"})
    net.files["https://e.com/a2.zip"] = z2
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                              version = "2")), net.http, 2, Options())
    check res[^1].action == aFailed
    check fileExists(cacheDir(root) / ("App-" & sha256Of("App")[0 ..< 8] & ".inprogress"))
    removeDir(statePath(root) & ".tmp")
    # A newer release now stops clearly instead of misreading v2's files.
    let z3 = zipOf({"a.dll": "v3"})
    net.files["https://e.com/a3.zip"] = z3
    check runUpdate(root, manifestOf(item("App", "https://e.com/a3.zip", "Tools/App", z3,
                                          version = "3")), net.http, 3, Options())[0].action == aFailed
    check readFile(root / "Tools/App/a.dll") == "v2"

  test "a symlinked subfolder in a folder being taken over is refused; the outside file survives":
    let outside = getTempDir() / "toolkit-updater-out5-" & $getCurrentProcessId()
    removeDir(outside)
    createDir(outside / "sub")
    defer: removeDir(outside)
    writeFile(outside / "sub/tool.exe", "TOOL")
    net.files["https://e.com/tool.exe"] = "TOOL"
    let plain = "{\"name\":\"App\",\"type\":\"url\",\"url\":\"https://e.com/tool.exe\"," &
      "\"version\":\"1\",\"dir\":\"Tools/App/sub\",\"sha256\":\"" & sha256Of("TOOL") & "\"}"
    discard runUpdate(root, manifestOf(plain), net.http, 1, Options())
    removeDir(root / "Tools/App/sub")
    createSymlink(outside / "sub", root / "Tools/App/sub")
    let z = zipOf({"app.exe": "a"})
    net.files["https://e.com/app.zip"] = z
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/app.zip", "Tools/App", z)),
                        net.http, 2, Options())
    check res[0].action == aFailed
    check readFile(outside / "sub/tool.exe") == "TOOL"

suite "review fixes (PR 3, round 6)":
  setup:
    let root = getTempDir() / "toolkit-updater-pr3r6-" & $getCurrentProcessId()
    removeDir(root)
    createDir(root / dataDirName)
    let net = FakeNet()
    let marker = cacheDir(root) / ("App-" & sha256Of("App")[0 ..< 8] & ".inprogress")
  teardown:
    for f in walkDirRec(root, yieldFilter = {pcDir}):
      setFilePermissions(f, {fpUserRead, fpUserWrite, fpUserExec})
    removeDir(root)

  test "a leftover marker for the recorded install doesn't block the next version":
    let z1 = zipOf({"a.txt": "a1"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    writeFile(marker, $(%*{"dir": "Tools/App", "version": "1"})) # unplugged before removal
    let z2 = zipOf({"a.txt": "a2"})
    net.files["https://e.com/a2.zip"] = z2
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                              version = "2")), net.http, 2, Options())
    check res[0].action == aUpdated
    check not fileExists(marker)

  test "a half-done upgrade is never called up to date":
    let z1 = zipOf({"a.txt": "a1", "sub/b.txt": "b1"})
    net.files["https://e.com/a1.zip"] = z1
    let m1 = manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1))
    discard runUpdate(root, m1, net.http, 1, Options())
    writeFile(root / "Tools/App/a.txt", "a2") # v2 got this far
    writeFile(marker, $(%*{"dir": "Tools/App", "version": "2"}))
    let res = runUpdate(root, m1, net.http, 2, Options()) # the due version went back to 1
    check res[0].action == aFailed
    check "stopped halfway" in res[0].message
    check runUpdate(root, m1, net.http, 3, Options(dryRun: true))[0].action == aFailed

  test "a failed run that changed nothing leaves no marker":
    let z1 = zipOf({"a.txt": "a1"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    setFilePermissions(root / "Tools/App", {fpUserRead, fpUserExec}) # write-protected
    let z2 = zipOf({"a.txt": "a2"})
    net.files["https://e.com/a2.zip"] = z2
    check runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                          version = "2")), net.http, 2, Options())[0].action == aFailed
    check not fileExists(marker)

  test "copies set aside before a failure are reported":
    let z1 = zipOf({"a.txt": "a1", "sub/b.txt": "b1"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    writeFile(root / "Tools/App/a.txt", "my edit")
    setFilePermissions(root / "Tools/App/sub", {fpUserRead, fpUserExec})
    let z2 = zipOf({"a.txt": "a2", "sub/b.txt": "b2"})
    net.files["https://e.com/a2.zip"] = z2
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                              version = "2")), net.http, 2, Options())
    check res[0].action == aFailed
    check "a.txt.before-update" in res[0].message

  test "your empty folders are never removed":
    let z1 = zipOf({"d/x": "x", "keep": "k"})
    net.files["https://e.com/a1.zip"] = z1
    discard runUpdate(root, manifestOf(item("App", "https://e.com/a1.zip", "Tools/App", z1)),
                      net.http, 1, Options())
    createDir(root / "Tools/App/d/my-empty")
    let z2 = zipOf({"d": "now a file", "keep": "k"})
    net.files["https://e.com/a2.zip"] = z2
    let res = runUpdate(root, manifestOf(item("App", "https://e.com/a2.zip", "Tools/App", z2,
                                              version = "2")), net.http, 2, Options())
    check res[0].action == aUpdated
    check dirExists(root / "Tools/App/d.before-update/my-empty")
    check readFile(root / "Tools/App/d") == "now a file"
