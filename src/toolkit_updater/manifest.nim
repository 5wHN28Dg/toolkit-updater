# SPDX-License-Identifier: GPL-3.0-or-later
## The manifest: the single list of everything the toolkit drive should hold.

import std/[json, os, sets, strutils, unicode]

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
    checksumName*: string  ## name to look up in a checksum file (default: the download's name)
    extract*: string       ## "" (keep the download), "all" (unpack into `dir`), or a glob
                           ## picking the one file to take out of the archive
    checkEveryHours*: int  ## 0 means check on every run
    allowUnverified*: bool ## install even when no checksum is available

  Manifest* = object
    items*: seq[Item]

  ManifestError* = object of CatchableError

const
  dataDirName* = ".toolkit-updater" ## the tool's own folder under the root
  maxCheckEveryHours = 24 * 365 * 10

proc fail(msg: string) {.noreturn.} =
  raise newException(ManifestError, msg)

proc normRel*(p: string): string =
  ## One spelling per path: '/' separators, no empty or "." parts.
  var parts: seq[string]
  for part in p.split({'/', '\\'}):
    if part.len > 0 and part != ".": parts.add part
  parts.join("/")

proc pathKey*(p: string): string =
  ## Comparison key for a path. USB drives are usually exFAT/FAT, which
  ## ignore letter case (including non-ASCII letters).
  unicode.toLower(normRel(p))

proc samePath*(a, b: string): bool = pathKey(a) == pathKey(b)

proc overlaps*(a, b: string): bool =
  ## Same path, or one is a folder containing the other.
  let ka = pathKey(a)
  let kb = pathKey(b)
  ka == kb or kb.startsWith(ka & "/") or ka.startsWith(kb & "/")

proc ownedPath*(item: Item): string =
  ## The path an item claims from the manifest alone: its fixed `path`, or the
  ## whole folder it unpacks an archive into. "" for plain `dir` items.
  if item.path.len > 0: item.path
  elif item.extract == "all": item.dir
  else: ""

proc hasControlChars*(s: string): bool =
  for c in s:
    if ord(c) < 32 or ord(c) == 127: return true
  false

proc isSafeRelative*(p: string): bool =
  ## True when `p` stays inside the toolkit root (not absolute, no `..`) and
  ## outside the tool's own folder.
  if p.len == 0 or p.isAbsolute or p.startsWith('/') or p.startsWith('\\'):
    return false
  if p.len >= 2 and p[1] == ':': # Windows drive letter
    return false
  if hasControlChars(p): return false
  let parts = normRel(p).split('/')
  if parts == @[""] or ".." in parts or cmpIgnoreCase(parts[0], dataDirName) == 0:
    return false
  # Windows and the Linux exFAT driver drop trailing dots and spaces, which
  # would let two different spellings name one file.
  for part in parts:
    if part[^1] in {'.', ' '}: return false
  true

proc str(node: JsonNode, key, ctx: string, required = false): string =
  if not node.hasKey(key):
    if required: fail(ctx & ": missing \"" & key & "\"")
    return ""
  let v = node[key]
  if v.kind != JString: fail(ctx & ": \"" & key & "\" must be a string")
  result = v.getStr
  if required and result.len == 0: fail(ctx & ": \"" & key & "\" is empty")
  if hasControlChars(result): fail(ctx & ": \"" & key & "\" contains control characters")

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
      fail(ctx & ": \"" & p & "\" must be relative to the toolkit root, not use .., " &
           "not end a name with a dot or space, and not point into " & dataDirName)
  result.path = normRel(result.path)
  result.dir = normRel(result.dir)

  case result.kind
  of skGithubRelease:
    result.repo = node.str("repo", ctx, required = true)
    if result.repo.count('/') != 1 or result.repo.startsWith('/') or result.repo.endsWith('/'):
      fail(ctx & ": \"repo\" must look like owner/name")
    result.asset = node.str("asset", ctx, required = true)
    result.checksumAsset = node.str("checksum_asset", ctx)
  of skUrl:
    result.url = node.str("url", ctx, required = true)
    # No version: the item is tracked by content (each update downloads it and
    # installs it when the bytes changed).
    result.version = node.str("version", ctx)
    result.checksumUrl = node.str("checksum_url", ctx)
  result.sha256 = node.str("sha256", ctx).toLowerAscii
  if result.sha256.len > 0 and
      (result.sha256.len != 64 or not result.sha256.allCharsInSet(HexDigits)):
    fail(ctx & ": \"sha256\" must be 64 hex characters")
  result.checksumName = node.str("checksum_name", ctx)
  result.extract = node.str("extract", ctx)
  if result.extract.len > 0:
    if result.dir.len == 0: fail(ctx & ": \"extract\" needs \"dir\"")
    if result.extract != "all" and ('/' in result.extract or '\\' in result.extract):
      fail(ctx & ": \"extract\" is \"all\" or a file name pattern without folders")
  if result.kind == skUrl and result.version.len == 0 and result.sha256.len > 0:
    fail(ctx & ": a pinned \"sha256\" needs a \"version\"")
  if result.kind == skUrl:
    # Over plain http anyone on the network can swap the file, so only a hash
    # written in the manifest can vouch for it.
    if result.url.startsWith("http://"):
      if result.sha256.len == 0:
        fail(ctx & ": a plain http:// \"url\" needs \"sha256\"; prefer https://")
    elif not result.url.startsWith("https://"):
      fail(ctx & ": \"url\" must start with https://")
    if result.checksumUrl.len > 0 and not result.checksumUrl.startsWith("https://"):
      fail(ctx & ": \"checksum_url\" must start with https://")

  if node.hasKey("check_every_hours"):
    let v = node["check_every_hours"]
    if v.kind != JInt or v.getBiggestInt < 0 or v.getBiggestInt > maxCheckEveryHours:
      fail(ctx & ": \"check_every_hours\" must be a whole number from 0 to " &
           $maxCheckEveryHours)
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
  # Fixed paths and unpacked folders belong to one item each. A plain `dir`
  # item may share a folder with others (its exact file is checked at run
  # time), but may not write into another item's path or unpacked folder.
  for i, a in result.items:
    let owned = ownedPath(a)
    if owned.len == 0: continue
    for j, b in result.items:
      if i == j: continue
      let otherOwned = ownedPath(b)
      let clash =
        if otherOwned.len > 0: overlaps(owned, otherOwned)
        else: pathKey(b.dir) == pathKey(owned) or pathKey(b.dir).startsWith(pathKey(owned) & "/")
      if clash:
        fail("item \"" & a.name & "\": " & owned & " is the same file as, or overlaps, the files of item \"" &
             b.name & "\"")

proc loadManifest*(path: string): Manifest =
  if not fileExists(path): fail("no manifest at " & path)
  parseManifest(readFile(path))
