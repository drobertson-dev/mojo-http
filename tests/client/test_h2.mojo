# The HTTP/2 client (mojo_http/client/h2.mojo) against this server: a
# request and its response, a body sent with the request, a response
# with none, trailers; 300 requests at once on one connection, and over
# several; a body sent in pieces by one task while another reads it
# coming back; a reader that stops, which stops the sender, and goes on;
# a deadline, and the handler stopped when the stream is let go; a stream
# the server resets; an origin that isn't there, and one that doesn't
# speak HTTP/2; a header block over a frame's size; a server that says
# GOAWAY; and the same over TLS, agreed by ALPN.

from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort
from std.pathlib import Path
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.client.h2 import (
    ERR_H2_CONNECT,
    ERR_H2_REFUSED,
    ERR_H2_RESET,
    H2_FAILED,
    H2_HEAD,
    H2_NEXT,
    H2_OWN,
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
    h2_pool_conns,
    h2_pool_new,
    h2_pool_release,
    h2_release,
    h2_request,
    h2_request_take,
    h2_send,
    h2_set_due,
    h2_status,
    h2_trailers,
)
from mojo_http.http import HttpServer, Request as ServerRequest, Response as ServerResponse, Router, ServerConfig
from mojo_http.runtime import Runtime, now_ns, sleep_ms, spawn
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT
from mojo_http.tls.x509 import TrustStore


# ------------------------------------------------------------ server side


@no_inline
def bump(at: Int, slot: Int):
    """Count at an address the request named (this process's own)."""
    if at != 0:
        Pointer[Int, MutUntrackedOrigin](unsafe_from_address=at + 8 * slot)[] += 1


@no_inline
def count(at: Int, slot: Int) -> Int:
    return Pointer[Int, MutUntrackedOrigin](unsafe_from_address=at + 8 * slot)[]


def hello(req: ServerRequest, res: ServerResponse):
    res.header("Content-Type", "text/plain")
    res.header("X-Seen", String(req.header("x-long").byte_length(), " ", "h2" if req.is_http2() else "h1"))
    res.text("hello")


def empty(req: ServerRequest, res: ServerResponse):
    res.status(204)
    res.header("X-Why", "nothing to say")


@no_inline
def echoed(res: ServerResponse, total: Int):
    res.trailer("x-count", String(total))


__async def echo(req: ServerRequest, res: ServerResponse) -> Int:
    """The body back as it comes, then how much there was, as a trailer."""
    var total = 0
    while True:
        var n = __await req.read()
        if n < 0:
            return 1
        if n == 0:
            echoed(res, total)
            return 0
        total += n
        if __await res.send_bytes(req.chunk_bytes()) != 0:
            return 1


__async def flood(req: ServerRequest, res: ServerResponse) -> Int:
    """256 MiB, 64 KiB at a time, counting each piece sent (slot 0) and
    the client going away (slot 1)."""
    var at = req.query_int("at")
    var piece = String("x") * 65536
    var data = Int(piece.unsafe_ptr())
    var n = piece.byte_length()
    var i = 0
    while i < 4096:
        if __await res.send_bytes(data, n) != 0:
            bump(at, 1)
            break
        bump(at, 0)
        i += 1
    _ = piece^
    return 0


__async def slow(req: ServerRequest, res: ServerResponse) -> Int:
    """Nothing for five seconds, unless its client goes first (slot 1)."""
    var at = req.query_int("at")
    var i = 0
    while i < 100:
        _ = __await sleep_ms(50)
        if req.context().cancelled():
            bump(at, 1)
            return 1
        i += 1
    res.text("at last")
    return 0


__async def drip(req: ServerRequest, res: ServerResponse) -> Int:
    """Eight pieces, one every 50 ms."""
    var i = 0
    while i < 8:
        if __await res.send(String("d", i, ";")) != 0:
            return 1
        _ = __await sleep_ms(50)
        i += 1
    return 0


__async def cut(req: ServerRequest, res: ServerResponse) -> Int:
    """Short of the length it declared: the server resets the stream."""
    res.content_length(1000)
    _ = __await res.send("only this much")
    return 0


