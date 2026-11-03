# mojo-http's entry for HttpArena (github.com/MDA2AV/HttpArena), run locally:
# the endpoints its HTTP/1.1, HTTP/2, TLS and WebSocket profiles call, on
# mojo_http's Router. One program per listener (bench/httparena/entrypoint.sh
# starts three):
#
#   server plain PORT WORKERS             HTTP/1.1, h2c by prior knowledge, /ws
#   server tls PORT WORKERS CERT KEY      TLS 1.3, ALPN http/1.1 only
#   server h2 PORT WORKERS CERT KEY       TLS 1.3, ALPN h2 (then http/1.1)
#
# See bench/httparena/README.md for what it covers and skips.

from std.ffi import _Global
from std.os import getenv
from std.sys import argv

from mojo_http.api import from_json, to_json
from mojo_http.http import WS_TEXT, Compress, Request, Response, Router, ServerConfig, Static, serve, serve_tls
from mojo_http.runtime import sleep_ms

comptime _AMP = UInt8(38)  # &
comptime _EQ = UInt8(61)  # =
comptime _MINUS = UInt8(45)  # -
comptime _ZERO = UInt8(48)
comptime _NINE = UInt8(57)


def _is_space(b: UInt8) -> Bool:
    return b == 32 or b == 9 or b == 13 or b == 10


def _int_at(b: Span[UInt8, _], start: Int, end: Int, mut ok: Bool) -> Int:
    """The decimal integer in b[start:end], spaces around it allowed; `ok`
    false if there is none."""
    var i = start
    var j = end
    while i < j and _is_space(b[i]):
        i += 1
    while j > i and _is_space(b[j - 1]):
        j -= 1
    var negative = False
    if i < j and b[i] == _MINUS:
        negative = True
        i += 1
    ok = i < j
    var value = 0
    while i < j:
        if b[i] < _ZERO or b[i] > _NINE:
            ok = False
            return 0
        value = value * 10 + Int(b[i] - _ZERO)
        i += 1
    return -value if negative else value


def _query_sum(q: StringSpan) -> Int:
    """The sum of the query's integer values (`a=13&b=42` is 55)."""
    var b = q.as_bytes()
    var n = len(b)
    var total = 0
    var i = 0
    while i < n:
        var eq = -1
        while i < n and b[i] != _AMP:
            if eq < 0 and b[i] == _EQ:
                eq = i
            i += 1
        if eq >= 0:
            var ok = False
            var v = _int_at(b, eq + 1, i, ok)
            if ok:
                total += v
        i += 1
    return total


def baseline(req: Request, res: Response):
    """GET or POST /baseline11, GET /baseline2: the query's values, plus the
    body's (Content-Length or chunked) for a POST."""
    var total = _query_sum(req.query())
    if req.method() == "POST":
        var body = req.body_bytes()
        var ok = False
        var v = _int_at(body, 0, len(body), ok)
        if ok:
            total += v
    res.header("Content-Type", "text/plain")
    res.text(String(total))


