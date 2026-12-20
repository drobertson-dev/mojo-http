# An HTTP/3 server for tests/h3/h3_check.py: start_tls with config.h3 on
# 127.0.0.1, HTTP/3 on the same port over UDP. Routes: a synchronous
# handler, an async one that streams, one that echoes the body, a
# declared-length response, Static under /s/, all behind Compress; /slow
# answers after 500 ms and /drain sends the process SIGTERM, which starts a
# graceful shutdown (h3_check.py's drain lane). WebSockets (RFC 9220):
# /ws/echo echoes, /ws/goodbye sends one message and closes with 4000.
# /views keeps a view of its request's x-tag field across a wait and counts
# whether the view still read the same afterwards (a POST waits for its
# body's end instead); /views/seen answers with
# the counts ("kept changed"); /pause holds its worker for 150 ms, so that
# what clients send meanwhile is read in one turn of the endpoint.
# Prints "ready <port>".
#
#   h3_server <cert.pem> <key.pem> [workers]

from std.ffi import _Global, c_int, external_call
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
from std.atomic import Ordering
from mojo_http.http.server import _StatsPtr, _conn, _ctx
from mojo_http.platform.memory import MemoryGauge


def hello(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.text(String("hello over ", "http/3" if req.is_http3() else "something else", "\n"))


def cookie(req: Request, res: Response):
    """The request's Cookie field, as a handler sees it."""
    res.text(String(req.header("cookie")))


def sum_query(req: Request, res: Response):
    var total = 0
    for part in String(req.query()).split("&"):
        var eq = part.find("=").or_else(-1)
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


def shed(req: Request, res: Response):
    """How many connections this worker has closed to keep within the memory budget
    (the server's own count: the lane runs one worker)."""
    var cx = _ctx(_conn(req._c())[].ctx)
    if cx[].config.memory_budget < 0:
        res.text("-1")  # no budget is kept (nothing to measure memory with here): the lane has nothing to check
        return
    res.text(String(_StatsPtr(unsafe_from_address=cx[].stats)[].shed.load[ordering=Ordering.relaxed]()))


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


struct Views(Movable):
    """What /views's handlers found once their wait was over."""

    var kept: Int
    var changed: Int

    def __init__(out self):
        self.kept = 0
        self.changed = 0


def _no_views() -> Views:
    return Views()


comptime VIEWS = _Global["mojo_http.h3_server.views", _no_views]


@no_inline
def view_seen(tag: StringSpan, was: String):
    try:
        if String(tag) == was:
            VIEWS.get_or_create_ptr()[].kept += 1
        else:
            VIEWS.get_or_create_ptr()[].changed += 1
    except:
        pass


__async def views(req: Request, res: Response) -> Int:
    # A view of the head stays valid until the handler returns
    # (docs/APP-CONTRACT.md), whatever becomes of the request meanwhile.
    var tag = req.header("x-tag")
    var was = String(tag)
    _ = __await sleep_ms(1000)  # over at once when the request is given up
    view_seen(tag, was)
    res.text("seen")
    return 0


__async def views_body(req: Request, res: Response) -> Int:
    # The same, waiting for a body: the context's buffer has grown for it.
    var tag = req.header("x-tag")
    var was = String(tag)
    while __await req.read() > 0:
        pass
    view_seen(tag, was)
    res.text("seen")
    return 0


def views_seen(req: Request, res: Response):
    var kept = 0
    var changed = 0
    try:
        kept = VIEWS.get_or_create_ptr()[].kept
        changed = VIEWS.get_or_create_ptr()[].changed
    except:
        pass
    res.text(String(kept, " ", changed))


def pause(req: Request, res: Response):
    _ = external_call["usleep", c_int](c_int(150_000))
    res.text("paused")


def drain(req: Request, res: Response):
    _ = external_call["kill", c_int](external_call["getpid", c_int](), c_int(15))
    res.text("draining")


def app() -> Router:
    var r = Router()
    r.get("/hello", hello)
    r.get("/baseline2", sum_query)
    r.get("/cookie", cookie)
    r.get("/big", big)
    r.get("/shed", shed)
    r.get("/t/body", trailed)
    r.get[trailed_stream]("/t/stream")
    r.get[stream_parts]("/parts")
    r.post[echo_body]("/echo")
    r.get[slow]("/slow")
    r.get("/drain", drain)
    r.get[views]("/views")
    r.post[views_body]("/views")
    r.get("/views/seen", views_seen)
    r.get("/pause", pause)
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
    if len(args) > 4 and String(args[4]) == "budget":
        # Room for 20 MiB more than is held now: h3_check.py's `budget` lane brings 57.
        var gauge = MemoryGauge()
        config.memory_budget = gauge.held() + 20 * 1024 * 1024 if gauge.limit > 0 else -1
    # /s/ from Static's cache, /u/ (no cache) read from the files.
    var routes = WithMiddleware(app())
    # Exercise Static without a response-head callback as well.
    if not (len(args) > 4 and String(args[4]) == "static"):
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
