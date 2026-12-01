# The outbound client's streams (mojo_http/client/client.mojo, sse.mojo)
# against this server. A response read piece by piece: chunked, with a
# Content-Length, with no body, cut short; its connection pooled after a
# whole read and closed after a dropped one. Backpressure: a sender of
# 256 MiB stops while the reader does, and goes on when it does. A
# deadline on one piece, after which the stream goes on; a task cancelled
# mid-stream. Server-sent events. A request body written in pieces.
# Redirects followed when asked: the methods kept and changed, the limit,
# another origin's credentials, the ones not followed. Then the same over
# TLS, where https is never left for http. And a handler relaying an
# upstream's stream (http_app.outbound): piece by piece, and when its own
# client leaves, the upstream's handler is stopped too.

from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort
from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_raises, assert_true, TestSuite

from http_app.outbound import Client as OutboundClient
from mojo_http.client.client import Client, ClientTlsConfig, ResponseStream, ServerEvents, Upload
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import ERR_HTTP_CLIENT, ERR_HTTP_LIMIT, Header, Request, Response, URL, encode_request, resolve_location
from mojo_http.client.sse import SseParser
from mojo_http.http import HttpServer, Request as ServerRequest, Response as ServerResponse, Router
from mojo_http.runtime import Runtime, now_ns, sleep_ms, spawn
from mojo_http.runtime.io import ERR_CANCELLED, ERR_TIMED_OUT


# ------------------------------------------------------------ server side


@no_inline
def bump(at: Int, slot: Int):
    """Count at an address the request named (this process's own)."""
    if at != 0:
        Pointer[Int, MutUntrackedOrigin](unsafe_from_address=at + 8 * slot)[] += 1


@no_inline
def count(at: Int, slot: Int) -> Int:
    return Pointer[Int, MutUntrackedOrigin](unsafe_from_address=at + 8 * slot)[]


@no_inline
def moved(at: Int) -> Bool:
    """Whether slot 0 has changed since this was last asked (slot 3
    remembers)."""
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=at)
    var changed = p[0] != p[3]
    p[3] = p[0]
    return changed


def hello(req: ServerRequest, res: ServerResponse):
    res.header("Content-Type", "text/plain")
    res.text("hello")


__async def parts(req: ServerRequest, res: ServerResponse) -> Int:
    res.text("p0;")
    var i = 1
    while i < 4:
        if __await res.send(String("p", i, ";")) != 0:
            return 1
        _ = __await sleep_ms(10)
        i += 1
    return 0


__async def big(req: ServerRequest, res: ServerResponse) -> Int:
    """1 MiB with a Content-Length, sent 16 KiB at a time."""
    res.content_length(1048576)
    var piece = String("0123456789abcdef") * 1024
    var data = Int(piece.unsafe_ptr())
    var n = piece.byte_length()
    var i = 0
    while i < 64:
        if __await res.send_bytes(data, n) != 0:
            return 1
        i += 1
    _ = piece^
    return 0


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


__async def drip(req: ServerRequest, res: ServerResponse) -> Int:
    """A piece every 150 ms."""
    var at = req.query_int("at")
    var i = 0
    while i < 40:
        if __await res.send(String("d", i, ";")) != 0:
            break
        _ = __await sleep_ms(150)
        if req.context().cancelled():  # the client went away: the server asks the handler to stop
            break
        i += 1
    if i < 40:
        bump(at, 1)
    return 0


__async def cut(req: ServerRequest, res: ServerResponse) -> Int:
    """Short of the length it declared: the server aborts the response."""
    res.content_length(1000)
    _ = __await res.send("only this much")
    return 0


__async def events(req: ServerRequest, res: ServerResponse) -> Int:
    res.header("Content-Type", "text/event-stream")
    if __await res.send(": a comment\n\ndata: first\n\n") != 0:
        return 1
    if __await res.send("event: update\r\ndata: one\r\ndata: two\r\nid: 7\r\n\r\n") != 0:
        return 1
    if __await res.send("data: spl") != 0:
        return 1
    _ = __await sleep_ms(20)
    if __await res.send("it\nretry: 1500\n\n") != 0:
        return 1
    if __await res.send("event: unseen\n\ndata\n\n") != 0:
        return 1
    if __await res.send("data: last\n\ndata: never ended") != 0:
        return 1
    return 0


@no_inline
def summed(req: ServerRequest) -> String:
    var total = 0
    var b = req.body_bytes()
    for i in range(len(b)):
        total += Int(b[i])
    return String(req.method(), "|", req.header("transfer-encoding"), "|", len(b), "|", total)


__async def sum(req: ServerRequest, res: ServerResponse) -> Int:
    if __await req.read_body() != 0:
        return 1
    res.text(summed(req))
    return 0


@no_inline
def described(req: ServerRequest) -> String:
    return String(req.method(), "|", req.body_len(), "|", req.header("content-type"), "|", req.header("authorization"))


__async def method(req: ServerRequest, res: ServerResponse) -> Int:
    if __await req.read_body() != 0:
        return 1
    res.text(described(req))
    return 0


__async def content(req: ServerRequest, res: ServerResponse) -> Int:
    """The method, the body's length and the four fields that describe a
    body."""
    if __await req.read_body() != 0:
        return 1
    res.text(
        String(
            req.method(),
            "|",
            req.body_len(),
            "|",
            req.header("content-type"),
            "|",
            req.header("content-encoding"),
            "|",
            req.header("content-language"),
            "|",
            req.header("content-location"),
            "|",
            req.header("x-content-note"),
        )
    )
    return 0


def go(res: ServerResponse, status: Int, where: StringSpan):
    res.status(status)
    res.header("Location", where)
    res.text("moved")


def hop3(req: ServerRequest, res: ServerResponse):
    go(res, 302, "/a/b/../../hop2")


def hop2(req: ServerRequest, res: ServerResponse):
    go(res, 301, "hop1")  # relative to /hop2: /hop1


def hop1(req: ServerRequest, res: ServerResponse):
    go(res, 307, "/hello?x=1#part")


def loop(req: ServerRequest, res: ServerResponse):
    go(res, 302, "/loop")


def nowhere(req: ServerRequest, res: ServerResponse):
    res.status(302)
    res.text("stay")


