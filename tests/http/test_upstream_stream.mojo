# The reverse proxy passing bodies on as they come
# (mojo_http/http/upstream.mojo): a front server whose fallback forwards
# to a back server, both here, read through the outbound client's streams.
# A response longer than the proxy holds, whole and byte for byte; a
# chunked one whose pieces arrive when they were sent, not at the end;
# server-sent events; HEAD; all of them over one upstream connection,
# back in the pool each time. An upstream that breaks off part way (with a
# length, and chunked) cuts the client's response short; one that stops
# sending is cut at the idle limit. A client that stops reading stops the
# upstream (256 MiB to send), and one that leaves stops its handler.
# Streams don't use up the pool. The same through a group, and to an
# upstream over TLS. And request bodies the other way: 12 MiB with a
# length (more than a server reads whole) and 3 MiB in chunks arrive
# byte for byte, with the fields a forwarded request has; an upstream
# that reads slowly slows the client's writes; a client that leaves part
# way stops the upstream's handler; an upstream that isn't there is a 502.
# And a request that is whole, its client gone while the upstream still
# works on it: the upstream's handler is told. And one pipelined behind a
# response that turns out to be a stream: it goes to another connection
# when the first is lent, and is answered long before the stream ends.

from std.ffi import _Global
from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.client.client import Client, ClientTlsConfig, ResponseStream, ServerEvents, Upload
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import Request as OutRequest, Response as OutResponse
from mojo_http.http import HttpServer, Request, Response, Router
from mojo_http.http.upstream import Upstream, UpstreamConfig, Upstreams
from mojo_http.runtime import Runtime, now_ns, sleep_ms, spawn
from mojo_http.tls.client import VERIFY_CA


# ---------------------------------------------------------------- the back


def _no_counts() -> List[Int]:
    return List[Int](length=8, fill=0)


@no_inline
def counts() -> Pointer[List[Int], MutUntrackedOrigin]:
    """0: pieces the flood sent; 1: floods stopped early; 2: other
    handlers stopped early; 3: bytes of request bodies read; 4: request
    bodies that broke off; 6: ticks."""
    try:
        return _Global["test_upstream_stream.counts", _no_counts].get_or_create_ptr()
    except:
        abort("no counts")


@no_inline
def bump(slot: Int):
    counts()[][slot] += 1


@no_inline
def count(slot: Int) -> Int:
    return counts()[][slot]


@no_inline
def moved() -> Bool:
    """Whether the flood has sent anything since this was last asked."""
    var now = counts()[][0]
    var changed = now != counts()[][5]
    counts()[][5] = now
    return changed


def hello(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.text("hello")


def tick(req: Request, res: Response):
    """Counted: how many times the upstream was asked."""
    bump(6)
    res.text("tick")


__async def big(req: Request, res: Response) -> Int:
    """4 MiB with a Content-Length, 64 KiB at a time."""
    res.content_length(4194304)
    var piece = String("0123456789abcdef") * 4096
    var data = Int(piece.unsafe_ptr())
    var n = piece.byte_length()
    var i = 0
    while i < 64:
        if __await res.send_bytes(data, n) != 0:
            break
        i += 1
    _ = piece^
    return 0


__async def big_cut(req: Request, res: Response) -> Int:
    """4 MiB declared, 1 MiB sent: the server cuts the response short."""
    res.content_length(4194304)
    var piece = String("0123456789abcdef") * 4096
    var data = Int(piece.unsafe_ptr())
    var n = piece.byte_length()
    var i = 0
    while i < 16:
        if __await res.send_bytes(data, n) != 0:
            break
        i += 1
    _ = piece^
    return 1


__async def flood(req: Request, res: Response) -> Int:
    """256 MiB, 64 KiB at a time, each piece counted."""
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


__async def drip(req: Request, res: Response) -> Int:
    """Five pieces, 80 ms apart (`?n=` for more)."""
    var n = req.query_int("n", 5)
    var i = 0
    while i < n:
        if __await res.send(String("d", i, ";")) != 0:
            break
        _ = __await sleep_ms(80)
        if req.context().cancelled():
            break
        i += 1
    if i < n:
        bump(2)
    return 0


__async def chunk_cut(req: Request, res: Response) -> Int:
    """Two pieces, then the handler fails: no last chunk."""
    _ = __await res.send("a;")
    _ = __await sleep_ms(60)
    _ = __await res.send("b;")
    _ = __await sleep_ms(60)
    return 1


__async def stall(req: Request, res: Response) -> Int:
    """A piece, then nothing for three seconds."""
    _ = __await res.send("s0;")
    _ = __await sleep_ms(3000)
    _ = __await res.send("s1;")
    return 0


__async def events(req: Request, res: Response) -> Int:
    res.header("Content-Type", "text/event-stream")
    var i = 0
    while i < 3:
        if __await res.send(String("id: ", i, "\ndata: tick ", i, "\n\n")) != 0:
            break
        _ = __await sleep_ms(80)
        i += 1
    return 0


@no_inline
def take(req: Request, at: Int):
    """Add the piece just read to the sum at `at` and its length to the
    count after it (in memory: two values a suspending loop changes can't
    both be read after it, on this compiler)."""
    var b = req.chunk_bytes()
    var total = 0
    for i in range(len(b)):
        total += Int(b[i])
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=at)
    p[] += total
    p[1] += len(b)
    counts()[][3] += len(b)


