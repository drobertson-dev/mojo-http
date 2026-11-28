# An application on the router: static files (examples/public/), synchronous
# and async handlers, path parameters, a streamed response, an upload read
# as it arrives, a WebSocket, an access log, and a graceful shutdown.
#
#   pixi run mojo build -I . examples/app_server.mojo -o build/app_server
#   ./build/app_server 8080 4          # port, workers; then open http://127.0.0.1:8080/
#   ./build/app_server 8080 4 30       # ...then shut down gracefully after 30 s
#   curl http://127.0.0.1:8080/users/42
#   curl http://127.0.0.1:8080/slow                  # answered after 100 ms
#   curl -N http://127.0.0.1:8080/events             # one line every 200 ms
#   curl --data-binary @big.iso http://127.0.0.1:8080/upload   # any size
#   curl --http2-prior-knowledge http://127.0.0.1:8080/slow
#   (the page at / talks to the WebSocket at /ws)

from std.sys import argv
from std.time import sleep

from mojo_http.http import WS_TEXT, AccessLog, HttpServer, Request, Response, Router, ServerConfig, Static, serve
from mojo_http.runtime import sleep_ms


def index(req: Request, res: Response):
    """Reached only when examples/public/ isn't there (run from elsewhere)."""
    res.header("Content-Type", "text/plain")
    res.text("mojo-http: run from the repository root to get examples/public/\n")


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


__async def echo(req: Request, res: Response) -> Int:
    """A WebSocket that answers each message (the page at / uses it)."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0  # not an upgrade: the 400 accept set goes out
    if __await ws.send_text("connected: say something") != 0:
        return 0
    while True:
        var kind = __await ws.receive()
        if kind < 0:
            return 0  # closed
        if kind == WS_TEXT:
            if __await ws.send_text(echo_line(ws.message())) != 0:
                return 0
        elif __await ws.send_binary(ws.message_bytes()) != 0:
            return 0


@no_inline
def echo_line(text: StringSpan) -> String:
    return String("echo: ", text)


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
    app.get[echo]("/ws")
    var port = arg_int(1, 8080)
    var workers = arg_int(2, 1)
    var seconds = arg_int(3, 0)
    # Files first (a GET for a file under examples/public/), then the routes;
    # a line per request on stdout.
    if seconds <= 0:
        serve(AccessLog(Static(app^, "examples/public")), "0.0.0.0", port, workers)
        return
    var server = HttpServer.start(AccessLog(Static(app^, "examples/public")), "0.0.0.0", port, workers)
    print("app_server listening on port", server.port(), "for", seconds, "s", flush=True)
    sleep(Float64(seconds))
    print("shutting down: finishing requests in progress (5 s at most)", flush=True)
    server.shutdown(grace_ms=5000)
    _ = server.join()
    print(server.stats())