def odd(req: ServerRequest, res: ServerResponse):
    go(res, 302, "ftp://example.test/file")


def moved(req: ServerRequest, res: ServerResponse):
    go(res, 302, "/method")


def see_other(req: ServerRequest, res: ServerResponse):
    go(res, 303, "/method")


def kept(req: ServerRequest, res: ServerResponse):
    go(res, 307, "/method")


def kept_for_good(req: ServerRequest, res: ServerResponse):
    go(res, 308, "/method")


def to_content(req: ServerRequest, res: ServerResponse):
    """To /content with the status the query names."""
    go(res, req.query_int("status"), "/content")


def away(req: ServerRequest, res: ServerResponse):
    """To the other server (another origin), over plain HTTP."""
    go(res, 302, String("http://127.0.0.1:", req.query_int("to"), "/method"))


def held(req: ServerRequest, res: ServerResponse):
    """The credentials the request came with, and its content type."""
    res.text(String(req.header("authorization"), "|", req.header("cookie"), "|", req.header("proxy-authorization"), "|", req.header("content-type")))


def kept_to(req: ServerRequest, res: ServerResponse):
    """307 to /held: the other server's (another origin) if `to` names its
    port, or this one's."""
    var to = req.query_int("to")
    go(res, 307, String("http://127.0.0.1:", to, "/held") if to > 0 else String("/held"))


def not_text(req: ServerRequest, res: ServerResponse):
    """A `Location` whose host is a byte no character begins with."""
    var where = List[UInt8]("http://".as_bytes())
    where.append(0x80)
    where.append(0x2F)
    go(res, 302, StringSlice(unsafe_from_utf8=Span(where)))


def numbered(req: ServerRequest, res: ServerResponse):
    """To this server by a number `getaddrinfo` reads as 127.0.0.1."""
    go(res, 302, String("http://2130706433:", req.query_int("to"), "/method"))


@no_inline
def outbound(req: ServerRequest) -> OutboundClient:
    try:
        return OutboundClient(req.context(), ClientTlsConfig())
    except e:
        abort(String(e))


@no_inline
def upstream_request(req: ServerRequest) -> Request:
    return make(url(req.query_int("to"), String("/drip?at=", req.query_int("at"))))


@no_inline
def quiet(var o: TaskOutcome[ResponseStream]) -> ResponseStream:
    if o.is_success():
        return o.take_value()
    return ResponseStream(0)


__async def relay(req: ServerRequest, res: ServerResponse) -> Int:
    """The upstream's /drip, passed on as it comes (slot 2: this handler
    ended before the upstream did)."""
    var at = req.query_int("at")
    var client = outbound(req)
    var request = upstream_request(req)
    var o = __await client.open(req.context(), request)
    var stream = quiet(o^)
    res.header("X-Upstream", String(stream.status()))
    var code = __await stream.next()
    while code == 1:
        if __await res.send_bytes(stream.piece()) != 0:
            break
        code = __await stream.next()
    if code != 0:
        bump(at, 2)
    return 0


def routes() -> Router:
    var r = Router()
    r.get[relay]("/relay")
    r.get("/hello", hello)
    r.get[parts]("/parts")
    r.get[big]("/big")
    r.get[flood]("/flood")
    r.get[drip]("/drip")
    r.get[cut]("/cut")
    r.get[events]("/events")
    r.post[sum]("/sum")
    r.get[method]("/method")
    r.post[method]("/method")
    r.get("/hop3", hop3)
    r.get("/hop2", hop2)
    r.get("/hop1", hop1)
    r.get("/loop", loop)
    r.get("/nowhere", nowhere)
    r.get("/odd", odd)
    r.get("/moved", moved)
    r.post("/moved", moved)
    r.post("/see-other", see_other)
    r.post("/kept", kept)
    r.post("/kept-for-good", kept_for_good)
    r.get[content]("/content")
    r.post[content]("/content")
    r.put[content]("/content")
    r.post("/to-content", to_content)
    r.put("/to-content", to_content)
    r.get("/away", away)
    r.get("/held", held)
    r.get("/kept-to", kept_to)
    r.get("/numbered", numbered)
    r.get("/not-text", not_text)
    return r^


def start() raises -> HttpServer:
    return HttpServer.start(routes(), "127.0.0.1", 0, workers=1)


comptime DATA = "tests/client/data/"


def start_tls() raises -> HttpServer:
    var cert = Path(String(DATA, "server_cert.pem")).read_text()
    var key = Path(String(DATA, "server_key.pem")).read_text()
    return HttpServer.start_tls(routes(), "127.0.0.1", 0, cert, key, workers=1)


# ------------------------------------------------------------ client side


@no_inline
def make_client(ca_file: StaticString = "") -> Client:
    try:
        return Client(ClientTlsConfig(ca_file), capacity=4, per_origin=2)
    except e:
        abort(String(e))


@no_inline
def make_small_client() -> Client:
    """One that gathers bodies of 1 KiB at most."""
    try:
        return Client(ClientTlsConfig(""), capacity=4, per_origin=2, max_body=1024)
    except e:
        abort(String(e))


@no_inline
def make(url: String, method: StaticString = "GET", body: StaticString = "") -> Request:
    try:
        return Request(url, method, body)
    except e:
        abort(String(e))


@no_inline
def with_field(var r: Request, name: StaticString, value: StaticString) -> Request:
    r.header(name, value)
    return r^


@no_inline
def url(port: Int, path: String, scheme: StringSpan = "http", host: StringSpan = "127.0.0.1") -> String:
    return String(scheme, "://", host, ":", port, path)


@no_inline
def note(dest: Int, var text: String):
    Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=dest)[].append(text^)


@no_inline
def failure[T: Movable & Deinitable](o: TaskOutcome[T]) -> String:
    if o.kind == TaskOutcome[T].CANCELLED:
        return String("cancelled")
    return String("failed ", o.error.code, ": ", o.error.message)


@no_inline
def whole(var o: TaskOutcome[Response]) -> String:
    """`status|body|reused`, or the failure."""
    if not o.is_success():
        return failure(o)
    var r = o.take_value()
    return String(r.status, "|", StringSlice(unsafe_from_utf8=Span(r.body)), "|", r.reused)