def routes() -> Router:
    var r = Router()
    r.get("/hello", hello)
    r.get("/empty", empty)
    r.post[echo]("/echo")
    r.get[flood]("/flood")
    r.get[slow]("/slow")
    r.get[drip]("/drip")
    r.get[cut]("/cut")
    return r^


def start(h2: Bool = True) raises -> HttpServer:
    var config = ServerConfig.default()
    config.h2 = h2
    config.max_head = 65536
    return HttpServer.start(routes(), "127.0.0.1", 0, workers=1, config=config)


comptime DATA = "tests/client/data/"


def start_tls() raises -> HttpServer:
    var cert = Path(String(DATA, "server_cert.pem")).read_text()
    var key = Path(String(DATA, "server_key.pem")).read_text()
    return HttpServer.start_tls(routes(), "127.0.0.1", 0, cert, key, workers=1)


# ------------------------------------------------------------ client side


@no_inline
def pool_for(port: Int, max_conns: Int = 8, trust: Int = 0) -> Int:
    var origin = H2Origin("localhost" if trust != 0 else "127.0.0.1", port, trust != 0, trust)
    origin.max_conns = max_conns
    return h2_pool_new(origin)


@no_inline
def fields_for(method: StringSpan, port: Int, path: StringSpan) -> H2Fields:
    var f = H2Fields()
    f.add(":method", method)
    f.add(":scheme", "http")
    f.add(":authority", String("127.0.0.1:", port))
    f.add(":path", path)
    return f^


@no_inline
def get(pool: Int, port: Int, path: StringSpan, method: StringSpan = "GET") -> Int:
    return h2_request(pool, fields_for(method, port, path))


@no_inline
def get_long(pool: Int, port: Int, n: Int) -> Int:
    """A request whose fields don't fit a frame."""
    var f = fields_for("GET", port, "/hello")
    f.add("X-Long", String("v") * n)
    return h2_request(pool, f)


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
def said(s: Int, n: Int, acc: Int, field: StringSpan = "content-type", trailer: StringSpan = "") -> String:
    """`CODE STATUS LENGTH FIELD BODY [TRAILER]`, and the stream let go."""
    var text = String(n, " ", h2_status(s), " ", h2_length(s), " ", h2_head(s)[].get(field), " ", bytes_text(acc))
    if trailer.byte_length() > 0:
        text += String(" ", h2_trailers(s)[].get(trailer))
    h2_release(s)
    return text^


__async def basics(port: Int, dest: Int) -> Int:
    var pool = pool_for(port)
    var s0 = get(pool, port, "/hello")
    var a0 = bytes_new()
    var n0 = __await read_whole(s0, a0)
    note(dest, said(s0, n0, a0))  # 0
    var s1 = post(pool, port, "/echo", "a body sent with the request")
    var a1 = bytes_new()
    var n1 = __await read_whole(s1, a1)
    note(dest, said(s1, n1, a1, "content-type", "x-count"))  # 1
    var s2 = get(pool, port, "/empty")
    var a2 = bytes_new()
    var n2 = __await read_whole(s2, a2)
    note(dest, said(s2, n2, a2, "x-why"))  # 2
    var s3 = get(pool, port, "/missing")
    var a3 = bytes_new()
    var n3 = __await read_whole(s3, a3)
    note(dest, String(n3, " ", h2_status(s3)))  # 3
    _ = bytes_text(a3)
    h2_release(s3)
    var s4 = get(pool, port, "/hello", "HEAD")
    var a4 = bytes_new()
    var n4 = __await read_whole(s4, a4)
    note(dest, said(s4, n4, a4))  # 4
    var s5 = get_long(pool, port, 40000)
    var a5 = bytes_new()
    var n5 = __await read_whole(s5, a5)
    note(dest, said(s5, n5, a5, "x-seen"))  # 5
    note(dest, String(h2_pool_conns(pool)))  # 6
    h2_pool_close(pool)
    h2_pool_release(pool)
    return 0


