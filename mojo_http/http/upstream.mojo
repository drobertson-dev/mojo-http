"""A reverse proxy's upstream side: requests forwarded to an HTTP/1.1
server over worker-local pools of pipelined connections.

    var backend = Upstream("http://127.0.0.1:8080")   # once; copy freely

    __async def forward(req: Request, res: Response) -> Int:
        return __await backend_of()[].forward(req, res)   # e.g. from a _Global

`Upstream` is a handle, as `Postgres` is (mojo_http/pg/client.mojo): each
worker that forwards gets its own connections (a pthread key finds them),
opened as requests need them, up to `max_conns`. A request goes to the
connection with the fewest outstanding; when every one is busy the pool
grows in the background while it waits its turn on the least-loaded one.
Requests on a connection are pipelined: what's queued goes out in one
write, and the responses come back in order (RFC 9112 9.3.2).

What goes up: the method and target as they came; the client's fields
less the hop-by-hop ones (Connection and the fields it names, Keep-Alive,
Proxy-Connection, TE, Trailer, Transfer-Encoding, Upgrade) and Expect;
Host as the client sent it (`preserve_host`, the default) or the
upstream's; `X-Forwarded-For` with the client's address appended,
`X-Forwarded-Host`, and `X-Forwarded-Proto` if `forwarded_proto` says;
the body, with its length. What comes back: the status, the fields less
the hop-by-hop ones and Date (the server writes its own), the body
(decoded from chunked). A HEAD keeps the upstream's Content-Length.

A connection lost with requests on it: the idempotent ones that weren't
retried yet go again on another connection; the rest are 502. One that
can't be reached is 502, one that answers too late (the deadline, 30 s by
default) 504. A client that goes away while its request is with the
upstream closes that connection, if the request has it to itself, so the
upstream's handler learns of it (with others pipelined behind, the
answer is read and dropped instead).

Bodies that are short and all there go whole, which is what the pool is
fast at. The rest are passed on as they come, with nothing held but the
piece in hand, so the slower side sets the pace and either side going
away ends the other:

- **A response** longer than `stream_over_bytes` (1 MiB), or one with no length
  whose body has paused part way for `stream_after_ms` (10 ms; at once
  if it says it is a stream: `text/event-stream`, or `X-Accel-Buffering:
  no`). Its connection is lent to the handler's task, which reads a piece
  and sends it to its client before reading the next ("a response passed
  on as it comes", below). A client that leaves closes the connection;
  an upstream that breaks off, or sends nothing for `stream_idle_ms`
  (60 s), cuts the client's response short. A lent connection is outside
  `max_conns` while it is, and the requests queued behind it go elsewhere.
- **A request** whose body isn't here yet and is longer than `stream_over_bytes`,
  or has no length. It goes on a connection of its own through the
  worker's outbound client (relay.mojo), a piece read from the client and
  written to the upstream before the next, and its response comes back
  the same way. It isn't pipelined or retried, and a group gives it to
  one member.

A WebSocket is carried by its messages (relay.mojo), since the server
speaks WebSocket to its client over HTTP/1.1, HTTP/2 and HTTP/3 alike:
the upstream is asked first, with the subprotocols the client offered
and the fields any forwarded request has; if it switches, the client's
handshake is answered with the subprotocol it chose, and two tasks pass
messages, one each way. A close crosses with its code and reason; either
side vanishing closes the other (1001 to the upstream, 1011 to the
client). An upstream that answers the handshake some other way (a 403, a
page) has that response passed on. No permessage-deflate towards the
upstream; the client's side has it if the server does. Other upgrades
aren't forwarded.

An upstream that speaks HTTP/2 (`Upstream(url, http2=True)`,
`UpstreamConfig.http2`): every request goes as a stream on the worker's
HTTP/2 connections to it (mojo_http/client/h2.mojo: prior knowledge in
cleartext, ALPN `h2` over TLS; one connection until it carries all the
streams its peer allows, `max_conns` at most), and is carried both ways
at once (relay_h2.mojo): the request's body up as the client sends it,
the response back as it comes, neither waiting for the other, and the
response's trailers passed on as trailers. That is what gRPC needs of a
proxy, unary and streaming calls alike: the client's `te: trailers` is
kept, and `grpc-status` arrives where its client looks for it. Nothing is
held whole, retried or pipelined; a client that leaves resets its
stream. A WebSocket to such an upstream is still asked for over
HTTP/1.1.

An `https://` upstream is reached over TLS 1.3 (ALPN http/1.1, SNI) by
the outbound client's sessions (mojo_http/tls/client.mojo), verified
against the system's roots or `ca_file`'s, for its host (`verify`:
VERIFY_CA the chain only, VERIFY_NONE nothing), presenting the client
certificate in `cert_file` and `key_file` (PEM) if the upstream asks for
one. A connection whose handshake fails counts as one never reached
(502).

Several servers for one service: `Upstreams` (a group of `Upstream`s)
sends each request to the member with the fewest requests in flight on
this worker, the scan starting at a member that turns with each request
(so ties go round). A member that can't be reached (nothing was sent:
its lookup, connect or handshake failed, and none of its connections is
up) is down on that worker for `DOWN_NS`, passed over while another
member is up, and the request goes on to the next member; once the time
is out it's tried again. A request sent and lost or answered late stays a
502 or 504 (the member's own retry of idempotent requests applies).

    var group = Upstreams(["http://10.0.0.1:8080", "http://10.0.0.2:8080"])
    ...
    return __await group.forward(req, res)

The frames of the awaiting functions hold Ints only (the async envelope);
the work is in `@no_inline` helpers over heap records.
"""

from std.atomic import Atomic, Ordering
from std.ffi import c_int, external_call
from std.memory import dealloc, Layout, ThinAllocation, unsafe_memcpy, unsafe_memmove
from std.memory.alloc import unsafe_alloc

from mojo_http.client.client import Client as OutClient, ClientTlsConfig, _UPLOADED, _call_new as _out_new, _ip_bytes
from mojo_http.client.h2 import (
    H2Fields,
    H2Origin,
    h2_pool_close,
    h2_pool_release,
    h2_pool_conns,
    h2_pool_drain,
    h2_pool_new,
    h2_pool_streams,
    h2_request,
    h2_request_take,
)
from mojo_http.client.websocket import ws_begin
from mojo_http.client.dns import lookup_count, lookup_failed, lookup_ip, lookup_notice, lookup_v6, release_lookup, start_lookup
from mojo_http.client.protocol import (
    FRAME_CHUNKED,
    FRAME_EOF,
    FRAME_LENGTH,
    FRAME_NONE,
    Header as OutHeader,
    MAX_INTERIM,
    Request as OutRequest,
    Response as UpResponse,
    URL,
    parse_response_head,
)
from mojo_http.net.tcp import ConnectResult, Connect, IPV6, TcpStream, connect_address
from mojo_http.platform.socket import EAGAIN, EINTR, Ipv6, errno, parse_ipv4, parse_ipv6, sys_recv, sys_send
from mojo_http.platform.tls import pthread_key_t
from mojo_http.tls.client import (
    VERIFY_FULL,
    tls_client_free,
    tls_client_new,
    tls_code,
    tls_open,
    tls_out,
    tls_out_len,
    tls_received,
    tls_room,
    tls_room_len,
    tls_seal,
    tls_sent_part,
    tls_why,
)
from mojo_http.tls.client import TlsIdentity
from mojo_http.tls.x509 import TrustStore
from mojo_http.runtime._coro import suspend_into
from mojo_http.runtime.executor import RawTask, current_executor, exec_at, raw_cancel, spawn
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT, IO_PENDING, src_at
from mojo_http.runtime.io_wait import io_budget_yield, io_slot, io_wake_check
from mojo_http.runtime.notice import wait_notice_until
from mojo_http.runtime.ops import wait_drain
from mojo_http.runtime.task import WAKE_NOTIFY, WaitToken, rec_at

from .parser import ChunkedDecoder, eq_ignore_case, parse_decimal
from .relay import hop_by_hop, relay_exchange, relay_websocket
from .relay_h2 import H2X_UNREACHED, relay_h2
from .server import Request, Response, _body_step

comptime ERR_UPSTREAM = 7500
"""The upstream couldn't be reached, broke the connection, or answered
with something unreadable (a 502)."""

comptime DEFAULT_DEADLINE_NS = 30_000_000_000
comptime DOWN_NS = 5_000_000_000
"""How long an `Upstreams` member that couldn't be reached is passed over,
on the worker that found it so."""


struct UpstreamConfig(Copyable, Movable):
    var host: String
    var port: Int
    var authority: String
    """`host:port` as the upstream's Host (when not preserving the client's)."""
    var max_conns: Int
    """Connections per worker."""
    var stream_over_bytes: Int
    """A body longer than this is passed on as it comes rather than held
    whole (1 MiB): a response's, and a request's that isn't all here yet.
    Nothing is refused for its length here (a server's own `max_body`
    does that, for bodies its handlers ask for whole)."""
    var stream_after_ms: Int
    """A body with no length that has paused this long part way is passed
    on as it comes rather than held for its end (10 ms; an event stream
    at once)."""
    var stream_idle_ms: Int
    """A response being passed on as it comes may go this long without a
    byte before it is cut (60 s; 0: no limit). To an HTTP/2 upstream, the
    exchange: a response is waited for while its request's body is still
    going up, and cut when neither has moved for this long."""
    var ws_max_message: Int
    """The longest WebSocket message taken from the upstream (16 MiB; the
    client's are bounded by `ServerConfig.ws_max_message`)."""
    var connect_timeout_ms: Int
    var preserve_host: Bool
    var forwarded_proto: String
    """`X-Forwarded-Proto`'s value ("https" at a TLS edge), or "" for none."""
    var tls: Bool
    """`https://`."""
    var ca_file: String
    """The roots to verify the upstream against ("": the system's)."""
    var verify: Int
    """VERIFY_FULL (the default), VERIFY_CA or VERIFY_NONE."""
    var cert_file: String
    var key_file: String
    """A client certificate and its key, for an upstream that asks for one
    (mutual TLS); "" for none."""
    var http2: Bool
    """Speak HTTP/2 to the upstream (module docs): what a gRPC server
    needs. Off by default."""

    def __init__(out self, url: StringSpan, max_conns: Int = 64, http2: Bool = False) raises:
        var u = URL(url)
        if u.target != "/":
            raise Error("upstream: the URL is an origin, with no path")
        if max_conns < 1 or max_conns > 1024:
            raise Error("upstream: max_conns must be 1-1024")
        self.host = u.host.copy()
        self.port = u.port
        self.authority = u.authority.copy()
        self.max_conns = max_conns
        self.stream_over_bytes = 1024 * 1024
        self.stream_after_ms = 10
        self.stream_idle_ms = 60000
        self.ws_max_message = 16 * 1024 * 1024
        self.connect_timeout_ms = 5000
        self.preserve_host = True
        self.forwarded_proto = String()
        self.tls = u.secure
        self.ca_file = String()
        self.verify = VERIFY_FULL
        self.cert_file = String()
        self.key_file = String()
        self.http2 = http2


