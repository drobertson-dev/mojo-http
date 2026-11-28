# The reverse proxy to an upstream that speaks HTTP/2
# (mojo_http/http/upstream.mojo, relay_h2.mojo): a front server whose
# fallback forwards to a back server, both here. Asked over HTTP/2 (the
# client in mojo_http/client/h2.mojo) and over HTTP/1.1 (the outbound
# client). A request and its response, with the fields a forwarded request
# has; a body echoed with a trailer after it; a response that is fields
# and trailers only, as a gRPC status is; 4 MiB sent while its echo is
# read; a body in chunks from an HTTP/1.1 client; HEAD; all of it over one
# upstream connection. An upstream that resets the stream, and one that
# stops sending, cut the client's response short. A client that stops
# reading stops the upstream, and one that leaves stops its handler. An
# upstream that isn't there is a 502, one that is late a 504. The two
# clocks: a head due some time after an upload however long the upload
# took, a deadline given kept to the moment, and a response that is quiet
# while its request's body is still going up left alone. 300 requests at
# once. And a group, one member gone.

from std.ffi import _Global
from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.client.client import Client, ClientTlsConfig, Upload
from mojo_http.client.h2 import (
    ERR_H2_RESET,
    H2_FAILED,
    H2_HEAD,
    H2_NEXT,
    H2_SENT,
    H2Fields,
    H2Origin,
    H2Wait,
    h2_code,
    h2_head,
    h2_hold,
    h2_length,
    h2_piece,
    h2_piece_len,
    h2_pool_close,
    h2_pool_new,
    h2_pool_release,
    h2_release,
    h2_request,
    h2_send,
    h2_status,
    h2_trailers,
)
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import Request as OutRequest, Response as OutResponse
from mojo_http.http import HttpServer, Request, Response, Router
from mojo_http.http.relay_h2 import relay_h2
from mojo_http.http.upstream import Upstream, UpstreamConfig, Upstreams, _h2x_begin, _h2x_done, _h2x_worker
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns, sleep_ms, spawn


# ---------------------------------------------------------------- the back


def _no_counts() -> List[Int]:
    return List[Int](length=8, fill=0)


@no_inline
def counts() -> Pointer[List[Int], MutUntrackedOrigin]:
    """0: pieces the flood sent; 1: floods stopped early; 2: other
    handlers stopped early."""
    try:
        return _Global["test_upstream_h2.counts", _no_counts].get_or_create_ptr()
    except:
        abort("no counts")


@no_inline
def bump(slot: Int):
    counts()[][slot] += 1


@no_inline
def count(slot: Int) -> Int:
    return counts()[][slot]