def pipeline(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.text("ok")


def echo_body(req: Request, res: Response):
    """POST /echo: the body back, byte for byte."""
    res.header("Content-Type", "application/octet-stream")
    res.write_bytes(req.body_bytes())


@fieldwise_init
struct Rating(Copyable, Movable):
    var score: Int
    var count: Int


@fieldwise_init
struct Item(Copyable, Movable):
    """An item of /data/dataset.json."""

    var id: Int
    var name: String
    var category: String
    var price: Int
    var quantity: Int
    var active: Bool
    var tags: List[String]
    var rating: Rating


@fieldwise_init
struct Priced(Copyable, Movable):
    """An item as /json answers it: with its total."""

    var id: Int
    var name: String
    var category: String
    var price: Int
    var quantity: Int
    var active: Bool
    var tags: List[String]
    var rating: Rating
    var total: Int


@fieldwise_init
struct JsonItems(Copyable, Movable):
    var items: List[Priced]
    var count: Int


def _load_dataset() -> List[Item]:
    """Read once per process ($DATASET_PATH, else /data/dataset.json), and
    only read after."""
    try:
        return from_json[List[Item]](_read_file(getenv("DATASET_PATH", "/data/dataset.json")))
    except:
        return List[Item]()


comptime _DATASET = _Global["httparena.dataset", _load_dataset]


def _query_int(q: StringSpan, name: StringSpan, default: Int) -> Int:
    """The integer value of `name` in the query, or `default`."""
    var b = q.as_bytes()
    var n = len(b)
    var key = name.as_bytes()
    var i = 0
    while i < n:
        var start = i
        while i < n and b[i] != _AMP:
            i += 1
        var k = len(key)
        if i - start > k and b[start + k] == _EQ:
            var same = True
            for j in range(k):
                if b[start + j] != key[j]:
                    same = False
                    break
            if same:
                var ok = False
                var v = _int_at(b, start + k + 1, i, ok)
                return v if ok else default
        i += 1
    return default


def json_items(req: Request, res: Response):
    """GET /json/{count}?m={multiplier}: the dataset's first `count` items
    with total = price x quantity x m, through the API layer's JSON writer
    (and, for a client that accepts it, `Compress`'s gzip)."""
    var text = req.param("count")
    var ok = False
    var count = _int_at(text.as_bytes(), 0, text.byte_length(), ok)
    if not ok or count < 0:
        count = 0
    var m = _query_int(req.query(), "m", 1)
    if m == 0:
        m = 1
    try:
        ref data = _DATASET.get_or_create_ptr()[]
        count = min(count, len(data))
        var items = List[Priced](capacity=count)
        for i in range(count):
            ref d = data[i]
            items.append(Priced(d.id, d.name, d.category, d.price, d.quantity, d.active, d.tags.copy(), d.rating.copy(), d.price * d.quantity * m))
        res.header("Content-Type", "application/json")
        res.text(to_json(JsonItems(items^, count)))
    except:
        res.status(500)
        res.text("no dataset\n")


__async def delay(req: Request, res: Response) -> Int:
    """GET /delay/{ms}: waits that long without holding up the worker."""
    var text = req.param("ms")
    var ok = False
    var ms = _int_at(text.as_bytes(), 0, text.byte_length(), ok)
    if not ok or ms < 0:
        res.status(400)
        res.text("bad delay\n")
        return 0
    if ms > 0:
        _ = __await sleep_ms(ms)
    res.header("Content-Type", "text/plain")
    res.text(String(ms))
    return 0


__async def ws_echo(req: Request, res: Response) -> Int:
    """/ws: each message back as it came (text or binary)."""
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


def _arg_int(i: Int, default: Int) -> Int:
    var args = argv()
    if len(args) > i:
        try:
            return Int(String(args[i]))
        except:
            pass
    return default


def _read_file(path: StringSpan) raises -> String:
    with open(path, "r") as f:
        return f.read()


def main() raises:
    var args = argv()
    var mode = String(args[1]) if len(args) > 1 else String("plain")
    var port = _arg_int(2, 8080)
    var workers = _arg_int(3, 1)
    var router = Router()
    router.get("/baseline11", baseline)
    router.post("/baseline11", baseline)
    router.get("/baseline2", baseline)
    router.get("/pipeline", pipeline)
    router.get("/json/:count", json_items)
    router.post("/echo", echo_body)
    router.get[delay]("/delay/:ms")
    router.get[ws_echo]("/ws")
    # /static/{file}: mojo_http's static handler, from the mounted directory
    # (each worker caches the files, checking the disk on every request),
    # its .br/.gz twins for clients that take them; buffered responses
    # gzip-coded for clients that accept it (json-comp).
    var app = Compress(Static(router^, "/data/static", prefix="/static/", precompressed=True))
    var config = ServerConfig.default()
    if mode == "plain":
        serve(app^, "0.0.0.0", port, workers=workers, config=config)
        return
    config.h2 = mode == "h2"
    config.h3 = mode == "h2"  # 8443: HTTP/3 too, on UDP 8443 (the h3 profiles)
    serve_tls(app^, "0.0.0.0", port, _read_file(args[4]), _read_file(args[5]), workers=workers, config=config)
