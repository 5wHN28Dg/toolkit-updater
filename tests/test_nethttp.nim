## The real download code against a local server that redirects on the same
## host, the way SourceForge does.

import std/[unittest, net, os, strutils]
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
        case parts[1]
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

suite "downloads":
  test "same-host redirect chains download the final file":
    let server = newSocket()
    server.setSockOpt(OptReuseAddr, true)
    server.bindAddr(Port(0), "127.0.0.1")
    server.listen()
    port = server.getLocalAddr()[1]
    var th: Thread[Socket]
    createThread(th, serve, server)
    let dest = getTempDir() / "toolkit-updater-redirect-" & $getCurrentProcessId()
    defer: removeFile(dest)
    newHttp().download("http://127.0.0.1:" & $port & "/a", dest)
    check readFile(dest) == "data"

  test "an https download never follows a redirect to plain http":
    check not isAllowedRedirect("https://a.example/x", "http://b.example/y")
    check isAllowedRedirect("https://a.example/x", "https://b.example/y")
    check isAllowedRedirect("http://a.example/x", "https://b.example/y")
