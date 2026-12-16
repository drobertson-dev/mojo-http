# mojo-http's entry for HttpArena (github.com/http-arena/HttpArena): the
# endpoints its profiles call, on mojo_http's Router. One program per
# listener (entrypoint.sh starts four):
#
#   server plain PORT WORKERS             HTTP/1.1, h2c by prior knowledge, /ws
#   server h2c PORT WORKERS               HTTP/2 alone, by prior knowledge
#   server tls PORT WORKERS CERT KEY      TLS 1.3, ALPN http/1.1 only
#   server h2 PORT WORKERS CERT KEY       TLS 1.3, ALPN h2 (then http/1.1),
#                                         and HTTP/3 on the same UDP port
#   server gateway PORT WORKERS CERT KEY UPSTREAM
#                                         mojo-http as its own edge: TLS,
#                                         h2 and h3, /static/* from disk,
#                                         the rest forwarded to UPSTREAM
#                                         (no profile's: their edge is a
#                                         proxy)
#
# The entry's README lists the endpoints.

from std.bit import byte_swap
from std.ffi import _Global, c_int, external_call
from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort, getenv, setenv
from std.sys import argv

from mojo_http.api import JsonDocument, from_json, read_form
from mojo_http.api.json import Flatten, RawJson, parse_int, send_json, span, to_json
from mojo_http.compress import INFLATE_OK, INFLATE_TOO_LARGE, Gunzip, Inflater
from mojo_http.http.compress import _adler32
from mojo_http.http.parser import utf8_valid
from mojo_http.http.buffer import ByteBuf
from mojo_http.cache import MemoryCache
from mojo_http.client.outcome import TaskOutcome
from mojo_http.grpc import GRPC_INVALID_ARGUMENT, GrpcCall, ProtoWriter
from mojo_http.http import WS_TEXT, Compress, Request, Response, Router, ServerConfig, Static, serve, serve_tls
from mojo_http.http.upstream import Upstream, UpstreamConfig
from mojo_http.pg import Params, Postgres, Rows
from mojo_http.redis import Cmd, Redis, Reply
from mojo_http.template import Template, TextRef
from std.builtin.sort import sort

def baseline(req: Request, res: Response):
    """GET or POST /baseline11, GET /baseline2: the query's values, plus the
    body's (Content-Length or chunked) for a POST."""
    var total = req.query_int("a") + req.query_int("b")
    if req.method() == "POST":
        total += req.body_int()
    res.header("Content-Type", "text/plain")
    res.text(total)


