# SPDX-License-Identifier: GPL-3.0-or-later
## Source adapters: each one turns a manifest item into "the newest version,
## where to download it, and what its SHA-256 should be". Network access goes
## through `Http` so tests can swap in a fake.

import std/[json, strutils]
import manifest, util

type
  Http* = object
    getText*: proc (url: string): string {.closure.}
    download*: proc (url, dest: string) {.closure.}

  Resolved* = object
    version*: string
    url*: string
    fileName*: string
    sha256*: string ## expected hash, lowercase hex; "" when none is known

  SourceError* = object of CatchableError

proc fail(msg: string) {.noreturn.} =
  raise newException(SourceError, msg)

proc checkUrl(url, what: string) =
  if hasControlChars(url): fail(what & " URL contains control characters")
  if not url.startsWith("https://"): fail(what & " URL is not https: " & url)

proc githubApiUrl*(repo: string): string =
  "https://api.github.com/repos/" & repo & "/releases/latest"

proc resolveGithub(item: Item, http: Http): Resolved =
  let body = http.getText(githubApiUrl(item.repo))
  let rel =
    try: parseJson(body)
    except JsonParsingError: fail("GitHub returned something that is not JSON")
  if rel.kind != JObject or rel{"tag_name"}.getStr.len == 0:
    fail("GitHub response has no release tag")
  result.version = rel["tag_name"].getStr

  var matches, sumsMatches: seq[JsonNode]
  for a in rel{"assets"}.getElems:
    let name = a{"name"}.getStr
    if matchGlob(item.asset, name): matches.add a
    if item.checksumAsset.len > 0 and matchGlob(item.checksumAsset, name):
      sumsMatches.add a
  if matches.len == 0:
    fail("no asset in release " & result.version & " matches \"" & item.asset & "\"")
  if matches.len > 1:
    var names: seq[string]
    for m in matches: names.add m{"name"}.getStr
    fail("\"" & item.asset & "\" matches several assets (" & names.join(", ") &
         "); make the pattern more specific")
  let asset = matches[0]
  result.fileName = asset{"name"}.getStr
  result.url = asset{"browser_download_url"}.getStr
  if result.url.len == 0: fail("asset " & result.fileName & " has no download URL")
  checkUrl(result.url, "download")

  # GitHub publishes a SHA-256 per asset ("digest": "sha256:...").
  let digest = asset{"digest"}.getStr
  if digest.startsWith("sha256:") and digest.len > "sha256:".len:
    result.sha256 = digest[7 .. ^1].toLowerAscii
  elif item.checksumAsset.len > 0:
    if sumsMatches.len != 1:
      fail("\"" & item.checksumAsset & "\" must match exactly one asset, matched " &
           $sumsMatches.len)
    let sumsUrl = sumsMatches[0]{"browser_download_url"}.getStr
    checkUrl(sumsUrl, "checksum")
    let sums = http.getText(sumsUrl)
    let lookup = if item.checksumName.len > 0: item.checksumName else: result.fileName
    result.sha256 = findInSums(sums, lookup)
    if result.sha256.len == 0:
      fail(lookup & " is not listed (or listed ambiguously) in " & sumsMatches[0]{"name"}.getStr)

proc resolveUrl(item: Item, http: Http): Resolved =
  result.version = item.version
  result.url = item.url
  result.fileName = fileNameFromUrl(item.url)
  if item.checksumUrl.len > 0 and item.sha256.len == 0:
    let lookup = if item.checksumName.len > 0: item.checksumName else: result.fileName
    result.sha256 = findInSums(http.getText(item.checksumUrl), lookup)
    if result.sha256.len == 0:
      fail(lookup & " is not listed (or listed ambiguously) in " & item.checksumUrl)

proc resolve*(item: Item, http: Http): Resolved =
  result =
    case item.kind
    of skGithubRelease: resolveGithub(item, http)
    of skUrl: resolveUrl(item, http)
  # A hash written in the manifest always wins: it is the one you checked.
  if item.sha256.len > 0: result.sha256 = item.sha256
  if result.sha256.len > 0 and
      (result.sha256.len != 64 or not result.sha256.allCharsInSet(HexDigits)):
    fail("upstream checksum for " & result.fileName & " is malformed")
  if item.dir.len > 0 and not isSafeFileName(result.fileName):
    fail("refusing unsafe upstream file name \"" & result.fileName & "\"")
  if result.sha256.len == 0 and not item.allowUnverified:
    fail("no checksum available for " & result.fileName &
         "; add \"sha256\", \"checksum_url\"/\"checksum_asset\", or set \"allow_unverified\": true")