def hello(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.header("X-Seen", String("h2" if req.is_http2() else "h1", "|", req.header("x-forwarded-for"), "|", req.header("te"), "|", req.header("x-tag")))
    res.text("hello")


def status(req: Request, res: Response):
    """Fields and trailers and no body: what a gRPC status looks like."""
    res.header("Content-Type", "application/grpc")
    res.trailer("grpc-status", "5")
    res.trailer("grpc-message", "not here")


@no_inline
def echoed(req: Request, res: Response, total: Int):
    res.trailer("x-count", String(total))
    res.trailer("x-how", String(req.header("content-length"), "|", "h2" if req.is_http2() else "h1"))


__async def echo(req: Request, res: Response) -> Int:
    """The body back as it comes, then how much there was, as a trailer."""
    var total = 0
    while True:
        var n = __await req.read()
        if n < 0:
            bump(2)
            return 1
        if n == 0:
            echoed(req, res, total)
            return 0
        total += n
        if __await res.send_bytes(req.chunk_bytes()) != 0:
            return 1


@no_inline
def counted(req: Request, res: Response, total: Int):
    res.text(String(total, "|", req.header("content-length"), "|", req.header("transfer-encoding"), "|", "h2" if req.is_http2() else "h1"))


__async def tally_body(req: Request, res: Response) -> Int:
    """The body read to its end, then how much there was."""
    var total = 0
    while True:
        var n = __await req.read()
        if n < 0:
            bump(2)
            return 1
        if n == 0:
            counted(req, res, total)
            return 0
        total += n


__async def flood(req: Request, res: Response) -> Int:
    """256 MiB, 64 KiB at a time."""
    var piece = String("x") * 65536
    var data = Int(piece.unsafe_ptr())
    var n = piece.byte_length()
    var i = 0
    while i < 4096:
        if __await res.send_bytes(data, n) != 0:
            bump(1)
            break
        bump(0)
        i += 1
    _ = piece^
    return 0


__async def slow(req: Request, res: Response) -> Int:
    """Nothing for three seconds, unless its client goes first."""
    var st = __await req.context().sleep_ms(3000)
    if st.code != 0:
        bump(2)
        return 1
    res.text("at last")
    return 0


__async def cut(req: Request, res: Response) -> Int:
    """Short of the length it declared: the server resets the stream."""
    res.content_length(1000)
    _ = __await res.send("only this much")
    return 0


__async def stall(req: Request, res: Response) -> Int:
    """A piece, then nothing for a long while."""
    _ = __await res.send("s0;")
    _ = __await req.context().sleep_ms(3000)
    return 0


__async def quiet(req: Request, res: Response) -> Int:
    """A piece at once, then nothing until the request's body has all
    come: how much there was."""
    _ = __await res.send("q0;")
    var total = 0
    var n = 1
    while n > 0:
        n = __await req.read()
        total += max(n, 0)
    var text = String(total)
    _ = __await res.send_bytes(Int(text.unsafe_ptr()), text.byte_length())
    _ = text^
    return 0


def back_routes() -> Router:
    var r = Router()
    r.get("/hello", hello)
    r.get("/status", status)
    r.post("/status", status)
    r.post[echo]("/echo")
    r.post[tally_body]("/count")
    r.get[flood]("/flood")
    r.get[slow]("/slow")
    r.post[slow]("/slow")
    r.post[quiet]("/quiet")
    r.get[cut]("/cut")
    r.get[stall]("/stall")
    return r^


def start_back() raises -> HttpServer:
    var s = HttpServer.start(back_routes(), "127.0.0.1", 0, workers=1)
    _ports()[].back = s.port()
    return s^


def closed_port() raises -> Int:
    var s = HttpServer.start(back_routes(), "127.0.0.1", 0, workers=1)
    var p = s.port()
    s.stop()
    _ = s.join()
    return p


# --------------------------------------------------------------- the front


@fieldwise_init
struct _Ports(Movable):
    var back: Int
    var gone: Int


def _no_ports() -> _Ports:
    return _Ports(0, 0)


@no_inline
def _ports() -> Pointer[_Ports, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_h2.ports", _no_ports].get_or_create_ptr()
    except:
        abort("no ports")


# Each test has its own upstream, made at its first request: by then the
# test has started its back server and said where it listens.


def _make_main() -> Upstream:
    try:
        var cfg = UpstreamConfig(String("http://127.0.0.1:", _ports()[].back), max_conns=4, http2=True)
        cfg.stream_idle_ms = 400
        return Upstream(cfg^)
    except e:
        abort(String(e))


def _make_flow() -> Upstream:
    try:
        return Upstream(String("http://127.0.0.1:", _ports()[].back), max_conns=4, http2=True)
    except e:
        abort(String(e))


def _make_late() -> Upstream:
    try:
        return Upstream(String("http://127.0.0.1:", _ports()[].back), max_conns=4, http2=True)
    except e:
        abort(String(e))


def _make_clock() -> Upstream:
    try:
        var cfg = UpstreamConfig(String("http://127.0.0.1:", _ports()[].back), max_conns=4, http2=True)
        cfg.stream_idle_ms = 400
        return Upstream(cfg^)
    except e:
        abort(String(e))


def _make_many() -> Upstream:
    try:
        return Upstream(String("http://127.0.0.1:", _ports()[].back), max_conns=4, http2=True)
    except e:
        abort(String(e))


def _make_group() -> Upstreams:
    try:
        var urls = List[String]()
        urls.append(String("http://127.0.0.1:", _ports()[].gone))
        urls.append(String("http://127.0.0.1:", _ports()[].back))
        return Upstreams(urls, max_conns=4, http2=True)
    except e:
        abort(String(e))


@no_inline
def _main() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_h2.main", _make_main].get_or_create_ptr()
    except:
        abort("no upstream")


@no_inline
def _flow() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_h2.flow", _make_flow].get_or_create_ptr()
    except:
        abort("no upstream")


@no_inline
def _late() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_h2.late", _make_late].get_or_create_ptr()
    except:
        abort("no upstream")


@no_inline
def _clock() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_h2.clock", _make_clock].get_or_create_ptr()
    except:
        abort("no upstream")


@no_inline
def _many() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_h2.many", _make_many].get_or_create_ptr()
    except:
        abort("no upstream")


@no_inline
def _group() -> Pointer[Upstreams, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_h2.group", _make_group].get_or_create_ptr()
    except:
        abort("no upstream")


__async def forward(req: Request, res: Response) -> Int:
    return __await _main()[].forward(req, res)


__async def forward_flow(req: Request, res: Response) -> Int:
    return __await _flow()[].forward(req, res)


@no_inline
def soon() -> Int:
    return now_ns() + 200_000_000


__async def forward_late(req: Request, res: Response) -> Int:
    return __await _late()[].forward(req, res, soon())


@no_inline
def clock_worker() -> Int:
    return _h2x_worker(_clock()[]._shared)


__async def forward_clock(req: Request, res: Response) -> Int:
    """As `forward` with no deadline given, but the head is due 300 ms
    after the request's body has gone where `forward` allows 30 s."""
    var w = clock_worker()
    var relayed = __await relay_h2(_h2x_begin(w, req), req, res, 400, -1, 300_000_000)
    return _h2x_done(w, relayed)


__async def forward_due(req: Request, res: Response) -> Int:
    return __await _clock()[].forward(req, res, soon())


__async def forward_idle(req: Request, res: Response) -> Int:
    return __await _clock()[].forward(req, res)


__async def forward_many(req: Request, res: Response) -> Int:
    return __await _many()[].forward(req, res)


__async def forward_group(req: Request, res: Response) -> Int:
    return __await _group()[].forward(req, res)


def conns(req: Request, res: Response):
    """This worker's connections to the upstream."""
    res.text(String(_main()[].connections()))


def conns_many(req: Request, res: Response):
    res.text(String(_many()[].connections()))


def front_routes() -> Router:
    var r = Router()
    r.get("/conns", conns)
    r.fallback[forward]()
    return r^


def front_flow() -> Router:
    var r = Router()
    r.fallback[forward_flow]()
    return r^


def front_late() -> Router:
    var r = Router()
    r.fallback[forward_late]()
    return r^


def front_clock() -> Router:
    var r = Router()
    r.fallback[forward_clock]()
    return r^


def front_due() -> Router:
    var r = Router()
    r.fallback[forward_due]()
    return r^


def front_idle() -> Router:
    var r = Router()
    r.fallback[forward_idle]()
    return r^


def front_many() -> Router:
    var r = Router()
    r.get("/conns", conns_many)
    r.fallback[forward_many]()
    return r^


def front_group() -> Router:
    var r = Router()
    r.fallback[forward_group]()
    return r^


# ------------------------------------------------------- the HTTP/2 client


@no_inline
def pool_for(port: Int) -> Int:
    return h2_pool_new(H2Origin("127.0.0.1", port))


@no_inline
def fields_for(method: StringSpan, port: Int, path: StringSpan) -> H2Fields:
    var f = H2Fields()
    f.add(":method", method)
    f.add(":scheme", "http")
    f.add(":authority", String("127.0.0.1:", port))
    f.add(":path", path)
    f.add("te", "trailers")
    f.add("x-tag", "kept")
    f.add("x-forwarded-for", "203.0.113.9")
    return f^


@no_inline
def get(pool: Int, port: Int, path: StringSpan, method: StringSpan = "GET") -> Int:
    return h2_request(pool, fields_for(method, port, path))


@no_inline
def post(pool: Int, port: Int, path: StringSpan, body: StringSpan, end: Bool = True) -> Int:
    return h2_request(pool, fields_for("POST", port, path), Int(body.unsafe_ptr()), body.byte_length(), end)


@no_inline
def note(dest: Int, var text: String):
    Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=dest)[].append(text^)


comptime _Bytes = Pointer[List[UInt8], MutUntrackedOrigin]


@no_inline
def bytes_new() -> Int:
    var p = unsafe_alloc[List[UInt8]](1)
    p.unsafe_write(List[UInt8]())
    return Int(p)


@no_inline
def bytes_text(acc: Int) -> String:
    """What was gathered, and the list let go."""
    var p = _Bytes(unsafe_from_address=acc)
    var text = String(StringSlice(unsafe_from_utf8=Span(p[])))
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[List[UInt8]].single()))
    return text^