def pipeline(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.text("ok")


def echo_body(req: Request, res: Response):
    """POST /echo: the body back, byte for byte."""
    res.header("Content-Type", "application/octet-stream")
    res.write_bytes(req.body_bytes())


def spec(req: Request, res: Response):
    """GET and HEAD /spec, for HttpArena's compliance suites: a fixed body
    (h2spec's flow-control test wants five bytes or more)."""
    res.header("Content-Type", "text/plain")
    res.text("spec ok")


def spec_options(req: Request, res: Response):
    """OPTIONS /spec: the route's methods. A body sent with it has been read."""
    res.header("Allow", "GET, HEAD, POST, OPTIONS")


def spec_headers(req: Request, res: Response):
    """GET and POST /spec/headers: the request's fields as the server holds
    them, a line each."""
    var lines = String()
    for i in range(req.header_count()):
        lines += String(req.header_name(i), ": ", req.header_value(i), "\n")
    res.header("Content-Type", "text/plain")
    res.text(lines)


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
struct PricedRef(Copyable, Movable):
    """A dataset item as /json answers it: its fields from where it is (no copy of its
    strings and tags), then its total."""

    var item: Flatten[Item]
    var total: Int


@fieldwise_init
struct JsonItems(Copyable, Movable):
    """/json's answer."""

    var items: List[PricedRef]
    var count: Int


def _load_dataset() -> List[Item]:
    """Read once per process ($DATASET_PATH, else /data/dataset.json), and
    only read after."""
    try:
        return from_json[List[Item]](_read_file(getenv("DATASET_PATH", "/data/dataset.json")))
    except:
        return List[Item]()


comptime _DATASET = _Global["httparena.dataset", _load_dataset]


def json_arrays(req: Request, res: Response):
    """POST /json?k=...: reorder every array in the submitted document."""
    if req.body_len() > 1024 * 1024:
        res.status(413)
        return
    var k = req.query_int("k", -1)
    if k < 0 or k > 999999999:
        res.status(400)
        return
    try:
        var doc = JsonDocument(req.body(), max_depth=32)
        if not doc.is_object() and not doc.is_array():
            res.status(400)
            return
        for i in range(doc.array_count()):
            doc.reverse_array(i)
            doc.rotate_array(i, k)
        send_json(res, doc)
    except:
        res.status(400)


comptime _PARSE_LIMIT = 1024 * 1024
"""POST /parse: the most a body may come to once decoded (a gzip or
deflate one past it is refused, 413), as for POST /json."""


def _lower(s: StringSpan) -> String:
    return String(s).lower()


def parse_body(req: Request, res: Response):
    """POST /parse, the resilience suite's parser target: the body decoded
    by the framework's own gzip or deflate decoder if it has a
    Content-Encoding (at most `_PARSE_LIMIT` of it), then parsed by the
    framework's own parsers: JSON by JsonDocument (64 levels at most), a
    form by read_form (Starlette's limits). Any other type is only read.
    200 "ok"; 400 for what a parser or decoder refuses, 413 past the
    limit, 415 for another coding or a coded form."""
    var body = req.body_bytes()
    var p = Int(body.unsafe_ptr())
    var n = len(body)
    var decoded = ByteBuf(4096)
    var ct = _lower(req.header("content-type"))
    var form = ct.startswith("application/x-www-form-urlencoded") or ct.startswith("multipart/form-data")
    var coding = _lower(req.header("content-encoding")) if req.has_header("content-encoding") else String("identity")
    if coding != "identity":
        if form or (coding != "gzip" and coding != "x-gzip" and coding != "deflate"):
            res.status(415)
            return
        var err: Int
        var whole: Bool
        if coding == "deflate":
            # RFC 9110's deflate is zlib's format (checked whole: header,
            # stream, Adler-32); a raw deflate stream is taken too, as
            # browsers and most servers take it.
            var inf = Inflater()
            var used = 0
            var zlib = n >= 6 and (Int(body[0]) & 15) == 8 and (Int(body[0]) >> 4) <= 7 and (Int(body[1]) & 0x20) == 0 and (Int(body[0]) * 256 + Int(body[1])) % 31 == 0
            if zlib:
                err = inf.inflate(p + 2, n - 6, decoded, _PARSE_LIMIT, used)
                whole = used == n - 6 and _adler32(decoded.read_ptr(), decoded.readable()) == (
                    (UInt32(body[n - 4]) << 24) | (UInt32(body[n - 3]) << 16) | (UInt32(body[n - 2]) << 8) | UInt32(body[n - 1])
                )
            else:
                err = inf.inflate(p, n, decoded, _PARSE_LIMIT, used)
                whole = used == n
        else:
            var gz = Gunzip()
            err = gz.decompress(p, n, decoded, _PARSE_LIMIT)
            whole = True
        if err == INFLATE_TOO_LARGE:
            res.status(413)
            return
        if err != INFLATE_OK or not whole:
            res.status(400)
            return
        p = decoded.read_ptr()
        n = decoded.readable()
    if ct.startswith("application/json"):
        if not utf8_valid(p, n):
            res.status(400)
            return
        try:
            _ = JsonDocument(span(p, n))
        except:
            res.status(400)
            return
    elif form:
        try:
            _ = read_form(req)
        except:
            res.status(400)
            return
    _ = decoded^  # alive until parsed: `p` may be its address (rule 8)
    res.header("Content-Type", "text/plain")
    res.text("ok")


def json_items(req: Request, res: Response):
    """GET /json/{count}?m={multiplier}: the dataset's first `count` items
    with total = price x quantity x m, through the API layer's JSON writer
    (and, for a client that accepts it, `Compress`'s gzip)."""
    var count = max(req.param_int("count"), 0)
    var m = req.query_int("m", 1)
    if m == 0:
        m = 1
    try:
        ref data = _DATASET.get_or_create_ptr()[]
        count = min(count, len(data))
        var items = List[PricedRef](capacity=count)
        for i in range(count):
            ref item = data[i]
            items.append(PricedRef(Flatten(item), item.price * item.quantity * m))
        send_json(res, JsonItems(items^, count))
    except:
        res.status(500)
        res.text("no dataset\n")


__async def delay(req: Request, res: Response) -> Int:
    """GET /delay/{ms}: waits that long without holding up the worker."""
    var ms = req.param_int("ms", -1)
    if ms < 0:
        res.status(400)
        res.text("bad delay\n")
        return 0
    if ms > 0:
        _ = __await req.context().sleep_ms(ms)  # on the request's worker, cancelled with it
    res.header("Content-Type", "text/plain")
    res.text(ms)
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
    var p = Params()
    p.add_int(req.query_int("min", 10))
    p.add_int(req.query_int("max", 50))
    p.add_int(min(max(req.query_int("limit", 50), 1), 50))
    return p^


@fieldwise_init
struct RowRating(Copyable, Movable):
    var score: RawJson
    var count: Int


@fieldwise_init
struct ItemRow(Copyable, Movable):
    """An item as /async-db answers it: text where the query's result holds it, and the
    tags (jsonb) and the score as the server wrote them."""

    var id: Int
    var name: TextRef
    var category: TextRef
    var price: Int
    var quantity: Int
    var active: Bool
    var tags: RawJson
    var rating: RowRating


@fieldwise_init
struct ItemRows(Copyable, Movable):
    var items: List[ItemRow]
    var count: Int


@no_inline
def _items_json(res: Response, var o: TaskOutcome[Rows]):
    """The rows as /async-db answers them."""
    if not o.is_success():
        res.header("Content-Type", "application/json")
        res.text(_NO_ITEMS)
        return
    var rows = o.take_value()
    var items = List[ItemRow](capacity=len(rows))
    for r in range(len(rows)):
        items.append(
            ItemRow(
                rows.int(r, 0),
                TextRef(rows.text(r, 1)),
                TextRef(rows.text(r, 2)),
                rows.int(r, 3),
                rows.int(r, 4),
                rows.bool(r, 5),
                RawJson(rows.text(r, 6)),
                RowRating(RawJson(rows.text(r, 7)), rows.int(r, 8)),
            )
        )
    send_json(res, ItemRows(items^, len(rows)))
    _ = rows^  # the text the items refer to: an address keeps nothing alive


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
    """The gRPC call benchmark.BenchmarkService/GetSum (unary-grpc, unary-grpc-tls):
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
    var message: TextRef
    """The row's text where the query's result holds it (or a constant):
    no String per row, made and freed for each request."""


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


@always_inline
def _word(addr: Int) -> UInt64:
    """Eight bytes as a number whose order is theirs."""
    return byte_swap(Pointer[UInt64, ImmUntrackedOrigin](unsafe_from_address=addr)[])


@always_inline
def _by_message(a: Fortune, b: Fortune) -> Bool:
    """Byte for byte, as the page wants them: eight at a time while both
    have eight (most pairs differ in the first sixteen), then the rest."""
    var n = min(a.message.len, b.message.len)
    var i = 0
    while i + 8 <= n:
        var x = _word(a.message.addr + i)
        var y = _word(b.message.addr + i)
        if x != y:
            return x < y
        i += 8
    var r = external_call["memcmp", c_int](a.message.addr + i, b.message.addr + i, n - i)
    return r < 0 or (r == 0 and a.message.len < b.message.len)


comptime _EXTRA_FORTUNE = "Additional fortune added at request time."


@no_inline
def _fortunes_page(res: Response, var o: TaskOutcome[Rows]):
    """The rows, the request's own fortune, sorted, through the template."""
    var page = _fortunes_addr()
    if page == 0 or not o.is_success():
        res.status(500)
        res.text("no fortunes\n")
        return
    var rows = o.take_value()  # holds the rows' text until the page is written
    var fs = List[Fortune](capacity=len(rows) + 1)
    for r in range(len(rows)):
        fs.append(Fortune(rows.int(r, 0), TextRef(rows.text(r, 1))))
    fs.append(Fortune(0, TextRef(_EXTRA_FORTUNE)))
    sort(fs, cmp_fn=_by_message)
    var data = FortunesPage(fs^)
    res.header("Content-Type", "text/html; charset=utf-8")
    # Into a buffer of about the page's size (24 KB), then the body: no
    # growing, and no String between.
    var html = List[UInt8](capacity=32 * 1024)
    Pointer[Template[FortunesPage], MutUntrackedOrigin](unsafe_from_address=page)[].render_into(data, html)
    res.write_bytes(Int(html.unsafe_ptr()), len(html))
    _ = html^
    _ = rows^  # the TextRefs' bytes: alive until the page is written (an address keeps nothing alive)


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


# ---------------------------------------------------------- production-stack
#
# /api/items/{id} and /api/me read through two caches, as the profile's
# reference does (ASP.NET's HybridCache): a process-wide one every worker
# shares (mojo_http.cache), then Redis ($REDIS_URL, mojo_http.redis), then
# Postgres. A hit at either is X-Cache: HIT; a read from Postgres fills
# both and is MISS. Items live 1 s, users 30 s. A POST updates the row and
# removes the item from both caches before it answers. The edge (nginx)
# has checked the JWT and says who the user is in X-User-Id.


struct _Caches(Movable):
    var l1: MemoryCache
    var redis: Optional[Redis]

    def __init__(out self):
        self.l1 = MemoryCache(200_000)
        self.redis = None
        var url = getenv("REDIS_URL")
        if url.byte_length() > 0:
            try:
                self.redis = Redis(url, max_conns=_env_int("MOJO_REDIS_POOL", 4))
            except e:
                print("redis:", e)


def _make_caches() -> _Caches:
    return _Caches()


comptime _CACHES = _Global["httparena.caches", _make_caches]


@no_inline
def _caches() -> Pointer[_Caches, MutUntrackedOrigin]:
    try:
        return _CACHES.get_or_create_ptr()
    except:
        abort("no caches")


@no_inline
def _redis_addr() -> Int:
    var c = _caches()
    if not c[].redis:
        return 0
    return Int(Pointer(to=c[].redis.value()))


comptime _ITEM_SQL = "SELECT id, name, category, price, quantity, active, rating_score, rating_count FROM items WHERE id = $1 LIMIT 1"
comptime _USER_SQL = "SELECT id, name, email, plan FROM users WHERE id = $1 LIMIT 1"
comptime _UPDATE_SQL = "UPDATE items SET name = $1, price = $2, quantity = $3 WHERE id = $4"

comptime _NEXT_DONE = 0
comptime _NEXT_REDIS = 1
comptime _NEXT_DB = 2


struct _Lookup(Movable):
    """A read through the caches: what's known, and what to ask next."""

    var key: String
    var user: Bool
    var ttl_ms: Int
    var params: Params
    var value: List[UInt8]
    var hit: Bool
    var status: Int
    var next: Int

    def __init__(out self):
        self.key = String()
        self.user = False
        self.ttl_ms = 1000
        self.params = Params()
        self.value = List[UInt8]()
        self.hit = False
        self.status = 500
        self.next = _NEXT_DONE


comptime _LookupPtr = Pointer[_Lookup, MutUntrackedOrigin]


@no_inline
def _lookup_new(req: Request, user: Bool) -> Int:
    var mem = unsafe_alloc[_Lookup](1)
    mem.unsafe_write(_Lookup())
    var lk = _LookupPtr(unsafe_from_address=Int(mem))
    lk[].user = user
    lk[].ttl_ms = 30000 if user else 1000
    var parsed = parse_int(req.header("x-user-id") if user else req.param("id"))
    if not parsed:
        lk[].status = 401 if user else 404
        return Int(mem)
    var id = parsed.value()
    lk[].key = String("user:" if user else "item:", id)
    lk[].params.add_int(id)
    if _caches()[].l1.get(lk[].key, lk[].value):
        lk[].hit = True
        lk[].status = 200
        return Int(mem)
    if _db_addr() == 0:
        return Int(mem)  # 500: nothing to read from
    lk[].next = _NEXT_REDIS if _redis_addr() != 0 else _NEXT_DB
    return Int(mem)


@no_inline
def _lookup_next(lk: Int) -> Int:
    return _LookupPtr(unsafe_from_address=lk)[].next


@no_inline
def _lookup_key(lk: Int) -> StringSpan[ImmUntrackedOrigin]:
    ref k = _LookupPtr(unsafe_from_address=lk)[].key
    return StringSpan[ImmUntrackedOrigin](unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(k.unsafe_ptr())), length=k.byte_length()))


