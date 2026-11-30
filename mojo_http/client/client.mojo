"""The outbound HTTP/1.1 client: requests to absolute URLs from a task, on
a worker-local pool of connections.

    var client = Client(ClientTlsConfig())            # in a task, on its worker
    var request = Request("http://127.0.0.1:8080/items")
    var result = __await client.request(request)
    if result.is_success():
        var response = result.take_value()            # .status, .headers, .body

Each call: a lookup (on a thread of its own) unless the host is an IP
literal; a connection, pooled or new (for `https://`, its TLS 1.3
handshake, the server's certificate verified: mojo_http/tls/client.mojo);
the request written; the response read, its framing decoded. HTTP error statuses are ordinary responses. A
failure is `TaskOutcome.failed(code, message)`, cancellation its own
outcome. A request that fails on a reused connection isn't sent again.

Bounds: `capacity` connections active or idle (16; 1-1024), `per_origin`
idle ones per origin (2), `idle_ms` an idle one lives (30 s; up to an hour;
0: no pooling), `max_body` bytes of a request's or response's body (16 MiB;
up to 64 MiB). The deadline is absolute, on the monotonic clock; -1, the
default, is 30 s from the call.

A body too large to hold, or one that comes over time, is streamed:

    var o = __await client.open(request)              # back once the head is in
    var stream = o.take_value()                       # .status(), .header("content-type")
    while __await stream.next() == 1:                 # 1: a piece; 0: the end; else a failure's code
        use(stream.piece())                           # until the next `next`

`next` reads the socket only when it has nothing to give, so a reader
that goes slowly holds the sender back through TCP's own window: nothing
piles up here, and `max_body`, which bounds what `request` gathers,
doesn't apply. A stream dropped before its end closes its connection; one
read to its end gives the connection back to the pool. Server-sent events
are read from a stream (`ServerEvents(stream^)`, then `__await
events.next()`: sse.mojo). A request's body goes out the same way with
`send`: the head, then `__await upload.write(piece)` for each piece
(chunked), then `__await upload.finish()` for the response.

Redirects are followed only when asked: `__await client.fetch(request,
max_redirects=5)` goes on from a 301, 302, 303, 307 or 308 with a
`Location`, as browsers do (303, and a POST's 301 or 302, become a GET
with no body; 307 and 308 repeat the request). Another origin doesn't get
`Authorization`, `Cookie` or `Proxy-Authorization`; `https` is never left
for `http`. Past `max_redirects`, or with a `Location` it can't follow,
the last response is the answer. `follow=f` asks `f(from, to)` (two
`URL`s) before each hop, and a redirect it refuses is the answer too;
there is no list of addresses the client won't go to (docs/OUTBOUND.md,
"Fetching a URL someone else chose").

Not done, on purpose: decompression, cookies, proxies, retries.

Its frame holds Ints only, and each wait is the last thing in its
statement: the work is in `@no_inline` helpers on the heap's `_Call` (the
async envelope, docs/ASYNC-ENVELOPE.md)."""

from std.ffi import c_int, external_call
from std.memory import dealloc, Layout, ThinAllocation, unsafe_memmove
from std.memory.alloc import unsafe_alloc
from std.os import abort

from mojo_http.http.parser import ChunkedDecoder
from mojo_http.net.tcp import ConnectResult, Connect, IoResult, IPV6, TcpStream, connect_address
from mojo_http.platform.socket import Ipv6, PEEK_NONE, parse_ipv4, parse_ipv6, sys_peek
from mojo_http.runtime.executor import current_executor
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT
from mojo_http.runtime.notice import wait_notice_until

from mojo_http.tls.client import (
    ERR_TLS_CLIENT,
    ERR_TLS_TRUNCATED,
    VERIFY_FULL,
    tls_client_free,
    tls_client_new,
    tls_closed,
    tls_code,
    tls_open,
    tls_out_take,
    tls_received,
    tls_reusable,
    tls_room,
    tls_room_len,
    tls_seal,
    tls_taken,
    tls_taken_len,
    tls_taken_sent,
    tls_why,
)
from mojo_http.tls.client import TlsIdentity
from mojo_http.tls.x509 import TrustStore, address_bytes

from .dns import lookup_count, lookup_failed, lookup_ip, lookup_notice, lookup_v6, release_lookup, start_lookup
from .outcome import TaskOutcome
from .protocol import (
    ERR_HTTP_CLIENT,
    ERR_HTTP_LIMIT,
    ERR_POOL_BUSY,
    ERR_WRONG_WORKER,
    FRAME_CHUNKED,
    FRAME_EOF,
    FRAME_LENGTH,
    FRAME_NONE,
    MAX_INTERIM,
    Header,
    Request,
    Response,
    URL,
    ascii_lower,
    encode_request,
    parse_response_head,
    resolve_location,
)
from .sse import SseParser

comptime DEFAULT_DEADLINE_NS = 30_000_000_000


struct ClientTlsConfig(ImplicitlyCopyable):
    """The roots the client's HTTPS connections are verified against: a
    PEM CA file, which replaces the defaults, or "" for the system's
    (mojo_http/tls/x509.mojo); and the client certificate presented to a
    server that asks for one (mutual TLS): a PEM certificate file (the
    leaf, then any intermediates) and its unencrypted PEM key file, or
    neither (a server that asks then gets an empty Certificate). They are
    loaded here, so a file that can't be read, or a key that doesn't match,
    fails at once; copies share them."""

    var ca_file: String
    var trust: TrustStore
    var identity: TlsIdentity
    var verify: Int
    """VERIFY_FULL unless changed (mojo_http/tls/client.mojo: VERIFY_CA
    checks the chain and not the name, VERIFY_NONE nothing)."""

    def __init__(out self, ca_file: String = "", cert_file: String = "", key_file: String = "") raises:
        self.ca_file = ca_file
        self.trust = TrustStore(ca_file)
        self.identity = _identity_files(cert_file, key_file)
        self.verify = VERIFY_FULL

    def __init__(out self, trust: TrustStore, identity: TlsIdentity, verify: Int = VERIFY_FULL):
        """From roots and a certificate loaded already (the reverse
        proxy's, which every worker shares)."""
        self.ca_file = String()
        self.trust = trust
        self.identity = identity
        self.verify = verify


def _identity_files(cert_file: String, key_file: String) raises -> TlsIdentity:
    """A client certificate from its files, or none if neither is given."""
    if cert_file.byte_length() == 0 and key_file.byte_length() == 0:
        return TlsIdentity()
    if cert_file.byte_length() == 0 or key_file.byte_length() == 0:
        raise Error("a client certificate needs both its certificate file and its key file")
    return TlsIdentity.from_files(cert_file, key_file)


# --------------------------------------------------------------- the pool


@fieldwise_init
struct _Idle(Copyable):
    var stream: TcpStream
    var secure: Bool
    var host: String
    var port: Int
    var since: Int
    var tls: Int
    """Its TLS session, or 0."""


def _retire(entry: _Idle):
    entry.stream.close()
    tls_client_free(entry.tls)


struct _Pool(Movable):
    var refs: Int
    """Clients and calls holding it (worker-local, so not atomic)."""
    var executor: Int
    var closed: Bool
    var trust: ClientTlsConfig
    var capacity: Int
    var per_origin: Int
    var idle_ms: Int
    var max_body: Int
    var active: Int
    var idle: List[_Idle]

    def __init__(out self, trust: ClientTlsConfig, capacity: Int, per_origin: Int, idle_ms: Int, max_body: Int):
        self.refs = 1
        self.executor = Int(current_executor())
        self.closed = False
        self.trust = trust
        self.capacity = capacity
        self.per_origin = per_origin
        self.idle_ms = idle_ms
        self.max_body = max_body
        self.active = 0
        self.idle = List[_Idle]()


