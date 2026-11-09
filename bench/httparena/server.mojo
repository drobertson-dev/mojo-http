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

from std.ffi import _Global, c_int, external_call
from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort, getenv, setenv
from std.sys import argv, size_of

from mojo_http.api import from_json
from mojo_http.api.json import JsonWritable, encode_fields_bytes, send_json, write_string
from mojo_http.http.buffer import ByteBuf
from mojo_http.cache import MemoryCache
from mojo_http.client.outcome import TaskOutcome
from mojo_http.grpc import GRPC_INVALID_ARGUMENT, GrpcCall, ProtoWriter
from mojo_http.http import WS_TEXT, Compress, Request, Response, Router, ServerConfig, Static, serve, serve_tls
from mojo_http.http.upstream import Upstream, UpstreamConfig
from mojo_http.pg import Params, Postgres, Rows
from mojo_http.redis import Cmd, Redis, Reply
from mojo_http.runtime import sleep_ms
from mojo_http.template import Template, TextRef
from std.bit import byte_swap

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


struct PricedRef(Copyable, JsonWritable, Movable):
    """A dataset item as /json answers it, with its total, written from the
    item where it is (no copy of its strings and tags): its fields by the
    JSON writer's reflection, then `total`."""

    var item: Int
    """The dataset's `Item` (its address; the dataset outlives the request)."""
    var m: Int

    def __init__(out self, item: Int, m: Int):
        self.item = item
        self.m = m

    def write_json(self, mut out: ByteBuf):
        ref d = Pointer[Item, ImmUntrackedOrigin](unsafe_from_address=self.item)[]
        out.append_byte(0x7B)  # {
        encode_fields_bytes(d, out)
        out.append_str(',"total":')
        out.append_int(d.price * d.quantity * self.m)
        out.append_byte(0x7D)  # }


struct JsonItems(Copyable, JsonWritable, Movable):
    """/json's answer, `{"items":[...],"count":N}`, written from the dataset
    where it is: no list of the items made for each request."""

    var data: Int
    """The dataset's first `Item` (its address)."""
    var count: Int
    var m: Int

    def __init__(out self, data: Int, count: Int, m: Int):
        self.data = data
        self.count = count
        self.m = m

    def write_json(self, mut out: ByteBuf):
        out.append_str('{"items":[')
        for i in range(self.count):
            if i > 0:
                out.append_byte(0x2C)  # ,
            PricedRef(self.data + i * size_of[Item](), self.m).write_json(out)
        out.append_str('],"count":')
        out.append_int(self.count)
        out.append_byte(0x7D)  # }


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
        send_json(res, JsonItems(Int(data.unsafe_ptr()), count, m))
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
    out.reserve_bytes(256 * len(rows) + 32)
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
def _key8(p: Int, n: Int, at: Int) -> UInt64:
    """Bytes [at, at + 8) of the n at `p`, big-endian, zero past the end:
    keys that order as the bytes do. One load and a byte swap when all
    eight are there."""
    if at + 8 <= n:
        return byte_swap(Pointer[UInt64, ImmUntrackedOrigin](unsafe_from_address=p + at)[])
    var k: UInt64 = 0
    for i in range(8):
        k <<= 8
        if at + i < n:
            k |= UInt64(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p + at + i)[])
    return k


def _sorted(var fs: List[Fortune]) -> List[Fortune]:
    """By message, byte for byte: a merge sort of indices on each message's
    first 16 bytes as two integers (most comparisons end there), memcmp for
    the rest, then the rows moved into that order in place (no copies).
    The table's 12 rows and 188 more, and the request's own."""
    var n = len(fs)
    var k1 = List[UInt64](capacity=n)
    var k2 = List[UInt64](capacity=n)
    var ptr = List[Int](capacity=n)
    var len_ = List[Int](capacity=n)
    for i in range(n):
        var p = fs[i].message.addr
        var m = fs[i].message.len
        k1.append(_key8(p, m, 0))
        k2.append(_key8(p, m, 8))
        ptr.append(p)
        len_.append(m)
    var idx = List[Int](capacity=n)
    for i in range(n):
        idx.append(i)
    var tmp = List[Int](length=n, fill=0)
    # The merge reads and writes through raw pointers: no bounds checks in
    # the loop that runs about n log n times.
    var K1 = k1.unsafe_ptr()
    var K2 = k2.unsafe_ptr()
    var P = ptr.unsafe_ptr()
    var L = len_.unsafe_ptr()
    var width = 1
    while width < n:
        var src = idx.unsafe_ptr()
        var dst = tmp.unsafe_ptr()
        var lo = 0
        while lo < n:
            var mid = min(lo + width, n)
            var hi = min(lo + 2 * width, n)
            var a = lo
            var b = mid
            var k = lo
            while a < mid and b < hi:
                var ia = src[unsafe_offset=a]
                var ib = src[unsafe_offset=b]
                var b_first: Bool
                if K1[unsafe_offset=ib] != K1[unsafe_offset=ia]:
                    b_first = K1[unsafe_offset=ib] < K1[unsafe_offset=ia]
                elif K2[unsafe_offset=ib] != K2[unsafe_offset=ia]:
                    b_first = K2[unsafe_offset=ib] < K2[unsafe_offset=ia]
                else:
                    var la = L[unsafe_offset=ia]
                    var lb = L[unsafe_offset=ib]
                    var r = 0
                    if la > 16 and lb > 16:
                        r = Int(external_call["memcmp", c_int](P[unsafe_offset=ib] + 16, P[unsafe_offset=ia] + 16, min(la, lb) - 16))
                    b_first = r < 0 or (r == 0 and lb < la)
                if b_first:
                    dst[unsafe_offset=k] = ib
                    b += 1
                else:
                    dst[unsafe_offset=k] = ia
                    a += 1
                k += 1
            while a < mid:
                dst[unsafe_offset=k] = src[unsafe_offset=a]
                a += 1
                k += 1
            while b < hi:
                dst[unsafe_offset=k] = src[unsafe_offset=b]
                b += 1
                k += 1
            lo = hi
        swap(idx, tmp)
        width *= 2
    # Position i takes row idx[i]: follow each cycle with swaps.
    for i in range(n):
        var j = idx[i]
        while j < i:
            j = idx[j]  # moved already: where it went
        if j != i:
            fs.swap_elements(i, j)
    _ = k1^
    _ = k2^
    _ = ptr^
    _ = len_^
    return fs^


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
    var data = FortunesPage(_sorted(fs^))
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