@no_inline
def pools(client: Client) -> String:
    return String(client.idle_count(), " idle, ", client.active_count(), " active")


struct Tally(Movable):
    """What a stream gave: its text (or only its size), the pieces and
    the largest of them."""

    var text: String
    var keep: Bool
    var bytes: Int
    var total: Int
    var pieces: Int
    var largest: Int

    def __init__(out self, keep: Bool = True):
        self.text = String()
        self.keep = keep
        self.bytes = 0
        self.total = 0
        self.pieces = 0
        self.largest = 0


comptime TallyPtr = Pointer[Tally, MutUntrackedOrigin]


@no_inline
def tally_new(keep: Bool = True) -> Int:
    var t = unsafe_alloc[Tally](1)
    t.unsafe_write(Tally(keep))
    return Int(t)


@no_inline
def tally_add(t: Int, stream: ResponseStream):
    var p = TallyPtr(unsafe_from_address=t)
    var piece = stream.piece()
    p[].pieces += 1
    p[].bytes += len(piece)
    p[].largest = max(p[].largest, len(piece))
    if p[].keep:
        p[].text += stream.text()
    else:
        for i in range(len(piece)):
            p[].total += Int(piece[i])


@no_inline
def tally_end(t: Int, stream: ResponseStream, code: Int, dest: Int):
    """Note the status, the text (or the bytes and their sum), whether
    there was more than one piece, whether the largest was within 32 KiB,
    and how it ended; nothing for a stream that never opened."""
    var p = TallyPtr(unsafe_from_address=t)
    if stream.status() != 0:
        var body = p[].text.copy() if p[].keep else String(p[].bytes, " bytes, sum ", p[].total)
        var end = String("end") if code == 0 else String("stopped ", code, ": ", stream.error())
        note(dest, String(stream.status(), "|", body, "|", p[].pieces > 1, "|", p[].largest <= 32768, "|", end))
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Tally].single()))


@no_inline
def tally_pieces(t: Int) -> Int:
    return TallyPtr(unsafe_from_address=t)[].pieces


@no_inline
def tally_largest(t: Int) -> Int:
    return TallyPtr(unsafe_from_address=t)[].largest


@no_inline
def tally_bytes(t: Int) -> Int:
    return TallyPtr(unsafe_from_address=t)[].bytes


@no_inline
def tally_free(t: Int):
    var p = TallyPtr(unsafe_from_address=t)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Tally].single()))


@no_inline
def opened(var o: TaskOutcome[ResponseStream], dest: Int) -> ResponseStream:
    """The stream, or (the failure noted) one that was never opened."""
    if o.is_success():
        return o.take_value()
    note(dest, failure(o))
    return ResponseStream(0)


@always_inline
__async def read_all(client: Client, request: Request, dest: Int, keep: Bool = True) -> Int:
    """Open `request` and read its stream to the end, noting what came
    (or why it didn't open)."""
    var o = __await client.open(request)
    var stream = opened(o^, dest)
    var t = tally_new(keep)
    var code = __await stream.next()
    while code == 1:
        tally_add(t, stream)
        code = __await stream.next()
    tally_end(t, stream, code, dest)
    return 0


@no_inline
def head_of(stream: ResponseStream) -> String:
    return String(stream.status(), " ", stream.length(), " ", stream.header("Content-Type"), " ", len(stream.headers()) > 0)


__async def streams(port: Int, closed: Int, dest: Int) -> Int:
    var client = make_client()
    var hello_req = make(url(port, "/hello"))
    var parts_req = make(url(port, "/parts"))
    _ = __await read_all(client, parts_req, dest)  # 0
    note(dest, pools(client))  # 1: read to its end, the connection is kept
    var again = __await client.request(hello_req)
    note(dest, whole(again^))  # 2: and used again
    var big_req = make(url(port, "/big"))
    _ = __await read_all(client, big_req, dest, False)  # 3
    _ = __await read_all(client, hello_req, dest)  # 4
    var missing_req = make(url(port, "/missing"))
    _ = __await read_all(client, missing_req, dest)  # 5
    var head_req = make(url(port, "/hello"), "HEAD")
    _ = __await read_all(client, head_req, dest)  # 6
    note(dest, pools(client))  # 7
    var cut_req = make(url(port, "/cut"))
    _ = __await read_all(client, cut_req, dest)  # 8
    note(dest, pools(client))  # 9: the cut connection isn't kept
    var o = __await client.open(hello_req)
    var unread = opened(o^, dest)
    note(dest, head_of(unread))  # 10
    _ = unread^  # dropped unread
    note(dest, pools(client))  # 11: closed
    var drip_req = make(url(port, "/drip?at=0"))
    var late = __await client.open(drip_req, now_ns() + 1_000_000_000)
    var s2 = opened(late^, dest)
    var first = __await s2.next()
    var timed = __await s2.next(now_ns() + 30_000_000)
    var second = __await s2.next()
    note(dest, String(first, " ", timed == ERR_TIMED_OUT, " ", second, " ", s2.text()))  # 12
    _ = s2^
    var refused_req = make(url(closed, "/"))
    var refused = __await client.open(refused_req)
    note(dest, String(refused.is_success(), " ", refused.kind == TaskOutcome[ResponseStream].FAILED))  # 13
    note(dest, pools(client))  # 14
    var small = make_small_client()
    var o2 = __await small.request(big_req)
    note(dest, String(o2.is_success(), " ", o2.error.code == ERR_HTTP_LIMIT))  # 15: past what `request` gathers
    _ = __await read_all(small, big_req, dest, False)  # 16: but a stream gathers nothing
    return 0


def closed_port() raises -> Int:
    """A port nothing listens on: a server's, once it has stopped."""
    var s = start()
    var p = s.port()
    s.stop()
    _ = s.join()
    return p