comptime _PoolPtr = Pointer[_Pool, MutUntrackedOrigin]


def _close_idle(p: _PoolPtr):
    for i in range(len(p[].idle)):
        _retire(p[].idle[i])
    p[].idle.clear()


def _release_pool(addr: Int):
    var p = _PoolPtr(unsafe_from_address=addr)
    p[].refs -= 1
    if p[].refs == 0:
        _close_idle(p)
        p.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_Pool].single()))


def _alive(stream: TcpStream) -> Bool:
    """Whether an idle connection still looks usable: nothing to read (the
    peer hasn't closed it, reset it, or sent anything unasked)."""
    return stream.fd() >= 0 and sys_peek(c_int(stream.fd())) == PEEK_NONE


def _take_idle(p: _PoolPtr, secure: Bool, host: String, port: Int, now: Int) -> Int:
    """The index of the pool's freshest live idle connection to the origin,
    or -1. Expired and dead ones on the way are closed and dropped."""
    var i = len(p[].idle) - 1
    while i >= 0:
        ref c = p[].idle[i]
        var expired = now - c.since > p[].idle_ms * 1_000_000
        if expired or not _alive(c.stream):
            _retire(c)
            _ = p[].idle.pop(i)
        elif c.secure == secure and c.port == port and c.host == host:
            return i
        i -= 1
    return -1


# --------------------------------------------------------------- a call


comptime _HEAD = 0
comptime _BODY = 1
comptime _DONE = 2

comptime _WHOLE = 0
"""A call's mode: the response read whole (`request`)."""
comptime _STREAMED = 1
"""Its body handed out in pieces (`open`)."""
comptime _UPLOADED = 2
"""The request's body written in pieces first (`send`)."""
comptime _UPGRADED = 3
"""It asks to switch protocols (`upgrade`): after a 101, the connection's
bytes are the stream's, both ways."""


struct _Call(Movable):
    var pool: Int
    var out: List[UInt8]
    var secure: Bool
    var host: String
    var port: Int
    var deadline: Int
    var head_request: Bool
    var max_body: Int
    var code: Int
    """0, or the failure's code (`message` says why)."""
    var message: String
    var cancelled: Bool
    var lookup: Int
    var ips: List[Int]
    var v6s: List[Ipv6]
    var next_addr: Int
    var stream: TcpStream
    var connected: Bool
    var tls: Int
    """The connection's TLS session (HTTPS), or 0."""
    var reused: Bool
    var counted: Bool
    """It holds one of the pool's active places."""
    var buf: List[UInt8]
    var filled: Int
    var phase: Int
    var framing: Int
    var body_start: Int
    var pos: Int
    var chunk: ChunkedDecoder
    var interim: Int
    var response: Response
    var streaming: Bool
    """The body isn't gathered: a `ResponseStream` hands it out in pieces."""
    var sending: Bool
    """The request's body is still being written (an `Upload`'s pieces)."""
    var left: Int
    """A streamed body with a Content-Length: its bytes still to come."""
    var piece_at: Int
    var piece_len: Int
    """The piece `next` last gave, in `buf`."""
    var eof: Bool
    """The connection's data ended."""
    var interrupted: Int
    """What cut a stream's last read short (a deadline, a cancellation)."""
    var upload_left: Int
    """An upload with a declared length: its bytes still to write (-1: it
    goes in chunks)."""
    var upgrading: Bool
    """It asked to switch protocols: a 101 is its answer, not an error."""
    var upgraded: Bool
    """The server switched: the connection is no longer HTTP's."""

    def __init__(out self, pool: Int):
        self.pool = pool
        self.out = List[UInt8]()
        self.secure = False
        self.host = String()
        self.port = 0
        self.deadline = -1
        self.head_request = False
        self.max_body = 0
        self.code = 0
        self.message = String()
        self.cancelled = False
        self.lookup = 0
        self.ips = List[Int]()
        self.v6s = List[Ipv6]()
        self.next_addr = 0
        self.stream = TcpStream(0, 0)
        self.connected = False
        self.tls = 0
        self.reused = False
        self.counted = False
        self.buf = List[UInt8]()
        self.filled = 0
        self.phase = _HEAD
        self.framing = FRAME_NONE
        self.body_start = 0
        self.pos = 0
        self.chunk = ChunkedDecoder(unfold=True)
        self.interim = 0
        self.response = Response()
        self.streaming = False
        self.sending = False
        self.left = 0
        self.piece_at = 0
        self.piece_len = 0
        self.eof = False
        self.interrupted = 0
        self.upload_left = -1
        self.upgrading = False
        self.upgraded = False

    def fail(mut self, code: Int, var message: String):
        if self.code == 0 and not self.cancelled:
            if code == ERR_CANCELLED:
                self.cancelled = True
            else:
                self.code = code
                self.message = message^


comptime _CallPtr = Pointer[_Call, MutUntrackedOrigin]


def _call(addr: Int) -> _CallPtr:
    return _CallPtr(unsafe_from_address=addr)


def _io_failure(code: Int) -> String:
    if code == ERR_TIMED_OUT:
        return "the request's deadline passed"
    if code == ERR_CLOSED:
        return "the connection closed"
    return String("connection error ", code)


@no_inline
def _call_new(
    pool: Int, request: Request, deadline_ns: Int, mode: Int = _WHOLE, length: Int = -1, upgrade: StringSpan = ""
) -> Int:
    """A call for `request`: encoded, its connection taken from the pool or
    its addresses to connect to known (or a lookup started). Its address;
    a call that failed here goes straight to `_call_finish`."""
    var p = _PoolPtr(unsafe_from_address=pool)
    p[].refs += 1
    var mem = unsafe_alloc[_Call](1)
    mem.unsafe_write(_Call(pool))
    var addr = Int(mem)
    var c = _call(addr)
    var now = current_executor()[].now()
    c[].deadline = now + DEFAULT_DEADLINE_NS if deadline_ns == -1 else deadline_ns
    c[].secure = request.url.secure
    c[].host = request.url.host.copy()
    c[].port = request.url.port
    c[].head_request = request.method == "HEAD"
    c[].max_body = p[].max_body
    c[].streaming = mode == _STREAMED or mode == _UPGRADED
    c[].upgrading = mode == _UPGRADED
    c[].phase = _DONE
    if Int(current_executor()) != p[].executor:
        c[].fail(ERR_WRONG_WORKER, "outbound client belongs to another worker")
        return addr
    if p[].closed:
        c[].fail(ERR_CLOSED, "the client is closed")
        return addr
    if c[].deadline <= now:
        c[].fail(ERR_TIMED_OUT, "the request's deadline passed")
        return addr
    var e = encode_request(request, p[].max_body, c[].out, mode == _UPLOADED, length, upgrade)
    if e[0] != 0:
        c[].fail(e[0], e[1].copy())
        return addr
    c[].sending = mode == _UPLOADED
    c[].upload_left = length if mode == _UPLOADED else -1
    var i = _take_idle(p, c[].secure, c[].host, c[].port, now)
    if i >= 0:
        c[].stream = p[].idle[i].stream
        c[].tls = p[].idle[i].tls
        _ = p[].idle.pop(i)
        c[].connected = True
        c[].reused = True
    else:
        if p[].active + len(p[].idle) >= p[].capacity and len(p[].idle) > 0:
            # Make room: the oldest idle connection, to whatever origin.
            _retire(p[].idle[0])
            _ = p[].idle.pop(0)
        if p[].active + len(p[].idle) >= p[].capacity:
            c[].fail(ERR_POOL_BUSY, "every connection the client may hold is in use")
            return addr
        var v6 = Ipv6(0, 0)
        if parse_ipv6(c[].host, v6):
            c[].ips.append(IPV6)
            c[].v6s.append(v6)
        elif parse_ipv4(c[].host) >= 0:
            c[].ips.append(parse_ipv4(c[].host))
            c[].v6s.append(v6)
        else:
            c[].lookup = start_lookup(c[].host)
    p[].active += 1
    c[].counted = True
    c[].phase = _HEAD
    return addr