@no_inline
def gather(s: Int, acc: Int):
    var piece = Span[UInt8, ImmUntrackedOrigin](
        unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=h2_piece(s)), length=h2_piece_len(s)
    )
    _Bytes(unsafe_from_address=acc)[].extend(piece)


@no_inline
def in_five() -> Int:
    return now_ns() + 5_000_000_000


@always_inline
__async def read_whole(s: Int, acc: Int) -> Int:
    """The head, then the body into the list at `acc`: 0 for a whole
    response, or what the wait that failed gave."""
    var code = __await H2Wait(s, H2_HEAD, in_five())
    var n = 1 if code == 0 else code
    while n > 0:
        n = __await H2Wait(s, H2_NEXT, in_five())
        if n > 0:
            gather(s, acc)
    return n


@no_inline
def said(s: Int, n: Int, acc: Int, field: StringSpan = "content-type", trailer: StringSpan = "", trailer2: StringSpan = "") -> String:
    """`CODE STATUS LENGTH FIELD BODY [TRAILER [TRAILER]]`, and the stream
    let go."""
    var text = String(n, " ", h2_status(s), " ", h2_length(s), " ", h2_head(s)[].get(field), " ", bytes_text(acc))
    if trailer.byte_length() > 0:
        text += String(" ", h2_trailers(s)[].get(trailer))
    if trailer2.byte_length() > 0:
        text += String(" ", h2_trailers(s)[].get(trailer2))
    h2_release(s)
    return text^