@no_inline
def sum_new() -> Int:
    var p = unsafe_alloc[Int](2)
    p[] = 0
    p[1] = 0
    return Int(p)


@no_inline
def sum_end(at: Int, req: Request, res: Response):
    """What came: the method, how it was framed, the bytes and their sum,
    and the fields a forwarded request has."""
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=at)
    res.text(String(req.method(), "|", req.header("transfer-encoding"), "|", req.header("content-length"), "|", p[1], "|", p[], "|",
                    req.header("host"), "|", req.header("x-forwarded-for"), "|", req.header("x-forwarded-host"), "|", req.header("x-tag")))
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Int](count=2)))


__async def sum(req: Request, res: Response) -> Int:
    """Read the body as it comes (`?slow=1`: a millisecond a piece)."""
    var slow = req.query_int("slow")
    var at = sum_new()
    var n = __await req.read()
    while n > 0:
        take(req, at)
        if slow > 0:
            _ = __await sleep_ms(1)
        n = __await req.read()
    if n < 0:
        bump(4)
    sum_end(at, req, res)
    return 0


__async def wait(req: Request, res: Response) -> Int:
    """Three seconds, unless its client goes first."""
    var st = __await req.context().sleep_ms(3000)
    if st.code != 0:
        bump(2)
    res.text("waited")
    return 0


def back_routes() -> Router:
    var r = Router()
    r.get[wait]("/wait")
    r.get("/tick", tick)
    r.post[sum]("/sum")
    r.get("/hello", hello)
    r.get[big]("/big")
    r.get[big_cut]("/bigcut")
    r.get[flood]("/flood")
    r.get[drip]("/drip")
    r.get[chunk_cut]("/chunkcut")
    r.get[stall]("/stall")
    r.get[events]("/events")
    return r^


# --------------------------------------------------------------- the front


@fieldwise_init
struct _Ports(Movable):
    var back: Int
    var tls: Int


def _no_ports() -> _Ports:
    return _Ports(0, 0)