comptime _STEP_DONE = 0
comptime _STEP_LOOKUP = 1
comptime _STEP_CONNECT = 2
comptime _STEP_WRITE = 3
comptime _STEP_READ = 4


@no_inline
def _call_step(addr: Int) -> Int:
    """What the call waits for next."""
    if addr == 0:
        return _STEP_DONE  # an upload already finished
    var c = _call(addr)
    if c[].code != 0 or c[].cancelled:
        return _STEP_DONE
    if c[].lookup != 0:
        return _STEP_LOOKUP
    if not c[].connected:
        if c[].next_addr < len(c[].ips):
            return _STEP_CONNECT
        c[].fail(ERR_HTTP_CLIENT, String("can't connect to ", c[].host))
        return _STEP_DONE
    if c[].tls != 0:
        # The handshake's flights, then the request, as records.
        # The write keeps the address of what it sends while it waits, and
        # another task may read meanwhile (a WebSocket's): the records are
        # set aside for it, and what a read seals waits behind them.
        if tls_out_take(c[].tls) > 0:
            return _STEP_WRITE
        if not tls_open(c[].tls):
            return _STEP_READ
        if len(c[].out) > 0:
            if not tls_seal(c[].tls, Int(c[].out.unsafe_ptr()), len(c[].out)):
                c[].fail(tls_code(c[].tls), tls_why(c[].tls))
                return _STEP_DONE
            c[].out = List[UInt8]()
            _ = tls_out_take(c[].tls)
            return _STEP_WRITE
    elif len(c[].out) > 0:
        return _STEP_WRITE
    if c[].sending:
        return _STEP_DONE  # what there was to write is out: the next piece is the caller's
    if c[].streaming and c[].phase == _BODY:
        return _STEP_DONE  # the head is in: the body is the stream's to read
    if c[].phase != _DONE:
        return _STEP_READ
    return _STEP_DONE


@no_inline
def _call_lookup(addr: Int) -> Int:
    """The lookup's notice to wait for, or 0."""
    var lk = _call(addr)[].lookup
    return lookup_notice(lk) if lk != 0 else 0


@no_inline
def _call_deadline(addr: Int) -> Int:
    return _call(addr)[].deadline


@no_inline
def _call_looked(addr: Int, status: Int):
    var c = _call(addr)
    var lk = c[].lookup
    c[].lookup = 0
    if status == 0:
        if lookup_failed(lk) != 0:
            c[].fail(ERR_HTTP_CLIENT, String("can't resolve ", c[].host))
        else:
            for i in range(lookup_count(lk)):
                c[].ips.append(lookup_ip(lk, i))
                c[].v6s.append(lookup_v6(lk, i))
    elif status == 1:
        c[].fail(ERR_CANCELLED, "")
    else:
        c[].fail(ERR_TIMED_OUT, "the request's deadline passed during the lookup")
    release_lookup(lk)


@no_inline
def _call_next(addr: Int) -> Bool:
    """Whether to try connecting to the next address."""
    var c = _call(addr)
    return c[].code == 0 and not c[].cancelled and not c[].connected and c[].next_addr < len(c[].ips)


@no_inline
def _call_connect(addr: Int) -> Connect:
    var c = _call(addr)
    var i = c[].next_addr
    c[].next_addr += 1
    return connect_address(c[].ips[i], c[].v6s[i], c[].port, c[].deadline)


@no_inline
def _call_connected(addr: Int, result: ConnectResult):
    var c = _call(addr)
    if result.ok():
        c[].stream = result.stream
        c[].connected = True
        if c[].secure:
            var p = _PoolPtr(unsafe_from_address=c[].pool)
            c[].tls = tls_client_new(
                p[].trust.trust.store, c[].host, _ip_bytes(c[].host), verify=p[].trust.verify, identity=p[].trust.identity.addr
            )
            if tls_code(c[].tls) != 0:
                c[].fail(tls_code(c[].tls), tls_why(c[].tls))
    elif result.err == ERR_CANCELLED or result.err == ERR_TIMED_OUT:
        c[].fail(result.err, _io_failure(result.err))
    elif c[].next_addr >= len(c[].ips):
        c[].fail(ERR_HTTP_CLIENT, String("can't connect to ", c[].host, ":", c[].port, " (", result.err, ")"))


def _ip_bytes(host: String) -> List[UInt8]:
    """An IP literal's bytes, for checking a certificate's IP SANs; empty
    for a name (`localhost` included, which is checked as a name)."""
    return address_bytes(host)


@no_inline
def _call_writing(addr: Int) -> Bool:
    var c = _call(addr)
    if c[].code == 0 and not c[].cancelled and not c[].connected:
        c[].fail(ERR_HTTP_CLIENT, String("can't connect to ", c[].host))
    return c[].code == 0 and not c[].cancelled and c[].connected


@no_inline
def _call_stream(addr: Int) -> TcpStream:
    return _call(addr)[].stream


@no_inline
def _call_out(addr: Int) -> Int:
    var c = _call(addr)
    return tls_taken(c[].tls) if c[].tls != 0 else Int(c[].out.unsafe_ptr())


@no_inline
def _call_out_len(addr: Int) -> Int:
    var c = _call(addr)
    return tls_taken_len(c[].tls) if c[].tls != 0 else len(c[].out)


@no_inline
def _call_wrote(addr: Int, result: IoResult):
    var c = _call(addr)
    if not result.ok():
        if c[].reused and result.err != ERR_CANCELLED and result.err != ERR_TIMED_OUT:
            c[].fail(ERR_HTTP_CLIENT, "the pooled connection closed before the request was sent (not retried)")
        else:
            c[].fail(result.err, _io_failure(result.err))
    elif c[].tls != 0:
        tls_taken_sent(c[].tls)
    else:
        c[].out = List[UInt8]()


@no_inline
def _call_reading(addr: Int) -> Bool:
    var c = _call(addr)
    return c[].code == 0 and not c[].cancelled and c[].connected and c[].phase != _DONE


comptime _ROOM = 16384


@no_inline
def _call_room(addr: Int) -> Int:
    """Where the next read goes: at least `_ROOM` free bytes (or a TLS
    record's room)."""
    var c = _call(addr)
    if c[].tls != 0:
        return tls_room(c[].tls)
    if len(c[].buf) - c[].filled < _ROOM:
        c[].buf.resize(c[].filled + 2 * _ROOM, 0)
    return Int(c[].buf.unsafe_ptr()) + c[].filled


@no_inline
def _call_room_len(addr: Int) -> Int:
    var c = _call(addr)
    return tls_room_len(c[].tls) if c[].tls != 0 else len(c[].buf) - c[].filled