# ------------------------------------------------- the HTTP/1.1 client's side


@no_inline
def make_client() -> Client:
    try:
        return Client(ClientTlsConfig(), capacity=16, per_origin=4)
    except e:
        abort(String(e))


@no_inline
def make(port: Int, path: StringSpan, method: StaticString = "GET", body: StaticString = "") -> OutRequest:
    try:
        var r = OutRequest(String("http://127.0.0.1:", port, path), method, body)
        r.header("X-Tag", "kept")
        return r^
    except e:
        abort(String(e))


@no_inline
def whole(var o: TaskOutcome[OutResponse], field: StringSpan = "x-seen") -> String:
    """`STATUS|BODY LENGTH|FIELD`, or the failure."""
    if not o.is_success():
        return String("failed ", o.error.code, ": ", o.error.message)
    var r = o.take_value()
    var value = String()
    for h in r.headers:
        if h.name == field:
            value = String(StringSlice(unsafe_from_utf8=Span(h.value)))
    return String(r.status, "|", len(r.body), "|", value)


@no_inline
def whole_text(var o: TaskOutcome[OutResponse]) -> String:
    """`STATUS|BODY`, or the failure."""
    if not o.is_success():
        return String("failed ", o.error.code, ": ", o.error.message)
    var r = o.take_value()
    return String(r.status, "|", StringSlice(unsafe_from_utf8=Span(r.body)))


@no_inline
def began(var o: TaskOutcome[Upload], dest: Int) -> Upload:
    if o.is_success():
        return o.take_value()
    note(dest, String("failed ", o.error.code, ": ", o.error.message))
    return Upload(0)


# --------------------------------------------------------------- the tests

comptime PIECE = 65536
comptime PIECES = 64


@no_inline
def send_piece(s: Int, i: Int):
    var p = List[UInt8](length=PIECE, fill=UInt8(i % 251))
    h2_send(s, Int(p.unsafe_ptr()), len(p), i == PIECES - 1)
    _ = p^


@no_inline
def sent_note(tally: Int, code: Int):
    if code != 0:
        Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=tally)[][3] += 1


__async def upload(s: Int, tally: Int) -> Int:
    """The request's body, a piece at a time, each waited for."""
    var i = 0
    while i < PIECES:
        send_piece(s, i)
        var code = __await H2Wait(s, H2_SENT, in_five())
        sent_note(tally, code)
        i += 1
    h2_release(s)
    return 0


@no_inline
def start_upload(s: Int, tally: Int):
    h2_hold(s)
    spawn(upload(s, tally)).detach()


