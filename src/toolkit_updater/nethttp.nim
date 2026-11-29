## The real network implementation of `Http`.

import std/[httpclient, os, uri]
import adapters

const userAgent = "toolkit-updater"

proc apiHeaders*(url, token: string): HttpHeaders =
  ## Headers for a text request. The token is only ever sent to the GitHub
  ## API over https, never to download or checksum hosts.
  result = newHttpHeaders({"Accept": "application/vnd.github+json"})
  let u = parseUri(url)
  if token.len > 0 and u.scheme == "https" and u.hostname == "api.github.com":
    result["Authorization"] = "Bearer " & token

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
  result.download = proc (url, dest: string) =
    let client = newHttpClient(userAgent = userAgent, timeout = 120_000)
    defer: client.close()
    client.downloadFile(url, dest)
