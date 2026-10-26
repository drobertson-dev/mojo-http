# HTTP/2 test server for tests/h2/h2_check.py and scripts/h2-check.sh:
# HTTP/2 on, short timeouts, and pages that exercise the parts of the server
# a client can't reach through hello_server.
#
#   h2_server PORT [CERT.pem KEY.pem]

from std.sys import argv

from mojo_http.http import HttpServer, Request, Response, ServerConfig, Stream
from mojo_http.runtime import sleep_ms

comptime PATTERN = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ+/"
"""64 bytes; /big and /stream bodies repeat it."""


def query_int(req: Request, key: StringSpan, default: Int) -> Int:
    """`key=N` from the query string."""
    var q = String(req.query())
    for part in q.split("&"):
        var kv = String(part)
        var eq = kv.find("=")
        if eq > 0 and String(kv[byte=:eq]) == key:
            try:
                return Int(String(kv[byte = eq + 1 :]))
            except:
                return default
    return default


def query_str(req: Request, key: StringSpan) -> String:
    var q = String(req.query())
    for part in q.split("&"):
        var kv = String(part)
        var eq = kv.find("=")
        if eq > 0 and String(kv[byte=:eq]) == key:
            return String(kv[byte = eq + 1 :])
    return String()


def write_pattern(res: Response, n: Int):
    var left = n
    while left > 0:
        var k = min(left, 64)
        res.write_bytes(Int(PATTERN.ptr()), k)
        left -= k


__async def fast(s: Stream) -> Int:
    """`n` chunks of `size` bytes, as fast as the stream takes them."""
    var req = s.request()
    var n = query_int(req, "n", 10)
    var size = query_int(req, "size", 1000)
    var chunk = String()
    for i in range(size):
        chunk += PATTERN[byte = i % 64]
    var i = 0
    while i < n:
        if __await s.send(chunk) != 0:
            return 1
        i += 1
    return 0


__async def slow(s: Stream) -> Int:
    """A line every 50 ms until the stream fails (reset, closing)."""
    var i = 0
    while True:
        if __await s.send(String("line ", i, "\n")) != 0:
            return 1
        _ = __await sleep_ms(50)
        i += 1


def handle(req: Request, res: Response):
    var path = req.path()
    if path == "/":
        res.header("Content-Type", "text/plain")
        res.text("Hello, World!")
    elif path == "/echo":
        res.header("Content-Type", "application/octet-stream")
        res.header("X-Body-Len", String(req.body_len()))
        res.text(req.body())
    elif path == "/big":
        write_pattern(res, query_int(req, "n", 100000))
    elif path == "/headers":
        var n = query_int(req, "n", 10)
        var value = String()
        for i in range(100):
            value += PATTERN[byte = i % 64]
        for i in range(n):
            res.header(String("X-H-", i), value)
        res.text("headers")
    elif path == "/req-header":
        res.text(req.header(query_str(req, "name")))
    elif path == "/status":
        res.status(query_int(req, "code", 200))
        res.text("s")
    elif path == "/conn-headers":
        res.header("Connection", "keep-alive")
        res.header("Keep-Alive", "timeout=5")
        res.header("Transfer-Encoding", "chunked")
        res.header("Upgrade", "h2c")
        res.header("Proxy-Connection", "close")
        res.header("X-Mixed-Case", "  padded value  ")
        res.text("ok")
    elif path == "/stream":
        res.stream[fast]()
    elif path == "/slow":
        res.stream[slow]()
    elif path == "/close":
        res.close_connection()
        res.text("bye")
    elif path == "/info":
        res.text(
            String(
                "h2=",
                req.is_http2(),
                " method=",
                req.method(),
                " target=",
                req.target(),
                " body=",
                req.body_len(),
                " headers=",
                req.header_count(),
            )
        )
    else:
        res.status(404)
        res.text("not found\n")


def read_file(path: StringSpan) raises -> String:
    with open(path, "r") as f:
        return f.read()


def main() raises:
    var args = argv()
    var port = Int(String(args[1])) if len(args) > 1 else 18560
    var config = ServerConfig.default()
    config.h2 = True
    config.idle_timeout_ms = 2000
    config.request_timeout_ms = 1500
    config.write_timeout_ms = 1500
    var server: HttpServer
    if len(args) > 3:
        server = HttpServer.start_tls(handle, "127.0.0.1", port, read_file(args[2]), read_file(args[3]), 1, config)
    else:
        server = HttpServer.start(handle, "127.0.0.1", port, 1, config)
    print("h2_server listening on port", server.port(), flush=True)
    _ = server.join()
