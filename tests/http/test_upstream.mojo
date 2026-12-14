# The reverse proxy's upstream side (mojo_http/http/upstream.mojo): a front
# server whose fallback forwards to a back server, both here, called
# through the outbound client. A GET and its fields both ways, the
# forwarded-for chain, a POST body, a chunked
# response decoded, HEAD keeping the length, a back server that closes
# after each response, 300 requests at once over at most 4 connections,
# a deadline (504) and an upstream that isn't there (502). A group
# (`Upstreams`) of two servers and a closed port: requests spread over the
# two, none lost to the closed one, 300 at once; a group of closed ports
# (502); one server stopped, and the rest (a POST too) go to the other.

from std.ffi import _Global
from std.os import abort
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.client.client import Client, ClientTlsConfig
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import Request as OutRequest, Response as OutResponse
from mojo_http.http import HttpServer, Request, Response, Router
from mojo_http.http.buffer import ByteBuf
from mojo_http.http.upstream import Upstream, UpstreamConfig, Upstreams, _hop_by_hop
from mojo_http.tls.client import VERIFY_CA
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns, sleep_ms, spawn


def hello(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.header("X-Seen-Host", req.header("host"))
    res.header("X-Seen-Xff", req.header("x-forwarded-for"))
    res.header("X-Seen-Proto", req.header("x-forwarded-proto"))
    res.text(String("hello ", req.target()))


__async def echo(req: Request, res: Response) -> Int:
    if __await req.read_body() != 0:
        return 1
    res.header("X-Method", String(req.method()))
    res.write_bytes(req.body_bytes())
    return 0


__async def chunked(req: Request, res: Response) -> Int:
    var i = 0
    while i < 4:
        if __await res.send(String("chunk", i, ";")) != 0:
            return 1
        i += 1
    return 0


def closing(req: Request, res: Response):
    res.close_connection()
    res.text(String("closing ", req.query()))


__async def slow(req: Request, res: Response) -> Int:
    _ = __await sleep_ms(400)
    res.text("slow")
    return 0


def double(req: Request, res: Response):
    var q = String(req.query())
    var n = 0
    try:
        n = Int(q)
    except:
        n = -1
    res.text(String(2 * n))


def back_routes() -> Router:
    var r = Router()
    r.get("/hello", hello)
    r.post[echo]("/echo")
    r.get[chunked]("/chunked")
    r.get("/closing", closing)
    r.get[slow]("/slow")
    r.get("/double", double)
    return r^


struct _Ups(Movable):
    var up: Upstream
    var dead: Upstream

    def __init__(out self, port: Int, dead_port: Int) raises:
        var cfg = UpstreamConfig(String("http://127.0.0.1:", port), max_conns=4)
        cfg.forwarded_proto = "https"
        cfg.preserve_host = False
        self.up = Upstream(cfg^)
        self.dead = Upstream(String("http://127.0.0.1:", dead_port))


@fieldwise_init
struct _Ports(Movable):
    var back: Int
    var dead: Int


def _no_ports() -> _Ports:
    return _Ports(0, 0)


@no_inline
def _ports() -> Pointer[_Ports, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream.ports", _no_ports].get_or_create_ptr()
    except:
        abort("no ports")


def _make_ups() -> _Ups:
    try:
        return _Ups(_ports()[].back, _ports()[].dead)
    except e:
        abort(String(e))


@no_inline
def _ups() -> Pointer[_Ups, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream.ups", _make_ups].get_or_create_ptr()
    except:
        abort("no upstream")


__async def forward(req: Request, res: Response) -> Int:
    var u = _ups()
    if req.path() == "/dead":
        return __await u[].dead.forward(req, res)
    if req.path() == "/slow":
        return __await u[].up.forward(req, res, current_deadline())
    return __await u[].up.forward(req, res)


@no_inline
def current_deadline() -> Int:
    from mojo_http.runtime import now_ns

    return now_ns() + 100_000_000


def front_routes() -> Router:
    var r = Router()
    r.fallback[forward]()
    return r^


@no_inline
def make_client() -> Client:
    try:
        return Client(ClientTlsConfig(), capacity=64, per_origin=64)
    except e:
        abort(String(e))


@no_inline
def make(port: Int, path: StringSpan, method: StaticString = "GET", body: StaticString = "") -> OutRequest:
    try:
        var r = OutRequest(String("http://127.0.0.1:", port, path), method, body)
        r.header("X-Forwarded-For", "203.0.113.9")
        return r^
    except e:
        abort(String(e))


@no_inline
def record(dest: Int, var o: TaskOutcome[OutResponse]):
    var s = Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=dest)
    if not o.is_success():
        s[].append(String("failed ", o.error.code, ": ", o.error.message))
        return
    var r = o.take_value()
    var fields = String()
    for h in r.headers:
        if h.name.startswith("x-") or h.name == "content-length":
            fields += String(h.name, "=", StringSlice(unsafe_from_utf8=Span(h.value)), ";")
    s[].append(String(r.status, "|", StringSlice(unsafe_from_utf8=Span(r.body)), "|", fields))


__async def scenario(port: Int, dest: Int) -> Int:
    var client = make_client()
    var r0 = make(port, "/hello?x=1")
    var o0 = __await client.request(r0)
    record(dest, o0^)
    var r1 = make(port, "/echo", "POST", "a posted body")
    var o1 = __await client.request(r1)
    record(dest, o1^)
    var r2 = make(port, "/chunked")
    var o2 = __await client.request(r2)
    record(dest, o2^)
    var r3 = make(port, "/hello", "HEAD")
    var o3 = __await client.request(r3)
    record(dest, o3^)
    var r4 = make(port, "/closing?a")
    var o4 = __await client.request(r4)
    record(dest, o4^)
    var r5 = make(port, "/closing?b")
    var o5 = __await client.request(r5)
    record(dest, o5^)
    var r6 = make(port, "/slow")
    var o6 = __await client.request(r6)
    record(dest, o6^)
    var r7 = make(port, "/dead")
    var o7 = __await client.request(r7)
    record(dest, o7^)
    var r8 = make(port, "/missing")
    var o8 = __await client.request(r8)
    record(dest, o8^)
    # Methods are case-sensitive: "head" is not HEAD, to the upstream as to
    # this proxy, so its answer has a body and the next request its own.
    var r9 = make(port, "/hello", "head")
    var o9 = __await client.request(r9)
    record(dest, o9^)
    var r10 = make(port, "/hello?after")
    var o10 = __await client.request(r10)
    record(dest, o10^)
    return 0


comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]


@no_inline
def alloc_buf() -> Int:
    from std.memory.alloc import unsafe_alloc

    var p = unsafe_alloc[ByteBuf](1)
    p.unsafe_write(ByteBuf(8192))
    return Int(p)


@no_inline
def buf_room(addr: Int, n: Int) -> Int:
    var b = BufPtr(unsafe_from_address=addr)
    b[].reserve(n)
    return b[].write_ptr()


@no_inline
def buf_writable(addr: Int) -> Int:
    return BufPtr(unsafe_from_address=addr)[].writable()


@no_inline
def buf_commit(addr: Int, n: Int):
    BufPtr(unsafe_from_address=addr)[].commit(n)


@no_inline
def take_buf(addr: Int) -> String:
    var p = BufPtr(unsafe_from_address=addr)
    var s = p[].to_string()
    p.unsafe_deinit_pointee()
    p.unsafe_free()
    return s


__async def raw(port: Int, p: Int, n: Int) -> String:
    """The bytes at `p` sent as they are (what the outbound client wouldn't
    send: a target in another form, a CONNECT), and what comes back."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    _ = __await c.stream.write_all(p, n)
    var buf = alloc_buf()
    var deadline = now_ns() + 5_000_000_000
    while True:
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


def raw_answer(mut rt: Runtime, port: Int, request: String) -> String:
    var resp = rt.block_on(raw(port, Int(request.unsafe_ptr()), request.byte_length()))
    _ = request
    return resp


@no_inline
def tally(dest: Int, i: Int, var o: TaskOutcome[OutResponse]):
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    if o.is_success():
        var r = o.take_value()
        if r.status == 200 and String(StringSlice(unsafe_from_utf8=Span(r.body))) == String(2 * i):
            counts[][0] += 1
            return
    counts[][1] += 1


@no_inline
def make_double(port: Int, i: Int) -> OutRequest:
    try:
        return OutRequest(String("http://127.0.0.1:", port, "/double?", i))
    except e:
        abort(String(e))


__async def one(port: Int, i: Int, dest: Int) -> Int:
    var client = make_client()
    var r = make_double(port, i)
    var o = __await client.request(r)
    tally(dest, i, o^)
    return 0


@no_inline
def spawn_many(port: Int, n: Int, dest: Int):
    for i in range(n):
        spawn(one(port, i, dest)).detach()


@no_inline
def finished(dest: Int) -> Int:
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    return counts[][0] + counts[][1]


__async def many(port: Int, n: Int, dest: Int) -> Int:
    spawn_many(port, n, dest)
    while finished(dest) < n:
        _ = __await sleep_ms(2)
    return 0


def closed_port() raises -> Int:
    var s = HttpServer.start(back_routes(), "127.0.0.1", 0, workers=1)
    var p = s.port()
    s.stop()
    _ = s.join()
    return p


def test_forwarding() raises:
    var back = HttpServer.start(back_routes(), "127.0.0.1", 0, workers=1)
    _ports()[].back = back.port()
    _ports()[].dead = closed_port()
    var front = HttpServer.start(front_routes(), "127.0.0.1", 0, workers=1)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(scenario(front.port(), Int(Pointer(to=out))))
    var counts = List[Int](length=2, fill=0)
    _ = rt.block_on(many(front.port(), 300, Int(Pointer(to=counts))))
    # What goes upstream is origin-form, whatever form the target came in:
    # the upstream, like any server, would take its host from an
    # absolute-form target over the Host field.
    var absolute = raw_answer(rt, front.port(), "GET http://other.internal/hello?abs HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    var bare = raw_answer(rt, front.port(), "GET http://other.internal HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    # And a CONNECT, which asks for a tunnel this proxy doesn't make, stops here.
    var tunnel = raw_answer(rt, front.port(), "CONNECT other.internal:443 HTTP/1.1\r\nHost: other.internal:443\r\n\r\n")
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    back.stop()
    _ = back.join()
    while len(out) < 11:
        out.append("missing")
    var authority = String("127.0.0.1:", _ports()[].back)
    assert_equal(
        out[0],
        String("200|hello /hello?x=1|content-length=16;x-seen-host=", authority, ";x-seen-xff=203.0.113.9, 127.0.0.1;x-seen-proto=https;"),
    )
    assert_equal(out[1], "200|a posted body|content-length=13;x-method=POST;")
    # (Whole, with a length, when its chunks came together; else as they came.)
    assert_true(out[2].startswith("200|chunk0;chunk1;chunk2;chunk3;|"), out[2])
    assert_true(out[3].startswith("200||content-length=12;"), out[3])  # "hello /hello", as a GET
    assert_equal(out[4], "200|closing a|content-length=9;")
    assert_equal(out[5], "200|closing b|content-length=9;")
    assert_true(out[6].startswith("504|504 Gateway Timeout"), out[6])
    assert_true(out[7].startswith("502|502 Bad Gateway"), out[7])
    assert_true(out[8].startswith("404|"), out[8])
    assert_true(out[9].startswith("501|501 Not Implemented"), out[9])  # a method no one defines
    assert_true(out[10].startswith("200|hello /hello?after|"), out[10])
    assert_equal(String(counts[0], " ok, ", counts[1], " bad"), "300 ok, 0 bad")
    assert_true(absolute.startswith("HTTP/1.1 200") and absolute.endswith("hello /hello?abs"), absolute)
    assert_true(bare.startswith("HTTP/1.1 404"), bare)
    assert_true(tunnel.startswith("HTTP/1.1 501"), tunnel)


# ------------------------------------------------- an upstream over TLS


struct _TlsUps(Movable):
    var up: Upstream
    """`https://`, the chain checked against the test certificate."""
    var strict: Upstream
    """The same, for its name too: it's for example.test, not 127.0.0.1."""

    def __init__(out self, port: Int) raises:
        var cfg = UpstreamConfig(String("https://127.0.0.1:", port), max_conns=4)
        cfg.ca_file = "tests/tls/data/test_ecdsa_cert.pem"
        cfg.verify = VERIFY_CA
        self.up = Upstream(cfg^)
        var strict = UpstreamConfig(String("https://127.0.0.1:", port))
        strict.ca_file = "tests/tls/data/test_ecdsa_cert.pem"
        self.strict = Upstream(strict^)


def _make_tls_ups() -> _TlsUps:
    try:
        return _TlsUps(_ports()[].back)
    except e:
        abort(String(e))


@no_inline
def _tls_ups() -> Pointer[_TlsUps, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream.tls_ups", _make_tls_ups].get_or_create_ptr()
    except:
        abort("no upstream")


__async def forward_tls(req: Request, res: Response) -> Int:
    var u = _tls_ups()
    if req.path() == "/strict":
        return __await u[].strict.forward(req, res)
    return __await u[].up.forward(req, res)


def read_text(name: StringSpan) raises -> String:
    with open(String("tests/tls/data/", name), "r") as f:
        return f.read()


def test_forwarding_over_tls() raises:
    """An `https://` upstream (the back end on start_tls): forwarded, 300
    at once over its pool, and refused (502) when its certificate's name
    doesn't match."""
    var back = HttpServer.start_tls(
        back_routes(), "127.0.0.1", 0, read_text("test_ecdsa_cert.pem"), read_text("test_ecdsa_key.pem"), workers=1
    )
    _ports()[].back = back.port()
    var r = Router()
    r.fallback[forward_tls]()
    var front = HttpServer.start(r^, "127.0.0.1", 0, workers=1)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(tls_scenario(front.port(), Int(Pointer(to=out))))
    var counts = List[Int](length=2, fill=0)
    _ = rt.block_on(many(front.port(), 300, Int(Pointer(to=counts))))
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    back.stop()
    _ = back.join()
    while len(out) < 3:
        out.append("missing")
    assert_true(out[0].startswith("200|hello /hello?x=1|"), out[0])
    assert_equal(out[1], "200|a posted body|content-length=13;x-method=POST;")
    assert_true(out[2].startswith("502|502 Bad Gateway"), out[2])
    assert_equal(String(counts[0], " ok, ", counts[1], " bad"), "300 ok, 0 bad")


__async def tls_scenario(port: Int, dest: Int) -> Int:
    var client = make_client()
    var r0 = make(port, "/hello?x=1")
    var o0 = __await client.request(r0)
    record(dest, o0^)
    var r1 = make(port, "/echo", "POST", "a posted body")
    var o1 = __await client.request(r1)
    record(dest, o1^)
    var r2 = make(port, "/strict")
    var o2 = __await client.request(r2)
    record(dest, o2^)
    return 0


def _hop(name: StaticString, connection: StaticString) -> Bool:
    return _hop_by_hop(Int(name.unsafe_ptr()), name.byte_length(), connection)


def test_hop_by_hop_fields() raises:
    assert_true(_hop("Connection", ""))
    assert_true(_hop("keep-alive", ""))
    assert_true(_hop("Transfer-Encoding", ""))
    assert_true(_hop("TE", ""))
    assert_true(_hop("Upgrade", ""))
    assert_true(_hop("X-Hop", "close, X-Hop"))
    assert_true(_hop("x-other", "x-hop,x-other"))
    assert_true(not _hop("X-Kept", "close, X-Hop"))
    assert_true(not _hop("Content-Type", ""))
    assert_true(not _hop("X-Hop", "X-Hopper"))


# ------------------------------------------------- a group of upstreams


def who_a(req: Request, res: Response):
    res.text("A")


def who_b(req: Request, res: Response):
    res.text("B")


def who_routes(a: Bool) -> Router:
    var r = Router()
    r.get("/who", who_a if a else who_b)
    r.get("/pair/who", who_a if a else who_b)
    r.post[echo]("/echo")
    return r^


@fieldwise_init
struct _GroupPorts(Movable):
    var a: Int
    var b: Int
    var dead1: Int
    var dead2: Int


def _no_group_ports() -> _GroupPorts:
    return _GroupPorts(0, 0, 0, 0)


@no_inline
def _gports() -> Pointer[_GroupPorts, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream.gports", _no_group_ports].get_or_create_ptr()
    except:
        abort("no ports")


struct _Groups(Movable):
    var mixed: Upstreams
    """A, a closed port, B."""
    var dead: Upstreams
    """Two closed ports."""
    var pair: Upstreams
    """A and B, nothing between them."""

    def __init__(out self) raises:
        var p = _gports()
        var urls = List[String]()
        urls.append(String("http://127.0.0.1:", p[].a))
        urls.append(String("http://127.0.0.1:", p[].dead1))
        urls.append(String("http://127.0.0.1:", p[].b))
        self.mixed = Upstreams(urls, max_conns=4)
        var dead = List[String]()
        dead.append(String("http://127.0.0.1:", p[].dead1))
        dead.append(String("http://127.0.0.1:", p[].dead2))
        self.dead = Upstreams(dead)
        var pair = List[String]()
        pair.append(String("http://127.0.0.1:", p[].a))
        pair.append(String("http://127.0.0.1:", p[].b))
        self.pair = Upstreams(pair, max_conns=4)


def _make_groups() -> _Groups:
    try:
        return _Groups()
    except e:
        abort(String(e))


@no_inline
def _groups() -> Pointer[_Groups, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream.groups", _make_groups].get_or_create_ptr()
    except:
        abort("no groups")


@no_inline
def _is_dead_path(req: Request) -> Bool:
    return req.path().startswith("/dead")


@no_inline
def _is_pair_path(req: Request) -> Bool:
    return req.path().startswith("/pair")


__async def forward_group(req: Request, res: Response) -> Int:
    var g = _groups()
    if _is_dead_path(req):
        return __await g[].dead.forward(req, res)
    if _is_pair_path(req):
        return __await g[].pair.forward(req, res)
    return __await g[].mixed.forward(req, res)


def group_front() -> Router:
    var r = Router()
    r.fallback[forward_group]()
    return r^


@no_inline
def count_who(dest: Int, var o: TaskOutcome[OutResponse]):
    """Counts in `dest`: A, B, anything else."""
    var c = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    if o.is_success():
        var r = o.take_value()
        var body = String(StringSlice(unsafe_from_utf8=Span(r.body)))
        if r.status == 200 and body == "A":
            c[][0] += 1
            return
        if r.status == 200 and body == "B":
            c[][1] += 1
            return
    c[][2] += 1


__async def who_seq(port: Int, n: Int, dest: Int, path: StaticString = "/who") -> Int:
    var client = make_client()
    var i = 0
    while i < n:
        var r = make(port, path)
        var o = __await client.request(r)
        count_who(dest, o^)
        i += 1
    return 0


__async def who_one(port: Int, dest: Int) -> Int:
    var client = make_client()
    var r = make(port, "/who")
    var o = __await client.request(r)
    count_who(dest, o^)
    return 0


@no_inline
def spawn_who(port: Int, n: Int, dest: Int):
    for _ in range(n):
        spawn(who_one(port, dest)).detach()


@no_inline
def who_done(dest: Int) -> Int:
    var c = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    return c[][0] + c[][1] + c[][2]


__async def who_many(port: Int, n: Int, dest: Int) -> Int:
    spawn_who(port, n, dest)
    while who_done(dest) < n:
        _ = __await sleep_ms(2)
    return 0


__async def group_misc(port: Int, dest: Int) -> Int:
    var client = make_client()
    var r0 = make(port, "/dead/who")
    var o0 = __await client.request(r0)
    record(dest, o0^)
    return 0


__async def group_post(port: Int, dest: Int) -> Int:
    var client = make_client()
    var r0 = make(port, "/echo", "POST", "sent on")
    var o0 = __await client.request(r0)
    record(dest, o0^)
    return 0


def test_group() raises:
    var a = HttpServer.start(who_routes(True), "127.0.0.1", 0, workers=1)
    var b = HttpServer.start(who_routes(False), "127.0.0.1", 0, workers=1)
    _gports()[] = _GroupPorts(a.port(), b.port(), closed_port(), closed_port())
    var front = HttpServer.start(group_front(), "127.0.0.1", 0, workers=1)
    var seq = List[Int](length=3, fill=0)
    var lots = List[Int](length=3, fill=0)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(who_seq(front.port(), 40, Int(Pointer(to=seq))))
    var pair = List[Int](length=3, fill=0)
    _ = rt.block_on(who_seq(front.port(), 40, Int(Pointer(to=pair)), "/pair/who"))
    _ = rt.block_on(who_many(front.port(), 300, Int(Pointer(to=lots))))
    _ = rt.block_on(group_misc(front.port(), Int(Pointer(to=out))))
    a.stop()
    _ = a.join()
    var after = List[Int](length=3, fill=0)
    _ = rt.block_on(who_seq(front.port(), 20, Int(Pointer(to=after))))
    _ = rt.block_on(group_post(front.port(), Int(Pointer(to=out))))
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    b.stop()
    _ = b.join()
    # Spread over A and B, none lost to the closed port between them.
    assert_equal(seq[2], 0)
    assert_true(seq[0] >= 10 and seq[1] >= 10, String("A ", seq[0], ", B ", seq[1]))
    # Two members and nothing between them, one request after another: turn about.
    assert_equal(String("A ", pair[0], ", B ", pair[1], ", bad ", pair[2]), "A 20, B 20, bad 0")
    assert_equal(String(lots[0] + lots[1], " ok, ", lots[2], " bad"), "300 ok, 0 bad")
    while len(out) < 2:
        out.append("missing")
    assert_true(out[0].startswith("502|502 Bad Gateway"), out[0])
    # A stopped: the rest from B, a POST (sent nowhere before) too.
    assert_equal(String(after[0], " A, ", after[1], " B, ", after[2], " bad"), "0 A, 20 B, 0 bad")
    assert_equal(out[1], "200|sent on|content-length=7;x-method=POST;")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