@no_inline
def _call_read(addr: Int, result: IoResult):
    var c = _call(addr)
    if not result.ok():
        c[].fail(result.err, _io_failure(result.err))
        return
    if c[].tls != 0:
        if result.n == 0:
            # A TCP EOF: over TLS, only close_notify ends the data.
            if not tls_open(c[].tls):
                c[].fail(ERR_TLS_CLIENT, "the server closed the connection during the TLS handshake")
            elif c[].filled == 0 and c[].reused:
                c[].fail(ERR_HTTP_CLIENT, "the pooled connection closed before a response (not retried)")
            else:
                c[].fail(ERR_TLS_TRUNCATED, "the connection closed without TLS close_notify (truncated)")
            return
        var code = tls_received(c[].tls, result.n, c[].buf, c[].filled)
        if code != 0:
            c[].fail(code, tls_why(c[].tls))
            return
        _advance(c)
        if c[].streaming and c[].phase == _BODY:
            c[].eof = tls_closed(c[].tls)  # with the head: the stream finds what was cut short
        elif c[].phase != _DONE and c[].code == 0 and tls_closed(c[].tls):
            _call_eof(c)
        return
    if result.n == 0:
        _call_eof(c)
        return
    c[].filled += result.n
    _advance(c)


def _call_eof(c: _CallPtr):
    """The connection's data ended: a body read until then is complete;
    anything else was cut short."""
    if c[].phase == _BODY and c[].framing == FRAME_EOF:
        c[].response.body = List[UInt8](Span(c[].buf)[c[].body_start : c[].filled])
        c[].phase = _DONE
    elif c[].filled == 0 and c[].reused:
        c[].fail(ERR_HTTP_CLIENT, "the pooled connection closed before a response (not retried)")
    else:
        c[].fail(ERR_HTTP_CLIENT, "the connection closed before the response was complete")


def _advance(c: _CallPtr):
    """Parse what has arrived: heads (a 1xx's dropped), then the body."""
    # `max_body` bounds what is gathered: a stream gathers nothing.
    var limit = Int.MAX if c[].streaming else c[].max_body
    while c[].phase == _HEAD:
        var head = parse_response_head(Span(c[].buf)[c[].pos : c[].filled], c[].head_request, limit, c[].response)
        if head[0] == 0:
            return
        if head[0] < 0:
            c[].fail(-head[0], head[2].copy())
            return
        if c[].response.status == 101 and c[].upgrading:
            # The answer to an upgrade: from here the connection's bytes are
            # the stream's, as they are, until it closes.
            c[].pos += head[0]
            c[].body_start = c[].pos
            c[].framing = FRAME_EOF
            c[].phase = _BODY
            c[].upgraded = True
            c[].response.reusable = False
            return
        if c[].response.status < 200:
            if c[].response.status == 101:
                c[].fail(ERR_HTTP_CLIENT, "the server switched protocols, which this client doesn't ask for")
                return
            c[].interim += 1
            if c[].interim > MAX_INTERIM:
                c[].fail(ERR_HTTP_CLIENT, "too many interim responses")
                return
            c[].pos += head[0]  # an interim response: read the next head
            continue
        c[].pos += head[0]
        c[].body_start = c[].pos
        c[].framing = head[1]
        c[].phase = _BODY
        c[].left = c[].response.length if c[].framing == FRAME_LENGTH else 0
    if c[].phase != _BODY or c[].streaming:
        return
    var have = c[].filled - c[].body_start
    if c[].framing == FRAME_NONE:
        c[].response.reusable = c[].response.reusable and have == 0
        c[].phase = _DONE
    elif c[].framing == FRAME_LENGTH:
        if have >= c[].response.length:
            c[].response.body = List[UInt8](Span(c[].buf)[c[].body_start : c[].body_start + c[].response.length])
            c[].response.reusable = c[].response.reusable and have == c[].response.length
            c[].phase = _DONE
    elif c[].framing == FRAME_CHUNKED:
        var at = c[].chunk.feed(Int(c[].buf.unsafe_ptr()), c[].body_start, max(c[].pos, c[].body_start), c[].filled, c[].max_body)
        if at < 0:
            if at == -413:
                c[].fail(ERR_HTTP_LIMIT, "response body past the client's limit")
            else:
                c[].fail(ERR_HTTP_CLIENT, "malformed chunked body")
            return
        c[].pos = at
        if c[].chunk.done():
            c[].response.body = List[UInt8](Span(c[].buf)[c[].body_start : c[].body_start + c[].chunk.body_len])
            c[].response.reusable = c[].response.reusable and at == c[].filled
            c[].phase = _DONE
    elif have > c[].max_body:
        c[].fail(ERR_HTTP_LIMIT, "response body past the client's limit")


@no_inline
def _call_finish(addr: Int) -> TaskOutcome[Response]:
    """The call's outcome. Its connection goes back to the pool if it can
    serve another request (within `per_origin`), else is closed; the call
    is freed."""
    if addr == 0:
        return TaskOutcome[Response].failed(ERR_HTTP_CLIENT, "the upload was already finished")
    var c = _call(addr)
    var p = _PoolPtr(unsafe_from_address=c[].pool)
    if c[].lookup != 0:
        release_lookup(c[].lookup)  # a call that failed before its wait
        c[].lookup = 0
    var ok = c[].code == 0 and not c[].cancelled
    if c[].connected:
        var whole = c[].phase == _DONE and not c[].sending
        var keep = ok and whole and c[].response.reusable and not p[].closed and p[].idle_ms > 0
        keep = keep and (c[].tls == 0 or tls_reusable(c[].tls))
        if keep:
            var same = 0
            for i in range(len(p[].idle)):
                ref idle = p[].idle[i]
                if idle.port == c[].port and idle.secure == c[].secure and idle.host == c[].host:
                    same += 1
            keep = same < p[].per_origin
        if keep:
            p[].idle.append(_Idle(c[].stream, c[].secure, c[].host.copy(), c[].port, current_executor()[].now(), c[].tls))
        else:
            c[].stream.close()
            tls_client_free(c[].tls)
        c[].tls = 0
    if c[].counted:
        p[].active -= 1
    var outcome: TaskOutcome[Response]
    if c[].cancelled:
        outcome = TaskOutcome[Response].cancelled()
    elif c[].code != 0:
        outcome = TaskOutcome[Response].failed(c[].code, c[].message.copy())
    else:
        c[].response.reused = c[].reused
        var response = Response()
        swap(response, c[].response)
        outcome = TaskOutcome[Response].success(response^)
    var pool = c[].pool
    c.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[_Call].single()))
    _release_pool(pool)
    return outcome^