@no_inline
def _lookup_sql(lk: Int) -> StaticString:
    return _USER_SQL if _LookupPtr(unsafe_from_address=lk)[].user else _ITEM_SQL


@no_inline
def _lookup_params(lk: Int) -> Int:
    return Int(Pointer(to=_LookupPtr(unsafe_from_address=lk)[].params))


@no_inline
def _lookup_redis(lk_addr: Int, var o: TaskOutcome[Reply]):
    """Redis answered: a value is a hit (and goes into L1); nil, or an
    error, sends the read on to Postgres."""
    var lk = _LookupPtr(unsafe_from_address=lk_addr)
    lk[].next = _NEXT_DB
    if not o.is_success():
        return
    var reply = o.take_value()
    if reply.is_nil() or reply.kind() != 4:
        return
    lk[].value = List[UInt8](reply.bytes())
    lk[].hit = True
    lk[].status = 200
    lk[].next = _NEXT_DONE
    _caches()[].l1.set(lk[].key, Span(lk[].value), lk[].ttl_ms)


@fieldwise_init
struct ApiItem(Copyable, Movable):
    """An item as /api/items/{id} answers it."""

    var id: Int
    var name: TextRef
    var category: TextRef
    var price: Int
    var quantity: Int
    var active: Bool
    var rating: RowRating


