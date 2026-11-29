# An HTTP/3 server for tests/h3/h3_check.py: start_tls with config.h3 on
# 127.0.0.1, HTTP/3 on the same port over UDP. Routes: a synchronous
# handler, an async one that streams, one that echoes the body, a
# declared-length response, Static under /s/, all behind Compress; /slow
# answers after 500 ms and /drain sends the process SIGTERM, which starts a
# graceful shutdown (h3_check.py's drain lane). WebSockets (RFC 9220):
# /ws/echo echoes, /ws/goodbye sends one message and closes with 4000.
# Prints "ready <port>".
#
#   h3_server <cert.pem> <key.pem> [workers]

from std.ffi import c_int, external_call
from std.sys import argv

from mojo_http.http import (
    WS_TEXT,
    Compress,
    HttpServer,
    Middleware,
    Request,
    Response,
    Router,
    ServerConfig,
    Static,
    WithMiddleware,
)
from mojo_http.runtime import sleep_ms


def hello(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.text(String("hello over ", "http/3" if req.is_http3() else "something else", "\n"))


def cookie(req: Request, res: Response):
    """The request's Cookie field, as a handler sees it."""
    res.text(String(req.header("cookie")))


def sum_query(req: Request, res: Response):
    var total = 0
    for part in String(req.query()).split("&"):
        var eq = part.find("=")
        if eq > 0:
            try:
                total += Int(String(part[byte = eq + 1 :]))
            except:
                pass
    res.header("Content-Type", "text/plain")
    res.text(String(total))


__async def stream_parts(req: Request, res: Response) -> Int:
    res.header("Content-Type", "text/plain")
    var i = 0  # no `for` around an await (docs/ASYNC-ENVELOPE.md)
    while i < 5:
        if __await res.send(String("part ", i, " of a streamed response, over and over\n")) != 0:
            return 1
        i += 1
    return 0


__async def echo_body(req: Request, res: Response) -> Int:
    var r = __await req.read_body()
    if r < 0:
        res.status(400)
        res.text("no body\n")
        return 0
    res.header("Content-Type", "application/octet-stream")
    res.write_bytes(req.body_bytes())
    return 0


def big(req: Request, res: Response):
    var s = String(capacity_bytes=300_000)
    for i in range(300_000):
        s += chr(65 + (i * 7 + i // 256) % 26)
    res.header("Content-Type", "text/plain")
    res.text(s)


def trailed(req: Request, res: Response):
    res.text("trailed body")
    res.trailer("x-checksum", "abc123")


__async def trailed_stream(req: Request, res: Response) -> Int:
    if __await res.send("a;") != 0 or __await res.send("b;") != 0:
        return 1
    res.trailer("x-pieces", "2")
    return 0


__async def slow(req: Request, res: Response) -> Int:
    _ = __await sleep_ms(500)
    res.text("slow done")
    return 0


@no_inline
def view_sum(tag: StringSpan) -> Int:
    """The bytes of a view of the request's head, added up."""
    var total = 0
    for b in tag.as_bytes():
        total += Int(b)
    return total


__async def late_view(req: Request, res: Response) -> Int:
    """Takes a view of the head, waits, and reads through the view after,
    as a handler may until it returns: whether or not its client still
    wants the answer by then."""
    var tag = req.header("x-tag")
    _ = __await sleep_ms(300)
    res.text(String(view_sum(tag)))
    return 0


__async def ws_echo(req: Request, res: Response) -> Int:
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    while True:
        var kind = __await ws.receive()
        if kind < 0:
            return 0
        if kind == WS_TEXT:
            if __await ws.send_text(ws.message()) != 0:
                return 0
        elif __await ws.send_binary(ws.message_bytes()) != 0:
            return 0


@no_inline
def ws_hello(req: Request) -> String:
    return String("bye from ", req.method(), " ", req.path(), " over http/3: ", req.is_http3() and req.is_websocket())


__async def ws_goodbye(req: Request, res: Response) -> Int:
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    if __await ws.send_text(ws_hello(req)) != 0:
        return 0
    _ = __await ws.close(4000, "done")
    return 0


def drain(req: Request, res: Response):
    _ = external_call["kill", c_int](external_call["getpid", c_int](), c_int(15))
    res.text("draining")


def app() -> Router:
    var r = Router()
    r.get("/hello", hello)
    r.get("/baseline2", sum_query)
    r.get("/cookie", cookie)
    r.get("/big", big)
    r.get("/t/body", trailed)
    r.get[trailed_stream]("/t/stream")
    r.get[stream_parts]("/parts")
    r.post[echo_body]("/echo")
    r.get[slow]("/slow")
    r.post[late_view]("/late-view")
    r.get("/drain", drain)
    r.get[ws_echo]("/ws/echo")
    r.get[ws_goodbye]("/ws/goodbye")
    return r^


struct Seen(Copyable, Middleware):
    """A middleware around the routes (under Static and Compress, which
    pass its hooks on): a field on every response's head, and its own
    answer for one path."""

    def __init__(out self):
        pass

    def before(mut self, req: Request, res: Response) -> Bool:
        if req.path() == "/mw/stop":
            res.status(403)
            res.text("stopped by the middleware")
            return False
        return True

    def on_head(mut self, req: Request, res: Response):
        res.header("x-middleware", "seen")


def read_file(path: StringSpan) raises -> String:
    with open(path, "r") as f:
        return f.read()


def main() raises:
    var args = argv()
    var cert = String(args[1]) if len(args) > 1 else String("tests/tls/data/test_ecdsa_cert.pem")
    var key = String(args[2]) if len(args) > 2 else String("tests/tls/data/test_ecdsa_key.pem")
    var workers = Int(String(args[3])) if len(args) > 3 else 1
    var config = ServerConfig.default()
    config.h3 = True
    config.h3_retry = len(args) > 4 and String(args[4]) == "retry"
    config.date_header = not (len(args) > 4 and String(args[4]) == "nodate")
    # /s/ from Static's cache, /u/ (no cache) read from the files.
    var routes = WithMiddleware(app())
    routes.add(Seen())
    var files = Static(Static(routes^, "tests/h3/data", prefix="/u/", cache_bytes=0), "tests/h3/data", prefix="/s/")
    var server = HttpServer.start_tls(
        Compress(files^), "127.0.0.1", 0, read_file(cert), read_file(key), workers, config
    )
    print("ready", server.port(), flush=True)
    if server.wait_for_signal() != 0:
        server.shutdown(grace_ms=5000)
    _ = server.join()
    print("stopped", flush=True)