@no_inline
def check_piece(s: Int, tally: Int):
    """Each byte is the one its place in the body says."""
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=tally)
    var p = h2_piece(s)
    for i in range(h2_piece_len(s)):
        var at = counts[][0] + i
        if Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p + i)[]) != (at // PIECE) % 251:
            counts[][1] += 1
    counts[][0] += h2_piece_len(s)
    counts[][2] += 1


__async def through(port: Int, tally: Int, dest: Int) -> Int:
    var pool = pool_for(port)
    var s0 = get(pool, port, "/hello")
    var a0 = bytes_new()
    var n0 = __await read_whole(s0, a0)
    note(dest, said(s0, n0, a0, "x-seen"))  # 0
    var s1 = post(pool, port, "/echo", "a body sent with the request")
    var a1 = bytes_new()
    var n1 = __await read_whole(s1, a1)
    note(dest, said(s1, n1, a1, "content-type", "x-count", "x-how"))  # 1
    var s2 = post(pool, port, "/status", "")
    var a2 = bytes_new()
    var n2 = __await read_whole(s2, a2)
    note(dest, said(s2, n2, a2, "content-type", "grpc-status", "grpc-message"))  # 2
    var s3 = get(pool, port, "/hello", "HEAD")
    var a3 = bytes_new()
    var n3 = __await read_whole(s3, a3)
    note(dest, said(s3, n3, a3))  # 3
    # 4 MiB up while its echo comes down.
    var s4 = post(pool, port, "/echo", "", False)
    start_upload(s4, tally)
    var c4 = __await H2Wait(s4, H2_HEAD, in_five())
    var n4 = 1 if c4 == 0 else c4
    while n4 > 0:
        n4 = __await H2Wait(s4, H2_NEXT, in_five())
        if n4 > 0:
            check_piece(s4, tally)
    note(dest, String(n4, " ", h2_status(s4), " ", h2_trailers(s4)[].get("x-count"), why(s4, tally)))  # 4
    h2_release(s4)
    # An upstream that resets the stream part way.
    var s5 = get(pool, port, "/cut")
    var a5 = bytes_new()
    var n5 = __await read_whole(s5, a5)
    _ = bytes_text(a5)  # (what the upstream sent before its reset may or may not have come)
    note(dest, String(n5 == H2_FAILED, " ", h2_code(s5) == ERR_H2_RESET, " ", h2_status(s5)))  # 5
    h2_release(s5)
    # One that stops sending: cut at the idle limit (400 ms here).
    var s6 = get(pool, port, "/stall")
    var a6 = bytes_new()
    var began = now_ns()
    var n6 = __await read_whole(s6, a6)
    note(dest, String(n6 == H2_FAILED, " ", bytes_text(a6), " ", now_ns() - began < 2_000_000_000))  # 6
    h2_release(s6)
    h2_pool_close(pool)
    h2_pool_release(pool)
    # Asked over HTTP/1.1.
    var client = make_client()
    var hello_req = make(port, "/hello")
    var o7 = __await client.request(hello_req)
    note(dest, whole(o7^))  # 7
    var echo_req = make(port, "/echo", "POST", "from an HTTP/1.1 client")
    var o8 = __await client.request(echo_req)
    note(dest, whole(o8^, "transfer-encoding"))  # 8
    var block = String("0123456789abcdef") * 4096  # 64 KiB
    var data = Int(block.unsafe_ptr())
    var size = block.byte_length()
    # (Counted, not echoed: this client reads nothing until it has written
    # everything, and an echo it doesn't read would in time hold up its own
    # writes.)
    var chunked_req = make(port, "/count", "POST")
    var o9 = __await client.send(chunked_req)
    var up = began_upload(o9^, dest)
    var k = 0
    var w = 0
    while k < 48 and w == 0:
        w = __await up.write_bytes(data, size)
        k += 1
    var done = __await up.finish()
    note(dest, whole_text(done^))  # 9
    _ = block^
    var conns_req = make(port, "/conns")
    var o10 = __await client.request(conns_req)
    note(dest, whole(o10^))  # 10
    return 0


@no_inline
def why(s: Int, tally: Int) -> String:
    """Nothing for a stream that didn't fail; else why, and how far it got."""
    if h2_code(s) == 0:
        return String()
    from mojo_http.client.h2 import h2_message, h2_reset_code

    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=tally)
    return String(" [", h2_code(s), " ", h2_message(s), " reset ", h2_reset_code(s), "; got ", counts[][0], " in ", counts[][2], ", sends failed ", counts[][3], "]")


@no_inline
def began_upload(var o: TaskOutcome[Upload], dest: Int) -> Upload:
    return began(o^, dest)


def test_requests_through_an_http2_upstream() raises:
    var back = start_back()
    var front = HttpServer.start(front_routes(), "127.0.0.1", 0, workers=1)
    var tally = List[Int](length=4, fill=0)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(through(front.port(), Int(Pointer(to=tally)), Int(Pointer(to=out))))
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    back.stop()
    _ = back.join()
    while len(out) < 11:
        out.append("missing")
    assert_equal(out[0], "0 200 5 h2|203.0.113.9, 127.0.0.1|trailers|kept hello")
    assert_equal(out[1], "0 200 -1  a body sent with the request 28 |h2")  # (this client declared no length)
    assert_equal(out[2], "0 200 -1 application/grpc  5 not here")
    assert_equal(out[3], "0 200 5 text/plain ")
    assert_equal(out[4], "0 200 4194304")
    assert_equal(tally[0], 4194304)
    assert_equal(tally[1], 0)
    assert_equal(tally[3], 0)
    assert_equal(out[5], "False False 502")  # broken off before any of it came: a 502, whole
    assert_equal(out[6], "True s0; True")
    assert_equal(out[7], "200|5|h2|127.0.0.1||kept")
    assert_equal(out[8], "200|23|chunked")
    assert_equal(out[9], String("200|", 48 * 65536, "|||h2"))  # every byte, as a stream with no length
    assert_equal(out[10], "200|1|")