@fieldwise_init
struct ApiUser(Copyable, Movable):
    """A user as /api/users/{id} answers it."""

    var id: Int
    var name: TextRef
    var email: TextRef
    var plan: TextRef


def _item_json(rows: Rows) -> String:
    return to_json(
        ApiItem(
            rows.int(0, 0),
            TextRef(rows.text(0, 1)),
            TextRef(rows.text(0, 2)),
            rows.int(0, 3),
            rows.int(0, 4),
            rows.bool(0, 5),
            RowRating(RawJson(rows.text(0, 6)), rows.int(0, 7)),
        )
    )


def _user_json(rows: Rows) -> String:
    return to_json(ApiUser(rows.int(0, 0), TextRef(rows.text(0, 1)), TextRef(rows.text(0, 2)), TextRef(rows.text(0, 3))))


@no_inline
def _lookup_db(lk_addr: Int, var o: TaskOutcome[Rows]):
    """Postgres answered: the row's JSON fills both caches (Redis without
    waiting), or there is no such row."""
    var lk = _LookupPtr(unsafe_from_address=lk_addr)
    lk[].next = _NEXT_DONE
    if not o.is_success():
        lk[].status = 500
        return
    var rows = o.take_value()
    if len(rows) == 0:
        lk[].status = 404
        return
    var json = _user_json(rows) if lk[].user else _item_json(rows)
    lk[].value = List[UInt8](json.as_bytes())
    lk[].status = 200
    _caches()[].l1.set(lk[].key, Span(lk[].value), lk[].ttl_ms)
    var r = _redis_addr()
    if r != 0:
        var cmd = Cmd("SET").arg(lk[].key).arg_bytes(Span(lk[].value)).arg("PX").arg_int(lk[].ttl_ms)
        Pointer[Redis, MutUntrackedOrigin](unsafe_from_address=r)[].send(cmd)