# --------------------------------------------------------------- shared handle


struct _Shared(Movable):
    var refs: Atomic[Int]
    var key: pthread_key_t
    var config: UpstreamConfig
    var trust: TrustStore
    """The roots TLS connections are verified against (loaded once)."""
    var identity: TlsIdentity
    """The client certificate (`cert_file`, `key_file`), or empty."""

    def __init__(out self, var config: UpstreamConfig, key: pthread_key_t, trust: TrustStore, identity: TlsIdentity):
        self.refs = Atomic[Int](1)
        self.key = key
        self.config = config^
        self.trust = trust
        self.identity = identity


comptime _SharedPtr = Pointer[_Shared, MutUntrackedOrigin]


def _hold(shared: Int):
    _ = _SharedPtr(unsafe_from_address=shared)[].refs.fetch_add[ordering=Ordering.ACQUIRE_RELEASE](1)


def _release_shared(shared: Int):
    var s = _SharedPtr(unsafe_from_address=shared)
    if s[].refs.fetch_sub[ordering=Ordering.ACQUIRE_RELEASE](1) == 1:
        _ = external_call["pthread_key_delete", c_int](s[].key)
        s.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=s).unsafe_with_layout(Layout[_Shared].single()))


def _slot(shared: Int) -> Int:
    return external_call["pthread_getspecific", Int](_SharedPtr(unsafe_from_address=shared)[].key)


def _set_slot(shared: Int, value: Int):
    _ = external_call["pthread_setspecific", c_int](_SharedPtr(unsafe_from_address=shared)[].key, value)


comptime _GONE = 1


# --------------------------------------------------------------- a worker's pool


struct _Worker(Movable):
    var shared: Int
    var executor: Int
    var config: UpstreamConfig
    var conns: List[Int]
    var connecting: Int
    var max_conns: Int
    var closed: Bool
    var draining: Bool
    var watcher: RawTask
    var holders: Int
    var down_until: Int
    """An `Upstreams` member found unreachable: passed over until then."""
    var lent: Int
    """Connections busy with a response being passed on as it comes: the
    pool's `max_conns` doesn't count them."""
    var client: List[OutClient]
    """The outbound client (one, made when first needed) for exchanges on
    a connection of their own: a request body passed on as it comes."""
    var h2: Int
    """The HTTP/2 connections to an `http2` upstream (the client's pool,
    made when first needed), or 0."""

    def __init__(out self, shared: Int, executor: Int):
        self.shared = shared
        self.down_until = 0
        self.lent = 0
        self.client = List[OutClient]()
        self.h2 = 0
        self.executor = executor
        self.config = _SharedPtr(unsafe_from_address=shared)[].config.copy()
        self.conns = List[Int]()
        self.connecting = 0
        self.max_conns = self.config.max_conns
        self.closed = False
        self.draining = False
        self.watcher = RawTask(0, 0)
        self.holders = 0


comptime _WorkerPtr = Pointer[_Worker, MutUntrackedOrigin]


def _worker(addr: Int) -> _WorkerPtr:
    return _WorkerPtr(unsafe_from_address=addr)


def _worker_for(shared: Int) -> Int:
    var ex = current_executor()
    if Int(ex) == 0:
        return 0
    var w = _slot(shared)
    if w == _GONE:
        return 0
    if w != 0 and _worker(w)[].executor == Int(ex):
        return w
    var p = unsafe_alloc[_Worker](1)
    p.unsafe_write(_Worker(shared, Int(ex)))
    var addr = Int(p)
    _hold(shared)
    _set_slot(shared, addr)
    _worker(addr)[].holders += 1
    spawn(_watch(addr)).detach()
    return addr


def _worker_unhold(addr: Int):
    var w = _worker(addr)
    w[].holders -= 1
    if w[].holders > 0:
        return
    var ex = exec_at(w[].executor)
    if not (w[].closed or w[].draining or ex[].stop_handled):
        return
    var shared = w[].shared
    if _slot(shared) == addr:
        _set_slot(shared, _GONE if w[].closed else 0)
    h2_pool_close(w[].h2)
    h2_pool_release(w[].h2)
    w.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=w).unsafe_with_layout(Layout[_Worker].single()))
    _release_shared(shared)


@no_inline
def _watch_begin(worker: Int):
    var ex = exec_at(_worker(worker)[].executor)
    _worker(worker)[].watcher = RawTask(ex[].current, rec_at(ex[].current)[].gen)


@no_inline
def _watch_end(worker: Int, code: Int):
    var w = _worker(worker)
    w[].watcher = RawTask(0, 0)
    if code == 0:
        w[].draining = True
        h2_pool_drain(w[].h2)
    for i in range(len(w[].conns)):
        _wake_driver(w[].conns[i])
    _worker_unhold(worker)


__async def _watch(worker: Int) -> Int:
    _watch_begin(worker)
    var st = __await wait_drain()
    _watch_end(worker, st.code)
    return 0


# --------------------------------------------------------------- a call

comptime _Q_DONE = 0
comptime _Q_QUEUED = 1
comptime _Q_ABANDONED = 2
comptime _Q_STREAM = 3
"""Its response's head is in and its body comes as it comes: the
connection is lent to the call's task, which reads it (below, "a response
passed on as it comes")."""


struct _Call(Movable):
    var worker: Int
    var conn: Int
    var msg: List[UInt8]
    var head_request: Bool
    var idempotent: Bool
    var retried: Bool
    var deadline: Int
    var waiter: WaitToken
    var state: Int
    var code: Int
    var message: String
    var response: UpResponse
    var stream_over_bytes: Int
    var unreached: Bool
    """It failed unsent, its upstream unreachable: another may take it."""
    var gone: Bool
    """Its client went away mid-stream."""

    def __init__(out self, worker: Int, deadline: Int):
        self.worker = worker
        self.conn = 0
        self.msg = List[UInt8]()
        self.head_request = False
        self.idempotent = False
        self.retried = False
        self.deadline = deadline
        self.waiter = WaitToken(0, 0, 0)
        self.state = _Q_DONE
        self.code = 0
        self.message = String()
        self.response = UpResponse()
        self.stream_over_bytes = 0
        self.unreached = False
        self.gone = False

    def fail(mut self, code: Int, var message: String):
        if self.code == 0:
            self.code = code
            self.message = message^


comptime _CallPtr = Pointer[_Call, MutUntrackedOrigin]


def _call(addr: Int) -> _CallPtr:
    return _CallPtr(unsafe_from_address=addr)


def _call_free(addr: Int):
    var q = _call(addr)
    var worker = q[].worker
    q.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=q).unsafe_with_layout(Layout[_Call].single()))
    if worker != 0:
        _worker_unhold(worker)


def _deliver(addr: Int):
    var q = _call(addr)
    if q[].state == _Q_ABANDONED:
        _call_free(addr)
        return
    q[].state = _Q_DONE
    if q[].waiter.rec != 0:
        _ = exec_at(_worker(q[].worker)[].executor)[].wake(q[].waiter, WAKE_NOTIFY)
        q[].waiter = WaitToken(0, 0, 0)


def _hop_by_hop(p: Int, n: Int, connection: StringSpan) -> Bool:
    return hop_by_hop(p, n, connection)


def _put(mut out: List[UInt8], s: StringSpan):
    out.extend(s.as_bytes())


@no_inline
def _call_new(shared: Int, req: Request, got_body: Int, deadline_ns: Int) -> Int:
    """The request, encoded for the upstream and queued on a connection (or
    done already, failed)."""
    var mem = unsafe_alloc[_Call](1)
    mem.unsafe_write(_Call(0, -1))
    var addr = Int(mem)
    var q = _call(addr)
    var ex = current_executor()
    if Int(ex) == 0:
        q[].fail(ERR_CLOSED, "forwarding runs in a task, on a worker")
        return addr
    if got_body < 0:
        q[].fail(ERR_CANCELLED, "")  # the server has answered the body's failure
        return addr
    var now = ex[].now()
    q[].deadline = now + DEFAULT_DEADLINE_NS if deadline_ns == -1 else deadline_ns
    var w_addr = _worker_for(shared)
    if w_addr == 0 or _worker(w_addr)[].closed:
        q[].fail(ERR_CLOSED, "the upstream is closed")
        return addr
    var w = _worker(w_addr)
    q[].worker = w_addr
    w[].holders += 1
    ref cfg = w[].config
    q[].stream_over_bytes = cfg.stream_over_bytes
    var method = req.method()
    q[].head_request = method == "HEAD"
    q[].idempotent = method == "GET" or method == "HEAD" or method == "OPTIONS" or method == "PUT" or method == "DELETE"
    ref out = q[].msg
    _put(out, method)
    _put(out, " ")
    _put(out, req.target())
    _put(out, " HTTP/1.1\r\nHost: ")
    var host = req.header("host")
    if cfg.preserve_host and host.byte_length() > 0:
        _put(out, host)
    else:
        _put(out, cfg.authority)
    _put(out, "\r\n")
    var connection = req.header("connection")
    var xff = String()
    for i in range(req.header_count()):
        var name = req.header_name(i)
        var p = Int(name.unsafe_ptr())
        var n = name.byte_length()
        if _hop_by_hop(p, n, connection) or eq_ignore_case(p, n, "host") or eq_ignore_case(p, n, "content-length"):
            continue
        if eq_ignore_case(p, n, "expect") or eq_ignore_case(p, n, "x-forwarded-host") or eq_ignore_case(p, n, "x-forwarded-proto"):
            continue
        if eq_ignore_case(p, n, "x-forwarded-for"):
            if xff.byte_length() > 0:
                xff += ", "
            xff += req.header_value(i)
            continue
        _put(out, name)
        _put(out, ": ")
        out.extend(req.header_value_bytes(i))
        _put(out, "\r\n")
    if xff.byte_length() > 0:
        xff += ", "
    xff += req.peer_host()
    _put(out, "X-Forwarded-For: ")
    _put(out, xff)
    _put(out, "\r\n")
    if host.byte_length() > 0:
        _put(out, "X-Forwarded-Host: ")
        _put(out, host)
        _put(out, "\r\n")
    if cfg.forwarded_proto.byte_length() > 0:
        _put(out, "X-Forwarded-Proto: ")
        _put(out, cfg.forwarded_proto)
        _put(out, "\r\n")
    var body = req.body_bytes()
    if len(body) > 0 or method == "POST" or method == "PUT" or method == "PATCH":
        _put(out, "Content-Length: ")
        _put(out, String(len(body)))
        _put(out, "\r\n")
    _put(out, "\r\n")
    out.extend(body)
    q[].state = _Q_QUEUED
    _route(w_addr, addr, 0)
    return addr