@no_inline
def _ports() -> Pointer[_Ports, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_stream.ports", _no_ports].get_or_create_ptr()
    except:
        abort("no ports")


# Each test has its own upstream, made at its first request: by then the
# test has started its back server and said where it listens.


def _make_main() -> Upstream:
    try:
        var cfg = UpstreamConfig(String("http://127.0.0.1:", _ports()[].back), max_conns=4)
        cfg.stream_idle_ms = 400
        return Upstream(cfg^)
    except e:
        abort(String(e))


def _make_plain() -> Upstream:
    try:
        return Upstream(String("http://127.0.0.1:", _ports()[].back), max_conns=4)
    except e:
        abort(String(e))


def _make_one() -> Upstream:
    try:
        return Upstream(String("http://127.0.0.1:", _ports()[].back), max_conns=1)
    except e:
        abort(String(e))


def _make_uploads() -> Upstream:
    try:
        return Upstream(String("http://127.0.0.1:", _ports()[].back), max_conns=4)
    except e:
        abort(String(e))


def _make_nowhere() -> Upstream:
    try:
        return Upstream(String("http://127.0.0.1:", _ports()[].tls), max_conns=4)
    except e:
        abort(String(e))


def _make_queued() -> Upstream:
    """One connection, and a body held 300 ms before it is passed on as
    it comes: long enough for a request to be pipelined behind it."""
    try:
        var cfg = UpstreamConfig(String("http://127.0.0.1:", _ports()[].back), max_conns=1)
        cfg.stream_after_ms = 300
        return Upstream(cfg^)
    except e:
        abort(String(e))


@no_inline
def _queued() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_stream.queued", _make_queued].get_or_create_ptr()
    except:
        abort("no upstream")


__async def forward_queued(req: Request, res: Response) -> Int:
    return __await _queued()[].forward(req, res)


def front_queued() -> Router:
    var r = Router()
    r.fallback[forward_queued]()
    return r^


def _make_leaver() -> Upstream:
    try:
        return Upstream(String("http://127.0.0.1:", _ports()[].back), max_conns=4)
    except e:
        abort(String(e))


@no_inline
def _leaver() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_stream.leaver", _make_leaver].get_or_create_ptr()
    except:
        abort("no upstream")


__async def forward_leaver(req: Request, res: Response) -> Int:
    return __await _leaver()[].forward(req, res)


def front_leaver() -> Router:
    var r = Router()
    r.fallback[forward_leaver]()
    return r^


def _make_group() -> Upstreams:
    try:
        var urls = List[String]()
        urls.append(String("http://127.0.0.1:", _ports()[].back))
        return Upstreams(urls)
    except e:
        abort(String(e))


def _make_tls() -> Upstream:
    try:
        var secure = UpstreamConfig(String("https://127.0.0.1:", _ports()[].tls), max_conns=4)
        secure.ca_file = "tests/tls/data/test_ecdsa_cert.pem"
        secure.verify = VERIFY_CA
        return Upstream(secure^)
    except e:
        abort(String(e))


@no_inline
def _main() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_stream.main", _make_main].get_or_create_ptr()
    except:
        abort("no upstream")


@no_inline
def _plain() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_stream.plain", _make_plain].get_or_create_ptr()
    except:
        abort("no upstream")


@no_inline
def _one() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_stream.one", _make_one].get_or_create_ptr()
    except:
        abort("no upstream")


@no_inline
def _uploads() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_stream.uploads", _make_uploads].get_or_create_ptr()
    except:
        abort("no upstream")


@no_inline
def _nowhere() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_stream.nowhere", _make_nowhere].get_or_create_ptr()
    except:
        abort("no upstream")


@no_inline
def _group() -> Pointer[Upstreams, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_stream.group", _make_group].get_or_create_ptr()
    except:
        abort("no upstream")


@no_inline
def _tls() -> Pointer[Upstream, MutUntrackedOrigin]:
    try:
        return _Global["test_upstream_stream.tls", _make_tls].get_or_create_ptr()
    except:
        abort("no upstream")


__async def forward(req: Request, res: Response) -> Int:
    return __await _main()[].forward(req, res)


__async def forward_plain(req: Request, res: Response) -> Int:
    return __await _plain()[].forward(req, res)


__async def forward_uploads(req: Request, res: Response) -> Int:
    if req.path() == "/nowhere":
        return __await _nowhere()[].forward(req, res)
    return __await _uploads()[].forward(req, res)


def front_uploads() -> Router:
    var r = Router()
    r.fallback[forward_uploads]()
    return r^


__async def forward_one(req: Request, res: Response) -> Int:
    return __await _one()[].forward(req, res)


__async def forward_group(req: Request, res: Response) -> Int:
    return __await _group()[].forward(req, res)


__async def forward_tls(req: Request, res: Response) -> Int:
    return __await _tls()[].forward(req, res)


def conns(req: Request, res: Response):
    """This worker's connections to the upstream."""
    res.text(String(_main()[].connections()))


def front_routes() -> Router:
    var r = Router()
    r.get("/conns", conns)
    r.fallback[forward]()
    return r^


def front_plain() -> Router:
    var r = Router()
    r.fallback[forward_plain]()
    return r^


def front_one() -> Router:
    var r = Router()
    r.fallback[forward_one]()
    return r^


def front_group() -> Router:
    var r = Router()
    r.fallback[forward_group]()
    return r^


def front_tls() -> Router:
    var r = Router()
    r.fallback[forward_tls]()
    return r^


# -------------------------------------------------------------- the client


@no_inline
def make_client() -> Client:
    try:
        return Client(ClientTlsConfig(), capacity=16, per_origin=4)
    except e:
        abort(String(e))


@no_inline
def make(port: Int, path: StringSpan, method: StaticString = "GET") -> OutRequest:
    try:
        return OutRequest(String("http://127.0.0.1:", port, path), method)
    except e:
        abort(String(e))


@no_inline
def note(dest: Int, var text: String):
    Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=dest)[].append(text^)


@no_inline
def opened(var o: TaskOutcome[ResponseStream], dest: Int) -> ResponseStream:
    """The stream, or (the failure noted) one that was never opened."""
    if o.is_success():
        return o.take_value()
    note(dest, String("failed ", o.error.code, ": ", o.error.message))
    return ResponseStream(0)


@no_inline
def whole(var o: TaskOutcome[OutResponse]) -> String:
    if not o.is_success():
        return String("failed ", o.error.code, ": ", o.error.message)
    var r = o.take_value()
    var length = String()
    for h in r.headers:
        if h.name == "content-length":
            length = String(StringSlice(unsafe_from_utf8=Span(h.value)))
    return String(r.status, "|", StringSlice(unsafe_from_utf8=Span(r.body)), "|", length)


struct Tally(Movable):
    """What a stream gave: its text (or its size and sum), when its first
    piece came and when it ended."""

    var text: String
    var keep: Bool
    var bytes: Int
    var total: Int
    var pieces: Int
    var started: Int
    var first: Int

    def __init__(out self, keep: Bool):
        self.text = String()
        self.keep = keep
        self.bytes = 0
        self.total = 0
        self.pieces = 0
        self.started = now_ns()
        self.first = 0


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
    if p[].pieces == 0:
        p[].first = now_ns()
    p[].pieces += 1
    p[].bytes += len(piece)
    if p[].keep:
        p[].text += stream.text()
    else:
        for i in range(len(piece)):
            p[].total += Int(piece[i])


@no_inline
def tally_pieces(t: Int) -> Int:
    return TallyPtr(unsafe_from_address=t)[].pieces


@no_inline
def tally_end(t: Int, stream: ResponseStream, code: Int, dest: Int):
    """Note the status, the body (or its size and sum), the declared
    length, whether the first piece came in the first half of the time it
    all took, whether that was under a second and a half, and how it
    ended."""
    var p = TallyPtr(unsafe_from_address=t)
    if stream.status() != 0:
        var took = now_ns() - p[].started
        var early = p[].pieces > 0 and (p[].first - p[].started) * 2 < took
        var body = p[].text.copy() if p[].keep else String(p[].bytes, " bytes, sum ", p[].total)
        var end = String("end") if code == 0 else String("stopped: ", stream.error())
        note(dest, String(stream.status(), "|", body, "|", stream.length(), "|", early, "|", took < 1_500_000_000, "|", end))
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Tally].single()))


