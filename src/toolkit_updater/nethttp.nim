# SPDX-License-Identifier: GPL-3.0-or-later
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
    "--max-time", "21600",       # 6 hours at most
    "--max-filesize", $(32'i64 * 1024 * 1024 * 1024), # nothing on a toolkit is bigger
    "--output", dest,
    "--write-out", "\n%{http_code}",
    "--", url]

proc curlExe*(): string =
  ## The curl to run. On Windows, Nim's findExe also looks in the current
  ## folder, so a stray curl.exe there would be used; use Windows' own copy
  ## or one on PATH only.
  when defined(windows):
    let system = getEnv("SystemRoot", "C:\\Windows") / "System32" / "curl.exe"
    if fileExists(system): return system
    for dir in getEnv("PATH").split(PathSep):
      if dir.len > 0 and fileExists(dir / "curl.exe"): return dir / "curl.exe"
    ""
  else:
    findExe("curl")

proc curlError*(output: string): string =
  ## curl's own error line ("curl: (60) SSL certificate problem: ...") from
  ## its combined output, or the first non-empty line.
  for line in output.splitLines:
    if line.strip.startsWith("curl:"): return line.strip
  for line in output.splitLines:
    if line.strip.len > 0: return line.strip
  ""

proc downloadTo*(url, dest: string) =
  ## Downloads `url` to `dest` with the system's curl, which follows
  ## redirects correctly and streams to disk. (Nim's httpclient can't: it
  ## misreads SourceForge's same-host redirect chain, and its async client
  ## can read a whole body into memory.) Only a final 200 counts.
  let curl = curlExe()
  if curl.len == 0:
    raise newException(HttpRequestError, "downloads need curl, which isn't installed")
  # One combined stream: curl's error line, then the status code last.
  let p = startProcess(curl, args = curlArgs(url, dest), options = {poStdErrToStdOut})
  var output = ""
  var code = -1
  try:
    output = p.outputStream.readAll
    code = p.waitForExit()
  except CatchableError:
    p.kill() # don't leave curl writing in the background
    discard p.waitForExit()
    raise
  finally:
    p.close()
  let lines = output.strip.splitLines
  let status = if lines.len > 0: lines[^1].strip else: ""
  if code != 0 or status != "200":
    if fileExists(dest): removeFile(dest)
    let host = parseUri(url).hostname
    let message = curlError(if lines.len > 1: lines[0 ..< ^1].join("\n") else: "")
    let why =
      if message.len > 0: message
      elif status.len > 0 and status != "000": "server answered " & status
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