def read_response(
    data: Span[UInt8, _], head_request: Bool, max_body: Int, piece: Int, streamed: Bool = False
) -> TaskOutcome[Response]:
    """A whole response as a call reads it: `data` arriving `piece` bytes at
    a time, then the connection closing. `streamed`: its body read as a
    `ResponseStream`'s, the pieces gathered (and `max_body` no bound on
    them). For checks against other parsers (tests/fuzz)."""
    var mem = unsafe_alloc[_Call](1)
    mem.unsafe_write(_Call(0))
    var addr = Int(mem)
    var c = _call(addr)
    c[].head_request = head_request
    c[].max_body = max_body
    c[].connected = True
    c[].phase = _HEAD
    c[].streaming = streamed
    var at = 0
    while _call_reading(addr) and at < len(data) and not (streamed and c[].phase == _BODY):
        var n = min(max(piece, 1), len(data) - at)
        var room = _call_room(addr)
        for k in range(n):
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=room + k)[] = data[at + k]
        _call_read(addr, IoResult(n, 0))
        at += n
    if streamed and c[].code == 0 and c[].phase == _BODY:
        var body = List[UInt8]()
        var step = _stream_step(addr, -1)
        while step == _S_PIECE or step == _S_READ:
            if step == _S_PIECE:
                body.extend(Span(c[].buf)[c[].piece_at : c[].piece_at + c[].piece_len])
                step = _stream_step(addr, -1)
            else:
                var n = min(max(piece, 1), len(data) - at)  # 0: the connection closes
                var room = _call_room(addr)
                for k in range(n):
                    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=room + k)[] = data[at + k]
                step = _stream_after(addr, IoResult(n, 0))
                at += n
        c[].response.body = body^
    elif _call_reading(addr):
        _call_read(addr, IoResult(0, 0))  # the connection closes
    var outcome: TaskOutcome[Response]
    if c[].code != 0:
        outcome = TaskOutcome[Response].failed(c[].code, c[].message.copy())
    else:
        var response = Response()
        swap(response, c[].response)
        outcome = TaskOutcome[Response].success(response^)
    c.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[_Call].single()))
    return outcome^


@always_inline
__async def _run(call: Int) -> Int:
    """Take the call as far as it goes without its caller: the lookup, the
    connection, what there is to write, then the response (its head only,
    for a stream; nothing, while an upload's pieces are still to come)."""
    while True:
        var step = _call_step(call)
        if step == _STEP_DONE:
            break
        if step == _STEP_LOOKUP:
            var st = __await wait_notice_until(_call_lookup(call), _call_deadline(call))
            _call_looked(call, st.code)
        elif step == _STEP_CONNECT:
            var op = _call_connect(call)
            var c = __await op
            _call_connected(call, c)
        elif step == _STEP_WRITE:
            var w = __await _call_stream(call).write_all_until(_call_out(call), _call_out_len(call), _call_deadline(call))
            _call_wrote(call, w)
        else:
            var r = __await _call_stream(call).read_until(_call_room(call), _call_room_len(call), _call_deadline(call))
            _call_read(call, r)
    return 0


# ------------------------------------------------------- a streamed body

comptime _S_END = 0
comptime _S_PIECE = 1
comptime _S_READ = 2
comptime _S_FAILED = 3
comptime _S_INTERRUPTED = 4
"""A deadline passed, or the task was cancelled, while it read: the
stream is as it was."""


def _stream_end(c: _CallPtr, clean: Bool) -> Int:
    c[].phase = _DONE
    c[].response.reusable = c[].response.reusable and clean
    return _S_END


def _stream_take(c: _CallPtr) -> Int:
    """What `next` does with what has arrived: a piece is ready
    (`piece_at`, `piece_len`), the body has ended, more must be read
    first, or the call has failed."""
    # What was given last time is done with: the rest moves to the front.
    c[].piece_len = 0
    if c[].pos > 0:
        var rest = c[].filled - c[].pos
        if rest > 0:
            var base = Int(c[].buf.unsafe_ptr())
            unsafe_memmove(
                dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=base),
                src=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=base + c[].pos),
                count=rest,
            )
        c[].filled = rest
        c[].pos = 0
    var have = c[].filled
    if c[].framing == FRAME_NONE:
        return _stream_end(c, have == 0)
    if c[].framing == FRAME_LENGTH:
        if c[].left == 0:
            return _stream_end(c, have == 0)
        if have > 0:
            var n = min(have, c[].left)
            c[].piece_at = 0
            c[].piece_len = n
            c[].pos = n
            c[].left -= n
            return _S_PIECE
    elif c[].framing == FRAME_EOF:
        if have > 0:
            c[].piece_at = 0
            c[].piece_len = have
            c[].pos = have
            return _S_PIECE
        if c[].eof:
            return _stream_end(c, False)
    else:
        if have > 0 and not c[].chunk.done():
            # The decoder leaves this turn's data at the front, its framing
            # taken out, and remembers where it is between turns.
            c[].chunk.body_len = 0
            var at = c[].chunk.feed(Int(c[].buf.unsafe_ptr()), 0, 0, have, Int.MAX)
            if at < 0:
                c[].fail(ERR_HTTP_CLIENT, "malformed chunked body")
                return _S_FAILED
            c[].pos = at
            if c[].chunk.body_len > 0:
                c[].piece_at = 0
                c[].piece_len = c[].chunk.body_len
                return _S_PIECE
        if c[].chunk.done():
            return _stream_end(c, c[].pos == c[].filled)
    if c[].eof:
        c[].fail(ERR_HTTP_CLIENT, "the connection closed before the response was complete")
        return _S_FAILED
    return _S_READ


@no_inline
def _stream_step(addr: Int, deadline_ns: Int) -> Int:
    """`next` begins: the piece it gave last is let go."""
    if addr == 0:
        return _S_FAILED
    var c = _call(addr)
    if c[].code != 0 or c[].cancelled:
        return _S_FAILED
    if c[].phase == _DONE:
        return _S_END
    c[].deadline = deadline_ns
    return _stream_take(c)


@no_inline
def _stream_after(addr: Int, result: IoResult) -> Int:
    """A read's result into the call, then what `next` does now. A
    deadline that passed, or a cancellation, leaves the stream as it was."""
    var c = _call(addr)
    if not result.ok():
        if result.err == ERR_TIMED_OUT or result.err == ERR_CANCELLED:
            c[].interrupted = result.err
            return _S_INTERRUPTED
        c[].fail(result.err, _io_failure(result.err))
        return _S_FAILED
    if c[].tls != 0:
        if result.n == 0:
            c[].fail(ERR_TLS_TRUNCATED, "the connection closed without TLS close_notify (truncated)")
            return _S_FAILED
        var code = tls_received(c[].tls, result.n, c[].buf, c[].filled)
        if code != 0:
            c[].fail(code, tls_why(c[].tls))
            return _S_FAILED
        if tls_closed(c[].tls):
            c[].eof = True
    elif result.n == 0:
        c[].eof = True
    else:
        c[].filled += result.n
    return _stream_take(c)


@no_inline
def _stream_result(addr: Int, step: Int) -> Int:
    """`next`'s answer: 1, 0, or the code of what stopped it."""
    if addr == 0:
        return ERR_HTTP_CLIENT  # given away (to a `ServerEvents`), or never opened
    if step == _S_PIECE:
        return 1
    if step == _S_END:
        return 0
    var c = _call(addr)
    if step == _S_INTERRUPTED:
        return c[].interrupted
    return ERR_CANCELLED if c[].cancelled else c[].code


@no_inline
def _stream_drop(addr: Int):
    """The stream's (or upload's) owner let go: its connection goes back to
    the pool if the exchange was complete, else it is closed."""
    if addr != 0:
        _ = _call_finish(addr)


@no_inline
def _raw_put(addr: Int, data: Int, n: Int, deadline_ns: Int):
    """Bytes for an upgraded connection, as they are, queued to write
    (`_run` then writes them). One writer at a time: nothing may be queued
    while a write is in flight."""
    if addr == 0:
        return
    var c = _call(addr)
    if c[].code != 0 or c[].cancelled:
        return
    if not c[].upgraded:
        c[].fail(ERR_HTTP_CLIENT, "the connection wasn't upgraded")
        return
    c[].deadline = deadline_ns
    c[].out.extend(Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=data), length=n))