# ------------------------------------------------- holding back, and leaving


__async def flows(port: Int, dest: Int) -> Int:
    """The reader stops: so does the upstream. The reader goes on: so does
    it. The reader leaves: the upstream's handler is told. And a request
    still waiting for its response when its client leaves."""
    var pool = pool_for(port)
    var s = get(pool, port, "/flood")
    var code = __await H2Wait(s, H2_HEAD, in_five())
    var first = __await H2Wait(s, H2_NEXT, in_five())
    _ = __await sleep_ms(300)
    var sent = count(0)
    _ = __await sleep_ms(300)
    var later = count(0)
    # Two windows and their buffers between: far short of 256 MiB.
    note(dest, String(code, " ", first > 0, " ", sent > 0, " ", sent == later, " ", sent < 256))  # 0
    var i = 0
    var n = 1
    while i < 400 and n > 0:
        n = __await H2Wait(s, H2_NEXT, in_five())
        i += 1
    _ = __await sleep_ms(50)
    note(dest, String(count(0) > later))  # 1: moving again
    h2_release(s)
    var waited = 0
    while count(1) == 0 and waited < 150:
        _ = __await sleep_ms(20)
        waited += 1
    note(dest, String(count(1), " ", count(0) < 4096))  # 2: the sender ended early
    var s2 = get(pool, port, "/slow")
    var c2 = __await H2Wait(s2, H2_HEAD, now_ns() + 150_000_000)
    h2_release(s2)
    waited = 0
    while count(2) == 0 and waited < 150:
        _ = __await sleep_ms(20)
        waited += 1
    note(dest, String(c2 != 0, " ", count(2)))  # 3: the waiting handler was stopped
    h2_pool_close(pool)
    h2_pool_release(pool)
    return 0


def test_a_slow_reader_holds_the_upstream_back_and_leaving_stops_it() raises:
    var back = start_back()
    var front = HttpServer.start(front_flow(), "127.0.0.1", 0, workers=1)
    for i in range(8):
        counts()[][i] = 0
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(flows(front.port(), Int(Pointer(to=out))))
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    back.stop()
    _ = back.join()
    while len(out) < 4:
        out.append("missing")
    assert_equal(out[0], "0 True True True True")
    assert_equal(out[1], "True")
    assert_equal(out[2], "1 True")
    assert_equal(out[3], "True 1")


# ------------------------- a body carried up by another task, then leaving


def _make_left() -> Upstream:
    try:
        return Upstream(String("http://127.0.0.1:", _ports()[].back), max_conns=4, http2=True)
    except e:
        abort(String(e))


@no_inline
def _left() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_h2.left", _make_left].get_or_create_ptr()
    except:
        abort("no upstream")


__async def forward_left(req: Request, res: Response) -> Int:
    return __await _left()[].forward(req, res)


def front_left() -> Router:
    var r = Router()
    r.fallback[forward_left]()
    return r^


__async def post_then_leave(port: Int, dest: Int) -> Int:
    """An HTTP/1.1 POST whose body comes after its head, so that the task
    carrying it upstream reads its last byte, not the request's handler;
    then the client leaves. Whether the upstream's handler was stopped
    (its counter), within two seconds."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        note(dest, String("no connection"))
        return 0
    var head = String("POST /slow HTTP/1.1\r\nHost: t\r\nContent-Length: 5\r\n\r\n")
    _ = __await c.stream.write_all(Int(head.unsafe_ptr()), head.byte_length())
    _ = __await sleep_ms(100)
    var body = String("hello")
    _ = __await c.stream.write_all(Int(body.unsafe_ptr()), body.byte_length())
    _ = __await sleep_ms(100)
    c.stream.close()
    var waited = 0
    while count(2) == 0 and waited < 100:
        _ = __await sleep_ms(20)
        waited += 1
    note(dest, String(count(2), " ", waited < 100))
    _ = head^
    _ = body^
    return 0


def test_a_client_that_leaves_after_its_body_was_carried_up_stops_the_upstream() raises:
    """The socket's guard is for the connection's task, which runs the
    handler, whichever task read the body's last byte (here the proxy's
    pump): a client that leaves then cancels the handler, and with it the
    upstream's."""
    var back = start_back()
    var front = HttpServer.start(front_left(), "127.0.0.1", 0, workers=1)
    for i in range(8):
        counts()[][i] = 0
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(post_then_leave(front.port(), Int(Pointer(to=out))))
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    back.stop()
    _ = back.join()
    assert_equal(len(out), 1)
    assert_equal(out[0], "1 True")


