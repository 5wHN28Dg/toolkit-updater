## The real network implementation of `Http`.

import std/[asyncdispatch, httpclient, monotimes, os, strutils, times, uri]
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
  ## Never let an https download be redirected to anything but https.
  let fromScheme = parseUri(fromUrl).scheme.toLowerAscii
  let toScheme = parseUri(toUrl).scheme.toLowerAscii
  toScheme in ["http", "https"] and not (fromScheme == "https" and toScheme != "https")

const
  maxHops = 10
  connectTimeout = 60_000 ## ms to get a response's headers
  readTimeout = 120_000   ## ms to wait for each piece of the body

proc await[T](fut: Future[T], timeoutMs: int, what: string): T =
  ## Runs the event loop until `fut` is done, failing after `timeoutMs` of
  ## waiting. Polls instead of arming a timer per call, so a download of
  ## millions of chunks doesn't pile up timers.
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while not fut.finished:
    if getMonoTime() > deadline:
      raise newException(HttpRequestError, "timed out " & what)
    poll(1000)
  fut.read

proc downloadTo*(url, dest: string) =
  ## Downloads `url` to `dest`, following redirects itself: one GET per hop
  ## on a fresh connection, and the body is only saved from a 2xx response.
  ## (httpclient's own redirect handling in downloadFile reuses a connection
  ## without reading the redirect's body, which breaks on SourceForge's
  ## same-host 301 -> 302 chain.)
  var current = url
  for _ in 0 ..< maxHops:
    let client = newAsyncHttpClient(userAgent = userAgent, maxRedirects = 0)
    try:
      let host = parseUri(current).hostname
      let resp = await(client.request(current, HttpGet), connectTimeout,
                       "waiting for " & host)
      if resp.code in [Http301, Http302, Http303, Http307, Http308] and
          resp.headers.getOrDefault("location").len > 0:
        let next = $combine(parseUri(current), parseUri(resp.headers["location"]))
        if not isAllowedRedirect(current, next):
          raise newException(HttpRequestError, "refusing a redirect from " & host &
            " to a " & parseUri(next).scheme & ": address")
        current = next
        continue
      if resp.code != Http200:
        raise newException(HttpRequestError, host & ": " & resp.status)
      # The async client can't stream a body to disk with back-pressure (it
      # reads ahead into memory), so fetch the final address again with the
      # blocking client, which streams. Redirects are off: a changed answer
      # can't be saved as the file, and the size must match.
      let expected = resp.headers.getOrDefault("content-length")
      try: client.close() except CatchableError: discard
      let fetch = newHttpClient(userAgent = userAgent, maxRedirects = 0,
                                timeout = readTimeout)
      try:
        fetch.downloadFile(current, dest)
      finally:
        try: fetch.close() except CatchableError: discard
      if expected.len > 0 and $getFileSize(dest) != expected:
        raise newException(HttpRequestError, "download from " & host &
          " has the wrong size (expected " & expected & " bytes)")
      return
    finally:
      # Closing a TLS connection can itself fail (e.g. after a reset); that
      # must not hide the real outcome.
      try: client.close() except CatchableError: discard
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
  result.download = proc (url, dest: string) = downloadTo(url, dest)
