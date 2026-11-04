# mojo-http's entry for HttpArena (github.com/MDA2AV/HttpArena), run locally:
# the endpoints its HTTP/1.1, HTTP/2, TLS and WebSocket profiles call, on
# mojo_http's Router. One program per listener (bench/httparena/entrypoint.sh
# starts three):
#
#   server plain PORT WORKERS             HTTP/1.1, h2c by prior knowledge, /ws
#   server tls PORT WORKERS CERT KEY      TLS 1.3, ALPN http/1.1 only
#   server h2 PORT WORKERS CERT KEY       TLS 1.3, ALPN h2 (then http/1.1)
#   server gateway PORT WORKERS CERT KEY UPSTREAM
#                                         mojo-http as its own edge: TLS,
#                                         h2 and h3, /static/* from disk,
#                                         the rest forwarded to UPSTREAM
#                                         (compose.gateway-mojo.yml)
#
# See bench/httparena/README.md for what it covers and skips.

from std.ffi import _Global
from std.os import getenv, setenv
from std.sys import argv

from mojo_http.api import from_json, to_json
from mojo_http.api.json import write_string
from mojo_http.client.outcome import TaskOutcome
from mojo_http.grpc import GRPC_INVALID_ARGUMENT, GrpcCall, ProtoWriter
from mojo_http.http import WS_TEXT, Compress, Request, Response, Router, ServerConfig, Static, serve, serve_tls
from mojo_http.http.upstream import Upstream, UpstreamConfig
from mojo_http.pg import Params, Postgres, Rows
from mojo_http.runtime import sleep_ms
from mojo_http.template import Template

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


# ---------------------------------------------------------------- the database


struct _Db(Movable):
    """The database handle, if $DATABASE_URL names one: each worker's pool
    opens on its first query, up to $MOJO_PG_POOL connections (main sets
    it from $DATABASE_MAX_CONN)."""

    var db: Optional[Postgres]

    def __init__(out self):
        self.db = None
        var url = getenv("DATABASE_URL")
        if url.byte_length() == 0:
            return
        try:
            self.db = Postgres(url, max_conns=_env_int("MOJO_PG_POOL", 16))
        except:
            self.db = None


def _make_db() -> _Db:
    return _Db()


comptime _DB = _Global["httparena.db", _make_db]


@no_inline
def _env_int(name: StringSpan, default: Int) -> Int:
    try:
        var v = getenv(String(name))
        return Int(v) if v.byte_length() > 0 else default
    except:
        return default


@no_inline
def _db_addr() -> Int:
    """The handle's address, or 0 when there's no database."""
    try:
        var h = _DB.get_or_create_ptr()
        if not h[].db:
            return 0
        return Int(Pointer(to=h[].db.value()))
    except:
        return 0


comptime _ITEMS = "SELECT id, name, category, price, quantity, active, tags, rating_score, rating_count FROM items WHERE price BETWEEN $1 AND $2 LIMIT $3"
comptime _NO_ITEMS = "{\"items\":[],\"count\":0}"


@no_inline
def _items_params(req: Request) -> Params:
    var q = req.query()
    var p = Params()
    p.add_int(_query_int(q, "min", 10))
    p.add_int(_query_int(q, "max", 50))
    p.add_int(min(max(_query_int(q, "limit", 50), 1), 50))
    return p^


@no_inline
def _items_json(res: Response, var o: TaskOutcome[Rows]):
    """The rows as /async-db answers them: integers and the tags (jsonb)
    as the server wrote them, text JSON-escaped, `active` a boolean."""
    res.header("Content-Type", "application/json")
    if not o.is_success():
        res.text(_NO_ITEMS)
        return
    var rows = o.take_value()
    var out = String()
    out.reserve(256 * len(rows) + 32)
    out += "{\"items\":["
    for r in range(len(rows)):
        out += "{\"id\":" if r == 0 else ",{\"id\":"
        out += rows.text(r, 0)
        out += ",\"name\":"
        write_string(rows.text(r, 1), out)
        out += ",\"category\":"
        write_string(rows.text(r, 2), out)
        out += ",\"price\":"
        out += rows.text(r, 3)
        out += ",\"quantity\":"
        out += rows.text(r, 4)
        out += ",\"active\":true" if rows.bool(r, 5) else ",\"active\":false"
        out += ",\"tags\":"
        out += rows.text(r, 6)
        out += ",\"rating\":{\"score\":"
        out += rows.text(r, 7)
        out += ",\"count\":"
        out += rows.text(r, 8)
        out += "}}"
    out += "],\"count\":"
    out += String(len(rows))
    out += "}"
    res.text(out)


