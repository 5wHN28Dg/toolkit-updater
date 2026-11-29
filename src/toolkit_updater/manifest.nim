## The manifest: the single list of everything the toolkit drive should hold.

import std/[json, os, sets, strutils]

type
  SourceKind* = enum
    skGithubRelease = "github_release"
    skUrl = "url"

  Item* = object
    name*: string
    kind*: SourceKind
    ## Where the file goes, relative to the toolkit root. Exactly one is set:
    path*: string ## a fixed file path; the download is saved under this name
    dir*: string  ## a folder; the download keeps its upstream file name
    # github_release
    repo*: string          ## "owner/name"
    asset*: string         ## glob matching exactly one release asset
    checksumAsset*: string ## optional glob for a SHA256SUMS-style asset
    # url
    url*: string
    version*: string
    sha256*: string
    checksumUrl*: string
    # common
    checkEveryHours*: int  ## 0 means check on every run
    allowUnverified*: bool ## install even when no checksum is available

  Manifest* = object
    items*: seq[Item]

  ManifestError* = object of CatchableError

proc fail(msg: string) {.noreturn.} =
  raise newException(ManifestError, msg)

proc isSafeRelative*(p: string): bool =
  ## True when `p` stays inside the toolkit root: not absolute, no `..`.
  if p.len == 0 or p.isAbsolute or p.startsWith('/') or p.startsWith('\\'):
    return false
  if p.len >= 2 and p[1] == ':': # Windows drive letter
    return false
  for part in p.split({'/', '\\'}):
    if part == "..":
      return false
  true

proc str(node: JsonNode, key, ctx: string, required = false): string =
  if not node.hasKey(key):
    if required: fail(ctx & ": missing \"" & key & "\"")
    return ""
  let v = node[key]
  if v.kind != JString: fail(ctx & ": \"" & key & "\" must be a string")
  result = v.getStr
  if required and result.len == 0: fail(ctx & ": \"" & key & "\" is empty")

proc parseItem(node: JsonNode, index: int): Item =
  var ctx = "item " & $(index + 1)
  if node.kind != JObject: fail(ctx & ": must be an object")
  result.name = node.str("name", ctx, required = true)
  ctx = "item \"" & result.name & "\""

  let kindStr = node.str("type", ctx, required = true)
  case kindStr
  of $skGithubRelease: result.kind = skGithubRelease
  of $skUrl: result.kind = skUrl
  else: fail(ctx & ": unknown type \"" & kindStr & "\" (use github_release or url)")

  result.path = node.str("path", ctx)
  result.dir = node.str("dir", ctx)
  if (result.path.len == 0) == (result.dir.len == 0):
    fail(ctx & ": set exactly one of \"path\" or \"dir\"")
  for p in [result.path, result.dir]:
    if p.len > 0 and not isSafeRelative(p):
      fail(ctx & ": \"" & p & "\" must be relative to the toolkit root and not use ..")

  case result.kind
  of skGithubRelease:
    result.repo = node.str("repo", ctx, required = true)
    if result.repo.count('/') != 1 or result.repo.startsWith('/') or result.repo.endsWith('/'):
      fail(ctx & ": \"repo\" must look like owner/name")
    result.asset = node.str("asset", ctx, required = true)
    result.checksumAsset = node.str("checksum_asset", ctx)
  of skUrl:
    result.url = node.str("url", ctx, required = true)
    if not (result.url.startsWith("https://") or result.url.startsWith("http://")):
      fail(ctx & ": \"url\" must start with https:// or http://")
    result.version = node.str("version", ctx, required = true)
    result.checksumUrl = node.str("checksum_url", ctx)
  result.sha256 = node.str("sha256", ctx).toLowerAscii
  if result.sha256.len > 0 and
      (result.sha256.len != 64 or not result.sha256.allCharsInSet(HexDigits)):
    fail(ctx & ": \"sha256\" must be 64 hex characters")

  if node.hasKey("check_every_hours"):
    let v = node["check_every_hours"]
    if v.kind != JInt or v.getInt < 0:
      fail(ctx & ": \"check_every_hours\" must be a whole number >= 0")
    result.checkEveryHours = v.getInt
  if node.hasKey("allow_unverified"):
    let v = node["allow_unverified"]
    if v.kind != JBool: fail(ctx & ": \"allow_unverified\" must be true or false")
    result.allowUnverified = v.getBool

proc parseManifest*(text: string): Manifest =
  let root =
    try: parseJson(text)
    except JsonParsingError as e: fail("manifest is not valid JSON: " & e.msg)
  if root.kind != JObject or not root.hasKey("items") or root["items"].kind != JArray:
    fail("manifest must be an object with an \"items\" list")
  var seen: HashSet[string]
  for i, node in root["items"].elems:
    let item = parseItem(node, i)
    if item.name in seen: fail("item name \"" & item.name & "\" is used twice")
    seen.incl item.name
    result.items.add item

proc loadManifest*(path: string): Manifest =
  if not fileExists(path): fail("no manifest at " & path)
  parseManifest(readFile(path))