@no_inline
def _call_wait_step(addr: Int, resumed: Bool) -> Int:
    var q = _call(addr)
    if q[].state == _Q_DONE or q[].state == _Q_STREAM:
        return 0
    var ex = current_executor()
    var why = 0
    if resumed:
        q[].waiter = WaitToken(0, 0, 0)
        why = io_wake_check(Int(ex))
        if q[].state == _Q_DONE or q[].state == _Q_STREAM:
            return 0
    if why == 0 and rec_at(ex[].current)[].cancel_requested:
        why = ERR_CANCELLED
    if why == 0 and q[].deadline <= ex[].now():
        why = ERR_TIMED_OUT
    if why != 0:
        q[].state = _Q_ABANDONED
        if why == ERR_CANCELLED:
            _left(q)
        return why
    q[].waiter = ex[].begin_wait()
    ex[].arm_timer(q[].deadline, q[].waiter)
    return IO_PENDING


def _left(q: _CallPtr):
    """The call's client went away (its task was cancelled) with the
    request on the wire. If the request has its connection to itself, the
    connection is closed, which is how the upstream learns to stop; with
    others pipelined on it, it is left to answer them, and this call's
    answer is dropped when it comes."""
    var addr = q[].conn
    if addr == 0:
        return
    var c = _conn(addr)
    if c[].state == _C_READY and c[].sent == 1 and len(c[].queue) == 1:
        _die(addr, ERR_CLOSED, "the client went away")  # (frees the call: it is abandoned)


struct _CallWait:
    var addr: Int

    def __init__(out self, addr: Int):
        self.addr = addr

    @always_inline
    def __await__(self) -> Int:
        var code = _call_wait_step(self.addr, False)
        while code == IO_PENDING:
            suspend_into(io_slot(Int(current_executor())))
            code = _call_wait_step(self.addr, True)
        return code


def _relay(res: Response, q: _CallPtr):
    """The upstream's response, as this server's."""
    ref r = q[].response
    res.status(r.status)
    for i in range(len(r.headers)):
        ref h = r.headers[i]
        var p = Int(h.name.unsafe_ptr())
        var n = h.name.byte_length()
        if _hop_by_hop(p, n, "") or eq_ignore_case(p, n, "date") or eq_ignore_case(p, n, "content-length"):
            continue
        res.header_bytes(h.name, Span(h.value))
    if q[].head_request:
        if r.length >= 0:
            res.content_length(r.length)
        return
    res.write_bytes(Span(r.body))


@no_inline
def _call_finish(addr: Int, code: Int, res: Response) -> Int:
    """Answer from the call's outcome (502 or 504 if it failed); the record
    is freed unless it was given up on (its connection frees it then)."""
    if code == ERR_CANCELLED:
        return 1
    if code == ERR_TIMED_OUT:
        res.status(504)
        res.header("Content-Type", "text/plain")
        res.text("504 Gateway Timeout\n")
        return 0
    var q = _call(addr)
    var status = 0
    if q[].code == ERR_CANCELLED:
        status = 1
    elif q[].code != 0:
        res.status(504 if q[].code == ERR_TIMED_OUT else 502)
        res.header("Content-Type", "text/plain")
        res.text("504 Gateway Timeout\n" if q[].code == ERR_TIMED_OUT else "502 Bad Gateway\n")
    else:
        _relay(res, q)
    _call_free(addr)
    return status


# --------------------------------------------------------------- connections

comptime _C_LOOKUP = 0
comptime _C_CONNECT = 1
comptime _C_READY = 3
comptime _C_DEAD = 4

comptime _MAX_CONNECTING = 8
comptime _ROOM = 65536

comptime _P_HEAD = 0
comptime _P_BODY = 1


struct _Conn(Movable):
    var worker: Int
    var state: Int
    var lookup: Int
    var ips: List[Int]
    var v6s: List[Ipv6]
    var next_addr: Int
    var stream: TcpStream
    var deadline: Int
    var out: List[UInt8]
    var out_sent: Int
    var inbuf: List[UInt8]
    var in_start: Int
    var in_end: Int
    var queue: List[Int]
    var sent: Int
    var notify: WaitToken
    var task: RawTask
    var phase: Int
    var framing: Int
    var body_start: Int
    var pos: Int
    var interim: Int
    var chunk: ChunkedDecoder
    var closing: Bool
    """The upstream said Connection: close: nothing more is sent."""
    var counted_connecting: Bool
    var tls: Int
    """The connection's TLS session (`https://`), or 0."""
    var lent: Bool
    """Its first call's task reads it (a response passed on as it comes);
    the driver waits to have it back."""
    var left: Int
    """That response's bytes still to give, when it has a length."""
    var piece_at: Int
    var piece_len: Int
    """The piece to pass on now, in `inbuf`."""
    var eof: Bool
    var grace: Int
    """When a body that has paused part way stops being waited for whole
    (0: none has)."""

    def __init__(out self, worker: Int, deadline: Int):
        self.worker = worker
        self.grace = 0
        self.lent = False
        self.left = 0
        self.piece_at = 0
        self.piece_len = 0
        self.eof = False
        self.state = _C_CONNECT
        self.lookup = 0
        self.ips = List[Int]()
        self.v6s = List[Ipv6]()
        self.next_addr = 0
        self.stream = TcpStream(0, 0)
        self.deadline = deadline
        self.out = List[UInt8]()
        self.out_sent = 0
        self.inbuf = List[UInt8]()
        self.in_start = 0
        self.in_end = 0
        self.queue = List[Int]()
        self.sent = 0
        self.notify = WaitToken(0, 0, 0)
        self.task = RawTask(0, 0)
        self.phase = _P_HEAD
        self.framing = FRAME_NONE
        self.body_start = 0
        self.pos = 0
        self.interim = 0
        self.chunk = ChunkedDecoder(unfold=True)
        self.closing = False
        self.counted_connecting = True
        self.tls = 0


comptime _ConnPtr = Pointer[_Conn, MutUntrackedOrigin]


def _conn(addr: Int) -> _ConnPtr:
    return _ConnPtr(unsafe_from_address=addr)


def _wake_driver(addr: Int):
    var c = _conn(addr)
    if c[].notify.rec != 0:
        _ = exec_at(_worker(c[].worker)[].executor)[].wake(c[].notify, WAKE_NOTIFY)
        c[].notify = WaitToken(0, 0, 0)


def _conn_new(w_addr: Int) -> Int:
    var w = _worker(w_addr)
    var ex = exec_at(w[].executor)
    var mem = unsafe_alloc[_Conn](1)
    mem.unsafe_write(_Conn(w_addr, ex[].now() + w[].config.connect_timeout_ms * 1_000_000))
    var addr = Int(mem)
    var c = _conn(addr)
    var host = w[].config.host.copy()
    var v6 = Ipv6(0, 0)
    if parse_ipv6(host, v6):
        c[].ips.append(IPV6)
        c[].v6s.append(v6)
    elif parse_ipv4(host) >= 0:
        c[].ips.append(parse_ipv4(host))
        c[].v6s.append(v6)
    else:
        c[].lookup = start_lookup(host)
        c[].state = _C_LOOKUP
    w[].conns.append(addr)
    w[].connecting += 1
    w[].holders += 1
    spawn(_driver(addr)).detach()
    return addr


def _route(w_addr: Int, q_addr: Int, avoid: Int):
    """Queue the call on the best connection (not `avoid`), growing the
    pool when every one is busy."""
    var w = _worker(w_addr)
    var best = 0
    var best_depth = 0
    var waiting = 0
    var waiting_depth = 0
    for i in range(len(w[].conns)):
        var a = w[].conns[i]
        var c = _conn(a)
        if a == avoid or c[].closing or c[].lent:
            continue
        var depth = len(c[].queue)
        if c[].state == _C_READY:
            if best == 0 or depth < best_depth:
                best = a
                best_depth = depth
        elif c[].state != _C_DEAD:
            if waiting == 0 or depth < waiting_depth:
                waiting = a
                waiting_depth = depth
    var target = best
    if best == 0 or best_depth > 0:
        var room = len(w[].conns) - w[].lent < w[].max_conns and w[].connecting < _MAX_CONNECTING
        if room and not (w[].draining and len(w[].conns) > 0):
            var fresh = _conn_new(w_addr)
            if best == 0 and (waiting == 0 or waiting_depth > 0):
                target = fresh
        if target == 0:
            target = waiting if waiting != 0 else _conn_new(w_addr)
    _call(q_addr)[].conn = target
    _conn(target)[].queue.append(q_addr)
    _wake_driver(target)


def _remove_conn(c: _ConnPtr, addr: Int):
    var w = _worker(c[].worker)
    for i in range(len(w[].conns)):
        if w[].conns[i] == addr:
            w[].conns[i] = w[].conns[len(w[].conns) - 1]
            _ = w[].conns.pop()
            break
    if c[].counted_connecting:
        w[].connecting -= 1
        c[].counted_connecting = False


def _die(addr: Int, code: Int, var message: String):
    """The connection is done: calls on the wire go again (idempotent, not
    retried yet) or fail; calls not sent go to another connection."""
    var c = _conn(addr)
    if c[].state == _C_DEAD:
        return
    if c[].lent:
        c[].lent = False
        _worker(c[].worker)[].lent -= 1
    # Over TLS, ready once the handshake is done: one that failed was never
    # reached, and what it held wasn't sent.
    var was_ready = c[].state == _C_READY and (c[].tls == 0 or tls_open(c[].tls))
    if not was_ready:
        c[].sent = 0
    c[].state = _C_DEAD
    if c[].stream.is_valid():
        c[].stream.close()
    if c[].tls != 0:
        tls_client_free(c[].tls)
        c[].tls = 0
    if c[].lookup != 0:
        release_lookup(c[].lookup)
        c[].lookup = 0
    _remove_conn(c, addr)
    var w = _worker(c[].worker)
    var queue = List[Int]()
    swap(queue, c[].queue)
    var sent = c[].sent
    c[].sent = 0
    var others = False
    for i in range(len(w[].conns)):
        if _conn(w[].conns[i])[].state == _C_READY:
            others = True
    var shutting = w[].closed or code == ERR_CANCELLED
    for i in range(len(queue)):
        var qa = queue[i]
        var q = _call(qa)
        if q[].state == _Q_ABANDONED:
            _call_free(qa)
            continue
        if q[].state == _Q_STREAM:
            # Part of its response has gone on: it ends here, its task told.
            q[].fail(code, message.copy())
            q[].conn = 0
            _deliver(qa)
            continue
        var again = (i >= sent and (was_ready or others)) or (i < sent and q[].idempotent and not q[].retried)
        if again and not shutting:
            if i < sent:
                q[].retried = True
                q[].response = UpResponse()
            _route(c[].worker, qa, addr)
        else:
            q[].fail(code, message.copy())
            q[].unreached = not was_ready and i >= sent and not others
            _deliver(qa)
    _wake_driver(addr)  # (parked while its connection was lent)