def _stream_piece(addr: Int) -> Int:
    """The piece `next` gave: its address (and `_stream_piece_len`)."""
    var c = _call(addr)
    return Int(c[].buf.unsafe_ptr()) + c[].piece_at


def _stream_piece_len(addr: Int) -> Int:
    return _call(addr)[].piece_len


def _stream_status(addr: Int) -> Int:
    return _call(addr)[].response.status if addr != 0 else 0


def _stream_error(addr: Int) -> String:
    return _call(addr)[].message.copy() if addr != 0 else String("no stream")


struct ResponseStream(Movable):
    """A response whose body is read piece by piece (`Client.open`), on the
    worker that opened it. Dropped before its end, its connection is
    closed."""

    var _call: Int

    def __init__(out self, call: Int):
        self._call = call

    def __deinit__(deinit self):
        _stream_drop(self._call)

    def status(self) -> Int:
        return _stream_status(self._call)

    def header(self, name: StringSpan) -> String:
        """The first field of that name (any case), as text; "" if there is
        none."""
        if self._call == 0:
            return String()
        var want = String(name).lower()
        ref headers = _call(self._call)[].response.headers
        for i in range(len(headers)):
            if headers[i].name == want:
                return String(StringSlice(unsafe_from_utf8=Span(headers[i].value)))
        return String()

    def headers(self) -> List[Header]:
        if self._call == 0:
            return List[Header]()
        return _call(self._call)[].response.headers.copy()

    def length(self) -> Int:
        """The Content-Length, or -1 (chunked, or read to the connection's
        end)."""
        return _call(self._call)[].response.length if self._call != 0 else -1

    def reused(self) -> Bool:
        """It came on a pooled connection."""
        return _call(self._call)[].response.reused if self._call != 0 else False

    def upgraded(self) -> Bool:
        """The server switched protocols (`Client.upgrade`, a 101): `next`
        gives the connection's bytes as they are, and `write_bytes` sends
        some."""
        return _call(self._call)[].upgraded if self._call != 0 else False

    @always_inline
    __async def write_bytes(self, addr: Int, n: Int, deadline_ns: Int = -1) -> Int:
        """On an upgraded connection: write `n` bytes at an address, as
        they are. 0, or the failure's code. One task writes at a time
        (another may be in `next`)."""
        var call = self._call
        _raw_put(call, addr, n, deadline_ns)
        _ = __await _run(call)
        return _upload_code(call)

    def piece(self) -> Span[UInt8, ImmUntrackedOrigin]:
        """The piece `next` gave, until the next `next`."""
        if self._call == 0:
            return Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=8), length=0)
        var c = _call(self._call)
        return Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(c[].buf.unsafe_ptr()) + c[].piece_at), length=c[].piece_len
        )

    def text(self) -> StringSpan[ImmUntrackedOrigin]:
        """`piece`, as text (a piece may end mid-character)."""
        return StringSpan[ImmUntrackedOrigin](unsafe_from_utf8=self.piece())

    def error(self) -> String:
        """Why `next` failed."""
        return _stream_error(self._call)

    @always_inline
    __async def next(self, deadline_ns: Int = -1) -> Int:
        """The next piece of the body: 1 (`piece()`), 0 at its end, or what
        stopped it: ERR_TIMED_OUT at `deadline_ns` (absolute; -1 for none),
        after which `next` may be called again; ERR_CANCELLED; or the
        failure's code (`error()`)."""
        var call = self._call
        var step = _stream_step(call, deadline_ns)
        while step == _S_READ:
            var r = __await _call_stream(call).read_until(_call_room(call), _call_room_len(call), _call_deadline(call))
            step = _stream_after(call, r)
        return _stream_result(call, step)


@no_inline
def _open_finish(addr: Int) -> TaskOutcome[ResponseStream]:
    if addr == 0:
        return TaskOutcome[ResponseStream].failed(ERR_HTTP_CLIENT, "the upload was already finished")
    var c = _call(addr)
    if c[].code == 0 and not c[].cancelled:
        c[].response.reused = c[].reused
        return TaskOutcome[ResponseStream].success(ResponseStream(addr))
    var o = _call_finish(addr)
    if o.kind == TaskOutcome[Response].CANCELLED:
        return TaskOutcome[ResponseStream].cancelled()
    return TaskOutcome[ResponseStream].failed(o.error.code, o.error.message.copy())


# --------------------------------------------------- server-sent events


struct _Events(Movable):
    var parser: SseParser
    var at: Int
    """How far into the stream's current piece the parser has read."""
    var fresh: Bool
    """The current piece has been read to its end."""

    def __init__(out self, max_event: Int):
        self.parser = SseParser(max_event)
        self.at = 0
        self.fresh = True


comptime _EventsPtr = Pointer[_Events, MutUntrackedOrigin]


def _events_feed(e: _EventsPtr, c: _CallPtr) -> Int:
    """Read on in the stream's current piece: an event (`_S_PIECE`), a
    failure, or the piece used up (`_S_READ`)."""
    var piece = Span[UInt8, ImmUntrackedOrigin](
        unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(c[].buf.unsafe_ptr()) + c[].piece_at), length=c[].piece_len
    )
    if e[].parser.feed(piece, e[].at):
        return _S_PIECE
    if e[].parser.too_large:
        c[].fail(ERR_HTTP_LIMIT, "a server-sent event past the reader's limit")
        return _S_FAILED
    e[].fresh = True
    return _S_READ


def _events_pump(call: Int, state: Int, step: Int) -> Int:
    """`step` is what the stream just said: while it gives pieces, read
    them for an event."""
    var e = _EventsPtr(unsafe_from_address=state)
    var c = _call(call)
    var s = step
    while s == _S_PIECE:
        e[].at = 0
        e[].fresh = False
        var got = _events_feed(e, c)
        if got != _S_READ:
            return got
        s = _stream_step(call, c[].deadline)
    return s


@no_inline
def _events_step(call: Int, state: Int, deadline_ns: Int) -> Int:
    """As `_stream_step`, with `_S_PIECE` meaning an event is ready."""
    if call == 0:
        return _S_FAILED
    var e = _EventsPtr(unsafe_from_address=state)
    if not e[].fresh:
        var got = _events_feed(e, _call(call))
        if got != _S_READ:
            return got
    return _events_pump(call, state, _stream_step(call, deadline_ns))


@no_inline
def _events_after(call: Int, state: Int, result: IoResult) -> Int:
    return _events_pump(call, state, _stream_after(call, result))


struct ServerEvents(Movable):
    """Server-sent events read from a stream (`text/event-stream`):

        var o = __await client.open(request)
        var events = ServerEvents(o.take_value())
        while __await events.next() == 1:
            use(events.event(), events.data())
    """

    var _call: Int
    var _state: Int

    def __init__(out self, var stream: ResponseStream, max_event: Int = 1048576):
        self._call = stream._call
        stream._call = 0  # the stream's connection is this reader's now
        var mem = unsafe_alloc[_Events](1)
        mem.unsafe_write(_Events(max_event))
        self._state = Int(mem)

    def __deinit__(deinit self):
        _stream_drop(self._call)
        var e = _EventsPtr(unsafe_from_address=self._state)
        e.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=e).unsafe_with_layout(Layout[_Events].single()))

    def status(self) -> Int:
        return _stream_status(self._call)

    def event(self) -> String:
        """The event's name (`message` when the stream named none)."""
        return _EventsPtr(unsafe_from_address=self._state)[].parser.event.copy()

    def data(self) -> String:
        """Its `data:` lines, a line feed between them."""
        return _EventsPtr(unsafe_from_address=self._state)[].parser.data.copy()

    def id(self) -> String:
        """The last `id:` the stream gave, this event's or an earlier one's."""
        return _EventsPtr(unsafe_from_address=self._state)[].parser.id.copy()

    def retry_ms(self) -> Int:
        """The reconnection time the stream asked for, or -1."""
        return _EventsPtr(unsafe_from_address=self._state)[].parser.retry_ms

    def error(self) -> String:
        return _stream_error(self._call)

    @always_inline
    __async def next(self, deadline_ns: Int = -1) -> Int:
        """The next event: 1, 0 once the stream has ended, or what stopped
        it, as `ResponseStream.next`."""
        var call = self._call
        var state = self._state
        var step = _events_step(call, state, deadline_ns)
        while step == _S_READ:
            var r = __await _call_stream(call).read_until(_call_room(call), _call_room_len(call), _call_deadline(call))
            step = _events_after(call, state, r)
        return _stream_result(call, step)