@no_inline
def _lookup_finish(lk_addr: Int, res: Response):
    var lk = _LookupPtr(unsafe_from_address=lk_addr)
    res.status(lk[].status)
    if lk[].status == 200:
        res.header("X-Cache", "HIT" if lk[].hit else "MISS")
        res.header("Content-Type", "application/json")
        res.write_bytes(Span(lk[].value))
    lk.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=lk).unsafe_with_layout(Layout[_Lookup].single()))


@always_inline
__async def _read_through(req: Request, res: Response, user: Bool) -> Int:
    """L1, then Redis, then Postgres. Inlined into each handler: an awaited
    child coroutine must be (docs/ASYNC-ENVELOPE.md, rule 3)."""
    var lk = _lookup_new(req, user)
    while True:
        var next = _lookup_next(lk)
        if next == _NEXT_DONE:
            break
        if next == _NEXT_REDIS:
            var o = __await Pointer[Redis, MutUntrackedOrigin](unsafe_from_address=_redis_addr())[].get(_lookup_key(lk))
            _lookup_redis(lk, o^)
        else:
            var o = __await Pointer[Postgres, MutUntrackedOrigin](unsafe_from_address=_db_addr())[].query(
                _lookup_sql(lk), Pointer[Params, MutUntrackedOrigin](unsafe_from_address=_lookup_params(lk))[]
            )
            _lookup_db(lk, o^)
    _lookup_finish(lk, res)
    return 0