# ---------------------------------------------------------------- the driver

comptime _STEP_DONE = 0
comptime _STEP_LOOKUP = 1
comptime _STEP_CONNECT = 2
comptime _STEP_WAIT = 3
comptime _STEP_PARK = 4
"""The connection is lent: wait to be given it back."""


@no_inline
def _driver_begin(addr: Int):
    var c = _conn(addr)
    var ex = exec_at(_worker(c[].worker)[].executor)
    c[].task = RawTask(ex[].current, rec_at(ex[].current)[].gen)


@no_inline
def _conn_lookup(addr: Int) -> Int:
    var lk = _conn(addr)[].lookup
    return lookup_notice(lk) if lk != 0 else 0


@no_inline
def _conn_deadline(addr: Int) -> Int:
    return _conn(addr)[].deadline


@no_inline
def _conn_looked(addr: Int, status: Int):
    var c = _conn(addr)
    var lk = c[].lookup
    c[].lookup = 0
    var host = _worker(c[].worker)[].config.host.copy()
    if status == 0 and lookup_failed(lk) == 0:
        for i in range(lookup_count(lk)):
            c[].ips.append(lookup_ip(lk, i))
            c[].v6s.append(lookup_v6(lk, i))
        c[].state = _C_CONNECT
        release_lookup(lk)
        return
    var failed = lookup_failed(lk) if status == 0 else 0
    release_lookup(lk)
    if status == 1:
        _die(addr, ERR_CANCELLED, "the worker stopped")
    elif status == 0:
        _die(addr, ERR_UPSTREAM, String("can't resolve ", host, " (", failed, ")"))
    else:
        _die(addr, ERR_TIMED_OUT, String("looking up ", host, " took too long"))


@no_inline
def _conn_connect(addr: Int) -> Connect:
    var c = _conn(addr)
    var i = c[].next_addr
    c[].next_addr += 1
    return connect_address(c[].ips[i], c[].v6s[i], _worker(c[].worker)[].config.port, c[].deadline)


@no_inline
def _conn_connected(addr: Int, result: ConnectResult):
    var c = _conn(addr)
    if c[].state == _C_DEAD:
        if result.ok():
            result.stream.close()
        return
    if result.ok():
        c[].stream = result.stream
        c[].state = _C_READY
        c[].deadline = -1
        if c[].counted_connecting:
            _worker(c[].worker)[].connecting -= 1
            c[].counted_connecting = False
        ref cfg = _worker(c[].worker)[].config
        if cfg.tls:
            var shared = _SharedPtr(unsafe_from_address=_worker(c[].worker)[].shared)
            c[].tls = tls_client_new(
                shared[].trust.store, cfg.host, _ip_bytes(cfg.host), verify=cfg.verify, identity=shared[].identity.addr
            )
            if tls_code(c[].tls) != 0:
                _die(addr, ERR_UPSTREAM, String("TLS to the upstream failed: ", tls_why(c[].tls)))
    elif result.err == ERR_CANCELLED:
        _die(addr, ERR_CANCELLED, "the worker stopped")
    elif result.err == ERR_TIMED_OUT:
        _die(addr, ERR_TIMED_OUT, "connecting to the upstream took too long")
    elif c[].next_addr >= len(c[].ips):
        ref cfg = _worker(c[].worker)[].config
        _die(addr, ERR_UPSTREAM, String("can't connect to ", cfg.host, ":", cfg.port, " (", result.err, ")"))


def _idle_end(c: _ConnPtr) -> Bool:
    var w = _worker(c[].worker)
    if c[].state != _C_READY or len(c[].queue) > 0:
        return False
    return w[].closed or w[].draining or c[].closing


def _encode(c: _ConnPtr):
    """Queued calls not yet on the wire, into `out`; none after the
    upstream said it closes."""
    if c[].closing:
        return
    var i = c[].sent
    while i < len(c[].queue):
        var qa = c[].queue[i]
        var q = _call(qa)
        if q[].state == _Q_ABANDONED:
            _ = c[].queue.pop(i)
            _call_free(qa)
            continue
        c[].out.extend(Span(q[].msg))
        i += 1
    c[].sent = len(c[].queue)


def _flush(addr: Int) -> Bool:
    var c = _conn(addr)
    var s = src_at(c[].stream.src)
    if c[].tls != 0:
        return _flush_tls(addr)
    while len(c[].out) - c[].out_sent > 0 and s[].writable:
        var want = len(c[].out) - c[].out_sent
        var n = sys_send(Int32(s[].fd), Int(c[].out.unsafe_ptr()) + c[].out_sent, want)
        if n >= 0:
            if n < want and not s[].hup and not s[].err:
                s[].writable = False
            c[].out_sent += n
        else:
            var e = Int(errno())
            if e == EAGAIN:
                s[].writable = False
            elif e != EINTR:
                _die(addr, ERR_UPSTREAM, String("writing to the upstream failed (errno ", e, ")"))
                return False
    if len(c[].out) == c[].out_sent:
        c[].out.clear()
        c[].out_sent = 0
    return True


def _flush_tls(addr: Int) -> Bool:
    """Over TLS: the queued requests sealed (once the handshake is done),
    then the session's records written."""
    var c = _conn(addr)
    var s = src_at(c[].stream.src)
    if len(c[].out) > 0 and tls_open(c[].tls):
        if not tls_seal(c[].tls, Int(c[].out.unsafe_ptr()), len(c[].out)):
            _die(addr, ERR_UPSTREAM, String("TLS to the upstream failed: ", tls_why(c[].tls)))
            return False
        c[].out.clear()
        c[].out_sent = 0
    while tls_out_len(c[].tls) > 0 and s[].writable:
        var want = tls_out_len(c[].tls)
        var n = sys_send(Int32(s[].fd), tls_out(c[].tls), want)
        if n >= 0:
            if n < want and not s[].hup and not s[].err:
                s[].writable = False
            tls_sent_part(c[].tls, n)
        else:
            var e = Int(errno())
            if e == EAGAIN:
                s[].writable = False
            elif e != EINTR:
                _die(addr, ERR_UPSTREAM, String("writing to the upstream failed (errno ", e, ")"))
                return False
    return True


def _compact(c: _ConnPtr):
    """Move what's unread to the front (offsets follow), and leave room."""
    var shift = c[].in_start
    var live = c[].in_end - shift
    if shift > 0:
        if live > 0:
            unsafe_memmove(
                dest=c[].inbuf.unsafe_ptr(),
                src=c[].inbuf.unsafe_ptr().unsafe_offset(shift),
                count=live,
            )
        c[].in_start = 0
        c[].in_end = live
        c[].body_start = max(c[].body_start - shift, 0)
        c[].pos = max(c[].pos - shift, 0)
    if len(c[].inbuf) - c[].in_end < _ROOM // 4:
        c[].inbuf.resize(max(len(c[].inbuf) * 2, c[].in_end + _ROOM), 0)


def _fill(addr: Int) -> Int:
    """Read what's there: bytes read, 0 for nothing now, -1 at EOF or an
    error (`_on_eof` decides then)."""
    var c = _conn(addr)
    var s = src_at(c[].stream.src)
    if not s[].readable:
        return 0
    if c[].in_start == c[].in_end and c[].phase == _P_HEAD:
        c[].in_start = 0
        c[].in_end = 0
    if len(c[].inbuf) - c[].in_end < _ROOM // 4:
        _compact(c)
    if c[].tls != 0:
        # Records into the session; what they carry, into `inbuf`.
        # (The room first: making it is what says how much there is. Asked
        # the other way round, a full buffer read as no room, and a
        # receive of nothing as the upstream's close.)
        var tptr = tls_room(c[].tls)
        var troom = tls_room_len(c[].tls)
        var tn = sys_recv(Int32(s[].fd), tptr, troom)
        if tn > 0:
            if tn < troom and not s[].hup and not s[].err:
                s[].readable = False
            var before = c[].in_end
            if tls_received(c[].tls, tn, c[].inbuf, c[].in_end) != 0:
                _die(addr, ERR_UPSTREAM, String("TLS to the upstream failed: ", tls_why(c[].tls)))
                return -1
            return max(c[].in_end - before, 1)  # a handshake record counts as progress
        if tn == 0:
            return -1
        var te = Int(errno())
        if te == EAGAIN:
            s[].readable = False
            return 0
        return 0 if te == EINTR else -1
    var room = len(c[].inbuf) - c[].in_end
    var n = sys_recv(Int32(s[].fd), Int(c[].inbuf.unsafe_ptr()) + c[].in_end, room)
    if n > 0:
        if n < room and not s[].hup and not s[].err:
            s[].readable = False
        c[].in_end += n
        return n
    if n == 0:
        return -1
    var e = Int(errno())
    if e == EAGAIN:
        s[].readable = False
        return 0
    if e == EINTR:
        return 0
    return -1


def _complete(addr: Int, end: Int):
    """The head call's response is whole, its bytes up to `end`."""
    var c = _conn(addr)
    var qa = c[].queue[0]
    _ = c[].queue.pop(0)
    c[].sent -= 1
    c[].in_start = end
    c[].phase = _P_HEAD
    c[].interim = 0
    c[].grace = 0
    if not _call(qa)[].response.reusable:
        c[].closing = True
    _deliver(qa)