@no_inline
def tally_free(t: Int):
    var p = TallyPtr(unsafe_from_address=t)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Tally].single()))


@always_inline
__async def read_all(client: Client, request: OutRequest, dest: Int, keep: Bool = True) -> Int:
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
def said(events: ServerEvents) -> String:
    return String(events.event(), ":", events.data(), ":", events.id())


__async def passed_on(port: Int, dest: Int) -> Int:
    var client = make_client()
    var big_req = make(port, "/big")
    _ = __await read_all(client, big_req, dest, False)  # 0
    var hello_req = make(port, "/hello")
    var o1 = __await client.request(hello_req)
    note(dest, whole(o1^))  # 1
    var drip_req = make(port, "/drip")
    _ = __await read_all(client, drip_req, dest)  # 2
    var head_req = make(port, "/big", "HEAD")
    var o3 = __await client.request(head_req)
    note(dest, whole(o3^))  # 3
    var events_req = make(port, "/events")
    var o4 = __await client.open(events_req)
    var events = ServerEvents(opened(o4^, dest))
    var t0 = now_ns()
    var first = __await events.next()
    var first_at = now_ns() - t0
    note(dest, String(first, " ", said(events), " ", first_at < 150_000_000))  # 4: the first event, long before the last
    var code = __await events.next()
    while code == 1:
        note(dest, said(events))  # 5, 6
        code = __await events.next()
    note(dest, String(code))  # 7
    _ = events^
    var conns_req = make(port, "/conns")
    var o8 = __await client.request(conns_req)
    note(dest, whole(o8^))  # 8: one connection did all of it
    var cut_req = make(port, "/bigcut")
    _ = __await read_all(client, cut_req, dest, False)  # 9
    var chunk_cut_req = make(port, "/chunkcut")
    _ = __await read_all(client, chunk_cut_req, dest)  # 10
    var stall_req = make(port, "/stall")
    _ = __await read_all(client, stall_req, dest)  # 11
    var o12 = __await client.request(hello_req)
    note(dest, whole(o12^))  # 12: and the proxy goes on
    return 0


