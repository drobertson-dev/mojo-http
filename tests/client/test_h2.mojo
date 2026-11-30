# The HTTP/2 client (mojo_http/client/h2.mojo) against this server: a
# request and its response, a body sent with the request, a response
# with none, trailers; 300 requests at once on one connection, and over
# several; a body sent in pieces by one task while another reads it
# coming back; a reader that stops, which stops the sender, and goes on;
# a deadline, and the handler stopped when the stream is let go; a stream
# the server resets; an origin that isn't there, and one that doesn't
# speak HTTP/2; a header block over a frame's size; a server that says
# GOAWAY; and the same over TLS, agreed by ALPN. And a peer that isn't
# this server and breaks the rules: fields sent on after the response
# has ended, and responses HTTP/2 calls malformed (a field's name or
# value, a field of HTTP/1.1's connection, a body that isn't the length
# it gave).

from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort
from std.pathlib import Path
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.client.h2 import (
    ERR_H2,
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
    h2_message,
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
from mojo_http.net import TcpListener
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
    # A window of 256 KiB, and the server's own buffers: far short of 256
    # MiB, however long the sender was given (a count, not a time: a
    # sender that is slow today has sent less still).
    note(dest, String(code, " ", first > 0, " ", sent > 0, " ", later < 64))  # 0
    # The reader takes what had been sent by then and a piece more: the
    # sender counts a piece once it is sent, so when any of the piece after
    # that has arrived the count has gone up.
    var got = 0
    var n = 1
    while got <= (later + 1) * 65536 and n > 0:
        n = __await H2Wait(s, H2_NEXT, in_five())
        got += n
    note(dest, String(count(at, 0) > later))  # 1: moving again
    h2_release(s)
    # (However long the sender takes to be told: the wait ends when it is.)
    var waited = 0
    while count(at, 1) == 0 and waited < 1500:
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
    assert_equal(out[0], "0 True True True")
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


@no_inline
def pool_at(host: StringSpan, port: Int) -> Int:
    return h2_pool_new(H2Origin(host, port))


def spellings() -> List[String]:
    """127.0.0.1, and what else `getaddrinfo` reads as that."""
    return ["127.0.0.1", "2130706433", "0x7f.1", "0X7F000001", "127.1", "0177.0.0.1", "127.0.0.01"]


__async def numbers(port: Int, dest: Int) -> Int:
    """A request to each spelling of this machine's address, and what
    came of it."""
    for host in spellings():
        var pool = pool_at(host, port)
        var s = get(pool, port, "/hello")
        var c = __await H2Wait(s, H2_HEAD, in_five())
        if c == H2_FAILED:
            note(dest, String(host, " ", h2_code(s) == ERR_H2_CONNECT, " ", h2_message(s)))
        else:
            note(dest, String(host, " ", h2_status(s)))
        h2_release(s)
        h2_pool_close(pool)
        h2_pool_release(pool)
    return 0


def test_an_origin_s_host_that_ends_in_a_number_is_an_address_or_refused() raises:
    # What `getaddrinfo` reads as 127.0.0.1 without asking a resolver: an
    # origin's host is held to what a URL's is, and nothing is connected.
    var server = start()
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(numbers(server.port(), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    assert_equal(len(out), 7)
    assert_equal(out[0], "127.0.0.1 200")
    var i = 0
    for host in spellings():
        if i > 0:
            assert_equal(out[i], String(host, " True can't connect to ", host, ": an IPv4 address is four decimal numbers, a.b.c.d"))
        i += 1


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


# ------------------------------------------- a peer that breaks the rules


@no_inline
def frame(mut out: List[UInt8], type: Int, flags: Int, payload: List[UInt8]):
    """One frame on stream 1 (the first a client opens)."""
    var n = len(payload)
    out.append(UInt8(n >> 16))
    out.append(UInt8((n >> 8) & 255))
    out.append(UInt8(n & 255))
    out.append(UInt8(type))
    out.append(UInt8(flags))
    out.append(UInt8(0))
    out.append(UInt8(0))
    out.append(UInt8(0))
    out.append(UInt8(1))
    out.extend(Span(payload))


@no_inline
def field(mut block: List[UInt8], name: StringSpan, value: StringSpan):
    """A field as HPACK writes one in full: neither indexed nor Huffman
    coded (RFC 7541 6.2.2), each under 127 bytes."""
    block.append(UInt8(0))
    block.append(UInt8(name.byte_length()))
    block.extend(name.as_bytes())
    block.append(UInt8(value.byte_length()))
    block.extend(value.as_bytes())


@no_inline
def fields_frame(mut out: List[UInt8], block: List[UInt8], end_stream: Bool):
    """HEADERS, a whole block."""
    frame(out, 1, 5 if end_stream else 4, block)


@no_inline
def ok_block() -> List[UInt8]:
    """`:status: 200`."""
    return [UInt8(0x88)]


@always_inline
def _u8(at: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=at)[])


@no_inline
def frame_of(buf: Int, n: Int, type: Int) -> Int:
    """Where the first frame of that type is among the `n` bytes a client
    has sent (after its preface), or -1."""
    var at = 24
    while at + 9 <= n:
        if _u8(buf + at + 3) == type:
            return at
        at += 9 + ((_u8(buf + at) << 16) | (_u8(buf + at + 1) << 8) | _u8(buf + at + 2))
    return -1


@no_inline
def reset_code(buf: Int, n: Int) -> Int:
    """The code of the client's RST_STREAM, or -1 for none."""
    var at = frame_of(buf, n, 3)
    if at < 0 or at + 13 > n:
        return -1
    return (_u8(buf + at + 9) << 24) | (_u8(buf + at + 10) << 16) | (_u8(buf + at + 11) << 8) | _u8(buf + at + 12)


@no_inline
def script_at(script: Int) -> Int:
    return Int(Pointer[List[UInt8], MutUntrackedOrigin](unsafe_from_address=script)[].unsafe_ptr())


@no_inline
def script_len(script: Int) -> Int:
    return len(Pointer[List[UInt8], MutUntrackedOrigin](unsafe_from_address=script)[])


@no_inline
def set_slot(at: Int, slot: Int, value: Int):
    Pointer[Int, MutUntrackedOrigin](unsafe_from_address=at + 8 * slot)[] = value


comptime _PEER_BUF = 65536


__async def peer(l: TcpListener, script: Int, at: Int) -> Int:
    """One connection: SETTINGS, and once the client's request has come,
    the frames at `script` (a list of bytes) whatever the request was.
    Then it reads until the client closes: slot 2 is the code of the
    RST_STREAM the client sent (-1 for none), slot 3 is 1 at the end."""
    var a = __await l.accept()
    l.close()
    if not a.ok():
        set_slot(at, 3, 1)
        return 1
    var buf = Int(unsafe_alloc[UInt8](_PEER_BUF))
    var settings = List[UInt8]()
    frame(settings, 4, 0, List[UInt8]())
    settings[8] = 0
    _ = __await a.stream.write_all(Int(settings.unsafe_ptr()), len(settings))
    var got = 0
    var sent = False
    while got < _PEER_BUF:
        if not sent and frame_of(buf, got, 1) >= 0:
            _ = __await a.stream.write_all(script_at(script), script_len(script))
            sent = True
        var r = __await a.stream.read_until(buf + got, _PEER_BUF - got, in_five())
        if not r.ok() or r.n == 0:
            break
        got += r.n
    a.stream.close()
    set_slot(at, 2, reset_code(buf, got))
    set_slot(at, 3, 1)
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=buf).unsafe_free()
    _ = settings^
    return 0


@no_inline
def start_peer(script: Int, at: Int) -> Int:
    """The peer, listening: its port, or 0."""
    try:
        var l = TcpListener.bind("127.0.0.1", 0)
        spawn(peer(l, script, at)).detach()
        return l.local_port()
    except:
        return 0


@always_inline
__async def peer_done(at: Int) -> Int:
    """Wait (five seconds at most) for the peer to have seen its client go."""
    var waited = 0
    while count(at, 3) == 0 and waited < 500:
        _ = __await sleep_ms(10)
        waited += 1
    return 0


comptime LATE_BLOCKS = 50


@no_inline
def late_fields() -> List[UInt8]:
    """A response's head, its trailers, which end it, and then the same
    trailers LATE_BLOCKS times more."""
    var out = List[UInt8]()
    fields_frame(out, ok_block(), False)
    var block = List[UInt8]()
    field(block, "x-after", "the end")
    for _ in range(1 + LATE_BLOCKS):
        fields_frame(out, block, True)
    return out^


@no_inline
def settled(s: Int) -> Bool:
    """The stream has failed, or has taken every block as trailers."""
    return h2_code(s) != 0 or h2_trailers(s)[].count() >= 1 + LATE_BLOCKS


@no_inline
def ended_how(s: Int, n: Int) -> String:
    return String(n, " ", h2_status(s), " ", h2_trailers(s)[].count(), " ", h2_code(s) == ERR_H2, " ", h2_message(s))


__async def fields_after_the_end(script: Int, at: Int, dest: Int) -> Int:
    """A request whose body is still going up when its response ends: the
    stream stays open for the body, and the peer sends fields on it."""
    var port = start_peer(script, at)
    var pool = pool_for(port)
    var s = post(pool, port, "/", "the first of a body", False)
    var acc = bytes_new()
    var n = __await read_whole(s, acc)
    _ = bytes_text(acc)
    var waited = 0
    while not settled(s) and waited < 500:
        _ = __await sleep_ms(10)
        waited += 1
    note(dest, ended_how(s, n))  # 0
    h2_release(s)
    h2_pool_close(pool)
    _ = __await peer_done(at)
    h2_pool_release(pool)
    return 0


def test_fields_after_the_response_has_ended_are_refused() raises:
    var script = late_fields()
    var counts = List[Int](length=4, fill=0)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(fields_after_the_end(Int(Pointer(to=script)), Int(counts.unsafe_ptr()), Int(Pointer(to=out))))
    assert_equal(len(out), 1)
    # The trailers that ended the response are all there is of them, and
    # the stream failed at the next block.
    assert_equal(out[0], "0 200 1 True fields after the response ended")
    assert_equal(counts[2], 5)  # RST_STREAM, STREAM_CLOSED
    assert_equal(counts[3], 1)  # (the peer saw the client go; and the lists live until here)
    _ = script^


# ------------------------------------------------------ malformed responses


@no_inline
def data_frame(mut out: List[UInt8], body: StringSpan, end_stream: Bool):
    frame(out, 0, 1 if end_stream else 0, List[UInt8](body.as_bytes()))


@no_inline
def head_with(name: StringSpan, value: StringSpan, name2: StringSpan = "", value2: StringSpan = "") -> List[UInt8]:
    """`:status: 200` and a field, or two."""
    var block = ok_block()
    field(block, name, value)
    if name2.byte_length() > 0:
        field(block, name2, value2)
    return block^


@no_inline
def answered(block: List[UInt8], body: StringSpan, has_body: Bool = True) -> List[UInt8]:
    """A response: its head and, unless the head ends it, its body in one
    frame."""
    var out = List[UInt8]()
    fields_frame(out, block, not has_body)
    if has_body:
        data_frame(out, body, True)
    return out^


@no_inline
def with_trailer(name: StringSpan, value: StringSpan) -> List[UInt8]:
    """A head, a body that doesn't end the response, and a trailer."""
    var out = List[UInt8]()
    fields_frame(out, ok_block(), False)
    data_frame(out, "hello", False)
    var block = List[UInt8]()
    field(block, name, value)
    fields_frame(out, block, True)
    return out^


comptime NOT_MODIFIED = 12
"""The first of the responses below that isn't a 200."""
comptime TO_HEAD = 13
"""The one that answers a HEAD."""
comptime TO_CONNECT = 17
"""The one that answers a CONNECT."""


@no_inline
def responses() -> List[List[UInt8]]:
    var all = List[List[UInt8]]()
    # Fields a response mustn't have (RFC 9113 8.2.1, 8.2.2).
    all.append(answered(head_with("x-split", "a\r\nset-cookie: evil=1"), "hello"))  # 0
    all.append(answered(head_with("x-nul", "a\x00b"), "hello"))  # 1
    all.append(answered(head_with("x-space", " a"), "hello"))  # 2
    all.append(answered(head_with("X-Upper", "v"), "hello"))  # 3
    all.append(answered(head_with("bad name\n", "v"), "hello"))  # 4
    all.append(answered(head_with("transfer-encoding", "chunked"), "hello"))  # 5
    all.append(with_trailer("x-split", "a\nb"))  # 6
    # A length that isn't one, and bodies that aren't theirs (8.1.1).
    all.append(answered(head_with("content-length", "5x"), "hello"))  # 7
    all.append(answered(head_with("content-length", "5", "content-length", "6"), "hello"))  # 8
    all.append(answered(head_with("content-length", "5"), "0123456789"))  # 9
    all.append(answered(head_with("content-length", "5"), "012"))  # 10
    all.append(answered(head_with("content-length", "5"), "", False))  # 11
    # And what is in order: a 304's length and a HEAD's are of a body that
    # isn't sent; a length said twice; a trailer; bytes past ASCII.
    var unchanged = List[UInt8]()
    unchanged.append(UInt8(0x8B))  # :status: 304
    field(unchanged, "content-length", "5")
    all.append(answered(unchanged, "", False))  # 12
    all.append(answered(head_with("content-length", "5"), "", False))  # 13
    all.append(answered(head_with("content-length", "5", "content-length", "5"), "hello"))  # 14
    all.append(with_trailer("x-after", "tab\tand space"))  # 15
    all.append(answered(head_with("x-name", "Zoë"), "hello"))  # 16
    # A CONNECT's 2xx answer: what follows is the tunnel, and a length it
    # gives is ignored (RFC 9110 9.3.6).
    all.append(answered(head_with("content-length", "5"), "0123456789"))  # 17
    return all^


@no_inline
def response_at(all: Int, i: Int) -> Int:
    """Where the list of that response's bytes is."""
    return Int(Pointer(to=Pointer[List[List[UInt8]], MutUntrackedOrigin](unsafe_from_address=all)[][i]))


@no_inline
def taken_how(s: Int, n: Int, acc: Int) -> String:
    """`CODE STATUS LENGTH BODY [TRAILERS] | whether it failed as a
    malformed response does, and why`."""
    var text = String(n, " ", h2_status(s), " ", h2_length(s), " ", bytes_text(acc), " ", h2_trailers(s)[].count())
    return String(text, " | ", h2_code(s) == ERR_H2, " ", h2_message(s))


@no_inline
def method_for(i: Int) -> String:
    return "HEAD" if i == TO_HEAD else ("CONNECT" if i == TO_CONNECT else "GET")


__async def one_response(script: Int, at: Int, i: Int, dest: Int) -> Int:
    var port = start_peer(script, at)
    var pool = pool_for(port)
    var s = get(pool, port, "/", method_for(i))
    var acc = bytes_new()
    var n = __await read_whole(s, acc)
    var how = taken_how(s, n, acc)
    h2_release(s)
    h2_pool_close(pool)
    _ = __await peer_done(at)
    h2_pool_release(pool)
    note(dest, String(how, " | ", count(at, 2)))
    return 0


__async def each_response(all: Int, cases: Int, at: Int, dest: Int) -> Int:
    var i = 0
    while i < cases:
        _ = __await one_response(response_at(all, i), at + 32 * i, i, dest)
        i += 1
    return 0


def test_malformed_responses_are_refused() raises:
    var all = responses()
    var counts = List[Int](length=4 * len(all), fill=0)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(each_response(Int(Pointer(to=all)), len(all), Int(counts.unsafe_ptr()), Int(Pointer(to=out))))
    assert_equal(len(out), len(all))
    # Refused: the stream fails before its head is given, or where its
    # body went wrong, and the peer is sent RST_STREAM PROTOCOL_ERROR (1).
    var field_refused = "-100 0 -1  0 | True a response with a field HTTP/2 doesn't allow | 1"
    for i in range(6):
        assert_equal(out[i], field_refused)
    assert_equal(out[6], "-100 200 -1 hello 0 | True trailers with a field HTTP/2 doesn't allow | 1")
    assert_equal(out[7], "-100 0 -1  0 | True a response with a content-length that isn't one length | 1")
    assert_equal(out[8], "-100 0 5  0 | True a response with a content-length that isn't one length | 1")
    var wrong = "True the response's body isn't the length it gave | 1"
    assert_equal(out[9], String("-100 200 5  0 | ", wrong))  # too long: none of it is given
    assert_equal(out[10], String("-100 200 5  0 | ", wrong))  # too short
    assert_equal(out[11], String("-100 0 5  0 | ", wrong))  # none at all
    # In order: nothing is reset (-1).
    assert_equal(out[NOT_MODIFIED], "0 304 5  0 | False  | -1")
    assert_equal(out[TO_HEAD], "0 200 5  0 | False  | -1")
    assert_equal(out[14], "0 200 5 hello 0 | False  | -1")
    assert_equal(out[15], "0 200 -1 hello 1 | False  | -1")
    assert_equal(out[16], "0 200 -1 hello 0 | False  | -1")
    assert_equal(out[TO_CONNECT], "0 200 5 0123456789 0 | False  | -1")
    assert_equal(counts[3], 1)  # (the lists live until here)
    _ = all^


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