def _process(addr: Int) -> Bool:
    """Parse responses for the calls on the wire, in order; False if the
    connection died."""
    var c = _conn(addr)
    while c[].sent > 0:
        var q = _call(c[].queue[0])
        if c[].phase == _P_HEAD:
            q[].response = UpResponse()
            var b = Span(c[].inbuf)[c[].in_start : c[].in_end]
            # (No bound on the length here: a long body is passed on as it comes.)
            var head = parse_response_head(b, q[].head_request, Int.MAX, q[].response)
            if head[0] == 0:
                return True
            if head[0] < 0:
                _die(addr, ERR_UPSTREAM, head[2].copy())
                return False
            if q[].response.status < 200:
                if q[].response.status == 101:
                    _die(addr, ERR_UPSTREAM, "the upstream switched protocols")
                    return False
                c[].interim += 1
                if c[].interim > MAX_INTERIM:
                    _die(addr, ERR_UPSTREAM, "too many interim responses")
                    return False
                c[].in_start += head[0]
                continue
            c[].in_start += head[0]
            c[].framing = head[1]
            c[].body_start = c[].in_start
            c[].pos = c[].in_start
            c[].chunk.reset()
            c[].phase = _P_BODY
        var have = c[].in_end - c[].body_start
        if c[].framing == FRAME_NONE:
            _complete(addr, c[].body_start)
        elif c[].framing == FRAME_LENGTH:
            var n = q[].response.length
            if have < n:
                if n > q[].stream_over_bytes:
                    return _lend(addr)
                if len(c[].inbuf) - c[].body_start < n:
                    _compact(c)
                    if len(c[].inbuf) - c[].body_start < n:
                        c[].inbuf.resize(c[].body_start + n + _ROOM, 0)
                return True
            q[].response.body = List[UInt8](Span(c[].inbuf)[c[].body_start : c[].body_start + n])
            _complete(addr, c[].body_start + n)
        elif c[].framing == FRAME_CHUNKED:
            var at = c[].chunk.feed(Int(c[].inbuf.unsafe_ptr()), c[].body_start, c[].pos, c[].in_end, Int.MAX)
            if at < 0:
                _die(addr, ERR_UPSTREAM, "a malformed chunked body from the upstream")
                return False
            c[].pos = at
            if not c[].chunk.done():
                if c[].chunk.body_len > q[].stream_over_bytes:
                    return _lend(addr)
                return True
            q[].response.body = List[UInt8](Span(c[].inbuf)[c[].body_start : c[].body_start + c[].chunk.body_len])
            _complete(addr, at)
        else:
            # Until the connection closes: `_on_eof` finishes it.
            if have > q[].stream_over_bytes:
                return _lend(addr)
            return True
        if c[].closing:
            return True
    return True


def _on_eof(addr: Int):
    """The upstream closed: a body read until then is complete; the rest
    is `_die`'s."""
    var c = _conn(addr)
    if c[].sent > 0 and c[].phase == _P_BODY and c[].framing == FRAME_EOF:
        var q = _call(c[].queue[0])
        q[].response.body = List[UInt8](Span(c[].inbuf)[c[].body_start : c[].in_end])
        q[].response.reusable = False
        _complete(addr, c[].in_end)
    _die(addr, ERR_UPSTREAM, "the upstream closed the connection")


@no_inline
def _drive(addr: Int) -> Int:
    var c = _conn(addr)
    if c[].state == _C_DEAD:
        return _STEP_DONE
    if c[].state == _C_LOOKUP:
        return _STEP_LOOKUP
    if c[].state == _C_CONNECT:
        if c[].next_addr < len(c[].ips):
            return _STEP_CONNECT
        ref cfg = _worker(c[].worker)[].config
        _die(addr, ERR_UPSTREAM, String("can't connect to ", cfg.host, ":", cfg.port))
        return _STEP_DONE
    if not c[].stream.is_valid():
        _die(addr, ERR_UPSTREAM, "the connection closed")
        return _STEP_DONE
    if c[].lent:
        return _STEP_PARK
    for _ in range(4):
        if _idle_end(c):
            _die(addr, ERR_CLOSED, "the upstream is closed")
            return _STEP_DONE
        if c[].sent < len(c[].queue):
            _encode(c)
        if not _flush(addr):
            return _STEP_DONE
        var got = _fill(addr)
        if got < 0:
            if not _process(addr):
                return _STEP_DONE
            _on_eof(addr)
            return _STEP_DONE
        if not _process(addr):
            return _STEP_DONE
        if c[].lent:
            return _STEP_PARK
        if c[].closing and c[].sent == 0:
            # Calls queued after the close go to another connection.
            _die(addr, ERR_UPSTREAM, "the upstream closed the connection")
            return _STEP_DONE
        if got == 0:
            # Nothing more for now. A body with no length that has paused
            # part way isn't held for its end: what there is goes on.
            # (One nobody waits for is read out where it is, up to the bound.)
            var unbounded = c[].framing == FRAME_CHUNKED or c[].framing == FRAME_EOF
            if c[].sent > 0 and c[].phase == _P_BODY and unbounded and _call(c[].queue[0])[].state == _Q_QUEUED:
                # Not at the first pause, unless it says it is a stream: a
                # body in two packets is still one answer.
                var w = _worker(c[].worker)
                var now = exec_at(w[].executor)[].now()
                if c[].grace == 0:
                    c[].grace = now if _is_stream(_call(c[].queue[0])) else now + w[].config.stream_after_ms * 1_000_000
                if c[].grace <= now:
                    if not _lend(addr):
                        return _STEP_DONE
                    return _STEP_PARK
            break
    return _STEP_WAIT


@no_inline
def _wait_step(addr: Int, resumed: Bool) -> Int:
    var c = _conn(addr)
    var ex = exec_at(_worker(c[].worker)[].executor)
    if resumed:
        c[].notify = WaitToken(0, 0, 0)
        return io_wake_check(Int(ex))
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    if c[].state == _C_DEAD or not c[].stream.is_valid():
        return 0
    var s = src_at(c[].stream.src)
    # Over TLS, what waits for the socket is the session's records.
    var pending = tls_out_len(c[].tls) > 0 if c[].tls != 0 else len(c[].out) - c[].out_sent > 0
    var more = s[].readable or (pending and s[].writable) or (c[].sent < len(c[].queue) and not c[].closing) or _idle_end(c)
    if more:
        if io_budget_yield(Int(ex)):
            return IO_PENDING
        return 0
    var tok = ex[].begin_wait()
    s[].set_reader(tok)
    if pending:
        s[].set_writer(tok)
    if c[].grace != 0:
        ex[].arm_timer(c[].grace, tok)
    c[].notify = tok
    return IO_PENDING


struct _Wait:
    var addr: Int

    def __init__(out self, addr: Int):
        self.addr = addr

    @always_inline
    def __await__(self) -> Int:
        var code = _wait_step(self.addr, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_worker(_conn(self.addr)[].worker)[].executor))
            code = _wait_step(self.addr, True)
        return code


@no_inline
def _park_step(addr: Int, resumed: Bool) -> Int:
    var c = _conn(addr)
    var ex = exec_at(_worker(c[].worker)[].executor)
    if resumed:
        c[].notify = WaitToken(0, 0, 0)
        return io_wake_check(Int(ex))
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    if not c[].lent or c[].state == _C_DEAD:
        return 0
    c[].notify = ex[].begin_wait()
    return IO_PENDING


struct _Park:
    """The driver's wait while its connection is lent: for `_wake_driver`
    (it is given back, or it died), or the worker stopping."""

    var addr: Int

    def __init__(out self, addr: Int):
        self.addr = addr

    @always_inline
    def __await__(self) -> Int:
        var code = _park_step(self.addr, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_worker(_conn(self.addr)[].worker)[].executor))
            code = _park_step(self.addr, True)
        return code


@no_inline
def _conn_woke(addr: Int, code: Int):
    if code == ERR_CANCELLED:
        _die(addr, ERR_CANCELLED, "the worker stopped")


@no_inline
def _conn_end(addr: Int):
    var c = _conn(addr)
    _die(addr, ERR_CLOSED, "the connection closed")
    var worker = c[].worker
    c.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[_Conn].single()))
    _worker_unhold(worker)


__async def _driver(addr: Int) -> Int:
    _driver_begin(addr)
    while True:
        var step = _drive(addr)
        if step == _STEP_DONE:
            break
        if step == _STEP_LOOKUP:
            var st = __await wait_notice_until(_conn_lookup(addr), _conn_deadline(addr))
            _conn_looked(addr, st.code)
        elif step == _STEP_CONNECT:
            var op = _conn_connect(addr)
            var r = __await op
            _conn_connected(addr, r)
        elif step == _STEP_PARK:
            var parked = __await _Park(addr)
            _conn_woke(addr, parked)
        else:
            var code = __await _Wait(addr)
            _conn_woke(addr, code)
    _conn_end(addr)
    return 0


# ------------------------------------------- a response passed on as it comes
#
# A response that is longer than `stream_over_bytes`, or whose body has no length
# and pauses part way (an event stream, a slow download), isn't gathered.
# Its connection is lent to the call's own task, the handler's: the driver
# parks, and the task reads the socket itself, a piece at a time, sending
# each to its client before it reads the next. So the client's pace is the
# upstream's (nothing is held but the piece in hand), a client that leaves
# closes the upstream connection, and an upstream that breaks off aborts
# the client's response. At the body's end the connection goes back to the
# driver, and to the pool.

comptime _L_WHOLE = 0
"""The call ended the ordinary way: its response whole, or none."""
comptime _L_SEND = 1
comptime _L_READ = 2
comptime _L_END = 3
comptime _L_FAILED = 4
comptime _L_GONE = 5
"""The client went away, or the task was cancelled."""


def _is_stream(q: _CallPtr) -> Bool:
    """A response that says it comes over time: an event stream, or one
    marked `X-Accel-Buffering: no` (the convention nginx began)."""
    ref r = q[].response
    for i in range(len(r.headers)):
        ref h = r.headers[i]
        var v = Int(h.value.unsafe_ptr())
        if h.name == "content-type" and len(h.value) >= 17 and eq_ignore_case(v, 17, "text/event-stream"):
            return True
        if h.name == "x-accel-buffering" and eq_ignore_case(v, len(h.value), "no"):
            return True
    return False


