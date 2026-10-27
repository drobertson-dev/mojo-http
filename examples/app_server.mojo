# An application on the router: synchronous and async handlers, path
# parameters, a streamed response, an upload read as it arrives, and a
# graceful shutdown.
#
#   pixi run mojo build -I . examples/app_server.mojo -o build/app_server
#   ./build/app_server 8080 4          # port, workers; then open http://127.0.0.1:8080/
#   ./build/app_server 8080 4 30       # ...then shut down gracefully after 30 s
#   curl http://127.0.0.1:8080/users/42
#   curl http://127.0.0.1:8080/slow                  # answered after 100 ms
#   curl -N http://127.0.0.1:8080/events             # one line every 200 ms
#   curl --data-binary @big.iso http://127.0.0.1:8080/upload   # any size
#   curl --http2-prior-knowledge http://127.0.0.1:8080/slow

from std.sys import argv
from std.time import sleep

from mojo_http.http import AccessLog, HttpServer, Request, Response, Router, ServerConfig, serve
from mojo_http.runtime import sleep_ms


comptime INDEX_HTML = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>mojo-http</title>
<style>
  body { font: 16px/1.6 system-ui, sans-serif; max-width: 40rem; margin: 3rem auto; padding: 0 1rem; color: #1d1d1f; background: #fff; }
  code { background: #f2f2f2; padding: 0 .3em; border-radius: 4px; }
  @media (prefers-color-scheme: dark) {
    body { background: #111; color: #eee; }
    code { background: #222; }
    a { color: #8ab4f8; }
  }
</style>
</head>
<body>
<h1>Hello from mojo-http</h1>
<p>This page comes from a native Mojo server: its own scheduler, kqueue or
epoll I/O, HTTP/1.1 and HTTP/2, TLS 1.3. No Python, no libuv.</p>
<ul>
  <li><a href="/users/42">/users/42</a>: a route with a parameter</li>
  <li><a href="/slow">/slow</a>: an async handler that waits 100 ms first</li>
  <li><a href="/events">/events</a>: a streamed response, a line every 200 ms</li>
</ul>
<p>Uploads of any size: <code>curl --data-binary @file http://127.0.0.1:8080/upload</code></p>
</body>
</html>
"""


def index(req: Request, res: Response):
    res.header("Content-Type", "text/html; charset=utf-8")
    res.text(INDEX_HTML)


def user(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.text(String("user ", req.param("id"), "\n"))


__async def slow(req: Request, res: Response) -> Int:
    """Waits (a database call, say) without holding up the worker."""
    _ = __await sleep_ms(100)
    res.header("Content-Type", "text/plain")
    res.text("slow, but nobody else waited\n")
    return 0


__async def events(req: Request, res: Response) -> Int:
    """A streamed response: the head goes out with the first send."""
    res.header("Content-Type", "text/plain")
    var i = 0
    while i < 5:
        if __await res.send(String("event ", i, "\n")) != 0:
            return 1  # the client went away
        _ = __await sleep_ms(200)
        i += 1
    return 0


@no_inline
def report(res: Response, total: Int, code: Int):
    if code < 0:
        res.status(400)
        res.text(String("upload failed (", code, ")\n"))
    else:
        res.text(String(total, " bytes\n"))


@no_inline
def add_bytes(total: Int, n: Int) -> Int:
    return total + n


__async def upload(req: Request, res: Response) -> Int:
    """Reads the body piece by piece: no size limit, constant memory."""
    var total = 0
    while True:
        var n = __await req.read()
        if n <= 0:
            report(res, total, n)
            return 0
        total = add_bytes(total, n)  # req.chunk_bytes() holds the n bytes


def arg_int(i: Int, default: Int) -> Int:
    var args = argv()
    if len(args) > i:
        try:
            return Int(String(args[i]))
        except:
            pass
    return default


def main() raises:
    var app = Router()
    app.get("/", index)
    app.get("/users/:id", user)
    app.get[slow]("/slow")
    app.get[events]("/events")
    app.post[upload]("/upload")
    var port = arg_int(1, 8080)
    var workers = arg_int(2, 1)
    var seconds = arg_int(3, 0)
    if seconds <= 0:
        serve(AccessLog(app^), "0.0.0.0", port, workers)  # a line per request on stdout
        return
    var server = HttpServer.start(AccessLog(app^), "0.0.0.0", port, workers)
    print("app_server listening on port", server.port(), "for", seconds, "s", flush=True)
    sleep(Float64(seconds))
    print("shutting down: finishing requests in progress (5 s at most)", flush=True)
    server.shutdown(grace_ms=5000)
    _ = server.join()
    print(server.stats())