def _int_text(t: StringSpan, mut ok: Bool) -> Int:
    return _int_at(t.as_bytes(), 0, t.byte_length(), ok)


@no_inline
def _lookup_new(req: Request, user: Bool) -> Int:
    var mem = unsafe_alloc[_Lookup](1)
    mem.unsafe_write(_Lookup())
    var lk = _LookupPtr(unsafe_from_address=Int(mem))
    lk[].user = user
    lk[].ttl_ms = 30000 if user else 1000
    var ok = False
    var id = _int_text(req.header("x-user-id") if user else req.param("id"), ok)
    if not ok:
        lk[].status = 401 if user else 404
        return Int(mem)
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


def _item_json(rows: Rows, mut out: String):
    out += "{\"id\":"
    out += rows.text(0, 0)
    out += ",\"name\":"
    write_string(rows.text(0, 1), out)
    out += ",\"category\":"
    write_string(rows.text(0, 2), out)
    out += ",\"price\":"
    out += rows.text(0, 3)
    out += ",\"quantity\":"
    out += rows.text(0, 4)
    out += ",\"active\":true" if rows.bool(0, 5) else ",\"active\":false"
    out += ",\"rating\":{\"score\":"
    out += rows.text(0, 6)
    out += ",\"count\":"
    out += rows.text(0, 7)
    out += "}}"


def _user_json(rows: Rows, mut out: String):
    out += "{\"id\":"
    out += rows.text(0, 0)
    out += ",\"name\":"
    write_string(rows.text(0, 1), out)
    out += ",\"email\":"
    write_string(rows.text(0, 2), out)
    out += ",\"plan\":"
    write_string(rows.text(0, 3), out)
    out += "}"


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
    var json = String()
    if lk[].user:
        _user_json(rows, json)
    else:
        _item_json(rows, json)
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
    var ok = False
    var id = _int_text(req.param("id"), ok)
    if not ok:
        up[].status = 404
        return Int(mem)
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
    router.post("/echo", echo_body)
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
    # (each worker caches the files, checking the disk on every request),
    # its .br/.gz twins for clients that take them; buffered responses
    # gzip-coded for clients that accept it (json-comp).
    # ARENA_STATIC: another directory (bench/alloc_census.py's), outside the image.
    var static_dir = getenv("ARENA_STATIC")
    if static_dir.byte_length() == 0:
        static_dir = "/data/static"
    # Level 2: json-comp is scored on rps / bytes^2 (bytes a response, against
    # the league's smallest). Measured on the 32-core box before level 2 took its
    # lazy step: level 1, 572k at 1,835 B; level 2, 435k at 1,448 B, the best of the
    # three by that score (22% over level 1; level 4, 323k at 1,333 B, was 7% over
    # level 1 and 12% under level 2). MOJO_COMPRESS_LEVEL overrides it.
    var app = Compress(
        Static(router^, static_dir, prefix="/static/", precompressed=True),
        level=_env_int("MOJO_COMPRESS_LEVEL", 2),
    )
    var config = ServerConfig.default()
    config.pin_workers = _env_int("MOJO_PIN_WORKERS", 0) != 0
    if mode == "gateway":
        _ = setenv("MOJO_UPSTREAM", String(args[6]) if len(args) > 6 else String("http://127.0.0.1:8080"))
        var edge = Router()
        edge.fallback[edge_forward]()
        var front = Static(edge^, static_dir, prefix="/static/", precompressed=True)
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