def start_back() raises -> HttpServer:
    var back = HttpServer.start(back_routes(), "127.0.0.1", 0, workers=1)
    _ports()[].back = back.port()
    return back^


def test_responses_passed_on_as_they_come() raises:
    var back = start_back()
    var front = HttpServer.start(front_routes(), "127.0.0.1", 0, workers=1)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(passed_on(front.port(), Int(Pointer(to=out))))
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    back.stop()
    _ = back.join()
    while len(out) < 13:
        out.append("missing")
    assert_true(out[0].startswith(String("200|4194304 bytes, sum ", 262144 * 1122, "|4194304|")), out[0])
    assert_true(out[0].endswith("|end"), out[0])
    assert_equal(out[1], "200|hello|5")
    assert_equal(out[2], "200|d0;d1;d2;d3;d4;|-1|True|True|end")
    assert_equal(out[3], "200||4194304")
    assert_equal(out[4], "1 message:tick 0:0 True")
    assert_equal(out[5], "message:tick 1:1")
    assert_equal(out[6], "message:tick 2:2")
    assert_equal(out[7], "0")
    assert_equal(out[8], "200|1|1")
    assert_true(out[9].startswith("200|1048576 bytes, sum "), out[9])
    assert_true(out[9].endswith("stopped: the connection closed before the response was complete"), out[9])
    assert_true(out[10].startswith("200|a;b;|-1|"), out[10])
    assert_true(out[10].endswith("stopped: the connection closed before the response was complete"), out[10])
    # One piece, then cut at the proxy's idle limit (0.4 s), not after the
    # upstream's three seconds.
    assert_true(out[11].startswith("200|s0;|-1|"), out[11])
    assert_true(out[11].endswith("|True|stopped: the connection closed before the response was complete"), out[11])
    assert_equal(out[12], "200|hello|5")


__async def held_back(port: Int, dest: Int) -> Int:
    """The client stops: so does the upstream, the proxy holding one piece.
    The client goes on: so does the upstream. The client leaves: the
    upstream's handler is told."""
    var client = make_client()
    var flood_req = make(port, "/flood")
    var o = __await client.open(flood_req)
    var stream = opened(o^, dest)
    var first = __await stream.next()
    # Until what lies between has filled: then nothing more is sent.
    var tries = 0
    while moved() and tries < 40:
        _ = __await sleep_ms(250)
        tries += 1
    var sent = count(0)
    _ = __await sleep_ms(300)
    var later = count(0)
    note(dest, String(first, " ", sent > 0, " ", sent == later, " ", sent < 1024))  # 0: stopped, under 64 MiB of 256
    var t = tally_new(False)
    var code = 1
    while code == 1 and tally_pieces(t) < 3000:
        code = __await stream.next()
        tally_add(t, stream)
    _ = __await sleep_ms(50)
    note(dest, String(code, " ", count(0) > later))  # 1: moving again
    tally_free(t)
    _ = stream^
    var waited = 0
    while count(1) == 0 and waited < 150:
        _ = __await sleep_ms(20)
        waited += 1
    note(dest, String(count(1), " ", count(0) < 4096))  # 2: the upstream's handler stopped early
    var hello_req = make(port, "/hello")
    var o2 = __await client.request(hello_req)
    note(dest, whole(o2^))  # 3
    return 0