def test_requests_and_responses() raises:
    var server = start()
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(basics(server.port(), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    assert_equal(len(out), 7)
    assert_equal(out[0], "0 200 5 text/plain hello")
    assert_equal(out[1], "0 200 -1  a body sent with the request 28")
    assert_equal(out[2], "0 204 -1 nothing to say ")
    assert_equal(out[3], "0 404")
    assert_equal(out[4], "0 200 5 text/plain ")
    assert_equal(out[5], "0 200 5 40000 h2 hello")
    assert_equal(out[6], "1")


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
def spawn_many(pool: Int, port: Int, count: Int, tally: Int):
    for _ in range(count):
        spawn(one(pool, port, tally)).detach()


@no_inline
def finished(tally: Int) -> Int:
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=tally)
    return counts[][0] + counts[][1]


@no_inline
def high_water(pool: Int, tally: Int):
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=tally)
    counts[][3] = max(counts[][3], h2_pool_conns(pool))


__async def many(port: Int, count: Int, max_conns: Int, tally: Int) -> Int:
    var pool = pool_for(port, max_conns)
    spawn_many(pool, port, count, tally)
    while finished(tally) < count:
        high_water(pool, tally)
        _ = __await sleep_ms(1)
    high_water(pool, tally)  # (idle connections stay)
    h2_pool_close(pool)
    h2_pool_release(pool)
    return 0


def test_many_at_once() raises:
    var server = start()
    # One connection: past what the server allows at once, the rest wait their turn.
    var one_conn = List[Int](length=4, fill=0)
    var rt = Runtime()
    _ = rt.block_on(many(server.port(), 300, 1, Int(Pointer(to=one_conn))))
    _ = rt^
    assert_equal(one_conn[0], 300)
    assert_equal(one_conn[1], 0)
    assert_equal(one_conn[3], 1)
    # Several: another connection opens once each carries all it may.
    var several = List[Int](length=4, fill=0)
    var rt2 = Runtime()
    _ = rt2.block_on(many(server.port(), 300, 4, Int(Pointer(to=several))))
    _ = rt2^
    server.stop()
    _ = server.join()
    assert_equal(several[0], 300)
    assert_equal(several[1], 0)
    assert_true(several[3] >= 2 and several[3] <= 4)


# -------------------------------------------------- both ways at the same time

comptime PIECE = 65536
comptime PIECES = 64


@no_inline
def piece_of(i: Int) -> List[UInt8]:
    return List[UInt8](length=PIECE, fill=UInt8(i % 251))


@no_inline
def send_piece(s: Int, i: Int):
    var p = piece_of(i)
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


__async def both_ways(port: Int, tally: Int, dest: Int) -> Int:
    var pool = pool_for(port)
    var s = post(pool, port, "/echo", "", False)
    start_upload(s, tally)
    var code = __await H2Wait(s, H2_HEAD, in_five())
    var n = 1 if code == 0 else code
    while n > 0:
        n = __await H2Wait(s, H2_NEXT, in_five())
        if n > 0:
            check_piece(s, tally)
    note(dest, String(n, " ", h2_status(s), " ", h2_trailers(s)[].get("x-count")))
    h2_release(s)
    h2_pool_close(pool)
    h2_pool_release(pool)
    return 0