# ----------------------------------------------- a request body in pieces


@no_inline
def _upload_piece(addr: Int, data: Int, n: Int, deadline_ns: Int):
    """A piece of the body, as a chunk, queued to write."""
    if addr == 0:
        return
    var c = _call(addr)
    if c[].code != 0 or c[].cancelled or n == 0:
        return
    if not c[].sending:
        c[].fail(ERR_HTTP_CLIENT, "the upload is finished")
        return
    c[].deadline = current_executor()[].now() + DEFAULT_DEADLINE_NS if deadline_ns == -1 else deadline_ns
    var piece = Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=data), length=n)
    if c[].upload_left >= 0:
        # A declared length: the bytes as they are, and no more of them.
        if n > c[].upload_left:
            c[].fail(ERR_HTTP_CLIENT, "more written than the upload's declared length")
            return
        c[].upload_left -= n
        c[].out.extend(piece)
        return
    var size = String(hex(n)[byte=2:], "\r\n")
    c[].out.extend(size.as_bytes())
    c[].out.extend(piece)
    c[].out.extend(StringSlice("\r\n").as_bytes())


@no_inline
def _upload_code(addr: Int) -> Int:
    if addr == 0:
        return ERR_HTTP_CLIENT  # already finished
    var c = _call(addr)
    return ERR_CANCELLED if c[].cancelled else c[].code


@no_inline
def _upload_end(addr: Int, deadline_ns: Int, streamed: Bool = False):
    """The last chunk; from here the call reads its response (`streamed`:
    as a stream, its head only)."""
    if addr == 0:
        return
    var c = _call(addr)
    if c[].code != 0 or c[].cancelled or not c[].sending:
        return
    c[].deadline = current_executor()[].now() + DEFAULT_DEADLINE_NS if deadline_ns == -1 else deadline_ns
    if c[].upload_left > 0:
        c[].fail(ERR_HTTP_CLIENT, "less written than the upload's declared length")
        return
    if c[].upload_left < 0:
        c[].out.extend(StringSlice("0\r\n\r\n").as_bytes())
    c[].sending = False
    c[].streaming = streamed


struct Upload(Movable):
    """A request whose body is written piece by piece (`Client.send`), on
    the worker that began it. Dropped before `finish`, its connection is
    closed."""

    var _call: Int

    def __init__(out self, call: Int):
        self._call = call

    def __deinit__(deinit self):
        _stream_drop(self._call)

    @always_inline
    __async def write(self, data: Span[UInt8, _], deadline_ns: Int = -1) -> Int:
        """Write a piece of the body, waiting while the connection can't
        take it: 0, or the failure's code."""
        var call = self._call
        _upload_piece(call, Int(data.unsafe_ptr()), len(data), deadline_ns)
        _ = __await _run(call)
        return _upload_code(call)

    @always_inline
    __async def write(self, text: StringSpan, deadline_ns: Int = -1) -> Int:
        var call = self._call
        _upload_piece(call, Int(text.unsafe_ptr()), text.byte_length(), deadline_ns)
        _ = __await _run(call)
        return _upload_code(call)

    @always_inline
    __async def write_bytes(self, addr: Int, n: Int, deadline_ns: Int = -1) -> Int:
        """`write`, of `n` bytes at an address: for a piece that is written
        again and again in a loop (Mojo 1.2 doesn't build a `String` made
        before a loop and read in it after an `__await`; take its address
        and length before the loop instead)."""
        var call = self._call
        _upload_piece(call, addr, n, deadline_ns)
        _ = __await _run(call)
        return _upload_code(call)

    @always_inline
    __async def finish(mut self, deadline_ns: Int = -1) -> TaskOutcome[Response]:
        """End the body and read the response, by `deadline_ns`."""
        var call = self._call
        self._call = 0
        _upload_end(call, deadline_ns)
        _ = __await _run(call)
        return _call_finish(call)

    @always_inline
    __async def respond(mut self, deadline_ns: Int = -1) -> TaskOutcome[ResponseStream]:
        """End the body and read the response's head, by `deadline_ns`:
        `finish`, with the response as a stream (`Client.open`'s)."""
        var call = self._call
        self._call = 0
        _upload_end(call, deadline_ns, True)
        _ = __await _run(call)
        return _open_finish(call)


@no_inline
def _send_finish(addr: Int) -> TaskOutcome[Upload]:
    var c = _call(addr)
    if c[].code == 0 and not c[].cancelled:
        return TaskOutcome[Upload].success(Upload(addr))
    var o = _call_finish(addr)
    if o.kind == TaskOutcome[Response].CANCELLED:
        return TaskOutcome[Upload].cancelled()
    return TaskOutcome[Upload].failed(o.error.code, o.error.message.copy())


# -------------------------------------------------------------- redirects


struct _Hop(Movable):
    """A request being followed through its redirects."""

    var request: Request
    var left: Int
    var deadline: Int
    var follow: def(URL, URL) thin -> Bool
    var outcome: TaskOutcome[Response]

    def __init__(out self, var request: Request, left: Int, deadline: Int, follow: def(URL, URL) thin -> Bool):
        self.request = request^
        self.left = left
        self.deadline = deadline
        self.follow = follow
        self.outcome = TaskOutcome[Response].cancelled()


comptime _HopPtr = Pointer[_Hop, MutUntrackedOrigin]


def _copy_request(r: Request) -> Request:
    var out = Request(r.url, r.method.copy(), r.headers.copy(), r.body.copy())
    out.host = r.host.copy()
    return out^


def follow_any(from_url: URL, to: URL) -> Bool:
    """`fetch`'s `follow` unless one is given: every redirect this client
    takes is followed."""
    return True


@no_inline
def _hop_new(request: Request, max_redirects: Int, deadline_ns: Int, follow: def(URL, URL) thin -> Bool) -> Int:
    var deadline = current_executor()[].now() + DEFAULT_DEADLINE_NS if deadline_ns == -1 else deadline_ns
    var mem = unsafe_alloc[_Hop](1)
    mem.unsafe_write(_Hop(_copy_request(request), max(max_redirects, 0), deadline, follow))
    return Int(mem)


def _location(response: Response) -> String:
    for i in range(len(response.headers)):
        if response.headers[i].name == "location":
            return String(StringSlice(unsafe_from_utf8=Span(response.headers[i].value)))
    return String()


