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

proc isAllowedRedirect*(fromUrl, toUrl: string): bool =
  ## Never let an https download be redirected to plain http.
  not (parseUri(fromUrl).scheme == "https" and parseUri(toUrl).scheme != "https")

proc resolveRedirects*(url: string): string =
  ## Follows redirects with HEAD requests, one fresh connection per hop, and
  ## returns the final URL. httpclient's own redirect handling in
  ## downloadFile leaves a redirect's body on a reused connection, so a
  ## second same-host redirect (SourceForge does this) is misread.
  result = url
  for _ in 0 ..< 10:
    let client = newHttpClient(userAgent = userAgent, timeout = 60_000, maxRedirects = 0)
    defer: client.close()
    let resp = client.request(result, HttpHead)
    if not resp.code.is3xx or not resp.headers.hasKey("location"):
      return
    let next = $combine(parseUri(result), parseUri(resp.headers["location"]))
    if not isAllowedRedirect(result, next):
      raise newException(HttpRequestError, "refusing redirect from https to " & next)
    result = next
  raise newException(HttpRequestError, "too many redirects for " & url)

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
    client.downloadFile(resolveRedirects(url), dest)