def test_a_body_sent_while_its_echo_is_read() raises:
    var server = start()
    var tally = List[Int](length=4, fill=0)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(both_ways(server.port(), Int(Pointer(to=tally)), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    assert_equal(len(out), 1)
    assert_equal(out[0], "0 200 4194304")
    assert_equal(tally[0], 4194304)  # all of it came back
    assert_equal(tally[1], 0)  # every byte in its place
    assert_true(tally[2] > 1)  # in pieces
    assert_equal(tally[3], 0)  # every send went


# ------------------------------------------------------------ backpressure


__async def held_back(port: Int, at: Int, dest: Int) -> Int:
    """The reader stops: so does the sender, within the stream's window.
    The reader goes on: so does the sender. The reader lets go: the sender
    is told."""
    var pool = pool_for(port)
    var s = get(pool, port, String("/flood?at=", at))
    var code = __await H2Wait(s, H2_HEAD, in_five())
    var first = __await H2Wait(s, H2_NEXT, in_five())
    _ = __await sleep_ms(300)
    var sent = count(at, 0)
    _ = __await sleep_ms(300)
    var later = count(at, 0)
    # A window of 256 KiB, and the server's own buffers: far short of 256 MiB.
    note(dest, String(code, " ", first > 0, " ", sent > 0, " ", sent == later, " ", sent < 64))  # 0
    var i = 0
    var n = 1
    while i < 200 and n > 0:
        n = __await H2Wait(s, H2_NEXT, in_five())
        i += 1
    _ = __await sleep_ms(50)
    note(dest, String(count(at, 0) > later))  # 1: moving again
    h2_release(s)
    var waited = 0
    while count(at, 1) == 0 and waited < 150:
        _ = __await sleep_ms(20)
        waited += 1
    note(dest, String(count(at, 1), " ", count(at, 0) < 4096))  # 2: the sender ended early
    h2_pool_close(pool)
    h2_pool_release(pool)
    return 0


def test_a_slow_reader_holds_the_sender_back() raises:
    var server = start()
    var counts = List[Int](length=4, fill=0)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(held_back(server.port(), Int(counts.unsafe_ptr()), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    assert_equal(len(out), 3)
    assert_equal(out[0], "0 True True True True")
    assert_equal(out[1], "True")
    assert_equal(out[2], "1 True")
    assert_true(counts[0] > 0)  # (and the list lives until here)


# -------------------------------------------------- deadlines, resets, ends


@no_inline
def why(s: Int) -> String:
    return String(h2_code(s))


__async def ends(port: Int, closed: Int, plain: Int, at: Int, dest: Int) -> Int:
    var pool = pool_for(port)
    # A head that doesn't come in time; letting go stops the handler.
    var s0 = get(pool, port, String("/slow?at=", at))
    var c0 = __await H2Wait(s0, H2_HEAD, now_ns() + 150_000_000)
    h2_release(s0)
    var waited = 0
    while count(at, 1) == 0 and waited < 100:
        _ = __await sleep_ms(20)
        waited += 1
    note(dest, String(c0 == ERR_TIMED_OUT, " ", count(at, 1)))  # 0
    # The connection is as good as it was.
    var s1 = get(pool, port, "/hello")
    var a1 = bytes_new()
    var n1 = __await read_whole(s1, a1)
    note(dest, String(said(s1, n1, a1), " ", h2_pool_conns(pool)))  # 1
    # A stream the server resets part way.
    var s2 = get(pool, port, "/cut")
    var a2 = bytes_new()
    var n2 = __await read_whole(s2, a2)
    _ = bytes_text(a2)  # (what was sent before the reset may or may not have come)
    note(dest, String(n2 == H2_FAILED, " ", h2_code(s2) == ERR_H2_RESET))  # 2
    h2_release(s2)
    # A piece's deadline passes; the stream goes on.
    var s3 = get(pool, port, "/drip")
    var c3 = __await H2Wait(s3, H2_HEAD, in_five())
    var p3 = __await H2Wait(s3, H2_NEXT, in_five())
    var t3 = __await H2Wait(s3, H2_NEXT, now_ns() + 10_000_000)
    var q3 = __await H2Wait(s3, H2_NEXT, in_five())
    note(dest, String(c3, " ", p3 > 0, " ", t3 == ERR_TIMED_OUT, " ", q3 > 0))  # 3
    h2_release(s3)
    h2_pool_close(pool)
    h2_pool_release(pool)
    # Nothing there.
    var gone = pool_for(closed)
    var s4 = get(gone, closed, "/hello")
    var c4 = __await H2Wait(s4, H2_HEAD, in_five())
    note(dest, String(c4 == H2_FAILED, " ", h2_code(s4) == ERR_H2_CONNECT))  # 4
    h2_release(s4)
    h2_pool_close(gone)
    h2_pool_release(gone)
    # A server that speaks HTTP/1.1 only.
    var old = pool_for(plain)
    var s5 = get(old, plain, "/hello")
    var c5 = __await H2Wait(s5, H2_HEAD, in_five())
    note(dest, String(c5 == H2_FAILED, " ", h2_code(s5) == ERR_H2_CONNECT))  # 5
    h2_release(s5)
    # A closed pool, for as long as it is held: one whose connection failed
    # and whose driver is gone, closed twice; and one never used.
    h2_pool_close(old)
    h2_pool_close(old)
    _ = __await sleep_ms(20)
    var s6 = get(old, plain, "/hello")
    var c6 = __await H2Wait(s6, H2_HEAD, in_five())
    note(dest, String(c6 == H2_FAILED, " ", h2_code(s6) == ERR_CLOSED))  # 6
    h2_release(s6)
    h2_pool_release(old)
    var unused = pool_for(port)
    h2_pool_close(unused)
    var s7 = get(unused, port, "/hello")
    var c7 = __await H2Wait(s7, H2_HEAD, in_five())
    note(dest, String(c7 == H2_FAILED, " ", h2_code(s7) == ERR_CLOSED))  # 7
    h2_release(s7)
    h2_pool_release(unused)
    return 0


def closed_port() raises -> Int:
    """A port nothing listens on: a server's, once it has stopped."""
    var s = start()
    var p = s.port()
    s.stop()
    _ = s.join()
    return p


def test_deadlines_resets_and_origins_that_dont_answer() raises:
    var server = start()
    var plain = start(False)
    var closed = closed_port()
    var counts = List[Int](length=4, fill=0)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(ends(server.port(), closed, plain.port(), Int(counts.unsafe_ptr()), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    plain.stop()
    _ = plain.join()
    assert_equal(len(out), 8)
    assert_equal(out[0], "True 1")
    assert_equal(out[1], "0 200 5 text/plain hello 1")
    assert_equal(out[2], "True True")
    assert_equal(out[3], "0 True True True")
    assert_equal(out[4], "True True")
    assert_equal(out[5], "True True")
    assert_equal(out[6], "True True")
    assert_equal(out[7], "True True")
    assert_equal(counts[1], 1)  # (and the list lives until here)


# ------------------------------- ended by its fields, a body taken, a deadline moved


@no_inline
def taken(pool: Int, port: Int, dest: Int) -> Int:
    """A request whose whole body is a list, handed over: how much of it
    the caller is left with."""
    var body = List[UInt8](length=70000, fill=UInt8(97))
    var s = h2_request_take(pool, fields_for("POST", port, "/echo"), body)
    note(dest, String(len(body)))
    return s


@no_inline
def taken_said(s: Int, n: Int, acc: Int) -> String:
    var text = String(n, " ", h2_status(s), " ", bytes_text(acc).byte_length(), " ", h2_trailers(s)[].get("x-count"))
    h2_release(s)
    return text^


__async def set_later(s: Int, after_ms: Int, due_ms: Int) -> Int:
    _ = __await sleep_ms(after_ms)
    h2_set_due(s, now_ns() + due_ms * 1_000_000)
    h2_release(s)
    return 0


@no_inline
def start_setter(s: Int, after_ms: Int, due_ms: Int):
    h2_hold(s)
    spawn(set_later(s, after_ms, due_ms)).detach()


__async def edges(port: Int, at: Int, dest: Int) -> Int:
    var pool = pool_for(port)
    # A request that ends with its fields: a wait for its end is over once
    # they have gone, not at its deadline.
    var first = now_ns()
    var s0 = get(pool, port, "/hello")
    var c0 = __await H2Wait(s0, H2_SENT, now_ns() + 2_000_000_000)
    var soon = now_ns() - first < 1_000_000_000
    var a0 = bytes_new()
    var n0 = __await read_whole(s0, a0)
    note(dest, String(c0, " ", soon, " ", said(s0, n0, a0)))  # 0
    # A body handed over rather than copied.
    var s1 = taken(pool, port, dest)  # 1
    var a1 = bytes_new()
    var n1 = __await read_whole(s1, a1)
    note(dest, taken_said(s1, n1, a1))  # 2
    # The stream's own deadline: none when the wait begins, set 200 ms in
    # for 150 ms on.
    var s2 = get(pool, port, String("/slow?at=", at))
    var began = now_ns()
    start_setter(s2, 200, 150)
    var c2 = __await H2Wait(s2, H2_HEAD, H2_OWN)
    var took = (now_ns() - began) // 1_000_000
    note(dest, String(c2 == ERR_TIMED_OUT, " ", took >= 300, " ", took < 2000))  # 3
    h2_release(s2)
    var waited = 0
    while count(at, 1) == 0 and waited < 100:
        _ = __await sleep_ms(20)
        waited += 1
    h2_pool_close(pool)
    h2_pool_release(pool)
    return 0


def test_a_request_ended_by_its_fields_a_body_taken_and_a_deadline_moved() raises:
    var server = start()
    var counts = List[Int](length=4, fill=0)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(edges(server.port(), Int(counts.unsafe_ptr()), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    while len(out) < 4:
        out.append("missing")
    assert_equal(out[0], "0 True 0 200 5 text/plain hello")
    assert_equal(out[1], "0")
    assert_equal(out[2], "0 200 70000 70000")
    assert_equal(out[3], "True True True")
    assert_equal(counts[1], 1)  # (the handler was stopped; and the list lives until here)


# ----------------------------------------------------------------- GOAWAY


@no_inline
def shut_down(server: Int):
    Pointer[HttpServer, MutUntrackedOrigin](unsafe_from_address=server)[].shutdown(5000)


__async def going_away(port: Int, server: Int, dest: Int) -> Int:
    """The server stops gracefully with a response under way: it finishes,
    and what is asked afterwards finds the origin gone."""
    var pool = pool_for(port)
    var s = get(pool, port, "/drip")
    var acc = bytes_new()
    var code = __await H2Wait(s, H2_HEAD, in_five())
    shut_down(server)
    var n = 1 if code == 0 else code
    while n > 0:
        n = __await H2Wait(s, H2_NEXT, in_five())
        if n > 0:
            gather(s, acc)
    note(dest, String(n, " ", bytes_text(acc)))  # 0
    h2_release(s)
    _ = __await sleep_ms(200)
    var s2 = get(pool, port, "/hello")
    var c2 = __await H2Wait(s2, H2_HEAD, in_five())
    note(dest, String(c2 == H2_FAILED, " ", h2_code(s2) == ERR_H2_CONNECT or h2_code(s2) == ERR_H2_REFUSED))  # 1
    h2_release(s2)
    h2_pool_close(pool)
    h2_pool_release(pool)
    return 0


def test_a_server_that_goes_away() raises:
    var server = start()
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(going_away(server.port(), Int(Pointer(to=server)), Int(Pointer(to=out))))
    _ = server.join()
    assert_equal(len(out), 2)
    assert_equal(out[0], "0 d0;d1;d2;d3;d4;d5;d6;d7;")
    assert_equal(out[1], "True True")


# -------------------------------------------------------------------- TLS


__async def over_tls(port: Int, trust: Int, dest: Int) -> Int:
    var pool = pool_for(port, 8, trust)
    var s0 = get(pool, port, "/hello")
    var a0 = bytes_new()
    var n0 = __await read_whole(s0, a0)
    note(dest, said(s0, n0, a0, "x-seen"))  # 0
    var s1 = post(pool, port, "/echo", "over TLS")
    var a1 = bytes_new()
    var n1 = __await read_whole(s1, a1)
    note(dest, said(s1, n1, a1, "content-type", "x-count"))  # 1
    h2_pool_close(pool)
    h2_pool_release(pool)
    return 0


def test_over_tls_by_alpn() raises:
    var server = start_tls()
    var trust = TrustStore(String(DATA, "ca.pem"))
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(over_tls(server.port(), trust.store, Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    _ = trust^
    assert_equal(len(out), 2)
    assert_equal(out[0], "0 200 5 0 h2 hello")
    assert_equal(out[1], "0 200 -1  over TLS 8")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
