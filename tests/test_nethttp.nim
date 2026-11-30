# SPDX-License-Identifier: GPL-3.0-or-later
## The real download code against a local server that redirects on the same
## host, the way SourceForge does.

import std/[unittest, net, os, strutils, httpclient]
import toolkit_updater/[nethttp, adapters]

var port: Port

proc serve(server: Socket) {.thread.} =
  while true:
    var client: Socket
    try: server.accept(client)
    except CatchableError: return
    try:
      while true: # keep-alive: several requests per connection
        let reqLine = client.recvLine(timeout = 5000)
        if reqLine.len == 0: break
        while client.recvLine(timeout = 5000) notin ["", "\r\n"]: discard
        let parts = reqLine.splitWhitespace
        let head = parts[0] == "HEAD"
        var resp = ""
        if head and parts[1].startsWith("/nohead"):
          client.send("HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\n\r\n")
          continue
        case parts[1]
        of "/nohead/a": # HEAD refused; GET redirects on the same host
          resp = "HTTP/1.1 301 Moved Permanently\r\nLocation: /b\r\n" &
                 "Content-Length: 21\r\n\r\n301 Moved Permanently"
        of "/ftp": # redirect to a non-http scheme
          resp = "HTTP/1.1 302 Found\r\nLocation: ftp://127.0.0.1/x\r\nContent-Length: 0\r\n\r\n"
        of "/huge": # 96 MB sent in 1 MB pieces, to check memory stays flat
          client.send("HTTP/1.1 200 OK\r\nContent-Length: " & $(96 * 1024 * 1024) & "\r\n\r\n")
          if not head:
            let piece = "y".repeat(1024 * 1024)
            for _ in 0 ..< 96: client.send(piece)
          continue
        of "/partial": # 206 to a request that asked for no range
          resp = "HTTP/1.1 206 Partial Content\r\nContent-Length: 4\r\n\r\n" & (if head: "" else: "part")
        of "/big": # several MB, to check the body streams in many chunks
          let body = "x".repeat(8 * 1024 * 1024)
          resp = "HTTP/1.1 200 OK\r\nContent-Length: " & $body.len & "\r\n\r\n" &
                 (if head: "" else: body)
        of "/loop":
          resp = "HTTP/1.1 302 Found\r\nLocation: /loop\r\nContent-Length: 0\r\n\r\n"
        of "/a": # same-host redirect with a body, like SourceForge
          resp = "HTTP/1.1 301 Moved Permanently\r\nLocation: /b\r\n" &
                 "Content-Length: 21\r\n\r\n" & (if head: "" else: "301 Moved Permanently")
        of "/b":
          resp = "HTTP/1.1 302 Found\r\nLocation: /c\r\n" &
                 "Content-Length: 9\r\n\r\n" & (if head: "" else: "302 Found")
        of "/c":
          resp = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n" & (if head: "" else: "data")
        else:
          resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n"
        client.send(resp)
    except CatchableError: discard
    client.close()

let server = newSocket()
server.setSockOpt(OptReuseAddr, true)
server.bindAddr(Port(0), "127.0.0.1")
server.listen()
port = server.getLocalAddr()[1]
var th: Thread[Socket]
createThread(th, serve, server)
let base = "http://127.0.0.1:" & $port
let dest = getTempDir() / "toolkit-updater-redirect-" & $getCurrentProcessId()

suite "downloads":
  teardown:
    if fileExists(dest): removeFile(dest)

  test "same-host redirect chains download the final file":
    newHttp().download(base & "/a", dest)
    check readFile(dest) == "data"

  test "servers that answer HEAD and GET differently still work":
    newHttp().download(base & "/nohead/a", dest)
    check readFile(dest) == "data"

  test "a redirect or error page is never saved as the download":
    expect HttpRequestError:
      newHttp().download(base & "/loop", dest)
    check not fileExists(dest)
    expect HttpRequestError:
      newHttp().download(base & "/missing", dest)
    check not fileExists(dest)

  test "downloads refuse redirects to other schemes":
    expect HttpRequestError:
      newHttp().download(base & "/ftp", dest)
    check not fileExists(dest)

  test "large downloads stream to disk instead of memory":
    proc peakKb(): int =
      for line in lines("/proc/self/status"):
        if line.startsWith("VmHWM:"): return parseInt(line.splitWhitespace[1])
    let before = peakKb()
    newHttp().download(base & "/huge", dest)
    check getFileSize(dest) == 96 * 1024 * 1024
    let grown = peakKb() - before
    checkpoint "peak memory grew by " & $grown & " KiB"
    check grown < 32 * 1024

  test "only a 200 is saved":
    expect HttpRequestError:
      newHttp().download(base & "/partial", dest)
    check not fileExists(dest)

  test "an https download never follows a redirect to anything but https":
    let a = curlArgs("https://a.example/x", "out")
    check "--proto-redir" in a
    check a[a.find("--proto-redir") + 1] == "=https"
    check a[a.find("--proto") + 1] == "=https"
    check a[0] == "--disable" # never reads ~/.curlrc
    let b = curlArgs("http://a.example/x", "out")
    check b[b.find("--proto-redir") + 1] == "=http,https"
    check a[^1] == "https://a.example/x" and a[^2] == "--" # a URL can't be read as an option

  test "curl's own error line is reported, not its help text":
    check curlError("curl: (60) SSL certificate problem: self-signed certificate\n" &
      "More details here: https://curl.se/docs/sslcerts.html\n\n" &
      "curl failed to verify the legitimacy of the server...\n" &
      "how to fix it, please visit the webpage mentioned above.") ==
      "curl: (60) SSL certificate problem: self-signed certificate"
    check curlError("\n  something odd\n") == "something odd"

  test "downloads have overall time and size limits":
    let a = curlArgs("https://a.example/x", "out")
    check "--max-time" in a
    check "--max-filesize" in a

  test "a missing curl is a clear error":
    let saved = getEnv("PATH")
    putEnv("PATH", "/nonexistent")
    defer: putEnv("PATH", saved)
    try:
      newHttp().download(base & "/a", dest)
      check false
    except HttpRequestError as e:
      check "need curl" in e.msg