def test_a_slow_client_holds_the_upstream_back() raises:
    var back = start_back()
    var front = HttpServer.start(front_plain(), "127.0.0.1", 0, workers=1)
    counts()[][0] = 0
    counts()[][1] = 0
    counts()[][5] = -1
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(held_back(front.port(), Int(Pointer(to=out))))
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    back.stop()
    _ = back.join()
    while len(out) < 4:
        out.append("missing")
    assert_equal(out[0], "1 True True True")
    assert_equal(out[1], "1 True")
    assert_equal(out[2], "1 True")
    assert_equal(out[3], "200|hello|5")


__async def beside_a_stream(port: Int, dest: Int) -> Int:
    """A pool of one connection, lent to a stream: other requests get
    connections of their own meanwhile."""
    var client = make_client()
    var drip_req = make(port, "/drip?n=12")
    var o = __await client.open(drip_req)
    var stream = opened(o^, dest)
    var first = __await stream.next()
    var hello_req = make(port, "/hello")
    var t0 = now_ns()
    var o1 = __await client.request(hello_req)
    var o2 = __await client.request(hello_req)
    note(dest, String(first, " ", whole(o1^), " ", whole(o2^), " ", now_ns() - t0 < 500_000_000))  # 0
    var t = tally_new()
    var code = __await stream.next()
    while code == 1:
        tally_add(t, stream)
        code = __await stream.next()
    note(dest, String(code, " ", tally_pieces(t) > 3))  # 1: and the stream went on to its end
    tally_free(t)
    return 0


def test_streams_do_not_use_up_the_pool() raises:
    var back = start_back()
    var front = HttpServer.start(front_one(), "127.0.0.1", 0, workers=1)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(beside_a_stream(front.port(), Int(Pointer(to=out))))
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    back.stop()
    _ = back.join()
    while len(out) < 2:
        out.append("missing")
    assert_equal(out[0], "1 200|hello|5 200|hello|5 True")
    assert_equal(out[1], "0 True")


__async def two_ways(group_port: Int, tls_port: Int, dest: Int) -> Int:
    var client = make_client()
    var g_big = make(group_port, "/big")
    _ = __await read_all(client, g_big, dest, False)  # 0
    var g_drip = make(group_port, "/drip")
    _ = __await read_all(client, g_drip, dest)  # 1
    var t_big = make(tls_port, "/big")
    _ = __await read_all(client, t_big, dest, False)  # 2
    var t_drip = make(tls_port, "/drip")
    _ = __await read_all(client, t_drip, dest)  # 3
    var t_cut = make(tls_port, "/bigcut")
    _ = __await read_all(client, t_cut, dest, False)  # 4
    var t_hello = make(tls_port, "/hello")
    var o = __await client.request(t_hello)
    note(dest, whole(o^))  # 5
    return 0


@no_inline
def post(port: Int, path: StringSpan) -> OutRequest:
    try:
        var r = OutRequest(String("http://127.0.0.1:", port, path), "POST")
        r.header("X-Tag", "kept")
        r.header("X-Forwarded-For", "203.0.113.9")
        return r^
    except e:
        abort(String(e))


@no_inline
def began(var o: TaskOutcome[Upload], dest: Int) -> Upload:
    if o.is_success():
        return o.take_value()
    note(dest, String("failed ", o.error.code, ": ", o.error.message))
    return Upload(0)


@no_inline
def left_behind(total: Int) -> Int:
    """How much of what the client has written the upstream hasn't read."""
    return total - count(3)