def _lend(addr: Int) -> Bool:
    """Lend the connection to its first call's task, with what has come
    of the body as the first piece. False if the connection died instead
    (nobody waits for the response any more)."""
    var c = _conn(addr)
    var qa = c[].queue[0]
    var q = _call(qa)
    if q[].state != _Q_QUEUED:
        _die(addr, ERR_UPSTREAM, "a response nobody waits for is too long to read out")
        return False
    var w = _worker(c[].worker)
    c[].lent = True
    w[].lent += 1
    c[].grace = 0
    c[].eof = False
    c[].piece_at = c[].body_start
    if c[].framing == FRAME_LENGTH:
        c[].piece_len = min(c[].in_end - c[].body_start, q[].response.length)
        c[].left = q[].response.length - c[].piece_len
        c[].pos = c[].body_start + c[].piece_len
    elif c[].framing == FRAME_CHUNKED:
        c[].piece_len = c[].chunk.body_len  # decoded in place; `pos` is past what was read
    else:
        c[].piece_len = c[].in_end - c[].body_start
        c[].pos = c[].in_end
    # The calls behind it wait for this response's end, which may be long
    # in coming. Those not sent go elsewhere now; so do the sent ones that
    # may be repeated, each leaving a stand-in whose response is read and
    # dropped when it comes.
    var i = len(c[].queue) - 1
    while i >= 1:
        var fa = c[].queue[i]
        var f = _call(fa)
        if f[].state == _Q_QUEUED and i >= c[].sent:
            _ = c[].queue.pop(i)
            _route(c[].worker, fa, addr)
        elif f[].state == _Q_QUEUED and f[].idempotent and not f[].retried:
            var mem = unsafe_alloc[_Call](1)
            mem.unsafe_write(_Call(0, -1))
            mem[].state = _Q_ABANDONED
            mem[].head_request = f[].head_request
            mem[].stream_over_bytes = f[].stream_over_bytes
            c[].queue[i] = Int(mem)
            f[].retried = True
            _route(c[].worker, fa, addr)
        i -= 1
    q[].state = _Q_STREAM
    if q[].waiter.rec != 0:
        _ = exec_at(w[].executor)[].wake(q[].waiter, WAKE_NOTIFY)
        q[].waiter = WaitToken(0, 0, 0)
    return True


def _lent_take(q: _CallPtr) -> Int:
    """What the task does next with what the connection holds: a piece to
    send, more to read, the body's end, or a failure (the connection has
    died then)."""
    var addr = q[].conn
    var c = _conn(addr)
    c[].piece_len = 0
    var have = c[].in_end - c[].pos
    if c[].framing == FRAME_LENGTH:
        if c[].left == 0:
            return _L_END
        if have > 0:
            var n = min(have, c[].left)
            c[].piece_at = c[].pos
            c[].piece_len = n
            c[].pos += n
            c[].left -= n
            return _L_SEND
    elif c[].framing == FRAME_EOF:
        if have > 0:
            c[].piece_at = c[].pos
            c[].piece_len = have
            c[].pos = c[].in_end
            return _L_SEND
        if c[].eof:
            q[].response.reusable = False
            return _L_END
    else:
        if have > 0 and not c[].chunk.done():
            c[].chunk.body_len = 0
            var at = c[].chunk.feed(Int(c[].inbuf.unsafe_ptr()), c[].pos, c[].pos, c[].in_end, Int.MAX)
            if at < 0:
                _die(addr, ERR_UPSTREAM, "a malformed chunked body from the upstream")
                return _L_FAILED
            c[].piece_at = c[].pos
            c[].piece_len = c[].chunk.body_len
            c[].pos = at
            if c[].piece_len > 0:
                return _L_SEND
        if c[].chunk.done():
            return _L_END
    if c[].eof:
        _die(addr, ERR_UPSTREAM, "the upstream closed the connection before its response's end")
        return _L_FAILED
    return _L_READ


@no_inline
def _lent_begin(addr: Int, code: Int, res: Response) -> Int:
    """The wait for the response is over. `_L_WHOLE` if it ended the
    ordinary way (`_lent_end` answers); else the head goes to the client
    and the first piece is ready. (A wait that was given up, `code` not
    0, has left the record to its connection, which may have freed it:
    it isn't read.)"""
    if code != 0:
        return _L_WHOLE
    var q = _call(addr)
    if q[].state != _Q_STREAM:
        return _L_WHOLE
    ref r = q[].response
    res.status(r.status)
    for i in range(len(r.headers)):
        ref h = r.headers[i]
        var p = Int(h.name.unsafe_ptr())
        var n = h.name.byte_length()
        if _hop_by_hop(p, n, "") or eq_ignore_case(p, n, "date") or eq_ignore_case(p, n, "content-length"):
            continue
        res.header_bytes(h.name, Span(h.value))
    if r.length >= 0:
        res.content_length(r.length)
    var c = _conn(q[].conn)
    if c[].piece_len > 0:
        return _L_SEND
    return _lent_take(q)


@no_inline
def _lent_piece(addr: Int) -> Int:
    var q = _call(addr)
    if q[].conn == 0:
        return 0
    var c = _conn(q[].conn)
    return Int(c[].inbuf.unsafe_ptr()) + c[].piece_at


@no_inline
def _lent_piece_len(addr: Int) -> Int:
    var q = _call(addr)
    return _conn(q[].conn)[].piece_len if q[].conn != 0 else 0


@no_inline
def _lent_sent(addr: Int, code: Int) -> Int:
    """The piece went to the client (or didn't: it has gone)."""
    var q = _call(addr)
    if q[].code != 0 or q[].conn == 0:
        return _L_FAILED
    if code != 0:
        q[].gone = True
        return _L_GONE
    return _lent_take(q)


@no_inline
def _lent_wait_step(addr: Int, resumed: Bool) -> Int:
    """Wait for the upstream to send more: 0 (look again), or what ended
    the wait instead (the idle limit, a cancellation)."""
    var q = _call(addr)
    var ex = current_executor()
    var why = 0
    if resumed:
        q[].waiter = WaitToken(0, 0, 0)
        why = io_wake_check(Int(ex))
    if q[].code != 0 or q[].conn == 0:
        return 0  # the connection died meanwhile: `_lent_read` finds the call failed
    if why == 0 and rec_at(ex[].current)[].cancel_requested:
        why = ERR_CANCELLED
    if why != 0:
        return why
    var c = _conn(q[].conn)
    var s = src_at(c[].stream.src)
    if s[].readable:
        return 0
    if resumed and q[].deadline > 0 and q[].deadline <= ex[].now():
        return ERR_TIMED_OUT
    if not resumed:
        var idle = _worker(q[].worker)[].config.stream_idle_ms
        q[].deadline = ex[].now() + idle * 1_000_000 if idle > 0 else 0
    var tok = ex[].begin_wait()
    s[].set_reader(tok)
    if q[].deadline > 0:
        ex[].arm_timer(q[].deadline, tok)
    q[].waiter = tok
    return IO_PENDING


struct _LentWait:
    var addr: Int

    def __init__(out self, addr: Int):
        self.addr = addr

    @always_inline
    def __await__(self) -> Int:
        var code = _lent_wait_step(self.addr, False)
        while code == IO_PENDING:
            suspend_into(io_slot(Int(current_executor())))
            code = _lent_wait_step(self.addr, True)
        return code


@no_inline
def _lent_read(addr: Int, why: Int) -> Int:
    """The wait ended: read what has come, and see what to do with it."""
    var q = _call(addr)
    if q[].code != 0 or q[].conn == 0:
        return _L_FAILED
    var conn = q[].conn
    if why == ERR_TIMED_OUT:
        _die(conn, ERR_TIMED_OUT, "the upstream's response stopped coming")
        return _L_FAILED
    if why != 0:
        q[].gone = True
        return _L_GONE
    var c = _conn(conn)
    # Every byte read so far has been given: read from the buffer's start.
    c[].in_start = 0
    c[].in_end = 0
    c[].pos = 0
    c[].body_start = 0
    var got = _fill(conn)
    if q[].code != 0 or q[].conn == 0:
        return _L_FAILED  # (TLS failed in the read)
    if got < 0:
        c[].eof = True
    return _lent_take(q)


@no_inline
def _lent_end(addr: Int, step: Int, code: Int, res: Response) -> Int:
    """The handler's return: 0, or 1 for a response given up part way (the
    server then cuts its client's short). The connection goes back to its
    driver (the body ended), or is closed (anything else), and the call is
    freed. `code` is what the wait for the response ended with."""
    if step == _L_WHOLE:
        return _call_finish(addr, code, res)
    var q = _call(addr)
    var status = 1
    if step == _L_END and q[].conn != 0:
        var conn = q[].conn
        var c = _conn(conn)
        c[].lent = False
        _worker(c[].worker)[].lent -= 1
        _complete(conn, c[].pos)
        _wake_driver(conn)
        status = 0
    elif q[].conn != 0:
        var gone = q[].conn
        _die(gone, ERR_CLOSED, "the client went away" if q[].gone else "the response was given up")
    _call_free(addr)
    return status


@always_inline
__async def _answer(call: Int, code: Int, res: Response) -> Int:
    """Answer from the call: its response whole, or passed on as it comes."""
    var step = _lent_begin(call, code, res)
    while step == _L_SEND or step == _L_READ:
        if step == _L_SEND:
            var sent = __await res.send_bytes(_lent_piece(call), _lent_piece_len(call))
            step = _lent_sent(call, sent)
        else:
            var why = __await _LentWait(call)
            step = _lent_read(call, why)
    return _lent_end(call, step, code, res)


# ------------------------------------------- a request passed on as it comes
#
# A request whose body isn't here yet, and is longer than `stream_over_bytes` or
# has no length, isn't read whole first. It goes on a connection of its
# own, through the worker's outbound client, piece by piece as its client
# sends it (relay.mojo), and its response comes back the same way. Such a
# request isn't pipelined behind others, isn't retried, and a group gives
# it to one member only: its body can be sent once.

comptime _M_WHOLE = 0
comptime _M_STREAM = 1
comptime _M_WEBSOCKET = 2
comptime _M_H2 = 3


@no_inline
def _mode(shared: Int, req: Request) -> Int:
    """How the request goes: whole over the pool (its body is here, or
    short), as it comes, as a WebSocket, or as a stream to an HTTP/2
    upstream."""
    if req.is_websocket():
        return _M_WEBSOCKET
    if _SharedPtr(unsafe_from_address=shared)[].config.http2:
        return _M_H2
    if req.body_complete():
        return _M_WHOLE
    var declared = req.header("content-length")
    if declared.byte_length() > 0:
        var ok = False
        var n = parse_decimal(Int(declared.unsafe_ptr()), declared.byte_length(), ok)
        if ok and n <= _SharedPtr(unsafe_from_address=shared)[].config.stream_over_bytes:
            return _M_WHOLE
    return _M_STREAM


@no_inline
def _idle_ms(shared: Int) -> Int:
    return _SharedPtr(unsafe_from_address=shared)[].config.stream_idle_ms


def _x_client(shared: Int) -> Int:
    """The worker's record, its outbound client made if it wasn't (0 if
    there is no worker here, or it is closed)."""
    var w_addr = _worker_for(shared)
    if w_addr == 0 or _worker(w_addr)[].closed:
        return 0
    var w = _worker(w_addr)
    if len(w[].client) == 0:
        var sh = _SharedPtr(unsafe_from_address=shared)
        try:
            w[].client.append(
                OutClient(ClientTlsConfig(sh[].trust, sh[].identity, w[].config.verify), capacity=1024, per_origin=w[].config.max_conns)
            )
        except:
            return 0
    return w_addr


