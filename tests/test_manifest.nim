import std/[unittest, strutils]
import toolkit_updater/manifest

proc expectError(text, fragment: string) =
  try:
    discard parseManifest(text)
    checkpoint "expected an error containing: " & fragment
    fail()
  except ManifestError as e:
    if fragment notin e.msg:
      checkpoint "got: " & e.msg
      fail()

suite "manifest":
  test "parses both kinds":
    let m = parseManifest("""{"items": [
      {"name": "Ventoy", "type": "github_release", "repo": "ventoy/Ventoy",
       "asset": "ventoy-*-windows.zip", "dir": "ventoy/releases", "check_every_hours": 24},
      {"name": "SR", "type": "url", "url": "https://e.com/sr.iso", "version": "11.03",
       "sha256": "ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789",
       "path": "Live/sr.iso"}]}""")
    check m.items.len == 2
    check m.items[0].kind == skGithubRelease
    check m.items[0].checkEveryHours == 24
    check m.items[1].sha256 == "ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789".toLowerAscii

  test "rejects paths that escape the root":
    expectError("""{"items":[{"name":"x","type":"url","url":"https://e.com/a","version":"1",
      "path":"../outside.iso"}]}""", "relative")
    expectError("""{"items":[{"name":"x","type":"url","url":"https://e.com/a","version":"1",
      "path":"/etc/passwd"}]}""", "relative")
    expectError("""{"items":[{"name":"x","type":"url","url":"https://e.com/a","version":"1",
      "dir":"C:\\Windows"}]}""", "relative")

  test "requires exactly one of path or dir":
    expectError("""{"items":[{"name":"x","type":"url","url":"https://e.com/a","version":"1"}]}""",
      "exactly one")
    expectError("""{"items":[{"name":"x","type":"url","url":"https://e.com/a","version":"1",
      "path":"a","dir":"b"}]}""", "exactly one")

  test "other validation":
    expectError("""{"items":[{"name":"x","type":"ftp","path":"a"}]}""", "unknown type")
    expectError("""{"items":[{"name":"x","type":"github_release","repo":"noslash",
      "asset":"*","path":"a"}]}""", "owner/name")
    expectError("""{"items":[{"name":"x","type":"url","url":"https://e.com/a","version":"1",
      "path":"a","sha256":"xyz"}]}""", "64 hex")
    expectError("""{"items":[
      {"name":"x","type":"url","url":"https://e.com/a","version":"1","path":"a"},
      {"name":"x","type":"url","url":"https://e.com/b","version":"1","path":"b"}]}""", "twice")
    expectError("not json", "not valid JSON")
