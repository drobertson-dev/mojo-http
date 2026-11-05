# The reverse proxy's upstream side (mojo_http/http/upstream.mojo): a front
# server whose fallback forwards to a back server, both here, called
# through the outbound client. A GET and its fields both ways, the
# forwarded-for chain, a POST body, a chunked
# response decoded, HEAD keeping the length, a back server that closes
# after each response, 300 requests at once over at most 4 connections,
# a deadline (504) and an upstream that isn't there (502).

from std.ffi import _Global
from std.os import abort
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.client.client import Client, ClientTlsConfig
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import Request as OutRequest, Response as OutResponse
from mojo_http.http import HttpServer, Request, Response, Router
from mojo_http.http.upstream import Upstream, UpstreamConfig, _hop_by_hop
from mojo_http.tls.client import VERIFY_CA
from mojo_http.runtime import Runtime, sleep_ms, spawn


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
    return 0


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
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    back.stop()
    _ = back.join()
    while len(out) < 9:
        out.append("missing")
    var authority = String("127.0.0.1:", _ports()[].back)
    assert_equal(
        out[0],
        String("200|hello /hello?x=1|content-length=16;x-seen-host=", authority, ";x-seen-xff=203.0.113.9, 127.0.0.1;x-seen-proto=https;"),
    )
    assert_equal(out[1], "200|a posted body|content-length=13;x-method=POST;")
    assert_equal(out[2], "200|chunk0;chunk1;chunk2;chunk3;|content-length=28;")
    assert_true(out[3].startswith("200||content-length=12;"), out[3])  # "hello /hello", as a GET
    assert_equal(out[4], "200|closing a|content-length=9;")
    assert_equal(out[5], "200|closing b|content-length=9;")
    assert_true(out[6].startswith("504|504 Gateway Timeout"), out[6])
    assert_true(out[7].startswith("502|502 Bad Gateway"), out[7])
    assert_true(out[8].startswith("404|"), out[8])
    assert_equal(String(counts[0], " ok, ", counts[1], " bad"), "300 ok, 0 bad")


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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