__async def api_item(req: Request, res: Response) -> Int:
    """GET /api/items/{id}: the item, through the caches."""
    return __await _read_through(req, res, False)


__async def api_me(req: Request, res: Response) -> Int:
    """GET /api/me: the user the edge named (X-User-Id), through the caches."""
    return __await _read_through(req, res, True)


@fieldwise_init
struct ItemUpdate(Copyable, Movable):
    var name: String
    var price: Int
    var quantity: Int


struct _Update(Movable):
    var key: String
    var params: Params
    var status: Int
    var next: Int

    def __init__(out self):
        self.key = String()
        self.params = Params()
        self.status = 500
        self.next = _NEXT_DONE


comptime _UpdatePtr = Pointer[_Update, MutUntrackedOrigin]


@no_inline
def _update_new(req: Request, got: Int) -> Int:
    var mem = unsafe_alloc[_Update](1)
    mem.unsafe_write(_Update())
    var up = _UpdatePtr(unsafe_from_address=Int(mem))
    var parsed = parse_int(req.param("id"))
    if not parsed:
        up[].status = 404
        return Int(mem)
    var id = parsed.value()
    if got != 0:
        up[].status = 400
        return Int(mem)
    try:
        var body = from_json[ItemUpdate](String(req.body()))
        up[].params.add_text(body.name)
        up[].params.add_int(body.price)
        up[].params.add_int(body.quantity)
        up[].params.add_int(id)
    except:
        up[].status = 400
        return Int(mem)
    if _db_addr() == 0:
        return Int(mem)
    up[].key = String("item:", id)
    up[].next = _NEXT_DB
    return Int(mem)


@no_inline
def _update_next(up: Int) -> Int:
    return _UpdatePtr(unsafe_from_address=up)[].next


@no_inline
def _update_params(up: Int) -> Int:
    return Int(Pointer(to=_UpdatePtr(unsafe_from_address=up)[].params))


@no_inline
def _update_key(up: Int) -> StringSpan[ImmUntrackedOrigin]:
    ref k = _UpdatePtr(unsafe_from_address=up)[].key
    return StringSpan[ImmUntrackedOrigin](unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(k.unsafe_ptr())), length=k.byte_length()))


@no_inline
def _update_db(up_addr: Int, var o: TaskOutcome[Rows]):
    """The UPDATE ran: no row is 404; else the item leaves L1 now and Redis
    next."""
    var up = _UpdatePtr(unsafe_from_address=up_addr)
    up[].next = _NEXT_DONE
    if not o.is_success():
        up[].status = 500
        return
    if o.take_value().affected() == 0:
        up[].status = 404
        return
    _caches()[].l1.remove(up[].key)
    up[].status = 204
    if _redis_addr() != 0:
        up[].next = _NEXT_REDIS