@no_inline
def _hop_next(pool: Int, hop: Int, call: Int) -> Int:
    """The call is done: its response is the answer, unless it redirects
    somewhere this client follows. Then the next call's address; else 0."""
    var h = _HopPtr(unsafe_from_address=hop)
    h[].outcome = _call_finish(call)
    if not h[].outcome.is_success() or h[].left == 0:
        return 0
    ref response = Pointer[Response, MutUntrackedOrigin](unsafe_from_address=h[].outcome._value)[]
    var status = response.status
    if status != 301 and status != 302 and status != 303 and status != 307 and status != 308:
        return 0
    var where = _location(response)
    if where.byte_length() == 0:
        return 0
    var next: URL
    try:
        next = resolve_location(h[].request.url, where)
    except:
        return 0  # not somewhere this client goes: the redirect is the answer
    if h[].request.url.secure and not next.secure:
        return 0  # never from https down to http
    if not h[].follow(h[].request.url, next):
        return 0  # not somewhere the caller goes
    var method = h[].request.method.copy()
    var body = h[].request.body.copy()
    # As browsers do (Fetch, "HTTP-redirect fetch"): a 303, or a POST's 301
    # or 302, goes on as a GET with no body, nor the fields that describe one.
    var to_get = (status == 303 and method != "GET" and method != "HEAD") or ((status == 301 or status == 302) and method == "POST")
    if to_get:
        method = String("GET")
        body = List[UInt8]()
    var headers = List[Header]()
    var same = h[].request.url.same_origin(next)
    for i in range(len(h[].request.headers)):
        ref f = h[].request.headers[i]
        # (In lower case here: `Header(String, List)` keeps a name as given.)
        var name = ascii_lower(f.name)
        if not same and (name == "authorization" or name == "cookie" or name == "proxy-authorization"):
            continue
        if to_get and (name == "content-type" or name == "content-encoding" or name == "content-language" or name == "content-location"):
            continue
        headers.append(f.copy())
    h[].request = Request(next, method^, headers^, body^)
    h[].left -= 1
    return _call_new(pool, h[].request, h[].deadline)


@no_inline
def _hop_finish(hop: Int) -> TaskOutcome[Response]:
    var h = _HopPtr(unsafe_from_address=hop)
    var outcome = TaskOutcome[Response].cancelled()
    swap(outcome, h[].outcome)
    h.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=h).unsafe_with_layout(Layout[_Hop].single()))
    return outcome^


struct Client(ImplicitlyCopyable):
    """A worker-local HTTP/1.1 client and its pool. Construct it in a task
    on the worker that uses it; copies share the pool (not across
    workers: another worker's call fails with ERR_WRONG_WORKER)."""

    var _state: Int

    def __init__(
        out self,
        trust: ClientTlsConfig,
        capacity: Int = 16,
        per_origin: Int = 2,
        idle_ms: Int = 30000,
        max_body: Int = 16777216,
    ) raises:
        if capacity < 1 or capacity > 1024 or per_origin < 0 or per_origin > capacity:
            raise Error("invalid outbound client limits")
        if idle_ms < 0 or idle_ms > 3600000 or max_body < 0 or max_body > 67108864:
            raise Error("invalid outbound client limits")
        if Int(current_executor()) == 0:
            raise Error("an outbound client is made in a task, on its worker")
        var p = unsafe_alloc[_Pool](1)
        p.unsafe_write(_Pool(trust, capacity, per_origin, idle_ms, max_body))
        self._state = Int(p)

    def __init__(out self, *, copy: Self):
        self._state = copy._state
        _PoolPtr(unsafe_from_address=self._state)[].refs += 1

    def __deinit__(deinit self):
        _release_pool(self._state)

    def close(self):
        """Stop new calls and close the idle connections; active ones close
        when their call is done."""
        var p = _PoolPtr(unsafe_from_address=self._state)
        p[].closed = True
        _close_idle(p)

    def idle_count(self) -> Int:
        return len(_PoolPtr(unsafe_from_address=self._state)[].idle)

    def active_count(self) -> Int:
        return _PoolPtr(unsafe_from_address=self._state)[].active

    @always_inline
    __async def request(self, request: Request, deadline_ns: Int = -1) -> TaskOutcome[Response]:
        """Send `request` and read its response, by `deadline_ns`: an
        absolute time on the monotonic clock (`perf_counter_ns()`, the
        executor's), or -1 for 30 s from now. One already past fails at
        once with ERR_TIMED_OUT."""
        # One wait loop, its exit inside, then a single return: the shape
        # that still builds when the caller raises right after awaiting
        # this (the envelope's rule 6).
        var call = _call_new(self._state, request, deadline_ns)
        while True:
            var step = _call_step(call)
            if step == _STEP_DONE:
                break
            if step == _STEP_LOOKUP:
                var st = __await wait_notice_until(_call_lookup(call), _call_deadline(call))
                _call_looked(call, st.code)
            elif step == _STEP_CONNECT:
                var op = _call_connect(call)
                var c = __await op
                _call_connected(call, c)
            elif step == _STEP_WRITE:
                var w = __await _call_stream(call).write_all_until(_call_out(call), _call_out_len(call), _call_deadline(call))
                _call_wrote(call, w)
            else:
                var r = __await _call_stream(call).read_until(_call_room(call), _call_room_len(call), _call_deadline(call))
                _call_read(call, r)
        return _call_finish(call)

    @always_inline
    __async def open(self, request: Request, deadline_ns: Int = -1) -> TaskOutcome[ResponseStream]:
        """Send `request` and read its response's head, by `deadline_ns`:
        the body is the stream's to read (`ResponseStream.next`), each
        piece by a deadline of its own."""
        var call = _call_new(self._state, request, deadline_ns, _STREAMED)
        _ = __await _run(call)
        return _open_finish(call)

    @always_inline
    __async def send(self, request: Request, deadline_ns: Int = -1, length: Int = -1) -> TaskOutcome[Upload]:
        """Send `request`'s head, its body to follow in pieces
        (`Upload.write`, then `finish` for the response, or `respond` for
        it as a stream). The body goes chunked, or, if its `length` is
        given, with a Content-Length that the pieces must add up to;
        `request.body` stays empty."""
        var call = _call_new(self._state, request, deadline_ns, _UPLOADED, length)
        _ = __await _run(call)
        return _send_finish(call)

    @always_inline
    __async def upgrade(self, request: Request, protocol: StringSpan, deadline_ns: Int = -1) -> TaskOutcome[ResponseStream]:
        """Send `request` asking to switch to `protocol` (`Connection:
        Upgrade`, `Upgrade: protocol`), and read the answer's head. A 101
        (`stream.upgraded()`): the connection is the stream's, read with
        `next` and written with `write_bytes`, and closed when it is
        dropped. Anything else is an ordinary response.
        (mojo_http/client/websocket.mojo does this for WebSockets.)"""
        var call = _call_new(self._state, request, deadline_ns, _UPGRADED, -1, protocol)
        _ = __await _run(call)
        return _open_finish(call)

    @always_inline
    __async def fetch(
        self,
        request: Request,
        max_redirects: Int = 5,
        deadline_ns: Int = -1,
        follow: def(URL, URL) thin -> Bool = follow_any,
    ) -> TaskOutcome[Response]:
        """`request`, following up to `max_redirects` redirects (module
        docs), all of it by `deadline_ns`. Past the count, the last
        redirect is the answer; so is one that `follow`, asked with the
        URL the redirect came from and the one it names, says no to."""
        var pool = self._state
        var hop = _hop_new(request, max_redirects, deadline_ns, follow)
        var call = _call_new(pool, request, deadline_ns)
        while call != 0:
            _ = __await _run(call)
            call = _hop_next(pool, hop, call)
        return _hop_finish(hop)
