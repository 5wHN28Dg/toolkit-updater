## The real network implementation of `Http`.

import std/[httpclient, os, osproc, streams, strutils, uri]
import adapters

const userAgent = "toolkit-updater"

proc apiHeaders*(url, token: string): HttpHeaders =
  ## Headers for a text request. The token is only ever sent to the GitHub
  ## API over https, never to download or checksum hosts.
  result = newHttpHeaders({"Accept": "application/vnd.github+json"})
  let u = parseUri(url)
  if token.len > 0 and u.scheme == "https" and u.hostname == "api.github.com":
    result["Authorization"] = "Bearer " & token

proc curlArgs*(url, dest: string): seq[string] =
  ## Arguments for downloading `url` to `dest` with curl. An https URL may
  ## only redirect to https; an http URL (allowed only with a pinned hash)
  ## to http or https. Nothing else (file:, ftp:, ...) is ever followed.
  let protocols = if parseUri(url).scheme.toLowerAscii == "https": "=https"
                  else: "=http,https"
  @["--disable",                 # ignore ~/.curlrc
    "--silent", "--show-error",
    "--fail",                    # 4xx/5xx are errors
    "--location", "--max-redirs", "10",
    "--proto", protocols, "--proto-redir", protocols,
    "--user-agent", userAgent,
    "--connect-timeout", "60",
    "--speed-limit", "1", "--speed-time", "120", # stalled for 2 minutes
    "--output", dest,
    "--write-out", "%{http_code}",
    "--", url]

proc downloadTo*(url, dest: string) =
  ## Downloads `url` to `dest` with the system's curl, which follows
  ## redirects correctly and streams to disk. (Nim's httpclient can't: it
  ## misreads SourceForge's same-host redirect chain, and its async client
  ## can read a whole body into memory.) Only a final 200 counts.
  let curl = findExe("curl")
  if curl.len == 0:
    raise newException(HttpRequestError, "downloads need curl, which isn't installed")
  let p = startProcess(curl, args = curlArgs(url, dest), options = {})
  defer: p.close()
  let output = p.outputStream.readAll.strip  # the final status code
  let errors = p.errorStream.readAll.strip
  let code = p.waitForExit()
  if code != 0 or output != "200":
    if fileExists(dest): removeFile(dest)
    let host = parseUri(url).hostname
    let why =
      if errors.len > 0: errors.splitLines[^1]
      elif output.len > 0: "server answered " & output
      else: "curl exit code " & $code
    raise newException(HttpRequestError, "download from " & host & " failed: " & why)

proc newHttp*(): Http =
  let token = getEnv("GITHUB_TOKEN")
  result.getText = proc (url: string): string =
    # Per-request headers (not client-wide ones), so httpclient drops the
    # token if GitHub ever redirects to another host.
    let client = newHttpClient(userAgent = userAgent, timeout = 60_000)
    defer: client.close()
    let resp = client.request(url, HttpGet, headers = apiHeaders(url, token))
    if not resp.code.is2xx:
      raise newException(HttpRequestError, url & ": " & resp.status)
    resp.body
  result.download = proc (url, dest: string) = downloadTo(url, dest)