@no_inline
def _update_deleted(up_addr: Int, var o: TaskOutcome[Reply]):
    var up = _UpdatePtr(unsafe_from_address=up_addr)
    up[].next = _NEXT_DONE
    up[].status = 204 if o.is_success() else 500


@no_inline
def _update_finish(up_addr: Int, res: Response):
    var up = _UpdatePtr(unsafe_from_address=up_addr)
    res.status(up[].status)
    up.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=up).unsafe_with_layout(Layout[_Update].single()))


__async def api_update(req: Request, res: Response) -> Int:
    """POST /api/items/{id}: {name, price, quantity} into the row, the item
    out of both caches, then 204."""
    var got = __await req.read_body()
    var up = _update_new(req, got)
    while True:
        var next = _update_next(up)
        if next == _NEXT_DONE:
            break
        if next == _NEXT_DB:
            var o = __await Pointer[Postgres, MutUntrackedOrigin](unsafe_from_address=_db_addr())[].query(
                _UPDATE_SQL, Pointer[Params, MutUntrackedOrigin](unsafe_from_address=_update_params(up))[]
            )
            _update_db(up, o^)
        else:
            var o = __await Pointer[Redis, MutUntrackedOrigin](unsafe_from_address=_redis_addr())[].delete(_update_key(up))
            _update_deleted(up, o^)
    _update_finish(up, res)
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
    router.post("/json", json_arrays)
    router.post("/parse", parse_body)
    router.post("/echo", echo_body)
    router.get("/spec", spec)
    router.post("/spec", echo_body)
    router.route("OPTIONS", "/spec", spec_options)
    router.get("/spec/headers", spec_headers)
    router.post("/spec/headers", spec_headers)
    router.get[delay]("/delay/:ms")
    router.get[async_db]("/async-db")
    router.get[fortunes]("/fortunes")
    router.get("/public/baseline", baseline)
    router.get("/public/json/:count", json_items)
    router.get[api_item]("/api/items/:id")
    router.post[api_update]("/api/items/:id")
    router.get[api_me]("/api/me")
    router.post("/benchmark.BenchmarkService/GetSum", get_sum)
    router.get[ws_echo]("/ws")
    # /static/{file}: mojo_http's static handler, from the mounted directory
    # (each worker caches the files and follows the disk),
    # its .br/.gz twins for clients that take them; buffered responses
    # gzip-coded for clients that accept it (json-comp).
    # ARENA_STATIC: another directory (bench/alloc_census.py's), outside the image.
    var static_dir = getenv("ARENA_STATIC")
    if static_dir.byte_length() == 0:
        static_dir = "/data/static"
    var app = Compress(Static(router^, static_dir, prefix="/static/", precompressed=True))
    var config = ServerConfig.default()
    if mode == "gateway":
        _ = setenv("MOJO_UPSTREAM", String(args[6]) if len(args) > 6 else String("http://127.0.0.1:8080"))
        var edge = Router()
        edge.fallback[edge_forward]()
        var front = Static(edge^, static_dir, prefix="/static/", precompressed=True)
        config.h2 = True
        config.h3 = True
        serve_tls(front^, "0.0.0.0", port, _read_file(args[4]), _read_file(args[5]), workers=workers, config=config)
        return
    if mode == "plain" or mode == "h2c":
        config.h1 = mode == "plain"  # 8082 is the h2c profiles' port: HTTP/2 alone, as 8081 is HTTP/1.1 alone
        serve(app^, "0.0.0.0", port, workers=workers, config=config)
        return
    config.h2 = mode == "h2"
    config.h3 = mode == "h2"  # 8443: HTTP/3 too, on UDP 8443 (the h3 profiles)
    serve_tls(app^, "0.0.0.0", port, _read_file(args[4]), _read_file(args[5]), workers=workers, config=config)
