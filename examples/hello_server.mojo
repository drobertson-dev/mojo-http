# Minimal HTTP server.
#
#   pixi run mojo build -I . examples/hello_server.mojo -o build/hello_server
#   ./build/hello_server 8080 4        # port, workers
#   curl -i http://127.0.0.1:8080/
#   curl -N http://127.0.0.1:8080/stream     # chunked, one line every 200 ms
#   H2=1 ./build/hello_server 8080 4   # HTTP/2 as well (h2 over TLS, h2c
#   curl --http2-prior-knowledge http://127.0.0.1:8080/   # by prior knowledge)

from std.os import getenv
from std.sys import argv

from mojo_http.http import Request, Response, ServerConfig, Stream, serve, serve_tls
from mojo_http.runtime import sleep_ms


__async def ticker(s: Stream) -> Int:
    """A slow streaming body: five lines, 200 ms apart, on the same worker
    that keeps serving every other connection meanwhile."""
    var i = 0
    while i < 5:
        var line = String("tick ", i, "\n")
        if __await s.send(line) != 0:
            return 1  # client went away
        _ = __await sleep_ms(200)
        i += 1
    return 0


def handle(req: Request, res: Response):
    if req.path() == "/":
        res.header("Content-Type", "text/plain")
        res.text("Hello, World!")
    elif req.path() == "/stream":
        res.header("Content-Type", "text/plain")
        res.stream[ticker]()
    elif req.path() == "/echo":
        res.header("Content-Type", "application/octet-stream")
        res.text(req.body())
    else:
        res.status(404)
        res.text("not found\n")


def arg_int(i: Int, default: Int) -> Int:
    var args = argv()
    if len(args) > i:
        try:
            return Int(String(args[i]))
        except:
            pass
    return default


def read_file(path: StringSpan) raises -> String:
    with open(path, "r") as f:
        return f.read()


def main() raises:
    var args = argv()
    var config = ServerConfig.default()
    config.h2 = getenv("H2") == "1"
    if len(args) > 4:  # PORT WORKERS CERT.pem KEY.pem: HTTPS (TLS 1.3)
        serve_tls(
            handle,
            "0.0.0.0",
            arg_int(1, 8443),
            read_file(args[3]),
            read_file(args[4]),
            workers=arg_int(2, 1),
            config=config,
        )
    else:
        serve(handle, "0.0.0.0", arg_int(1, 8080), workers=arg_int(2, 1), config=config)