__async def uploads(port: Int, dest: Int) -> Int:
    var client = make_client()
    var block = String("0123456789abcdef") * 4096  # 64 KiB
    var data = Int(block.unsafe_ptr())
    var size = block.byte_length()
    # 12 MiB with its length: more than a server reads whole.
    var sized_req = post(port, "/sum")
    var o1 = __await client.send(sized_req, length=192 * 65536)
    var up1 = began(o1^, dest)
    var k = 0
    var w = 0
    while k < 192 and w == 0:
        w = __await up1.write_bytes(data, size)
        k += 1
    var done1 = __await up1.finish()
    note(dest, whole(done1^))  # 0
    # 3 MiB with no length.
    var chunked_req = post(port, "/sum")
    var o2 = __await client.send(chunked_req)
    var up2 = began(o2^, dest)
    k = 0
    w = 0
    while k < 48 and w == 0:
        w = __await up2.write_bytes(data, size)
        k += 1
    var done2 = __await up2.finish()
    note(dest, whole(done2^))  # 1
    # An upstream that reads slowly: the client's writes wait for it.
    var before = count(3)
    var slow_req = post(port, "/sum?slow=1")
    var o3 = __await client.send(slow_req, length=1024 * 65536)
    var up3 = began(o3^, dest)
    k = 0
    w = 0
    while k < 1024 and w == 0:
        w = __await up3.write_bytes(data, size)
        k += 1
    note(dest, String(w, " ", left_behind(before + 1024 * 65536) < 40 * 1048576))  # 2: 64 MiB written, most of it read
    var done3 = __await up3.finish()
    note(dest, whole(done3^))  # 3
    # A client that leaves part way.
    var gone_req = post(port, "/sum?slow=1")
    var o4 = __await client.send(gone_req, length=1024 * 65536)
    var up4 = began(o4^, dest)
    k = 0
    w = 0
    while k < 16 and w == 0:
        w = __await up4.write_bytes(data, size)
        k += 1
    _ = up4^
    var waited = 0
    while count(4) == 0 and waited < 150:
        _ = __await sleep_ms(20)
        waited += 1
    note(dest, String(w, " ", count(4)))  # 4: the upstream's handler saw its body break off
    # An upstream that isn't there.
    var nowhere_req = post(port, "/nowhere")
    var o5 = __await client.send(nowhere_req)
    var up5 = began(o5^, dest)
    _ = __await up5.write_bytes(data, size)
    var done5 = __await up5.finish()
    note(dest, whole(done5^))  # 5
    _ = block^
    return 0


def test_request_bodies_passed_on_as_they_come() raises:
    var back = start_back()
    _ports()[].tls = closed_port()
    var front = HttpServer.start(front_uploads(), "127.0.0.1", 0, workers=1)
    counts()[][3] = 0
    counts()[][4] = 0
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(uploads(front.port(), Int(Pointer(to=out))))
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    back.stop()
    _ = back.join()
    while len(out) < 6:
        out.append("missing")
    var host = String("127.0.0.1:", front.port())
    var fields = String("|", host, "|203.0.113.9, 127.0.0.1|", host, "|kept|")
    var sized = String("200|POST||", 192 * 65536, "|", 192 * 65536, "|", 192 * 4096 * 1122, fields)
    assert_true(out[0].startswith(sized), out[0])
    var chunked = String("200|POST|chunked||", 48 * 65536, "|", 48 * 4096 * 1122, fields)
    assert_true(out[1].startswith(chunked), out[1])
    assert_equal(out[2], "0 True")
    var slow = String("200|POST||", 1024 * 65536, "|", 1024 * 65536, "|", 1024 * 4096 * 1122, fields)
    assert_true(out[3].startswith(slow), out[3])
    assert_equal(out[4], "0 1")
    assert_true(out[5].startswith("502|502 Bad Gateway"), out[5])


__async def dripped(port: Int, dest: Int) -> Int:
    """Read the upstream's eight pieces (640 ms of them) to their end."""
    var client = make_client()
    var drip_req = make(port, "/drip?n=8")
    _ = __await read_all(client, drip_req, dest)
    return 0


__async def behind(port: Int, dest: Int) -> Int:
    """A request sent while the pool's one connection is still gathering a
    response that will turn out to be a stream: pipelined behind it. When
    the connection is lent, the request (a GET: it may be repeated) goes
    to a connection of its own, and the copy already on the wire leaves a
    stand-in, whose answer is read and dropped after the stream."""
    var h = spawn(dripped(port, dest))
    _ = __await sleep_ms(60)
    var client = make_client()
    var tick_req = make(port, "/tick")
    var t0 = now_ns()
    var o = __await client.request(tick_req)
    var took = now_ns() - t0
    note(dest, String(whole(o^), " ", took > 100_000_000, " ", took < 520_000_000))  # 0: it waited for the lending, not for the stream
    _ = __await h^.join()  # 1: the stream, whole
    var waited = 0
    while count(6) < 2 and waited < 100:
        _ = __await sleep_ms(20)
        waited += 1
    var again = __await client.request(tick_req)
    note(dest, String(whole(again^), " ", count(6)))  # 2: in step still; the upstream was asked three times in all
    return 0