__async def async_db(req: Request, res: Response) -> Int:
    """GET /async-db?min=&max=&limit=: items priced in range, from
    PostgreSQL (a prepared statement per connection, queries pipelined)."""
    var db = _db_addr()
    if db == 0:
        res.header("Content-Type", "application/json")
        res.text(_NO_ITEMS)
        return 0
    var p = _items_params(req)
    var o = __await Pointer[Postgres, MutUntrackedOrigin](unsafe_from_address=db)[].query(_ITEMS, p)
    _items_json(res, o^)
    return 0


def get_sum(req: Request, res: Response):
    """gRPC benchmark.BenchmarkService/GetSum (unary-grpc, unary-grpc-tls):
    SumRequest{a, b} to SumReply{result: a + b}, over HTTP/2."""
    var call = GrpcCall(req, res)
    if not call.ok():
        return
    var r = call.reader()
    var a = 0
    var b = 0
    while r.next():
        if r.field == 1:
            a = r.int32()
        elif r.field == 2:
            b = r.int32()
    if r.bad:
        call.fail(GRPC_INVALID_ARGUMENT, "malformed SumRequest")
        return
    var w = ProtoWriter()
    w.int32(1, a + b)
    call.reply(w)


# ---------------------------------------------------------------- fortunes


@fieldwise_init
struct Fortune(Copyable, Movable):
    var id: Int
    var message: String


@fieldwise_init
struct FortunesPage(Copyable, Movable):
    var fortunes: List[Fortune]


struct _Fortunes(Movable):
    """fortunes.html, checked once ($FORTUNES_TEMPLATE, else beside the
    program's source in the image)."""

    var page: Optional[Template[FortunesPage]]

    def __init__(out self):
        self.page = None
        try:
            self.page = Template[FortunesPage].load(getenv("FORTUNES_TEMPLATE", "/src/arena/fortunes.html"))
        except e:
            print("fortunes:", e)
            self.page = None


def _make_fortunes() -> _Fortunes:
    return _Fortunes()


comptime _FORTUNES = _Global["httparena.fortunes", _make_fortunes]


@no_inline
def _fortunes_addr() -> Int:
    try:
        var f = _FORTUNES.get_or_create_ptr()
        if not f[].page:
            return 0
        return Int(Pointer(to=f[].page.value()))
    except:
        return 0


def _sorted(var fs: List[Fortune]) -> List[Fortune]:
    """By message, byte for byte (a merge sort: 201 rows a request)."""
    var n = len(fs)
    var idx = List[Int](capacity=n)
    for i in range(n):
        idx.append(i)
    var tmp = List[Int](length=n, fill=0)
    var width = 1
    while width < n:
        var lo = 0
        while lo < n:
            var mid = min(lo + width, n)
            var hi = min(lo + 2 * width, n)
            var a = lo
            var b = mid
            var k = lo
            while a < mid and b < hi:
                if fs[idx[b]].message < fs[idx[a]].message:
                    tmp[k] = idx[b]
                    b += 1
                else:
                    tmp[k] = idx[a]
                    a += 1
                k += 1
            while a < mid:
                tmp[k] = idx[a]
                a += 1
                k += 1
            while b < hi:
                tmp[k] = idx[b]
                b += 1
                k += 1
            lo = hi
        swap(idx, tmp)
        width *= 2
    var out = List[Fortune](capacity=n)
    for i in range(n):
        out.append(fs[idx[i]].copy())
    return out^


@no_inline
def _fortunes_page(res: Response, var o: TaskOutcome[Rows]):
    """The rows, the request's own fortune, sorted, through the template."""
    var page = _fortunes_addr()
    if page == 0 or not o.is_success():
        res.status(500)
        res.text("no fortunes\n")
        return
    var rows = o.take_value()
    var fs = List[Fortune](capacity=len(rows) + 1)
    for r in range(len(rows)):
        fs.append(Fortune(rows.int(r, 0), String(rows.text(r, 1))))
    fs.append(Fortune(0, "Additional fortune added at request time."))
    var data = FortunesPage(_sorted(fs^))
    res.header("Content-Type", "text/html; charset=utf-8")
    res.text(Pointer[Template[FortunesPage], MutUntrackedOrigin](unsafe_from_address=page)[].render(data))


