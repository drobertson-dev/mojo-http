"""The outbound HTTP/1.1 client: requests to absolute URLs from a task, on
a worker-local pool of connections (mojo-native-http's `http_client.Client`,
with handoff 55's arguments: the request borrowed, the deadline an `Int`).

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

Bounds (as mojo-native-http's): `capacity` connections active or idle (16;
1-1024), `per_origin` idle ones per origin (2), `idle_ms` an idle one lives
(30 s; up to an hour; 0: no pooling), `max_body` bytes of a request's or response's body
(16 MiB; up to 64 MiB). The deadline is absolute, on the monotonic clock;
-1, the default, is 30 s from the call.

Not done, on purpose (as in mojo-native-http): redirects, decompression,
cookies, proxies, retries.

Its frame holds Ints only, and each wait is the last thing in its
statement: the work is in `@no_inline` helpers on the heap's `_Call` (the
async envelope, docs/ASYNC-ENVELOPE.md)."""

from std.ffi import c_int, external_call
from std.memory import dealloc, Layout, ThinAllocation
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
    tls_client_free,
    tls_client_new,
    tls_closed,
    tls_code,
    tls_open,
    tls_out,
    tls_out_len,
    tls_received,
    tls_reusable,
    tls_room,
    tls_room_len,
    tls_seal,
    tls_sent,
    tls_why,
)
from mojo_http.tls.client import TlsIdentity
from mojo_http.tls.x509 import TrustStore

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
    Request,
    Response,
    encode_request,
    parse_response_head,
)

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

    def __init__(out self, ca_file: String = "", cert_file: String = "", key_file: String = "") raises:
        self.ca_file = ca_file
        self.trust = TrustStore(ca_file)
        self.identity = _identity_files(cert_file, key_file)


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
def _call_new(pool: Int, request: Request, deadline_ns: Int) -> Int:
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
    var e = encode_request(request, p[].max_body, c[].out)
    if e[0] != 0:
        c[].fail(e[0], e[1].copy())
        return addr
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
        if tls_out_len(c[].tls) > 0:
            return _STEP_WRITE
        if not tls_open(c[].tls):
            return _STEP_READ
        if len(c[].out) > 0:
            if not tls_seal(c[].tls, Int(c[].out.unsafe_ptr()), len(c[].out)):
                c[].fail(tls_code(c[].tls), tls_why(c[].tls))
                return _STEP_DONE
            c[].out = List[UInt8]()
            return _STEP_WRITE
    elif len(c[].out) > 0:
        return _STEP_WRITE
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
            c[].tls = tls_client_new(p[].trust.trust.store, c[].host, _ip_bytes(c[].host), identity=p[].trust.identity.addr)
            if tls_code(c[].tls) != 0:
                c[].fail(tls_code(c[].tls), tls_why(c[].tls))
    elif result.err == ERR_CANCELLED or result.err == ERR_TIMED_OUT:
        c[].fail(result.err, _io_failure(result.err))
    elif c[].next_addr >= len(c[].ips):
        c[].fail(ERR_HTTP_CLIENT, String("can't connect to ", c[].host, ":", c[].port, " (", result.err, ")"))


def _ip_bytes(host: String) -> List[UInt8]:
    """An IP literal's bytes, for checking a certificate's IP SANs; empty
    for a name (`localhost` included, which is checked as a name)."""
    var out = List[UInt8]()
    var v6 = Ipv6(0, 0)
    if parse_ipv6(host, v6):
        for i in range(8):
            out.append(UInt8((v6.hi >> UInt64(56 - 8 * i)) & 0xFF))
        for i in range(8):
            out.append(UInt8((v6.lo >> UInt64(56 - 8 * i)) & 0xFF))
    elif host != "localhost" and parse_ipv4(host) >= 0:
        var v4 = parse_ipv4(host)
        for i in range(4):
            out.append(UInt8((v4 >> (24 - 8 * i)) & 0xFF))
    return out^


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
    return tls_out(c[].tls) if c[].tls != 0 else Int(c[].out.unsafe_ptr())


@no_inline
def _call_out_len(addr: Int) -> Int:
    var c = _call(addr)
    return tls_out_len(c[].tls) if c[].tls != 0 else len(c[].out)


@no_inline
def _call_wrote(addr: Int, result: IoResult):
    var c = _call(addr)
    if not result.ok():
        if c[].reused and result.err != ERR_CANCELLED and result.err != ERR_TIMED_OUT:
            c[].fail(ERR_HTTP_CLIENT, "the pooled connection closed before the request was sent (not retried)")
        else:
            c[].fail(result.err, _io_failure(result.err))
    elif c[].tls != 0:
        tls_sent(c[].tls)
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
        if c[].phase != _DONE and c[].code == 0 and tls_closed(c[].tls):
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
    while c[].phase == _HEAD:
        var head = parse_response_head(Span(c[].buf)[c[].pos : c[].filled], c[].head_request, c[].max_body, c[].response)
        if head[0] == 0:
            return
        if head[0] < 0:
            c[].fail(-head[0], head[2].copy())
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
    if c[].phase != _BODY:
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
    var c = _call(addr)
    var p = _PoolPtr(unsafe_from_address=c[].pool)
    if c[].lookup != 0:
        release_lookup(c[].lookup)  # a call that failed before its wait
        c[].lookup = 0
    var ok = c[].code == 0 and not c[].cancelled
    if c[].connected:
        var keep = ok and c[].response.reusable and not p[].closed and p[].idle_ms > 0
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


def read_response(data: Span[UInt8, _], head_request: Bool, max_body: Int, piece: Int) -> TaskOutcome[Response]:
    """A whole response as a call reads it: `data` arriving `piece` bytes at
    a time, then the connection closing. For checks against other parsers
    (tests/fuzz)."""
    var mem = unsafe_alloc[_Call](1)
    mem.unsafe_write(_Call(0))
    var addr = Int(mem)
    var c = _call(addr)
    c[].head_request = head_request
    c[].max_body = max_body
    c[].connected = True
    c[].phase = _HEAD
    var at = 0
    while _call_reading(addr) and at < len(data):
        var n = min(max(piece, 1), len(data) - at)
        var room = _call_room(addr)
        for k in range(n):
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=room + k)[] = data[at + k]
        _call_read(addr, IoResult(n, 0))
        at += n
    if _call_reading(addr):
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