# ------------------------------------------------------- late, and not there


__async def lates(port: Int, dest: Int) -> Int:
    var client = make_client()
    var slow_req = make(port, "/slow")
    var o0 = __await client.request(slow_req)
    note(dest, whole(o0^))  # 0
    var hello_req = make(port, "/hello")
    var o1 = __await client.request(hello_req)
    note(dest, whole(o1^))  # 1: the connection is as good as it was
    return 0


__async def gones(port: Int, dest: Int) -> Int:
    var client = make_client()
    var req = make(port, "/hello")
    var o0 = __await client.request(req)
    note(dest, whole(o0^))  # 0
    var o1 = __await client.request(req)
    note(dest, whole(o1^))  # 1
    return 0


def test_an_upstream_that_is_late_or_not_there() raises:
    var back = start_back()
    var late = HttpServer.start(front_late(), "127.0.0.1", 0, workers=1)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(lates(late.port(), Int(Pointer(to=out))))
    _ = rt^
    late.shutdown(2000)
    _ = late.join()
    back.stop()
    _ = back.join()
    # The same upstream, its server gone.
    var gone = HttpServer.start(front_late(), "127.0.0.1", 0, workers=1)
    var out2 = List[String]()
    var rt2 = Runtime()
    _ = rt2.block_on(gones(gone.port(), Int(Pointer(to=out2))))
    _ = rt2^
    gone.shutdown(2000)
    _ = gone.join()
    while len(out) < 2:
        out.append("missing")
    while len(out2) < 2:
        out2.append("missing")
    assert_equal(out[0], "504|20|")
    assert_equal(out[1], "200|5|h2|127.0.0.1||kept")
    assert_equal(out2[0], "502|16|")
    assert_equal(out2[1], "502|16|")


# ------------------------------------------------------------ the two clocks


@no_inline
def send_small(s: Int, last: Bool):
    var p = List[UInt8](length=1024, fill=UInt8(120))
    h2_send(s, Int(p.unsafe_ptr()), len(p), last)
    _ = p^


__async def trickle(s: Int, pieces: Int, gap_ms: Int) -> Int:
    """A kilobyte of the request's body every `gap_ms`, until it has all
    gone or the stream takes no more."""
    var i = 0
    while i < pieces:
        _ = __await sleep_ms(gap_ms)
        send_small(s, i == pieces - 1)
        var code = __await H2Wait(s, H2_SENT, in_five())
        i = i + 1 if code == 0 else pieces
    h2_release(s)
    bump(5)
    return 0


@no_inline
def start_trickle(s: Int, pieces: Int, gap_ms: Int):
    h2_hold(s)
    spawn(trickle(s, pieces, gap_ms)).detach()


@no_inline
def ms_since(began: Int) -> Int:
    return (now_ns() - began) // 1_000_000


__async def clocks(clock_port: Int, late_port: Int, main_port: Int, dest: Int) -> Int:
    # No deadline given: the head is due 300 ms after the body has gone,
    # and the body takes three times that.
    var pool = pool_for(clock_port)
    var s0 = post(pool, clock_port, "/count", "", False)
    start_trickle(s0, 6, 150)
    var a0 = bytes_new()
    var n0 = __await read_whole(s0, a0)
    note(dest, said(s0, n0, a0))  # 0
    # The body gone, and no head 300 ms after: a 504 then.
    var began = now_ns()
    var s1 = post(pool, clock_port, "/slow", "", False)
    start_trickle(s1, 4, 150)
    var a1 = bytes_new()
    _ = __await read_whole(s1, a1)
    var took = ms_since(began)
    note(dest, String(h2_status(s1), " ", bytes_text(a1), took >= 850, " ", took < 2500))  # 1
    h2_release(s1)
    # A deadline given (200 ms here) is kept to the moment, the body still
    # going up or not.
    var pool2 = pool_for(late_port)
    began = now_ns()
    var s2 = post(pool2, late_port, "/count", "", False)
    start_trickle(s2, 6, 150)
    var a2 = bytes_new()
    _ = __await read_whole(s2, a2)
    took = ms_since(began)
    note(dest, String(h2_status(s2), " ", bytes_text(a2), took < 700))  # 2
    h2_release(s2)
    # A response with nothing to say for three idle limits (400 ms each)
    # while its request's body is still going up.
    var pool3 = pool_for(main_port)
    var s3 = post(pool3, main_port, "/quiet", "", False)
    start_trickle(s3, 8, 150)
    var a3 = bytes_new()
    var n3 = __await read_whole(s3, a3)
    note(dest, String(n3, " ", h2_status(s3), " ", bytes_text(a3)))  # 3
    h2_release(s3)
    var waited = 0
    while count(5) < 4 and waited < 150:
        _ = __await sleep_ms(20)
        waited += 1
    note(dest, String(count(5)))  # 4: every upload's task is done
    h2_pool_close(pool)
    h2_pool_release(pool)
    h2_pool_close(pool2)
    h2_pool_release(pool2)
    h2_pool_close(pool3)
    h2_pool_release(pool3)
    return 0