def _x_request(w: _WorkerPtr, req: Request, websocket: Bool, mut length: Int) raises -> OutRequest:
    """The request as the outbound client sends it: the head `_call_new`
    writes for the pool (the same fields kept, dropped and added). A
    WebSocket's handshake keeps the subprotocols offered and leaves the
    key, version and extensions to the client that makes it."""
    ref cfg = w[].config
    var host = req.header("host")
    var connection = req.header("connection")
    var headers = List[OutHeader]()
    var xff = String()
    length = -1
    for i in range(req.header_count()):
        var name = req.header_name(i)
        var p = Int(name.unsafe_ptr())
        var n = name.byte_length()
        if eq_ignore_case(p, n, "content-length"):
            var v = req.header_value(i)
            var ok = False
            var declared = parse_decimal(Int(v.unsafe_ptr()), v.byte_length(), ok)
            if ok:
                length = declared
            continue
        if hop_by_hop(p, n, connection) or eq_ignore_case(p, n, "host"):
            continue
        if eq_ignore_case(p, n, "expect") or eq_ignore_case(p, n, "x-forwarded-host") or eq_ignore_case(p, n, "x-forwarded-proto"):
            continue
        if websocket and (
            eq_ignore_case(p, n, "sec-websocket-key")
            or eq_ignore_case(p, n, "sec-websocket-version")
            or eq_ignore_case(p, n, "sec-websocket-extensions")
            or eq_ignore_case(p, n, "sec-websocket-accept")
        ):
            continue
        if eq_ignore_case(p, n, "x-forwarded-for"):
            if xff.byte_length() > 0:
                xff += ", "
            xff += req.header_value(i)
            continue
        headers.append(OutHeader(String(name).lower(), List[UInt8](req.header_value_bytes(i))))
    if xff.byte_length() > 0:
        xff += ", "
    xff += req.peer_host()
    headers.append(OutHeader("x-forwarded-for", xff))
    if host.byte_length() > 0:
        headers.append(OutHeader("x-forwarded-host", host))
    if cfg.forwarded_proto.byte_length() > 0:
        headers.append(OutHeader("x-forwarded-proto", cfg.forwarded_proto))
    var url = URL(String("https" if cfg.tls else "http", "://", cfg.authority, req.target()))
    var request = OutRequest(url, String("GET") if websocket else String(req.method()), headers^, List[UInt8]())
    if cfg.preserve_host and host.byte_length() > 0:
        request.host = String(host)
    return request^


@no_inline
def _x_begin(shared: Int, req: Request, deadline_ns: Int) -> Int:
    """The request begun on the worker's outbound client, its body to
    follow. The client's call (0 if it can't be made: a 502)."""
    var w_addr = _x_client(shared)
    if w_addr == 0:
        return 0
    var w = _worker(w_addr)
    try:
        var length = -1
        var request = _x_request(w, req, False, length)
        return _out_new(w[].client[0]._state, request, deadline_ns, _UPLOADED, length)
    except:
        return 0  # a target the client's URL doesn't take


@no_inline
def _wsx_begin(shared: Int, req: Request, deadline_ns: Int) -> Int:
    """A WebSocket's handshake begun with the upstream, on the worker's
    outbound client: the WebSocket client's record (0 if it can't be
    made: a 502)."""
    var w_addr = _x_client(shared)
    if w_addr == 0:
        return 0
    var w = _worker(w_addr)
    try:
        var length = -1
        var request = _x_request(w, req, True, length)
        return ws_begin(w[].client[0]._state, request, deadline_ns, w[].config.ws_max_message)
    except:
        return 0


# ------------------------------------------------ to an upstream over HTTP/2
#
# Every request to an `http2` upstream is a stream on the worker's HTTP/2
# connections, carried both ways at once (relay_h2.mojo).


@no_inline
def _h2x_worker(shared: Int) -> Int:
    """The worker's record, held, its HTTP/2 pool made if it wasn't (0 if
    there is no worker here, or it is closed)."""
    var w_addr = _worker_for(shared)
    if w_addr == 0 or _worker(w_addr)[].closed:
        return 0
    var w = _worker(w_addr)
    if w[].h2 == 0:
        var sh = _SharedPtr(unsafe_from_address=shared)
        ref cfg = w[].config
        var origin = H2Origin(cfg.host, cfg.port, cfg.tls, sh[].trust.store, sh[].identity.addr)
        origin.verify = cfg.verify
        origin.connect_timeout_ms = cfg.connect_timeout_ms
        origin.max_conns = cfg.max_conns
        w[].h2 = h2_pool_new(origin)
    w[].holders += 1
    return w_addr


def _has_token(value: StringSpan, token: StringSpan) -> Bool:
    """Whether a comma-separated field value has `token` (any case)."""
    var b = value.as_bytes()
    var i = 0
    while i < len(b):
        while i < len(b) and (b[i] == 32 or b[i] == 44 or b[i] == 9):
            i += 1
        var start = i
        while i < len(b) and b[i] != 44 and b[i] != 32 and b[i] != 9 and b[i] != 59:
            i += 1
        if i > start and eq_ignore_case(Int(b.unsafe_ptr()) + start, i - start, token):
            return True
        while i < len(b) and b[i] != 44:
            i += 1
    return False


def _h2x_fields(w: _WorkerPtr, req: Request) raises -> H2Fields:
    """The request's head as HTTP/2 sends it: the pseudo-header fields,
    then the fields a forwarded request has (`_x_request`), its length if
    it declared one, and `te: trailers` if its client takes them."""
    ref cfg = w[].config
    var length = -1
    var request = _x_request(w, req, False, length)
    var f = H2Fields()
    f.add(":method", request.method)
    f.add(":scheme", "https" if cfg.tls else "http")
    f.add(":authority", request.host if request.host.byte_length() > 0 else cfg.authority)
    f.add(":path", req.target())
    for i in range(len(request.headers)):
        f.add_bytes(request.headers[i].name, Span(request.headers[i].value))
    if length >= 0:
        f.add("content-length", String(length))
    if _has_token(req.header("te"), "trailers"):
        f.add("te", "trailers")
    return f^


@no_inline
def _h2x_begin(w_addr: Int, req: Request) -> Int:
    """The request begun as a stream to the upstream (the HTTP/2 client's;
    never 0, failed already if it can't be made: a 502). A body that is
    all here goes with it; one still coming is the relay's to carry."""
    if w_addr == 0:
        return h2_request(0, H2Fields())
    var w = _worker(w_addr)
    try:
        var fields = _h2x_fields(w, req)
        if not req.body_complete():
            return h2_request(w[].h2, fields, 0, 0, False)
        # Here already: read without waiting, as one piece or several.
        var body = List[UInt8]()
        var n = _body_step(req._h, req._g, False, False)
        while n > 0:
            body.extend(req.chunk_bytes())
            n = _body_step(req._h, req._g, False, False)
        if n != 0:
            return h2_request(0, H2Fields())
        return h2_request_take(w[].h2, fields, body)
    except:
        return h2_request(0, H2Fields())  # a target the client's URL doesn't take


@no_inline
def _h2x_done(w_addr: Int, relayed: Int) -> Int:
    """The exchange is over: the handler's return. An upstream that
    couldn't be reached (its 502 answered) is down here for a while, for a
    group to pass over."""
    if w_addr == 0:
        return 0 if relayed == H2X_UNREACHED else relayed
    var w = _worker(w_addr)
    var status = relayed
    if relayed == H2X_UNREACHED:
        var ex = current_executor()
        if Int(ex) != 0:
            w[].down_until = ex[].now() + DOWN_NS
        status = 0
    _worker_unhold(w_addr)
    return status


# --------------------------------------------------------------- the handle


struct Upstream(ImplicitlyCopyable):
    """An upstream server's handle: each worker that forwards to it gets
    its own connections."""

    var _shared: Int

    def __init__(out self, var config: UpstreamConfig) raises:
        var identity = TlsIdentity()
        if config.cert_file.byte_length() > 0 or config.key_file.byte_length() > 0:
            if config.cert_file.byte_length() == 0 or config.key_file.byte_length() == 0:
                raise Error("upstream: cert_file and key_file go together")
            identity = TlsIdentity.from_files(config.cert_file, config.key_file)
        var key: pthread_key_t = 0
        if external_call["pthread_key_create", c_int](Pointer(to=key), 0) != 0:
            raise Error("upstream: no thread-specific key left")
        var trust = TrustStore(config.ca_file) if config.tls else TrustStore(unloaded=True)
        var p = unsafe_alloc[_Shared](1)
        p.unsafe_write(_Shared(config^, key, trust, identity))
        self._shared = Int(p)

    def __init__(out self, url: StringSpan, max_conns: Int = 64, http2: Bool = False) raises:
        self = Upstream(UpstreamConfig(url, max_conns, http2))

    def __init__(out self, *, copy: Self):
        self._shared = copy._shared
        _hold(self._shared)

    def __init__(out self, *, copy_shared: Int):
        """Another handle to the upstream at `copy_shared` (a group's member)."""
        self._shared = copy_shared
        _hold(self._shared)

    def __deinit__(deinit self):
        _release_shared(self._shared)

    def close(self):
        """Close this worker's connections once each has answered what it
        has; later forwards here are 502."""
        var ex = current_executor()
        if Int(ex) == 0:
            return
        var w_addr = _slot(self._shared)
        if w_addr == 0:
            _set_slot(self._shared, _GONE)
            return
        if w_addr == _GONE or _worker(w_addr)[].executor != Int(ex):
            return
        var w = _worker(w_addr)
        w[].closed = True
        if w[].watcher.rec != 0:
            raw_cancel(w[].watcher)
        for i in range(len(w[].conns)):
            _wake_driver(w[].conns[i])
        h2_pool_close(w[].h2)
        h2_pool_release(w[].h2)  # (no request reaches it again: the worker is closed)
        w[].h2 = 0

    def connections(self) -> Int:
        """This worker's connections to the upstream (HTTP/2's included)."""
        var w_addr = _slot(self._shared)
        if w_addr == 0 or w_addr == _GONE:
            return 0
        return len(_worker(w_addr)[].conns) + h2_pool_conns(_worker(w_addr)[].h2)

    @always_inline
    __async def forward(self, req: Request, res: Response, deadline_ns: Int = -1) -> Int:
        """Forward the request and answer with the upstream's response (502
        or 504 if there's none), its head by `deadline_ns` (absolute, the
        executor's clock; -1 for 30 s from now, or from when the request's
        body has gone if that is passed on as it comes). 0, or 1 if the
        request was given up (its body failed, the task was cancelled, or
        a response passed on as it came broke off)."""
        var shared = self._shared
        var mode = _mode(shared, req)
        var status = 0
        if mode == _M_WHOLE:
            var got = __await req.read_body()
            var call = _call_new(shared, req, got, deadline_ns)
            var code = __await _CallWait(call)
            status = __await _answer(call, code, res)
        elif mode == _M_STREAM:
            status = __await relay_exchange(_x_begin(shared, req, deadline_ns), req, res, _idle_ms(shared), deadline_ns)
        elif mode == _M_H2:
            var w = _h2x_worker(shared)
            var relayed = __await relay_h2(_h2x_begin(w, req), req, res, _idle_ms(shared), deadline_ns)
            status = _h2x_done(w, relayed)
        else:
            status = __await relay_websocket(_wsx_begin(shared, req, deadline_ns), req, res, _idle_ms(shared))
        return status