def test_a_request_behind_a_response_that_becomes_a_stream() raises:
    var back = start_back()
    var front = HttpServer.start(front_queued(), "127.0.0.1", 0, workers=1)
    counts()[][6] = 0
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(behind(front.port(), Int(Pointer(to=out))))
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    back.stop()
    _ = back.join()
    while len(out) < 3:
        out.append("missing")
    assert_equal(out[0], "200|tick|4 True True")
    assert_equal(out[1], "200|d0;d1;d2;d3;d4;d5;d6;d7;|-1|True|True|end")
    assert_equal(out[2], "200|tick|4 3")


__async def left(port: Int, dest: Int) -> Int:
    """A client gives up on a request the upstream is still working on."""
    var client = make_client()
    var before = count(2)
    var wait_req = make(port, "/wait")
    var o = __await client.request(wait_req, now_ns() + 200_000_000)
    note(dest, String(o.is_success()))  # 0: its deadline passed, and it closed its connection
    var waited = 0
    while count(2) == before and waited < 60:
        _ = __await sleep_ms(20)
        waited += 1
    note(dest, String(count(2) - before, " ", waited < 60))  # 1: the upstream's handler was told, well inside its three seconds
    var hello_req = make(port, "/hello")
    var o2 = __await client.request(hello_req)
    note(dest, whole(o2^))  # 2: and the proxy goes on, on a new connection
    return 0


def test_a_client_that_leaves_is_told_to_the_upstream() raises:
    var back = start_back()
    var front = HttpServer.start(front_leaver(), "127.0.0.1", 0, workers=1)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(left(front.port(), Int(Pointer(to=out))))
    _ = rt^
    front.shutdown(2000)
    _ = front.join()
    back.stop()
    _ = back.join()
    while len(out) < 3:
        out.append("missing")
    assert_equal(out[0], "False")
    assert_equal(out[1], "1 True")
    assert_equal(out[2], "200|hello|5")


def closed_port() raises -> Int:
    """A port nothing listens on: a server's, once it has stopped."""
    var s = HttpServer.start(back_routes(), "127.0.0.1", 0, workers=1)
    var p = s.port()
    s.stop()
    _ = s.join()
    return p


def read_text(name: StringSpan) raises -> String:
    with open(String("tests/tls/data/", name), "r") as f:
        return f.read()


def test_through_a_group_and_over_tls() raises:
    var back = start_back()
    var secure = HttpServer.start_tls(
        back_routes(), "127.0.0.1", 0, read_text("test_ecdsa_cert.pem"), read_text("test_ecdsa_key.pem"), workers=1
    )
    _ports()[].tls = secure.port()
    var by_group = HttpServer.start(front_group(), "127.0.0.1", 0, workers=1)
    var by_tls = HttpServer.start(front_tls(), "127.0.0.1", 0, workers=1)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(two_ways(by_group.port(), by_tls.port(), Int(Pointer(to=out))))
    _ = rt^
    by_group.shutdown(2000)
    _ = by_group.join()
    by_tls.shutdown(2000)
    _ = by_tls.join()
    back.stop()
    _ = back.join()
    secure.stop()
    _ = secure.join()
    while len(out) < 6:
        out.append("missing")
    var big_sum = String("200|4194304 bytes, sum ", 262144 * 1122, "|4194304|")
    assert_true(out[0].startswith(big_sum) and out[0].endswith("|end"), out[0])
    assert_equal(out[1], "200|d0;d1;d2;d3;d4;|-1|True|True|end")
    assert_true(out[2].startswith(big_sum) and out[2].endswith("|end"), out[2])
    assert_equal(out[3], "200|d0;d1;d2;d3;d4;|-1|True|True|end")
    assert_true(out[4].startswith("200|1048576 bytes, sum "), out[4])
    assert_true(out[4].endswith("stopped: the connection closed before the response was complete"), out[4])
    assert_equal(out[5], "200|hello|5")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