def test_the_head_is_due_after_the_body_and_a_quiet_response_is_waited_for() raises:
    var back = start_back()
    var clock = HttpServer.start(front_clock(), "127.0.0.1", 0, workers=1)
    var late = HttpServer.start(front_due(), "127.0.0.1", 0, workers=1)
    var front = HttpServer.start(front_idle(), "127.0.0.1", 0, workers=1)
    for i in range(8):
        counts()[][i] = 0
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(clocks(clock.port(), late.port(), front.port(), Int(Pointer(to=out))))
    _ = rt^
    clock.shutdown(2000)
    _ = clock.join()
    late.shutdown(2000)
    _ = late.join()
    front.shutdown(2000)
    _ = front.join()
    back.stop()
    _ = back.join()
    while len(out) < 5:
        out.append("missing")
    assert_equal(out[0], "0 200 9  6144|||h2")
    assert_equal(out[1], "504 504 Gateway Timeout\nTrue True")
    assert_equal(out[2], "504 504 Gateway Timeout\nTrue")
    assert_equal(out[3], "0 200 q0;8192")
    assert_equal(out[4], "4")


# ----------------------------------------------------------- many at once


@no_inline
def one_done(s: Int, n: Int, acc: Int, tally: Int):
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=tally)
    var ok = n == 0 and h2_status(s) == 200 and bytes_text(acc) == "hello"
    h2_release(s)
    counts[][0 if ok else 1] += 1


__async def one(pool: Int, port: Int, tally: Int) -> Int:
    var s = get(pool, port, "/hello")
    var acc = bytes_new()
    var n = __await read_whole(s, acc)
    one_done(s, n, acc, tally)
    return 0


@no_inline
def spawn_many(pool: Int, port: Int, n: Int, tally: Int):
    for _ in range(n):
        spawn(one(pool, port, tally)).detach()


@no_inline
def finished(tally: Int) -> Int:
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=tally)
    return counts[][0] + counts[][1]


__async def many(port: Int, n: Int, tally: Int, dest: Int) -> Int:
    var pool = pool_for(port)
    spawn_many(pool, port, n, tally)
    while finished(tally) < n:
        _ = __await sleep_ms(1)
    var s = get(pool, port, "/conns")
    var acc = bytes_new()
    var code = __await read_whole(s, acc)
    note(dest, String(code, " ", bytes_text(acc)))
    h2_release(s)
    h2_pool_close(pool)
    h2_pool_release(pool)
    return 0


def test_many_at_once() raises:
    var back = start_back()
    var front = HttpServer.start(front_many(), "127.0.0.1", 0, workers=1)
    var tally = List[Int](length=4, fill=0)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(many(front.port(), 300, Int(Pointer(to=tally)), Int(Pointer(to=out))))
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    back.stop()
    _ = back.join()
    assert_equal(tally[0], 300)
    assert_equal(tally[1], 0)
    assert_equal(len(out), 1)
    # Each connection carries what its server allows at once (100 here):
    # more of them than one, no more than the upstream's `max_conns`.
    assert_true(out[0] == "0 1" or out[0] == "0 2" or out[0] == "0 3" or out[0] == "0 4", out[0])


# ------------------------------------------------------------------ a group


__async def grouped(port: Int, dest: Int) -> Int:
    var client = make_client()
    var req = make(port, "/hello")
    var ok = 0
    var i = 0
    while i < 20:
        var o = __await client.request(req)
        ok += group_ok(o^)
        i += 1
    note(dest, String(ok))
    return 0


@no_inline
def group_ok(var o: TaskOutcome[OutResponse]) -> Int:
    return 1 if whole(o^) == "200|5|h2|127.0.0.1||kept" else 0


def test_a_group_with_a_member_gone() raises:
    var back = start_back()
    _ports()[].gone = closed_port()
    var front = HttpServer.start(front_group(), "127.0.0.1", 0, workers=1)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(grouped(front.port(), Int(Pointer(to=out))))
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    back.stop()
    _ = back.join()
    assert_equal(len(out), 1)
    # The member that is gone answers its first request with a 502 and is
    # passed over from then on.
    assert_true(out[0] == "19" or out[0] == "20", out[0])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