# ------------------------------------------------------------- a group of them


struct _Group(Movable):
    var members: List[Int]
    """Each member's `_Shared` (held)."""
    var next: Atomic[Int]
    """Where the next request's scan starts (turns with each request)."""
    var refs: Atomic[Int]

    def __init__(out self):
        self.members = List[Int]()
        self.next = Atomic[Int](0)
        self.refs = Atomic[Int](1)


comptime _GroupPtr = Pointer[_Group, MutUntrackedOrigin]


struct _Plan(Movable):
    """One request's way through a group: the members tried, the one now."""

    var group: Int
    var got: Int
    var deadline: Int
    var tried: List[Bool]
    var member: Int
    var first: Int
    """The member the group's turn gave this request (`_pick`), for its
    first try; 0 once that is made."""
    var call: Int
    """The call that settled it."""
    var code: Int
    """What its wait ended with."""

    def __init__(out self, group: Int, got: Int, deadline: Int, n: Int, first: Int):
        self.first = first
        self.call = 0
        self.code = 0
        self.group = group
        self.got = got
        self.deadline = deadline
        self.tried = List[Bool](length=n, fill=False)
        self.member = -1


comptime _PlanPtr = Pointer[_Plan, MutUntrackedOrigin]


def _member_worker(shared: Int) -> Int:
    """The member's record for this worker, if it has one (0: none yet)."""
    var w = _slot(shared)
    if w == 0 or w == _GONE:
        return 0
    var ex = current_executor()
    if Int(ex) == 0 or _worker(w)[].executor != Int(ex):
        return 0
    return w


def _in_flight(shared: Int) -> Int:
    var w = _member_worker(shared)
    if w == 0:
        return 0
    var n = h2_pool_streams(_worker(w)[].h2)
    for i in range(len(_worker(w)[].conns)):
        n += len(_conn(_worker(w)[].conns[i])[].queue)
    return n


@no_inline
def _plan_new(group: Int, got: Int, deadline_ns: Int, first: Int) -> Int:
    var g = _GroupPtr(unsafe_from_address=group)
    var deadline = deadline_ns
    var ex = current_executor()
    if deadline == -1 and Int(ex) != 0:
        deadline = ex[].now() + DEFAULT_DEADLINE_NS  # one deadline for every try
    var p = unsafe_alloc[_Plan](1)
    p.unsafe_write(_Plan(group, got, deadline, len(g[].members), first))
    return Int(p)


@no_inline
def _plan_call(plan: Int, req: Request) -> Int:
    """The request, sent to the next member. The first try goes to the
    member the group's turn gave it (`_pick`: taking another turn here sent
    every request of two members' group to the same one). A later try: one
    not tried that is up (not found unreachable lately) with the fewest in
    flight here, the scan starting where the group's turn is; or, if every
    one left is down, the first of those."""
    var pl = _PlanPtr(unsafe_from_address=plan)
    var g = _GroupPtr(unsafe_from_address=pl[].group)
    var n = len(g[].members)
    var best = -1
    var best_load = 0
    var fallback = -1
    var picked = pl[].first
    pl[].first = 0
    for i in range(n):
        if picked != 0 and g[].members[i] == picked:
            best = i
    var start = g[].next.fetch_add(1) % n if n > 0 and best < 0 else 0
    var ex = current_executor()
    var now = ex[].now() if Int(ex) != 0 else 0
    for k in range(n if best < 0 else 0):
        var i = (start + k) % n
        if pl[].tried[i]:
            continue
        var shared = g[].members[i]
        var w = _member_worker(shared)
        if w != 0 and _worker(w)[].down_until > now:
            if fallback < 0:
                fallback = i
            continue
        var load = _in_flight(shared)
        if best < 0 or load < best_load:
            best = i
            best_load = load
    if best < 0:
        best = fallback
    pl[].member = best
    if best < 0:
        # None left (`_plan_settled` ends the plan before): a 502.
        var mem = unsafe_alloc[_Call](1)
        mem.unsafe_write(_Call(0, pl[].deadline))
        mem[].fail(ERR_UPSTREAM, "no upstream left to try")
        return Int(mem)
    pl[].tried[best] = True
    return _call_new(g[].members[best], req, pl[].got, pl[].deadline)


@no_inline
def _plan_settled(plan: Int, call: Int, code: Int) -> Bool:
    """Whether the request's answer is this call's (the plan keeps it
    then): True unless the member couldn't be reached and another is left
    to try (then the member is down here for DOWN_NS, and the call is
    dropped)."""
    var pl = _PlanPtr(unsafe_from_address=plan)
    pl[].call = call
    pl[].code = code
    if code != 0:
        return True  # (given up: the record is its connection's now, and isn't read)
    var q = _call(call)
    if not (q[].unreached and q[].code == ERR_UPSTREAM):
        return True
    var g = _GroupPtr(unsafe_from_address=pl[].group)
    if pl[].member >= 0:
        var w = _member_worker(g[].members[pl[].member])
        var ex = current_executor()
        if w != 0 and Int(ex) != 0:
            _worker(w)[].down_until = ex[].now() + DOWN_NS
    var left = False
    for i in range(len(pl[].tried)):
        if not pl[].tried[i]:
            left = True
    if not left:
        return True
    _call_free(call)
    return False


@no_inline
def _pick(group: Int) -> Int:
    """The member a request passed on as it comes goes to: one that is up
    (not found unreachable lately) with the fewest in flight here, the
    scan starting where the group's turn is; the first if none is up."""
    var g = _GroupPtr(unsafe_from_address=group)
    var n = len(g[].members)
    var start = g[].next.fetch_add(1) % n
    var ex = current_executor()
    var now = ex[].now() if Int(ex) != 0 else 0
    var best = -1
    var best_load = 0
    for k in range(n):
        var i = (start + k) % n
        var w = _member_worker(g[].members[i])
        if w != 0 and _worker(w)[].down_until > now:
            continue
        var load = _in_flight(g[].members[i])
        if best < 0 or load < best_load:
            best = i
            best_load = load
    return g[].members[best if best >= 0 else start]


@no_inline
def _plan_code(plan: Int) -> Int:
    return _PlanPtr(unsafe_from_address=plan)[].code


@no_inline
def _plan_end(plan: Int) -> Int:
    """The plan is done with: the call whose answer is the request's."""
    var p = _PlanPtr(unsafe_from_address=plan)
    var call = p[].call
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_Plan].single()))
    return call


struct Upstreams(ImplicitlyCopyable, Sized):
    """Several upstream servers for one service (module docs): each request
    to the least busy member that's up, the next one if it can't be
    reached."""

    var _group: Int

    def __init__(out self, urls: List[String], max_conns: Int = 64, http2: Bool = False) raises:
        """One `Upstream(url, max_conns, http2)` a URL."""
        var members = List[Upstream]()
        for i in range(len(urls)):
            members.append(Upstream(urls[i], max_conns, http2))
        self = Upstreams(members^)

    def __init__(out self, var members: List[Upstream]) raises:
        """From members configured as each needs (TLS, Host, limits). They
        speak one protocol: all HTTP/2, or none."""
        if len(members) == 0:
            raise Error("Upstreams: no members")
        for i in range(1, len(members)):
            var a = _SharedPtr(unsafe_from_address=members[0]._shared)[].config.http2
            if _SharedPtr(unsafe_from_address=members[i]._shared)[].config.http2 != a:
                raise Error("Upstreams: members that speak HTTP/2 and members that don't")
        var p = unsafe_alloc[_Group](1)
        p.unsafe_write(_Group())
        for i in range(len(members)):
            _hold(members[i]._shared)
            p[].members.append(members[i]._shared)
        self._group = Int(p)

    def __init__(out self, *, copy: Self):
        self._group = copy._group
        _ = _GroupPtr(unsafe_from_address=self._group)[].refs.fetch_add(1)

    def __deinit__(deinit self):
        var g = _GroupPtr(unsafe_from_address=self._group)
        if g[].refs.fetch_sub(1) != 1:
            return
        for i in range(len(g[].members)):
            _release_shared(g[].members[i])
        g.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=g).unsafe_with_layout(Layout[_Group].single()))

    def __len__(self) -> Int:
        return len(_GroupPtr(unsafe_from_address=self._group)[].members)

    def member(self, i: Int) -> Upstream:
        """Member `i`'s handle (to close it, or count its connections)."""
        var u = Upstream(copy_shared=_GroupPtr(unsafe_from_address=self._group)[].members[i])
        return u^

    @always_inline
    __async def forward(self, req: Request, res: Response, deadline_ns: Int = -1) -> Int:
        """As `Upstream.forward`, through the group: the deadline covers
        every member tried. A request passed on as it comes goes to one
        member (the least busy that is up) and no further."""
        var group = self._group
        var first = _pick(group)
        var mode = _mode(first, req)
        var status = 0
        if mode == _M_WHOLE:
            var got = __await req.read_body()
            var plan = _plan_new(group, got, deadline_ns, first)
            var settled = False
            while not settled:
                var call = _plan_call(plan, req)
                var code = __await _CallWait(call)
                settled = _plan_settled(plan, call, code)
            var waited = _plan_code(plan)
            var answer = _plan_end(plan)
            status = __await _answer(answer, waited, res)
        elif mode == _M_STREAM:
            status = __await relay_exchange(_x_begin(first, req, deadline_ns), req, res, _idle_ms(first), deadline_ns)
        elif mode == _M_H2:
            var w = _h2x_worker(first)
            var relayed = __await relay_h2(_h2x_begin(w, req), req, res, _idle_ms(first), deadline_ns)
            status = _h2x_done(w, relayed)
        else:
            status = __await relay_websocket(_wsx_begin(first, req, deadline_ns), req, res, _idle_ms(first))
        return status