__async def fortunes(req: Request, res: Response) -> Int:
    """GET /fortunes: the fortune table, rendered per request by
    mojo_http.template (fortunes.html)."""
    var db = _db_addr()
    if db == 0:
        res.status(500)
        res.text("no database\n")
        return 0
    var o = __await Pointer[Postgres, MutUntrackedOrigin](unsafe_from_address=db)[].query("SELECT id, message FROM fortune")
    _fortunes_page(res, o^)
    return 0


# ---------------------------------------------------------------- the edge


struct _Edge(Movable):
    """The gateway mode's upstream ($MOJO_UPSTREAM, which main sets)."""

    var up: Optional[Upstream]

    def __init__(out self):
        self.up = None
        try:
            var cfg = UpstreamConfig(getenv("MOJO_UPSTREAM"), max_conns=_env_int("MOJO_UPSTREAM_CONNS", 64))
            cfg.forwarded_proto = "https"
            self.up = Upstream(cfg^)
        except:
            self.up = None


def _make_edge() -> _Edge:
    return _Edge()


comptime _EDGE = _Global["httparena.edge", _make_edge]


@no_inline
def _edge_addr() -> Int:
    try:
        var e = _EDGE.get_or_create_ptr()
        if not e[].up:
            return 0
        return Int(Pointer(to=e[].up.value()))
    except:
        return 0


__async def edge_forward(req: Request, res: Response) -> Int:
    """Everything but /static/*: to the server behind (pipelined HTTP/1.1
    over each worker's pool)."""
    var up = _edge_addr()
    if up == 0:
        res.status(502)
        res.text("no upstream\n")
        return 0
    return __await Pointer[Upstream, MutUntrackedOrigin](unsafe_from_address=up)[].forward(req, res)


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
    # Each worker's database pool: its share of the server's connections,
    # less the three it keeps for superusers.
    if getenv("MOJO_PG_POOL").byte_length() == 0:
        var share = max((_env_int("DATABASE_MAX_CONN", 256) - 3) // max(workers, 1), 1)
        _ = setenv("MOJO_PG_POOL", String(share))
    var router = Router()
    router.get("/baseline11", baseline)
    router.post("/baseline11", baseline)
    router.get("/baseline2", baseline)
    router.get("/pipeline", pipeline)
    router.get("/json/:count", json_items)
    router.post("/echo", echo_body)
    router.get[delay]("/delay/:ms")
    router.get[async_db]("/async-db")
    router.get[fortunes]("/fortunes")
    router.post("/benchmark.BenchmarkService/GetSum", get_sum)
    router.get[ws_echo]("/ws")
    # /static/{file}: mojo_http's static handler, from the mounted directory
    # (each worker caches the files, checking the disk on every request),
    # its .br/.gz twins for clients that take them; buffered responses
    # gzip-coded for clients that accept it (json-comp).
    var app = Compress(Static(router^, "/data/static", prefix="/static/", precompressed=True))
    var config = ServerConfig.default()
    if mode == "gateway":
        _ = setenv("MOJO_UPSTREAM", String(args[6]) if len(args) > 6 else String("http://127.0.0.1:8080"))
        var edge = Router()
        edge.fallback[edge_forward]()
        var front = Static(edge^, "/data/static", prefix="/static/", precompressed=True)
        config.h2 = True
        config.h3 = True
        serve_tls(front^, "0.0.0.0", port, _read_file(args[4]), _read_file(args[5]), workers=workers, config=config)
        return
    if mode == "plain":
        serve(app^, "0.0.0.0", port, workers=workers, config=config)
        return
    config.h2 = mode == "h2"
    config.h3 = mode == "h2"  # 8443: HTTP/3 too, on UDP 8443 (the h3 profiles)
    serve_tls(app^, "0.0.0.0", port, _read_file(args[4]), _read_file(args[5]), workers=workers, config=config)