def test_streams() raises:
    var server = start()
    var closed = closed_port()
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(streams(server.port(), closed, Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    assert_equal(len(out), 17)
    assert_equal(out[15], "False True")
    assert_equal(out[16], String("200|1048576 bytes, sum ", 65536 * 1122, "|True|True|end"))
    assert_equal(out[0], "200|p0;p1;p2;p3;|True|True|end")
    assert_equal(out[1], "1 idle, 0 active")
    assert_equal(out[2], "200|hello|True")
    assert_equal(out[3], String("200|1048576 bytes, sum ", 65536 * 1122, "|True|True|end"))
    assert_equal(out[4], "200|hello|False|True|end")
    assert_equal(out[5], "404|404 Not Found\n|False|True|end")
    assert_equal(out[6], "200||False|True|end")
    assert_equal(out[7], "1 idle, 0 active")
    assert_equal(out[8], String("200|only this much|False|True|stopped ", ERR_HTTP_CLIENT, ": the connection closed before the response was complete"))
    assert_equal(out[9], "0 idle, 0 active")
    assert_equal(out[10], "200 5 text/plain True")
    assert_equal(out[11], "0 idle, 0 active")
    assert_equal(out[12], "1 True 1 d1;")
    assert_equal(out[13], "False True")
    assert_equal(out[14], "0 idle, 0 active")


@no_inline
def host_for(scheme: StaticString) -> String:
    """The TLS server's certificate names localhost."""
    if scheme == "https":
        return String("localhost")
    return String("127.0.0.1")


@no_inline
def flood_url(port: Int, at: Int, path: StaticString = "/flood", scheme: StaticString = "http") -> String:
    return url(port, String(path, "?at=", at), scheme, host_for(scheme))


__async def held_back(port: Int, at: Int, dest: Int, scheme: StaticString, ca: StaticString) -> Int:
    """The reader stops: so does the sender, well short of what it has to
    send. The reader goes on: so does the sender. The reader lets go: the
    sender is told."""
    var client = make_client(ca)
    var flood_req = make(flood_url(port, at, "/flood", scheme))
    var o = __await client.open(flood_req)
    var stream = opened(o^, dest)
    var first = __await stream.next()
    # The sender is given until it stops moving (the sockets between have
    # filled), eight seconds at most, and then a little longer. What is
    # asked is a count, not a time: however long it was given, it has sent
    # less than a quarter of what it has to send. (A sender that is slow
    # today has sent less still.) The sender counts a piece once its send
    # returns, and the reader may have the piece's first bytes before that
    # (over TLS, its first record): so the first count is waited for, and
    # only then is the count asked whether it still moves.
    var counted = 0
    while count(at, 0) == 0 and counted < 400:
        _ = __await sleep_ms(20)
        counted += 1
    var tries = 0
    while moved(at) and tries < 40:
        _ = __await sleep_ms(200)
        tries += 1
    var sent = count(at, 0)
    _ = __await sleep_ms(200)
    var later = count(at, 0)
    note(dest, String(first, " ", sent > 0, " ", later < 1024))  # 0: held back, under 64 MiB of 256
    var t = tally_new(False)
    var code = 1
    # The reader takes what had been sent by then and a piece more. The
    # sender counts a piece once it is sent, so by the time any of the piece
    # after that has arrived the count has gone up: no wait is needed to see
    # it move.
    while code == 1 and tally_bytes(t) <= (later + 1) * 65536:
        code = __await stream.next()
        tally_add(t, stream)
    # A piece is what one read brought: 32 KiB at most, or over TLS the
    # records that fit the client's record buffer.
    var bound = 32768 if scheme == "http" else 131072
    note(dest, String(code, " ", count(at, 0) > later, " ", tally_largest(t) <= bound, "" if tally_largest(t) <= bound else String(tally_largest(t))))  # 1: moving again
    tally_free(t)
    _ = stream^
    # (However long the sender takes to be told: the wait ends when it is.)
    var waited = 0
    while count(at, 1) == 0 and waited < 1500:
        _ = __await sleep_ms(20)
        waited += 1
    note(dest, String(count(at, 1), " ", count(at, 0) < 4096, " ", pools(client)))  # 2: the sender ended early
    return 0


def test_a_slow_reader_holds_the_sender_back() raises:
    var server = start()
    var counts = List[Int](length=4, fill=0)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(held_back(server.port(), Int(counts.unsafe_ptr()), Int(Pointer(to=out)), "http", ""))
    server.stop()
    _ = server.join()
    assert_equal(len(out), 3)
    assert_equal(out[0], "1 True True")
    assert_equal(out[1], "1 True True")
    assert_equal(out[2], "1 True 0 idle, 0 active")
    assert_true(counts[0] > 0)


__async def dripper(port: Int, at: Int, dest: Int) -> Int:
    var client = make_client()
    var drip_req = make(flood_url(port, at, "/drip"))
    var o = __await client.open(drip_req)
    var stream = opened(o^, dest)
    var t = tally_new()
    var code = __await stream.next()
    while code == 1:
        tally_add(t, stream)
        code = __await stream.next()
    note(dest, String(tally_pieces(t) > 0, " ", tally_pieces(t) < 10, " ", code == ERR_CANCELLED))  # 0
    tally_free(t)
    return 0


__async def cancelled(port: Int, at: Int, dest: Int) -> Int:
    """A task cancelled while it waits for a piece: `next` says so, the
    task ends, and its stream's connection closes (the server's handler
    finds out at its next piece)."""
    var h = spawn(dripper(port, at, dest))
    _ = __await sleep_ms(400)
    h.cancel()
    _ = __await h^.join()
    var waited = 0
    while count(at, 1) == 0 and waited < 150:
        _ = __await sleep_ms(20)
        waited += 1
    note(dest, String(count(at, 1)))  # 1
    return 0


def test_a_task_cancelled_mid_stream() raises:
    var server = start()
    var counts = List[Int](length=4, fill=0)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(cancelled(server.port(), Int(counts.unsafe_ptr()), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    assert_equal(len(out), 2)
    assert_equal(out[0], "True True True")
    assert_equal(out[1], "1")
    assert_true(counts[1] == 1)


@no_inline
def said(events: ServerEvents) -> String:
    return String(events.event(), "|", events.data(), "|", events.id(), "|", events.retry_ms())


@always_inline
__async def listen(client: Client, request: Request, dest: Int, max_event: Int = 1048576) -> Int:
    var o = __await client.open(request)
    var events = ServerEvents(opened(o^, dest), max_event)
    var code = __await events.next()
    while code == 1:
        note(dest, said(events))
        code = __await events.next()
    note(dest, String(events.status(), " ", code, " ", events.error()))
    return 0


__async def event_streams(port: Int, dest: Int) -> Int:
    var client = make_client()
    var events_req = with_field(make(url(port, "/events")), "Accept", "text/event-stream")
    _ = __await listen(client, events_req, dest)  # 0-5
    note(dest, pools(client))  # 6
    _ = __await listen(client, events_req, dest, 12)  # 7, 8: a line past the limit
    note(dest, pools(client))  # 9
    return 0


def test_server_sent_events() raises:
    var server = start()
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(event_streams(server.port(), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    assert_equal(len(out), 10)
    assert_equal(out[0], "message|first||-1")
    assert_equal(out[1], "update|one\ntwo|7|-1")
    assert_equal(out[2], "message|split|7|1500")
    assert_equal(out[3], "message||7|1500")
    assert_equal(out[4], "message|last|7|1500")
    assert_equal(out[5], "200 0 ")
    assert_equal(out[6], "1 idle, 0 active")
    assert_equal(out[7], "message|first||-1")
    assert_equal(out[8], String("200 ", ERR_HTTP_LIMIT, " a server-sent event past the reader's limit"))
    assert_equal(out[9], "0 idle, 0 active")  # it took the pooled connection, and left mid-stream


def events_of(text: StringSpan, step: Int, mark: Bool = False) -> String:
    """The events in `text` (after a byte order mark, if `mark`), fed
    `step` bytes at a time."""
    var p = SseParser()
    var out = String()
    var all = List[UInt8]()
    if mark:
        all.append(0xEF)
        all.append(0xBB)
        all.append(0xBF)
    all.extend(text.as_bytes())
    var b = Span(all)
    var start = 0
    while start < len(b):
        var piece = b[start : min(start + step, len(b))]
        var at = 0
        while p.feed(piece, at):
            out += String("[", p.event, "|", p.data, "|", p.id, "]")
        start += step
    return String(out, p.retry_ms)


def test_event_stream_parsing() raises:
    var text = "data: a\n\nevent: e\rdata:b\rdata: c\r\rid: 1\ndata:  two spaces\n\n:note\nretry: 250\nretry: 1x\ndata\ndata\n\nid\ndata: no id\n\nother: x\ndata: d\r\n\r\nevent: gone\n\n"
    var want = "[message|a|][e|b\nc|][message| two spaces|1][message|\n|1][message|no id|][message|d|]250"
    assert_equal(events_of(text, 1), want)
    assert_equal(events_of(text, 3), want)
    assert_equal(events_of(text, 1000), want)
    assert_equal(events_of(text, 1, True), want)
    assert_equal(events_of(text, 2, True), want)
    assert_equal(events_of(text, 1000, True), want)
    assert_equal(events_of("data: unfinished\n", 5), "-1")
    var p = SseParser(8)
    var at = 0
    assert_false(p.feed(StringSlice("data: 0123456789\n\n").as_bytes(), at))
    assert_true(p.too_large)


@no_inline
def block(n: Int) -> String:
    return String("m") * n


@no_inline
def began(var o: TaskOutcome[Upload], dest: Int) -> Upload:
    """The upload, or (the failure noted) one that never began."""
    if o.is_success():
        return o.take_value()
    note(dest, failure(o))
    return Upload(0)


__async def uploads(port: Int, dest: Int, scheme: StaticString, ca: StaticString) -> Int:
    var client = make_client(ca)
    var host = host_for(scheme)
    var sum_req = with_field(make(url(port, "/sum", scheme, host), "POST"), "Content-Type", "text/plain")
    var large = block(300000)
    var data = Int(large.unsafe_ptr())
    var n = large.byte_length()
    var k = 0
    while k < 2:  # the second on the first's connection
        var o = __await client.send(sum_req)
        var up = began(o^, dest)
        var w1 = __await up.write("abc")
        var w2 = __await up.write_bytes(data, n)
        var w3 = __await up.write("")
        var w4 = __await up.write("xyz")
        var done = __await up.finish()
        note(dest, String(w1, w2, w3, w4, " ", whole(done^)))  # 0, 1
        var after = __await up.write("too late")
        var twice = __await up.finish()
        note(dest, String(after, " ", whole(twice^)))
        k += 1
    _ = large^
    note(dest, pools(client))  # 4
    var o2 = __await client.send(sum_req)
    var left = began(o2^, dest)
    _ = __await left.write("never finished")
    _ = left^
    note(dest, pools(client))  # 5: the unfinished upload's connection (the pooled one) is closed
    var whole_req = make(url(port, "/sum", scheme, host), "POST", "a body given whole")
    var o3 = __await client.send(whole_req)
    note(dest, failure(o3))  # 6
    # With its length declared: a Content-Length, and the pieces as they are.
    var o4 = __await client.send(sum_req, length=6)
    var sized = began(o4^, dest)
    var s1 = __await sized.write("abc")
    var s2 = __await sized.write("xyz")
    var done4 = __await sized.finish()
    note(dest, String(s1, s2, " ", whole(done4^)))  # 7
    var o5 = __await client.send(sum_req, length=4)
    var over = began(o5^, dest)
    var v1 = __await over.write("abc")
    var v2 = __await over.write("xyz")
    note(dest, String(v1, " ", v2 == ERR_HTTP_CLIENT))  # 8: more than it declared
    _ = over^
    var o6 = __await client.send(sum_req, length=10)
    var under = began(o6^, dest)
    _ = __await under.write("abc")
    var done6 = __await under.finish()
    note(dest, whole(done6^))  # 9: less than it declared
    # The response as a stream.
    var o7 = __await client.send(sum_req)
    var streamed = began(o7^, dest)
    _ = __await streamed.write("abcxyz")
    var o8 = __await streamed.respond()
    var back = opened(o8^, dest)
    var t = tally_new()
    var code = __await back.next()
    while code == 1:
        tally_add(t, back)
        code = __await back.next()
    tally_end(t, back, code, dest)  # 10
    return 0


comptime SUMMED = "POST|chunked|300006|"


def test_a_body_sent_in_pieces() raises:
    var server = start()
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(uploads(server.port(), Int(Pointer(to=out)), "http", ""))
    server.stop()
    _ = server.join()
    var total = 300000 * 109 + 97 + 98 + 99 + 120 + 121 + 122
    var finished = String(ERR_HTTP_CLIENT, " failed ", ERR_HTTP_CLIENT, ": the upload was already finished")
    assert_equal(len(out), 11)
    assert_equal(out[0], String("0000 200|", SUMMED, total, "|False"))
    assert_equal(out[1], finished)
    assert_equal(out[2], String("0000 200|", SUMMED, total, "|True"))
    assert_equal(out[3], finished)
    assert_equal(out[4], "1 idle, 0 active")
    assert_equal(out[5], "0 idle, 0 active")
    assert_equal(out[6], String("failed ", ERR_HTTP_CLIENT, ": a streamed request's body is written piece by piece, not given with it"))
    assert_equal(out[7], "00 200|POST||6|657|False")
    assert_equal(out[8], "0 True")
    assert_equal(out[9], String("failed ", ERR_HTTP_CLIENT, ": less written than the upload's declared length"))
    assert_equal(out[10], "200|POST|chunked|6|657|False|True|end")


@no_inline
def signed(var r: Request) -> Request:
    r.header("Authorization", "Bearer t")
    r.header("Content-Type", "text/plain")
    return r^


@no_inline
def as_given(mut r: Request, name: StaticString, value: StaticString):
    """A field whose name keeps the case it was written in, as one copied
    from elsewhere into `headers` does."""
    r.headers.append(Header(String(name), List[UInt8](value.as_bytes())))


@no_inline
def signed_as_given(var r: Request) -> Request:
    as_given(r, "Authorization", "Bearer t")
    as_given(r, "Cookie", "c=1")
    as_given(r, "PROXY-AUTHORIZATION", "Basic p")
    as_given(r, "Content-Type", "text/plain")
    return r^


@no_inline
def describing(var r: Request) -> Request:
    """With the four fields that describe a body, their names in the case
    they were written in, and one that only looks like them."""
    as_given(r, "Content-Type", "text/plain")
    as_given(r, "CONTENT-ENCODING", "identity")
    as_given(r, "Content-Language", "en")
    as_given(r, "content-LOCATION", "/here")
    as_given(r, "X-Content-Note", "kept")
    return r^


__async def changes_of_method(port: Int, dest: Int) -> Int:
    var client = make_client()
    # A POST, by each status.
    for status in [301, 302, 303, 307, 308]:
        var r = describing(make(url(port, String("/to-content?status=", status)), "POST", "a body"))
        var o = __await client.fetch(r)
        note(dest, whole(o^))
    # A PUT is a GET after a 303 only.
    for status in [303, 301, 302, 307]:
        var r = describing(make(url(port, String("/to-content?status=", status)), "PUT", "a body"))
        var o = __await client.fetch(r)
        note(dest, whole(o^))
    return 0


def test_a_redirect_that_changes_the_method_drops_what_describes_the_body() raises:
    # A 303, or a POST's 301 or 302, goes on as a GET with no body: then
    # without the four fields that describe one, whatever the case of
    # their names (`Header(String, List)` keeps a name as given). A 307 or
    # a 308, and a PUT's 301 or 302, repeat the request with all of them.
    var server = start()
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(changes_of_method(server.port(), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    assert_equal(len(out), 9)
    assert_equal(out[0], "200|GET|0|||||kept|True", "a POST's 301")
    assert_equal(out[1], "200|GET|0|||||kept|True", "a POST's 302")
    assert_equal(out[2], "200|GET|0|||||kept|True", "a POST's 303")
    assert_equal(out[3], "200|POST|6|text/plain|identity|en|/here|kept|True", "a POST's 307")
    assert_equal(out[4], "200|POST|6|text/plain|identity|en|/here|kept|True", "a POST's 308")
    assert_equal(out[5], "200|GET|0|||||kept|True", "a PUT's 303")
    assert_equal(out[6], "200|PUT|6|text/plain|identity|en|/here|kept|True", "a PUT's 301")
    assert_equal(out[7], "200|PUT|6|text/plain|identity|en|/here|kept|True", "a PUT's 302")
    assert_equal(out[8], "200|PUT|6|text/plain|identity|en|/here|kept|True", "a PUT's 307")


def to_its_own_origin(from_url: URL, to: URL) -> Bool:
    """A `follow` for `fetch`: no further than where the request went."""
    return from_url.same_origin(to)


__async def redirects(port: Int, other: Int, dest: Int) -> Int:
    var client = make_client()
    var r0 = make(url(port, "/hop3"))
    var o0 = __await client.fetch(r0)
    note(dest, whole(o0^))  # 0: three hops, to /hello
    var r1 = make(url(port, "/hop3"))
    var o1 = __await client.request(r1)
    note(dest, whole(o1^))  # 1: `request` follows nothing
    var r2 = make(url(port, "/hop3"))
    var o2 = __await client.fetch(r2, max_redirects=2)
    note(dest, whole(o2^))  # 2: the third redirect is the answer
    var r3 = make(url(port, "/loop"))
    var o3 = __await client.fetch(r3, max_redirects=4)
    note(dest, whole(o3^))  # 3
    var r4 = make(url(port, "/nowhere"))
    var o4 = __await client.fetch(r4)
    note(dest, whole(o4^))  # 4: no Location
    var r5 = make(url(port, "/odd"))
    var o5 = __await client.fetch(r5)
    note(dest, whole(o5^))  # 5: not http
    var r6 = signed(make(url(port, "/moved"), "POST", "a body"))
    var o6 = __await client.fetch(r6)
    note(dest, whole(o6^))  # 6: 302 after a POST: a GET, no body
    var r7 = signed(make(url(port, "/see-other"), "POST", "a body"))
    var o7 = __await client.fetch(r7)
    note(dest, whole(o7^))  # 7: 303
    var r8 = signed(make(url(port, "/kept"), "POST", "a body"))
    var o8 = __await client.fetch(r8)
    note(dest, whole(o8^))  # 8: 307 repeats the request
    var r9 = signed(make(url(port, "/kept-for-good"), "POST", "a body"))
    var o9 = __await client.fetch(r9)
    note(dest, whole(o9^))  # 9: 308 too
    var r10 = signed(make(url(port, String("/away?to=", other))))
    var o10 = __await client.fetch(r10)
    note(dest, whole(o10^))  # 10: another origin isn't given the credentials
    var r11 = signed(make(url(port, "/moved")))
    var o11 = __await client.fetch(r11)
    note(dest, whole(o11^))  # 11: the same origin is
    var r12 = make(url(port, "/loop"))
    var o12 = __await client.fetch(r12, max_redirects=1000000, deadline_ns=now_ns() + 200_000_000)
    note(dest, String(o12.is_success(), " ", o12.error.code == ERR_TIMED_OUT))  # 12: one deadline for all of it
    # Fields whose names aren't in lower case are the same fields.
    var r13 = signed_as_given(make(url(port, String("/kept-to?to=", other))))
    var o13 = __await client.fetch(r13)
    note(dest, whole(o13^))  # 13: another origin is given none of the three
    var r14 = signed_as_given(make(url(port, "/kept-to")))
    var o14 = __await client.fetch(r14)
    note(dest, whole(o14^))  # 14: the same origin all of them
    var r15 = signed_as_given(make(url(port, "/moved"), "POST", "a body"))
    var o15 = __await client.fetch(r15)
    note(dest, whole(o15^))  # 15: a POST that became a GET has no content type
    # The caller's say in each hop.
    var r16 = make(url(port, String("/away?to=", other)))
    var o16 = __await client.fetch(r16, follow=to_its_own_origin)
    note(dest, whole(o16^))  # 16: refused, the redirect is the answer
    var r17 = make(url(port, "/hop3"))
    var o17 = __await client.fetch(r17, follow=to_its_own_origin)
    note(dest, whole(o17^))  # 17: three hops it allows
    # A host that is a number isn't a URL this client takes.
    var r18 = make(url(port, String("/numbered?to=", port)))
    var o18 = __await client.fetch(r18)
    note(dest, whole(o18^))  # 18
    # Nor is a `Location` that isn't UTF-8. (It is taken apart by byte
    # slices: before it was checked first, this fetch ended the process.)
    var r19 = make(url(port, "/not-text"))
    var o19 = __await client.fetch(r19)
    note(dest, whole(o19^))  # 19
    return 0


def test_redirects() raises:
    var server = start()
    var other = start()
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(redirects(server.port(), other.port(), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    other.stop()
    _ = other.join()
    assert_equal(len(out), 20)
    assert_equal(out[0], "200|hello|True")
    assert_equal(out[1], "302|moved|True")
    assert_equal(out[2], "307|moved|True")
    assert_equal(out[3], "302|moved|True")
    assert_equal(out[4], "302|stay|True")
    assert_equal(out[5], "302|moved|True")
    assert_equal(out[6], "200|GET|0||Bearer t|True")
    assert_equal(out[7], "200|GET|0||Bearer t|True")
    assert_equal(out[8], "200|POST|6|text/plain|Bearer t|True")
    assert_equal(out[9], "200|POST|6|text/plain|Bearer t|True")
    assert_equal(out[10], "200|GET|0|text/plain||False")
    assert_equal(out[11], "200|GET|0|text/plain|Bearer t|True")
    assert_equal(out[12], "False True")
    assert_equal(out[13], "200||||text/plain|True")
    assert_equal(out[14], "200|Bearer t|c=1|Basic p|text/plain|True")
    assert_equal(out[15], "200|GET|0||Bearer t|True")
    assert_equal(out[16], "302|moved|True")
    assert_equal(out[17], "200|hello|True")
    assert_equal(out[18], "302|moved|True")
    assert_equal(out[19], "302|moved|True")


__async def relayed(port: Int, upstream: Int, at: Int, dest: Int) -> Int:
    var client = make_client()
    var request = make(url(port, String("/relay?to=", upstream, "&at=", at)))
    var o = __await client.open(request)
    var stream = opened(o^, dest)
    var t0 = now_ns()
    var first = __await stream.next()
    var second = __await stream.next()
    # Two pieces, 150 ms apart at the upstream, long before its 6 s are up.
    note(dest, String(stream.status(), " ", stream.header("x-upstream"), " ", first, second, " ", stream.text(), " ", now_ns() - t0 < 2_000_000_000))  # 0
    _ = stream^
    var waited = 0
    while (count(at, 1) == 0 or count(at, 2) == 0) and waited < 150:
        _ = __await sleep_ms(20)
        waited += 1
    note(dest, String(count(at, 1), count(at, 2)))  # 1: both handlers stopped
    return 0


def test_a_relay_stops_its_upstream() raises:
    var upstream = start()
    var server = start()
    var counts = List[Int](length=4, fill=0)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(relayed(server.port(), upstream.port(), Int(counts.unsafe_ptr()), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    upstream.stop()
    _ = upstream.join()
    assert_equal(len(out), 2)
    assert_equal(out[0], "200 200 11 d1; True")
    assert_equal(out[1], "11")
    assert_true(counts[1] == 1 and counts[2] == 1)


def at(base: StringSpan, location: StringSpan) raises -> String:
    var u = resolve_location(URL(base), location)
    return String("https" if u.secure else "http", "://", u.authority, u.target)


def test_redirect_locations() raises:
    var base = "http://example.test:8080/a/b/c?q=1"
    assert_equal(at(base, "https://Other.test/x?y#z"), "https://other.test/x?y")
    assert_equal(at(base, "//other.test/x"), "http://other.test/x")
    assert_equal(at(base, "/x/y"), "http://example.test:8080/x/y")
    assert_equal(at(base, "d"), "http://example.test:8080/a/b/d")
    assert_equal(at(base, "d/e?f=g"), "http://example.test:8080/a/b/d/e?f=g")
    assert_equal(at(base, "../d"), "http://example.test:8080/a/d")
    assert_equal(at(base, "../../../../d"), "http://example.test:8080/d")
    assert_equal(at(base, "./d/./e/../f/"), "http://example.test:8080/a/b/d/f/")
    assert_equal(at(base, "?r=2"), "http://example.test:8080/a/b/c?r=2")
    assert_equal(at(base, ""), "http://example.test:8080/a/b/c?q=1")
    assert_equal(at(base, "#only"), "http://example.test:8080/a/b/c?q=1")
    assert_equal(at(base, ".."), "http://example.test:8080/a/")
    assert_equal(at("https://example.test", "x"), "https://example.test/x")
    assert_equal(at("https://example.test/", "//other.test"), "https://other.test/")
    with assert_raises():
        _ = at(base, "ftp://example.test/")
    with assert_raises():
        _ = at(base, "mailto:someone@example.test")
    with assert_raises():
        _ = at(base, "http:no-slashes")
    assert_equal(at(base, "./a:b"), "http://example.test:8080/a/b/a:b")
    assert_equal(at(base, "/a:b"), "http://example.test:8080/a:b")
    assert_equal(at(base, "1a:b"), "http://example.test:8080/a/b/1a:b")


def test_a_streamed_request_head() raises:
    var out = List[UInt8]()
    var r = Request("http://example.test/up", "POST")
    r.header("Content-Type", "application/octet-stream")
    var e = encode_request(r, 1 << 20, out, True)
    assert_equal(e[0], 0)
    assert_equal(
        String(StringSlice(unsafe_from_utf8=Span(out))),
        "POST /up HTTP/1.1\r\nHost: example.test\r\ncontent-type: application/octet-stream\r\nTransfer-Encoding: chunked\r\n\r\n",
    )
    var given = Request("http://example.test/up", "POST", "whole")
    var out2 = List[UInt8]()
    assert_equal(encode_request(given, 1 << 20, out2, True)[0], ERR_HTTP_CLIENT)
    assert_equal(len(out2), 0)
    var named = Request("http://example.test/up", "POST")
    named.header("Transfer-Encoding", "chunked")
    assert_equal(encode_request(named, 1 << 20, out2, True)[0], ERR_HTTP_CLIENT)  # the client's to write
    # With a length; with another Host; asking to switch protocols.
    var sized = Request("http://10.0.0.7:8080/up", "PUT")
    sized.host = "files.example.test"
    var out3 = List[UInt8]()
    assert_equal(encode_request(sized, 1 << 20, out3, True, 12345)[0], 0)
    assert_equal(
        String(StringSlice(unsafe_from_utf8=Span(out3))),
        "PUT /up HTTP/1.1\r\nHost: files.example.test\r\nContent-Length: 12345\r\n\r\n",
    )
    sized.host = "bad\r\nhost"
    assert_equal(encode_request(sized, 1 << 20, out3, True, 12345)[0], ERR_HTTP_CLIENT)
    var ws = Request("http://example.test/feed")
    var out4 = List[UInt8]()
    assert_equal(encode_request(ws, 1 << 20, out4, upgrade="websocket")[0], 0)
    assert_equal(
        String(StringSlice(unsafe_from_utf8=Span(out4))),
        "GET /feed HTTP/1.1\r\nHost: example.test\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n",
    )
    assert_equal(encode_request(ws, 1 << 20, out4, upgrade="not a token")[0], ERR_HTTP_CLIENT)


__async def secure(port: Int, plain: Int, at: Int, dest: Int) -> Int:
    var client = make_client(DATA + "ca.pem")
    var parts_req = make(url(port, "/parts", "https", "localhost"))
    _ = __await read_all(client, parts_req, dest)  # 0
    var big_req = make(url(port, "/big", "https", "localhost"))
    _ = __await read_all(client, big_req, dest, False)  # 1
    note(dest, pools(client))  # 2
    var cut_req = make(url(port, "/cut", "https", "localhost"))
    _ = __await read_all(client, cut_req, dest)  # 3
    var events_req = make(url(port, "/events", "https", "localhost"))
    _ = __await listen(client, events_req, dest)  # 4-9
    var away_req = make(url(port, String("/away?to=", plain), "https", "localhost"))
    var o = __await client.fetch(away_req)
    note(dest, whole(o^))  # 10: https is never left for http
    var hop_req = make(url(port, "/hop3", "https", "localhost"))
    var o2 = __await client.fetch(hop_req)
    note(dest, whole(o2^))  # 11
    return 0


def test_streams_over_tls() raises:
    var server = start_tls()
    var plain = start()
    var counts = List[Int](length=4, fill=0)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(secure(server.port(), plain.port(), Int(counts.unsafe_ptr()), Int(Pointer(to=out))))
    var held = List[String]()
    var rt2 = Runtime()
    _ = rt2.block_on(held_back(server.port(), Int(counts.unsafe_ptr()), Int(Pointer(to=held)), "https", DATA + "ca.pem"))
    var sent = List[String]()
    var rt3 = Runtime()
    _ = rt3.block_on(uploads(server.port(), Int(Pointer(to=sent)), "https", DATA + "ca.pem"))
    server.stop()
    _ = server.join()
    plain.stop()
    _ = plain.join()
    assert_equal(len(out), 12)
    assert_equal(out[0], "200|p0;p1;p2;p3;|True|True|end")
    assert_equal(out[1], String("200|1048576 bytes, sum ", 65536 * 1122, "|True|True|end"))
    assert_equal(out[2], "1 idle, 0 active")
    assert_true(out[3].startswith("200|only this much|False|True|stopped "), out[3])
    assert_equal(out[4], "message|first||-1")
    assert_equal(out[8], "message|last|7|1500")
    assert_equal(out[9], "200 0 ")
    assert_equal(out[10], "302|moved|True")
    assert_equal(out[11], "200|hello|True")
    assert_equal(len(held), 3)
    assert_equal(held[0], "1 True True")
    assert_equal(held[1], "1 True True")
    assert_equal(held[2], "1 True 0 idle, 0 active")
    var total = 300000 * 109 + 97 + 98 + 99 + 120 + 121 + 122
    assert_equal(len(sent), 11)
    assert_equal(sent[7], "00 200|POST||6|657|False")
    assert_equal(sent[10], "200|POST|chunked|6|657|False|True|end")
    assert_equal(sent[0], String("0000 200|", SUMMED, total, "|False"))
    assert_equal(sent[2], String("0000 200|", SUMMED, total, "|True"))
    assert_equal(sent[5], "0 idle, 0 active")
    assert_true(counts[0] > 0 and counts[1] == 1)  # (and the handlers' counters outlive the server)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
