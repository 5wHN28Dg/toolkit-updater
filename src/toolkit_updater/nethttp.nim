## The real network implementation of `Http`.

import std/[httpclient, os, uri]
import adapters

const userAgent = "toolkit-updater"

proc newHttp*(): Http =
  let token = getEnv("GITHUB_TOKEN")
  result.getText = proc (url: string): string =
    var headers = newHttpHeaders({"Accept": "application/vnd.github+json"})
    # Only ever send the token to the GitHub API, never to download hosts.
    if token.len > 0 and parseUri(url).hostname == "api.github.com":
      headers["Authorization"] = "Bearer " & token
    let client = newHttpClient(userAgent = userAgent, timeout = 60_000, headers = headers)
    defer: client.close()
    client.getContent(url)
  result.download = proc (url, dest: string) =
    let client = newHttpClient(userAgent = userAgent, timeout = 120_000)
    defer: client.close()
    client.downloadFile(url, dest)
