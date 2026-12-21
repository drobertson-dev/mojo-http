"""What a handler holds: `Request`, `Response`, `Context`, `Stream`.

A handle is a control record and its generation. Each request takes a
record from its worker's pool when its head is parsed and gives it back
(generation bumped) when it is over; records are only freed with the
server, after its workers have stopped. So a handle kept past its request
finds a newer generation and gets empty views and ERR_CLOSED instead of
reaching a connection that was freed or now serves another request.
Handles belong to their worker: using one on another thread is not
supported."""

from std.atomic import Atomic, Ordering
from std.memory import alloc, dealloc, Layout, ThinAllocation, unsafe_memmove
from std.os import getenv
from std.sys import CompilationTarget, size_of
from mojo_http.h2.frame import PREFACE, PREFACE_LEN
from mojo_http.h2.server import (
    h2_body_step,
    h2_drain,
    h2_file_send,
    h2_pool_free,
    h2_shared_body,
    h2_shared_send,
    h2_step,
    h2_stream_send,
    h2_tables_free,
)
from mojo_http.h3.server import (
    _h3_input_step,
    h3_body_step,
    h3_drain,
    h3_endpoint,
    h3_endpoint_free,
    h3_file_send,
    h3_server_of,
    h3_shared_send,
    h3_stream_send,
    h3_tables_free,
)
from mojo_http.quic.server import serve_quic
from .shared import shared_bytes, shared_release
from .compress import compress_buffered, compress_file_piece, compress_piece, compressor_free, stream_end
from mojo_http.net.tcp import LISTEN_FD_ENV, SharedListener, unbind_unix, unix_path
from mojo_http.net.transport import (
    LINGER_BYTES,
    LINGER_NS,
    PROTO_H2,
    PROTO_HTTP11,
    WANT_READ,
    WANT_WRITE,
    TcpTransport,
    TransportOps,
    transport_ops,
)
from mojo_http.platform.clock import deadline_after, monotonic_ns, ms_to_ns
from mojo_http.platform.fs import pread
from mojo_http.platform.socket import PEEK_DATA, PEEK_NONE, Ipv6, format_ipv4, format_ipv6, sys_peek
from mojo_http.runtime import WorkerGroup, sleep_ms, spawn, wait_drain
from mojo_http.runtime._coro import suspend_into
from mojo_http.quic.token import TOKEN_KEY_LEN
from mojo_http.tls.crypto import random_bytes
from mojo_http.tls.identity import CLIENT_AUTH_NONE, ClientAuth, ClientCertificate, no_client_certificate
from mojo_http.tls.session import H2_ALPN, H3_ALPN, HTTP11_ALPN, TlsConfig, TlsTransport, tls_client_certificate, tls_reload
from mojo_http.runtime.executor import (
    RawTask,
    current_executor,
    exec_at,
    raw_cancel,
    raw_done,
    raw_join_step,
    raw_release,
    raw_set_joiner,
)
from mojo_http.runtime.io import (
    ERR_CANCELLED,
    ERR_CLOSED,
    ERR_TIMED_OUT,
    IO_PENDING,
    src_at,
)
from mojo_http.runtime.io_wait import io_begin_sleep, io_begin_wait, io_budget_yield, io_slot, io_wake_check
from mojo_http.runtime.task import WAKE_NOTIFY, Status, WaitToken, rec_at
from .app import App, Endpoint, FnApp, ResponseHook, ResponseInfo, Resolver, _on_response, _resolve
from .buffer import ByteBuf, bytes_equal
from .parser import (
    ChunkedDecoder,
    RequestHead,
    eq_ignore_case,
    is_token,
    parse_decimal,
    query_value,
    sendable_value,
    load8,
    printable8,
    find_head_end,
    parse_complete_head,
    path_start,
    utf8_valid,
)
from .response import DateCache, reason_phrase
from .websocket import WebSocket, is_upgrade, ws_closing_step, ws_drain, ws_finish, ws_free
from mojo_http.platform.signal import unblock_stop_signals, wait_stop_signal

from .server import (
    ConnPtr,
    FIELD_SLOTS,
    ServerConfig,
    conn_borrow_response,
    fresh_response,
    Streamer,
    _StatsPtr,
    _body_step,
    _bump,
    _conn,
    _ctx,
    _file_send_step,
    _send_step,
    _shared_send_step,
)


comptime ERR_MALFORMED = -400
"""`Request.read`: the body's framing (chunked coding) is malformed."""

comptime ERR_TOO_LARGE = -413
"""`Request.read_body`: the body is longer than `max_body`."""

comptime ERR_BUSY = -409
"""Another task is already reading (or sending) on this request."""

comptime ERR_FILE = -500
"""`Response.send_file`: the file couldn't be read, or ended early."""

comptime _MAX_RESPONSE_BODY = 64 * 1024 * 1024
"""A buffered response body (`text`/`write`) beyond this becomes a 500:
stream larger responses with `send`."""

comptime _MAX_RESPONSE_FIELDS = 64 * 1024
"""Bytes of response fields; more becomes a 500."""

struct _Ctl(Movable):
    var gen: Int
    var conn: Int
    """The request's context while it lasts, else 0; _CLEANUP_CALL for a
    dependency cleanup's call (`cleanup_context`)."""
    var ex: Int
    """Its worker's executor (handles suspend on it)."""
    var next: Int
    var file: Int
    """File block owned by this request, or 0. Includes a reference
    through the response hook, even when the transfer is cancelled."""
    var file_policy: StringSpan[ImmUntrackedOrigin]
    """View of the serving Static's Cache-Control setting."""
    var deadline: Int
    """A cleanup call's phase deadline (monotonic ns), or 0: its contexts'
    waits end there, cancelled."""

    def __init__(out self, ex: Int):
        self.gen = 1
        self.conn = 0
        self.ex = ex
        self.next = 0
        self.file = 0
        self.file_policy = _empty()
        self.deadline = 0

comptime _CLEANUP_CALL = -1
"""`_Ctl.conn` of a cleanup call: live, but no connection."""

comptime _CtlPtr = Pointer[_Ctl, MutUntrackedOrigin]

@always_inline
def _ctl(addr: Int) -> _CtlPtr:
    return _CtlPtr(unsafe_from_address=addr)

struct _CtlPool(Movable):
    """One worker's control records (see above). Padded to 128 bytes: the
    workers' pools sit side by side, and `free` changes on every request."""

    var free: Int
    var all: List[Int]
    var _pad: Array[Int, 12]

    def __init__(out self):
        comptime assert size_of[Self]() == 128, "_CtlPool is padded to 128 bytes"
        self.free = 0
        self.all = List[Int]()
        self._pad = Array[Int, 12](fill=0)

    def __deinit__(deinit self):
        for k in range(len(self.all)):
            var p = _ctl(self.all[k])
            p.unsafe_deinit_pointee()
            dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_Ctl].single()))

@no_inline
def _req_begin(ca: Int):
    """A request starts on context `ca`: give it a control record."""
    var c = _conn(ca)
    if c[].ctl != 0:
        return
    var cx = _ctx(c[].ctx)
    var pool = Pointer[_CtlPool, MutUntrackedOrigin](unsafe_from_address=cx[].ctl_pool)
    var k = pool[].free
    if k != 0:
        pool[].free = _ctl(k)[].next
    else:
        var mem = alloc(Layout[_Ctl].single())
        mem.unsafe_ptr().unsafe_write(_Ctl(cx[].executor))
        k = Int(mem^.unsafe_leak())
        pool[].all.append(k)
    _ctl(k)[].conn = ca
    c[].ctl = k
    c[].ctl_gen = _ctl(k)[].gen
    c[].req_start = exec_at(cx[].executor)[].now()
    c[].resp_bytes = 0
    c[].resp_done = False
    c[].aborted = False
    c[].settled = False
    c[].after_write = False
    c[].declared_len = -1
    c[].compress_level = 0
    c[].zstream = False
    c[].head_made = False
    c[].head_hook = False
    c[].produce = False

@no_inline
def app_head(c: ConnPtr):
    """The application's `on_head` for this request's response, once
    (`Conn.head_hook`): called where a head is about to be made, while the
    response's fields can still change."""
    c[].head_hook = False
    if c[].ctl == 0:
        return
    var cx = _ctx(c[].ctx)
    cx[].head_hook(cx[].app, Request(c[].ctl, c[].ctl_gen), Response(c[].ctl, c[].ctl_gen))


@no_inline
def _req_end(ca: Int):
    """The request on context `ca` is over: its handles go stale."""
    var c = _conn(ca)
    var k = c[].ctl
    if k == 0:
        return
    var cx = _ctx(c[].ctx)
    var info = ResponseInfo(
        c[].status if c[].head_made else 0,
        c[].resp_bytes,
        exec_at(cx[].executor)[].now() - c[].req_start,
        c[].resp_done,
    )
    var st = _StatsPtr(unsafe_from_address=cx[].stats)
    _bump(st[].requests, 1)
    _bump(st[].body_bytes, c[].resp_bytes)
    if not c[].resp_done:
        _bump(st[].aborted, 1)
    elif c[].status < 200:
        _bump(st[].s1xx, 1)
    elif c[].status < 300:
        _bump(st[].s2xx, 1)
    elif c[].status < 400:
        _bump(st[].s3xx, 1)
    elif c[].status < 500:
        _bump(st[].s4xx, 1)
    else:
        _bump(st[].s5xx, 1)
    cx[].response_hook(cx[].app, Request(k, c[].ctl_gen), info)
    # Its path parameters and notes go with it: a request the server answers
    # itself (a head it refuses) asks no application, so nothing else would
    # clear them, and `on_response` would be given the last request's.
    c[].params.clear()
    var pool = Pointer[_CtlPool, MutUntrackedOrigin](unsafe_from_address=cx[].ctl_pool)
    if _ctl(k)[].file != 0:
        shared_release(_ctl(k)[].file)
        _ctl(k)[].file = 0
        _ctl(k)[].file_policy = _empty()
    _ctl(k)[].gen += 1
    _ctl(k)[].conn = 0
    _ctl(k)[].next = pool[].free
    pool[].free = k
    c[].ctl = 0
    ws_free(c)

@always_inline
def _live(h: Int, g: Int) -> Int:
    """The context of a handle's request, or 0 if the request is over."""
    var k = _ctl(h)
    return k[].conn if k[].gen == g else 0

@always_inline
def _req(ca: Int) -> Request:
    var c = _conn(ca)
    return Request(c[].ctl, c[].ctl_gen)

@always_inline
def _res(ca: Int) -> Response:
    var c = _conn(ca)
    return Response(c[].ctl, c[].ctl_gen)

@always_inline
def _view(addr: Int, n: Int) -> StringSpan[ImmUntrackedOrigin]:
    return StringSpan[ImmUntrackedOrigin](
        unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
            length=n,
        )
    )

@always_inline
def _bytes(addr: Int, n: Int) -> Span[UInt8, ImmUntrackedOrigin]:
    return Span[UInt8, ImmUntrackedOrigin](
        unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
        length=n,
    )

@always_inline
def _empty() -> StringSpan[ImmUntrackedOrigin]:
    return _view(Int("".ptr()), 0)

def _text(addr: Int, n: Int) -> StringSpan[ImmUntrackedOrigin]:
    """The bytes as text if they are UTF-8, else empty."""
    if utf8_valid(addr, n):
        return _view(addr, n)
    return _empty()

@fieldwise_init
struct Request(TrivialRegisterPassable):
    """The request being handled (a handle; see "Request / Response
    handles"). Views of the head (method, target, fields, parameters) are
    text and stay valid until the request is over; body views as stated on
    each method. After the request, every view is empty."""

    var _h: Int
    var _g: Int

    @always_inline
    def _c(self) -> Int:
        return _live(self._h, self._g)

    def _hold_file(self, block: Int, policy: StringSpan) -> Bool:
        """Take the reference from Static's lookup for as long as the
        handler can use it. Release it even if dispatch stops here."""
        if self._c() == 0 or _ctl(self._h)[].file != 0:
            shared_release(block)
            return False
        _ctl(self._h)[].file = block
        # The worker owns the Static instance through the response hook.
        _ctl(self._h)[].file_policy = _view(Int(policy.unsafe_ptr()), policy.byte_length())
        return True

    def _file(self) -> Int:
        """The block selected for this request, or 0 after it ends."""
        return _ctl(self._h)[].file if self._c() != 0 else 0

    def _file_policy(self) -> StringSpan[ImmUntrackedOrigin]:
        return _ctl(self._h)[].file_policy if self._c() != 0 else _empty()

    def _executor(self) -> Int:
        """The address of its worker's executor, from its connection: what the runtime's
        `current_executor` finds through a thread-specific lookup. 0 once it's over."""
        var a = self._c()
        if a == 0:
            return 0
        return _ctx(_conn(a)[].ctx)[].executor

    def method(self) -> StringSpan[ImmUntrackedOrigin]:
        var a = self._c()
        if a == 0:
            return _empty()
        var c = _conn(a)
        return _view(c[].inbuf.ptr() + c[].head.method_off, c[].head.method_len)

    def target(self) -> StringSpan[ImmUntrackedOrigin]:
        """The request target as sent: in absolute-form, with the scheme
        and authority."""
        var a = self._c()
        if a == 0:
            return _empty()
        var c = _conn(a)
        return _view(c[].inbuf.ptr() + c[].head.target_off, c[].head.target_len)

    def _query_mark(self, c: ConnPtr) -> Int:
        """Where the target's `?` is, or its length if it has none: found once a request."""
        if c[].head.query_mark < 0:
            var n = c[].head.target_len
            var bp = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=c[].inbuf.ptr() + c[].head.target_off)
            var i = 0
            while i < n and bp[unsafe_offset=i] != UInt8(ord("?")):
                i += 1
            c[].head.query_mark = i
        return c[].head.query_mark

    def host(self) -> StringSpan[ImmUntrackedOrigin]:
        """The host the request is for, with its port if it gave one: an
        absolute-form target's authority, which the `Host` field gives way
        to (RFC 9112 3.2.2), and otherwise the `Host` field's value
        (`:authority`'s over HTTP/2 and HTTP/3)."""
        var a = self._c()
        if a == 0:
            return _empty()
        var c = _conn(a)
        var p = c[].inbuf.ptr() + c[].head.target_off
        var n = c[].head.target_len
        if n > 0 and Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)[] != UInt8(ord("/")):
            var m = self.method()
            var s = path_start(p, n, Int(m.unsafe_ptr()), m.byte_length())
            if s > 0:
                var scheme = 7 if Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)[unsafe_offset=4] == UInt8(ord(":")) else 8
                return _view(p + scheme, s - scheme)  # after "http://" or "https://"
        return self.header("host")

    def path(self) -> StringSpan[ImmUntrackedOrigin]:
        """The target's path, undecoded. In absolute-form it follows the
        authority, and is "/" when there is none; CONNECT's authority-form
        has none."""
        var a = self._c()
        if a == 0:
            return _empty()
        var c = _conn(a)
        var p = c[].inbuf.ptr() + c[].head.target_off
        var n = c[].head.target_len
        if n == 0:
            return _view(p, 0)
        var s = 0
        if Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)[] != UInt8(ord("/")):
            var m = self.method()
            s = path_start(p, n, Int(m.unsafe_ptr()), m.byte_length())
            if s < 0:
                return _view(p, 0)
        var i = self._query_mark(c)
        if i == s:
            return _view(Int("/".ptr()), 1)
        return _view(p + s, i - s)

    def query(self) -> StringSpan[ImmUntrackedOrigin]:
        var a = self._c()
        if a == 0:
            return _empty()
        var c = _conn(a)
        var p = c[].inbuf.ptr() + c[].head.target_off
        var n = c[].head.target_len
        var i = self._query_mark(c)
        if i >= n:
            return _view(p, 0)
        return _view(p + i + 1, n - i - 1)

    @always_inline
    def query_param(self, name: StringSpan) -> StringSpan[ImmUntrackedOrigin]:
        """The query parameter `name`'s last value as it came, percent-escapes and
        all, else empty (`api`'s `Query[T]` decodes and checks them)."""
        var q = self.query()
        var at = 0
        var length = 0
        if not query_value(Int(q.unsafe_ptr()), q.byte_length(), Int(name.unsafe_ptr()), name.byte_length(), at, length):
            return _empty()
        return _view(Int(q.unsafe_ptr()) + at, length)

    def query_int(self, name: StringSpan, default: Int = 0) -> Int:
        """The query parameter `name` as a decimal integer, or `default` if it's
        missing or isn't one."""
        var v = self.query_param(name)
        var ok = False
        var n = parse_decimal(Int(v.unsafe_ptr()), v.byte_length(), ok)
        return n if ok else default

    def version_minor(self) -> Int:
        """1 for HTTP/1.1 and HTTP/2, 0 for HTTP/1.0."""
        var a = self._c()
        return _conn(a)[].head.version_minor if a != 0 else 1

    def is_http2(self) -> Bool:
        var a = self._c()
        return a != 0 and _conn(a)[].h2_slot >= 0

    def is_http3(self) -> Bool:
        var a = self._c()
        return a != 0 and _conn(a)[].h3 != 0

    def is_secure(self) -> Bool:
        """Whether the request came over TLS to this server (HTTP/3 always
        does). A proxy in front that ends TLS is another matter:
        `ProxyHeaders.resolve` reads what it forwards."""
        var a = self._c()
        return a != 0 and _conn(a)[].tls != 0

    def body_complete(self) -> Bool:
        """Whether the whole body is already here (or there is none), so
        `read_body` finishes without waiting for the network. Async
        handlers; a synchronous one always has its body."""
        var a = self._c()
        return a == 0 or _conn(a)[].body_done or not _conn(a)[].body_streamed

    def server_config(self) -> ServerConfig:
        """The settings of the server the request came to (`ServerConfig`: its limits
        and timeouts); the defaults once the request is over."""
        var a = self._c()
        if a == 0:
            return ServerConfig.default()
        return _ctx(_conn(a)[].ctx)[].config

    def peer_ip(self) -> UInt32:
        """The IPv4 address (host order) of the client's end of the TCP
        connection, which may be a proxy's (`ProxyHeaders` reads what a
        trusted proxy forwarded); 0 if unknown or IPv6 (`peer_ipv6`).
        `format_ipv4` makes text; `peer_host` is the text of either."""
        return UInt32(self._peer() >> 16)

    def peer_ipv6(self) -> Ipv6:
        """The IPv6 address of the client's end of the TCP connection, when
        it is one (an IPv4-mapped one is IPv4: `peer_ip`); else zero."""
        var a = self._c()
        return _conn(a)[].peer6 if a != 0 else Ipv6(0, 0)

    def peer_host(self) -> String:
        """The client's end of the TCP connection as text: a dotted quad, or
        an IPv6 address (RFC 5952, without brackets); empty if unknown."""
        var v6 = self.peer_ipv6()
        if v6.hi != 0 or v6.lo != 0:
            return format_ipv6(v6)
        var ip = self.peer_ip()
        return format_ipv4(ip) if ip != 0 else String()

    def peer_port(self) -> Int:
        """The port of the client's end of the TCP connection; 0 if unknown."""
        return self._peer() & 0xFFFF

    def _peer(self) -> Int:
        var a = self._c()
        return _conn(a)[].peer if a != 0 else 0

    def client_certificate(self) -> ClientCertificate:
        """The certificate the client authenticated with over TLS (mutual
        TLS: `start_tls`'s `client_auth`), verified against the server's
        client roots; empty (`present()` False) without one, without TLS,
        and after the request. A session resumed from a ticket has the
        certificate of the handshake that issued it. HTTP/1.1, HTTP/2 and
        HTTP/3 alike."""
        var a = self._c()
        if a == 0 or _conn(a)[].tls == 0:
            return ClientCertificate()
        return _ctx(_conn(a)[].ctx)[].client_cert(_conn(a)[].tls)

    def is_live(self) -> Bool:
        """Whether the request is still in progress (this handle valid)."""
        return self._c() != 0

    def header_count(self) -> Int:
        var a = self._c()
        return _conn(a)[].head.header_count() if a != 0 else 0

    def header_name(self, i: Int) -> StringSpan[ImmUntrackedOrigin]:
        var a = self._c()
        if a == 0 or i < 0 or i >= _conn(a)[].head.header_count():
            return _empty()
        var c = _conn(a)
        return _view(c[].inbuf.ptr() + c[].head.headers[4 * i], c[].head.headers[4 * i + 1])

    def header_value(self, i: Int) -> StringSpan[ImmUntrackedOrigin]:
        """Field `i`'s value as text: empty if it isn't UTF-8
        (`header_value_bytes` has it)."""
        var v = self.header_value_bytes(i)
        return _text(Int(v.unsafe_ptr()), len(v))

    def header_value_bytes(self, i: Int) -> Span[UInt8, ImmUntrackedOrigin]:
        """Field `i`'s value as received (outer whitespace stripped): any
        bytes but controls other than HTAB, and DEL. Valid as the text
        views are."""
        var a = self._c()
        if a == 0 or i < 0 or i >= _conn(a)[].head.header_count():
            return _bytes(Int("".ptr()), 0)
        var c = _conn(a)
        return _bytes(c[].inbuf.ptr() + c[].head.headers[4 * i + 2], c[].head.headers[4 * i + 3])

    def header(self, name: StringSpan) -> StringSpan[ImmUntrackedOrigin]:
        """First field value with this name (case-insensitive) as text; empty
        if there is none, or it isn't UTF-8 (`header_bytes` has it)."""
        var v = self.header_bytes(name)
        return _text(Int(v.unsafe_ptr()), len(v))

    def header_bytes(self, name: StringSpan) -> Span[UInt8, ImmUntrackedOrigin]:
        """First field value with this name (case-insensitive) as received,
        else empty (`has_header` tells the two apart)."""
        var a = self._c()
        if a == 0:
            return _bytes(Int("".ptr()), 0)
        var c = _conn(a)
        var base = c[].inbuf.ptr()
        var i = 0
        while i < c[].head.header_count():
            if eq_ignore_case(base + c[].head.headers[4 * i], c[].head.headers[4 * i + 1], name):
                return _bytes(base + c[].head.headers[4 * i + 2], c[].head.headers[4 * i + 3])
            i += 1
        return _bytes(Int("".ptr()), 0)

    def compress_response(self, level: Int = 2, min_size: Int = 1024):
        """Let the server gzip this request's response, if it's buffered and
        the client and the response allow it (`mojo_http.http.Compress`,
        which calls this, has the rules, and why 2). `level` 1 (fastest) to 9."""
        var a = self._c()
        if a != 0:
            var c = _conn(a)
            c[].compress_level = max(1, min(level, 9))
            c[].compress_min = max(0, min_size)

    def has_header(self, name: StringSpan) -> Bool:
        var a = self._c()
        if a == 0:
            return False
        var c = _conn(a)
        var base = c[].inbuf.ptr()
        var i = 0
        while i < c[].head.header_count():
            if eq_ignore_case(base + c[].head.headers[4 * i], c[].head.headers[4 * i + 1], name):
                return True
            i += 1
        return False

    def body_bytes(self) -> Span[UInt8, ImmUntrackedOrigin]:
        """The (de-chunked) body: a synchronous handler's, or what an async
        handler's `read_body` collected. Valid until the request is over."""
        var a = self._c()
        if a == 0:
            return _bytes(Int("".ptr()), 0)
        var c = _conn(a)
        if c[].body_buf != 0 and c[].body_collected:
            var b = _buf(c[].body_buf)
            return _bytes(b[].read_ptr(), b[].readable())
        return _bytes(c[].inbuf.ptr() + c[].head.head_len, c[].body_len)

    def body(self) -> StringSpan[ImmUntrackedOrigin]:
        """`body_bytes()` as text if they are valid UTF-8, else empty."""
        var b = self.body_bytes()
        return _text(Int(b.unsafe_ptr()), len(b))

    def body_len(self) -> Int:
        return len(self.body_bytes())

    def body_int(self, default: Int = 0) -> Int:
        """The body as a decimal integer, spaces around it allowed, or `default` if
        it isn't one."""
        var b = self.body_bytes()
        var ok = False
        var n = parse_decimal(Int(b.unsafe_ptr()), len(b), ok)
        return n if ok else default

    def read(self) -> BodyRead:
        """Awaitable: the next piece of the body (async handlers). Returns
        how many bytes `chunk_bytes()` now holds, 0 at the end of the body,
        or a negative error, each distinct from the end: ERR_CLOSED (the
        client went away, reset the stream, or closed before the body
        ended), ERR_TIMED_OUT (`body_idle_timeout_ms` without body bytes, or
        `body_deadline_ms`), ERR_CANCELLED, ERR_MALFORMED (bad chunked
        framing), ERR_BUSY (another task is reading this request). Each call
        replaces the previous chunk. A buffered body (a synchronous
        endpoint's) comes back whole, as one chunk.

            while True:
                var n = __await req.read()
                if n <= 0:
                    break
                ...  # req.chunk_bytes()
        """
        return BodyRead(self._h, self._g, False)

    def read_body(self) -> BodyRead:
        """Awaitable: collect the rest of the body (what `read` hasn't handed
        out) into `body_bytes()` (async handlers). Returns 0, ERR_TOO_LARGE
        if that rest is longer than `max_body` (answer 413; the connection
        then closes, or the stream is reset), or an error as for `read`. A
        buffered body is already there: 0."""
        return BodyRead(self._h, self._g, True)

    def chunk_bytes(self) -> Span[UInt8, ImmUntrackedOrigin]:
        """The bytes of the last `read`: valid until the next `read` or
        `read_body`, or the end of the request."""
        var a = self._c()
        if a == 0:
            return _bytes(Int("".ptr()), 0)
        var c = _conn(a)
        return _bytes(c[].inbuf.ptr() + c[].head.head_len, c[].chunk_len)

    def chunk(self) -> StringSpan[ImmUntrackedOrigin]:
        """`chunk_bytes()` as text if they are valid UTF-8, else empty (a
        chunk can end inside a character)."""
        var b = self.chunk_bytes()
        return _text(Int(b.unsafe_ptr()), len(b))

    @always_inline
    def param(self, name: StringSpan) -> StringSpan[ImmUntrackedOrigin]:
        """A path parameter the application recorded (`add_param`; the
        router's `:name` segments), else empty."""
        var a = self._c()
        if a == 0:
            return _empty()
        var c = _conn(a)
        var k = 0
        while k < len(c[].params):
            if c[].params[k + 1] == name.byte_length() and bytes_equal(c[].params[k], Int(name.unsafe_ptr()), c[].params[k + 1]):
                var n = c[].params[k + 3]
                if n < 0:
                    return _view(c[].inbuf.ptr() + c[].params[k + 2], -n - 1)
                return _view(c[].params[k + 2], n)
            k += 4
        return _empty()

    def param_int(self, name: StringSpan, default: Int = 0) -> Int:
        """The path parameter `name` as a decimal integer, or `default` if it's
        missing or isn't one."""
        var v = self.param(name)
        var ok = False
        var n = parse_decimal(Int(v.unsafe_ptr()), v.byte_length(), ok)
        return n if ok else default

    def ring_reap(self) -> Int:
        """If this request's bytes came through its worker's io_uring ring, how
        many times that ring's completions have been applied; else -1. Whatever
        a task reads from the ring arrived by the latest of these, so anything
        that happened before a request with this count was sent had happened by
        then too."""
        var a = self._c()
        if a == 0 or _conn(a)[].src == 0:
            return -1
        var s = src_at(_conn(a)[].src)
        return exec_at(s[].executor)[].io.reaps if s[].uring else -1

    def _input_batch(self) -> Int:
        """Identify a worker's most recent input for Static. Ring reaps
        are nonnegative and HTTP/3 steps count down from -2, so a server
        handling TCP and UDP never confuses the two. A value of -1 means
        the request needs its own check."""
        var a = self._c()
        if a != 0 and _conn(a)[].h3 != 0:
            return -1 - _h3_input_step(_ctx(_conn(a)[].ctx)[].h3_env)
        return self.ring_reap()

    def _param_mark(self) -> Int:
        var a = self._c()
        return len(_conn(a)[].params) if a != 0 else 0

    def _undo_params(self, mark: Int):
        """Forget tentative captures when a later path segment fails."""
        var a = self._c()
        if a != 0:
            var c = _conn(a)
            while len(c[].params) > mark:
                _ = c[].params.pop()

    @always_inline
    def add_param(self, name: StringSpan, value: StringSpan):
        """Record a path parameter for `param` (at most 32). `name` must stay
        valid as long as the application does (its own strings); `value` is
        usually a view of `path()`."""
        var a = self._c()
        if a == 0 or len(_conn(a)[].params) >= 4 * 32:
            return
        var c = _conn(a)
        var v = Int(value.unsafe_ptr())
        var n = value.byte_length()
        var base = c[].inbuf.ptr()
        # Inside the buffer only if it starts there: an empty value at its
        # very end may be the start of whatever follows it (the ASGI
        # bridge's queue address, say), not a view that moves with it.
        if v >= base and v < base + c[].inbuf.cap and v + n <= base + c[].inbuf.cap:
            v -= base
            n = -n - 1
        var row: Array[Int, 4] = [Int(name.unsafe_ptr()), name.byte_length(), v, n]
        c[].params.extend(Span(row))

    def _note(self, name: StaticString, a: Int, b: Int):
        """Two words kept with the request under `name`, for an application
        that wraps another to find again (`_noted`): stored beside the
        path parameters, as given (`b` not negative)."""
        var c = self._c()
        if c == 0 or b < 0:
            return
        var row: Array[Int, 4] = [Int(name.unsafe_ptr()), name.byte_length(), a, b]
        _conn(c)[].params.extend(Span(row))

    def _noted(self, name: StaticString, skip: Int, mut a: Int, mut b: Int) -> Bool:
        """The words of a `_note` under `name`: the last one made, or with
        `skip` the one that many before it. False if there is none."""
        var c = self._c()
        if c == 0:
            return False
        var p = _conn(c)
        var k = len(p[].params) - 4
        var left = skip
        while k >= 0:
            if p[].params[k + 1] == name.byte_length() and bytes_equal(p[].params[k], Int(name.unsafe_ptr()), p[].params[k + 1]):
                if left == 0:
                    a = p[].params[k + 2]
                    b = p[].params[k + 3]
                    return True
                left -= 1
            k -= 4
        return False

    def context(self) -> Context:
        """Runtime services for this request, from its own worker."""
        return Context(self._h, self._g)

    def is_websocket(self) -> Bool:
        """The request asks for a WebSocket: a GET with `Upgrade: websocket`
        over HTTP/1.1, an extended CONNECT with `:protocol websocket` over
        HTTP/2 or HTTP/3 (shown as the GET it stands for); see
        `Response.websocket`."""
        return is_upgrade(self)

@fieldwise_init
struct Context(TrivialRegisterPassable):
    """What a handler may ask of the runtime, without reaching for a worker
    or executor: time, sleeping and cancellation, on the request's own
    worker (`req.context()`)."""

    var _h: Int
    var _g: Int

    def now_ns(self) -> Int:
        """The worker's clock (monotonic, cached per scheduler tick)."""
        return exec_at(_ctl(self._h)[].ex)[].now()

    def sleep_ms(self, ms: Int) -> CtxSleep:
        """Awaitable: `Status.OK` after `ms`, or `Status.CANCELLED` if the
        task is cancelled or the request is (or gets) over: a stale context
        doesn't wait at all."""
        return CtxSleep(self._h, self._g, deadline_after(self.now_ns(), ms_to_ns(ms)))

    def sleep_until(self, deadline_ns: Int) -> CtxSleep:
        return CtxSleep(self._h, self._g, deadline_ns)

    def cancelled(self) -> Bool:
        """The task was asked to stop (the server is shutting down past its
        grace period, the stream was reset), or the request is over. For a
        cleanup call's context (`CleanupContext.context()`): also once its
        phase deadline has passed, or the call has ended."""
        var k = _ctl(self._h)
        var ex = exec_at(k[].ex)
        if _live(self._h, self._g) == 0:
            return True
        if k[].deadline != 0 and k[].deadline <= ex[].now():
            return True
        return ex[].current != 0 and rec_at(ex[].current)[].cancel_requested

    def deadline_ns(self) -> Int:
        """A cleanup call's phase deadline (monotonic ns), or 0 for none (a
        request's context has none). Metadata: an outbound call through
        this context is capped by it already."""
        if _live(self._h, self._g) == 0:
            return 0
        return _ctl(self._h)[].deadline

struct CtxSleep:
    var h: Int
    var g: Int
    var deadline: Int

    def __init__(out self, h: Int, g: Int, deadline: Int):
        self.h = h
        self.g = g
        self.deadline = deadline

    @always_inline
    def __await__(self) -> Status:
        var code = _sleep_step(self.h, self.g, self.deadline, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_ctl(self.h)[].ex))
            code = _sleep_step(self.h, self.g, self.deadline, True)
        return Status.OK if code == 0 else Status.CANCELLED

@no_inline
def _sleep_step(h: Int, g: Int, deadline: Int, resumed: Bool) -> Int:
    var ex = _ctl(h)[].ex
    var e = exec_at(ex)
    if _live(h, g) == 0:
        return ERR_CANCELLED  # the request is over
    var cap = _ctl(h)[].deadline
    if resumed:
        var w = io_wake_check(ex)
        if w == ERR_CANCELLED:
            return w
        if w == ERR_TIMED_OUT:
            if cap != 0 and cap <= e[].now() and cap < deadline:
                return ERR_CANCELLED  # a cleanup call's phase ended first
            return 0
    if rec_at(e[].current)[].cancel_requested:
        return ERR_CANCELLED
    if cap != 0 and cap <= e[].now():
        return ERR_CANCELLED
    if deadline <= e[].now():
        return 0
    return io_begin_sleep(ex, min(deadline, cap) if cap != 0 else deadline)

struct BodyRead:
    var h: Int
    var g: Int
    var all: Bool

    def __init__(out self, h: Int, g: Int, all: Bool):
        self.h = h
        self.g = g
        self.all = all

    @always_inline
    def __await__(self) -> Int:
        var code = _body_step(self.h, self.g, self.all, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_ctl(self.h)[].ex))
            code = _body_step(self.h, self.g, self.all, True)
        return code

def _server_field(p: Int, n: Int) -> Bool:
    """A response field only the server sets (framing and connection)."""
    if n != 2 and n != 7 and n != 10 and n != 14 and n != 16 and n != 17:
        return False
    return (
        eq_ignore_case(p, n, "te")
        or eq_ignore_case(p, n, "trailer")
        or eq_ignore_case(p, n, "content-length")
        or eq_ignore_case(p, n, "transfer-encoding")
        or eq_ignore_case(p, n, "connection")
        or eq_ignore_case(p, n, "keep-alive")
        or eq_ignore_case(p, n, "upgrade")
        or eq_ignore_case(p, n, "proxy-connection")
    )

@always_inline
def _field_checked(ctx: Int, name: Int, name_len: Int, value: Int, value_len: Int) -> Bool:
    """Whether a field written out in the program may be sent (`Response.header`'s
    rules). Its bytes can't change, so a worker judges it once and knows it again
    by where they are; one it refuses is judged, and refused, every time."""
    var cx = _ctx(ctx)
    var k = 3 * ((name ^ (name >> 4) ^ value ^ (value >> 4)) & (FIELD_SLOTS - 1))
    var lens = (name_len << 32) | value_len
    if cx[].fields_checked[k] == name and cx[].fields_checked[k + 1] == value and cx[].fields_checked[k + 2] == lens:
        return True
    return _field_check(ctx, k, name, name_len, value, value_len)


@no_inline
def _field_check(ctx: Int, k: Int, name: Int, name_len: Int, value: Int, value_len: Int) -> Bool:
    if not is_token(name, name_len) or not sendable_value(value, value_len) or _server_field(name, name_len):
        return False
    var cx = _ctx(ctx)
    cx[].fields_checked[k] = name
    cx[].fields_checked[k + 1] = value
    cx[].fields_checked[k + 2] = (name_len << 32) | value_len
    return True


@always_inline
def _safe_field_bytes(s: StringSpan, name: Bool) -> Bool:
    """Names are tokens; values are `sendable_value`s: visible ASCII, SP,
    HTAB and obs-text inside (RFC 9110 5.5; no CR, LF or NUL for response
    splitting), with no space or tab at either end."""
    var p = Int(s.unsafe_ptr())
    return is_token(p, s.byte_length()) if name else sendable_value(p, s.byte_length())

@fieldwise_init
struct Response(TrivialRegisterPassable):
    """The response being built (a handle, like `Request`). Content-Length,
    Date and Connection are added by the server.

    Until the response is committed, status, fields and a buffered body
    (bounded: a larger one becomes a 500) may change. The first `send`
    commits it: the head and the buffered body go out, and from then on
    `status`, `header`, `text` and `write` have no effect (`committed()`
    tells); only `send` adds to the body. When the request is over every
    call has no effect."""

    var _h: Int
    var _g: Int

    @always_inline
    def _open(self) -> Int:
        """The context, if the response can still change; else 0."""
        var a = _live(self._h, self._g)
        if a == 0 or _conn(a)[].head_out:
            return 0
        if _conn(a)[].resp_body.cap == 0:
            conn_borrow_response(_conn(a))
        return a

    def committed(self) -> Bool:
        """Whether the head has been sent (or the request is over)."""
        return self._open() == 0

    def reset(self):
        """Forget the status (200 again), fields and buffered body, while
        the response isn't committed: for an error that replaces it (a
        dependency's cleanup failing, mojo_http.api)."""
        var a = self._open()
        if a == 0:
            return
        var c = _conn(a)
        fresh_response(c)
        c[].resp_overflow = False
        c[].declared_len = -1

    def abort(self):
        """Abandon the response while it isn't committed: an async handler
        that then returns sends nothing, and the connection closes (an
        HTTP/2 stream is reset). The request ends incomplete. For a
        failure with no response to give (mojo_http.api: a dependency's
        cleanup raising after its phase's deadline)."""
        var a = self._open()
        if a == 0:
            return
        _conn(a)[].aborted = True

    def settle(self):
        """The response stands as it is now, whatever the async handler
        goes on to return: what is set (or already sent, and its
        trailers) is the answer. For an answer given on the handler's
        behalf while it is being stopped (mojo_http.grpc: a call's
        deadline)."""
        var a = _live(self._h, self._g)
        if a != 0:
            _conn(a)[].settled = True

    def in_task(self) -> Bool:
        """Whether an async handler serves this request (a task of its
        own), rather than a synchronous one."""
        var a = _live(self._h, self._g)
        return a != 0 and _conn(a)[].endpoint.is_task()

    def status(self, code: Int):
        var a = self._open()
        if a != 0 and code >= 200 and code <= 999:
            _conn(a)[].status = code

    def has_header(self, name: StringSpan) -> Bool:
        """Whether a field of this name (case-insensitive) has been added
        to the response (`header`): not the server's own (Date,
        Content-Length, Connection)."""
        var a = _live(self._h, self._g)
        if a == 0:
            return False
        var p = _conn(a)[].resp_headers.read_ptr()
        var n = _conn(a)[].resp_headers.readable()
        var i = 0
        while i < n:
            # A line: name, ": ", value, CR LF.
            var j = i
            while j < n and Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p + j)[] != 58:
                j += 1
            if j - i == name.byte_length() and eq_ignore_case(p + i, j - i, name):
                return True
            while j < n and Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p + j)[] != 10:
                j += 1
            i = j + 1
        return False

    def header(self, name: StringSpan, value: StringSpan):
        """Add a response field (`header_bytes` takes the value as bytes).
        Refused: a name that isn't a token; a value with a control byte
        other than HTAB (CR, LF and NUL would allow response splitting), or
        DEL, or a space or tab at either end; and the fields the server owns:
        Content-Length, Trailer, TE and the connection-specific ones
        (Connection, Transfer-Encoding, Keep-Alive, Upgrade, Proxy-Connection;
        use `close_connection`)."""
        self.header_bytes(name, value.as_bytes())

    def header(self, name: StaticString, value: StaticString):
        """`header` for a name and value both written out in the program, as most
        are: the same rules, applied to each such field once by each worker
        (`_field_checked`), not for every response."""
        var a = self._open()
        if a == 0:
            return
        var c = _conn(a)
        var np = Int(name.unsafe_ptr())
        var nn = name.byte_length()
        var vp = Int(value.unsafe_ptr())
        var vn = value.byte_length()
        if not _field_checked(c[].ctx, np, nn, vp, vn):
            return
        if c[].resp_headers.readable() + nn + vn + 4 > _MAX_RESPONSE_FIELDS:
            c[].resp_overflow = True
            return
        c[].resp_headers.append_field(np, nn, vp, vn)

    def header_bytes(self, name: StringSpan, value: Span[UInt8, _]):
        """Add a response field whose value is bytes, obs-text (0x80-0xFF)
        included; refused as `header` says."""
        var a = self._open()
        if a == 0:
            return
        var vp = Int(value.unsafe_ptr())
        var vn = len(value)
        if not _safe_field_bytes(name, True) or not sendable_value(vp, vn):
            return
        if _server_field(Int(name.unsafe_ptr()), name.byte_length()):
            return
        var c = _conn(a)
        if c[].resp_headers.readable() + name.byte_length() + vn + 4 > _MAX_RESPONSE_FIELDS:
            c[].resp_overflow = True
            return
        c[].resp_headers.append_field(Int(name.unsafe_ptr()), name.byte_length(), vp, vn)

    def _file_fields(self, lines: Int, n: Int):
        """The static handler's field lines, checked when the file
        block is made. Like header(), subject to the whole head limit."""
        var a = self._open()
        if a == 0:
            return
        var c = _conn(a)
        if c[].resp_headers.readable() + n > _MAX_RESPONSE_FIELDS:
            c[].resp_overflow = True
            return
        c[].resp_headers.append(lines, n)

    @always_inline
    def trailer(self, name: StringSpan, value: StringSpan):
        """Add a field to send after the body: HTTP/2's and HTTP/3's
        trailing HEADERS, HTTP/1.1's last chunk (a buffered body is sent
        chunked for it; HTTP/1.0 and HEAD drop them). What gRPC's
        `grpc-status` rides in. Refused as `header` refuses, and the fields
        that describe or route the content (Content-Type, Content-Encoding,
        Content-Range, Host), which RFC 9110 keeps out of trailers. Taken
        until the response ends, after a streamed body's `send`s too."""
        var a = _live(self._h, self._g)
        if a == 0 or _conn(a)[].resp_done:
            return
        var p = Int(name.unsafe_ptr())
        var n = name.byte_length()
        if not _safe_field_bytes(name, True) or not _safe_field_bytes(value, False):
            return
        if _server_field(p, n) or eq_ignore_case(p, n, "content-type") or eq_ignore_case(p, n, "content-encoding"):
            return
        if eq_ignore_case(p, n, "content-range") or eq_ignore_case(p, n, "host"):
            return
        var c = _conn(a)
        if c[].resp_trailers.readable() + n + value.byte_length() + 4 > _MAX_RESPONSE_FIELDS:
            c[].resp_overflow = True
            return
        c[].resp_trailers.append_field(p, n, Int(value.unsafe_ptr()), value.byte_length())

    def text(self, s: StringSpan):
        """Replace the buffered body."""
        var a = self._open()
        if a != 0:
            _conn(a)[].resp_body.clear()
            self.write_bytes(Int(s.unsafe_ptr()), s.byte_length())

    def text(self, value: Int):
        """Replace the buffered body with a number's digits."""
        var a = self._open()
        if a != 0:
            var c = _conn(a)
            c[].resp_body.clear()
            c[].resp_body.append_int(value)

    def write(self, s: StringSpan):
        """Append to the buffered body."""
        self.write_bytes(Int(s.unsafe_ptr()), s.byte_length())

    def _body_buffer(self) -> Int:
        """The buffered body (its ByteBuf's address), for a writer that
        fills it in place (mojo_http.api.json's `send_json`); 0 once the
        response can't change. Then `_body_written`."""
        var a = self._open()
        if a == 0:
            return 0
        return Int(Pointer(to=_conn(a)[].resp_body))

    def _body_written(self):
        """After `_body_buffer`'s writer: the body limit, as `write` keeps
        it."""
        var a = self._open()
        if a != 0 and _conn(a)[].resp_body.readable() > _MAX_RESPONSE_BODY:
            _conn(a)[].resp_overflow = True

    def write_byte(self, b: UInt8):
        var a = self._open()
        if a == 0:
            return
        var c = _conn(a)
        if c[].resp_body.readable() + 1 > _MAX_RESPONSE_BODY:
            c[].resp_overflow = True
            return
        c[].resp_body.append_byte(b)

    def write_bytes(self, b: Span[UInt8, _]):
        self.write_bytes(Int(b.unsafe_ptr()), len(b))

    def write_bytes(self, addr: Int, n: Int):
        var a = self._open()
        if a == 0:
            return
        var c = _conn(a)
        if c[].resp_body.readable() + n > _MAX_RESPONSE_BODY:
            c[].resp_overflow = True
            return
        c[].resp_body.append(addr, n)

    def content_length(self, n: Int):
        """Declare the length of a body sent with `send` (async handlers):
        HTTP/1.1 then sends it with a Content-Length instead of chunked
        coding, and HTTP/2 with a content-length field. Sends past `n` are
        refused (ERR_TOO_LARGE); returning before `n` bytes were sent
        aborts the response. A HEAD response carries it without a body.
        Before commitment only."""
        var a = self._open()
        if a != 0 and n >= 0:
            _conn(a)[].declared_len = n

    def close_connection(self):
        """Close the connection after this response (HTTP/2: GOAWAY, and
        the connection closes once its other streams have finished)."""
        var a = _live(self._h, self._g)
        if a != 0:
            _conn(a)[].keep_alive = False

    def stream[producer: Streamer](self):
        """Send the body incrementally: after this handler returns, the head
        is sent and `producer(Stream)` runs as a task on this worker (with
        HTTP/2, one per stream, sending as DATA frames within the stream's
        flow-control window). Any body set with `text`/`write` is sent
        first:

            res.stream[ticker]()

        For synchronous handlers; an async handler sends itself (`send`).
        Under a middleware that waits (`mojo_http.http.middleware`) a
        synchronous handler is part of an async one: there the head goes
        out and the producer is awaited in that handler's task, and no
        task is made for it."""
        var a = self._open()
        if a == 0:
            return
        var c = _conn(a)
        c[].streamer = producer
        if c[].endpoint.is_task():
            c[].produce = True  # for the handler around this one: `produce_registered`
        else:
            c[].streaming = True

    @always_inline
    def _produces(self) -> Bool:
        """Whether a producer waits for `produce_registered`."""
        var a = _live(self._h, self._g)
        return a != 0 and _conn(a)[].produce

    def send(self, text: StringSpan) -> StreamSend:
        """Awaitable (async handlers): send `text` as the next piece of the
        body. The first call commits the response: the status and fields
        set so far go out, with chunked transfer coding on HTTP/1.1
        (HTTP/1.0: the body ends when the connection closes), then any
        buffered body, then `text`; `send("")` commits without adding
        anything. The bytes are copied before the call can wait, so they
        needn't outlive it. Returns 0, or a negative error: ERR_CLOSED (the
        client went away, the stream was reset), ERR_TIMED_OUT
        (`write_timeout_ms`), ERR_CANCELLED, ERR_BUSY (another task is
        sending on this request). Stop then and return nonzero. Await it
        before anything else: the bytes are taken when it's called."""
        return StreamSend(self._h, self._g, Int(text.unsafe_ptr()), text.byte_length())

    def send_bytes(self, b: Span[UInt8, _]) -> StreamSend:
        return StreamSend(self._h, self._g, Int(b.unsafe_ptr()), len(b))

    def send_bytes(self, addr: Int, n: Int) -> StreamSend:
        return StreamSend(self._h, self._g, addr, n)

    def send_file(self, fd: Int, offset: Int, n: Int) -> FileSend:
        """Awaitable (async handlers): send up to `n` bytes of the open file
        `fd`, from `offset`, as the next piece of the body, as `send` does,
        but read straight into the connection's (an HTTP/2 stream's)
        buffer, and only once there's room for them: a response holds at
        most one buffer of the file, never a copy as well. Returns how many
        bytes went (fewer than `n` is usual: call again from there), or a
        negative error as `send`'s, or ERR_FILE (the file couldn't be read,
        or ended early)."""
        return FileSend(self._h, self._g, fd, offset, n)

    def _shared_body(self, block: Int, offset: Int, n: Int):
        """Set an immutable shared block as the entire body. Only from
        the synchronous handler of an Endpoint._shared_task."""
        var a = self._open()
        if a != 0 and _conn(a)[].h2_slot >= 0:
            h2_shared_body(a, block, offset, n)

    def send_shared(self, block: Int, offset: Int, n: Int) -> SharedSend:
        """Awaitable (async handlers): send `n` bytes of a shared block
        (`mojo_http/http/shared.mojo`), from `offset`, as the next piece of
        the body: on HTTP/2 the stream takes a reference and its DATA is
        copied from the block as it goes (no buffer per stream); on
        HTTP/1.1 at most 64 KiB is copied into the connection at a time.
        The caller keeps its own reference until this returns. Returns how
        many bytes went, or a negative error as `send`'s. Like a file, it
        doesn't start compression."""
        return SharedSend(self._h, self._g, block, offset, n)

    def websocket(self) -> WebSocket:
        """This request as a WebSocket (async handlers; HTTP/1.1, HTTP/2 and
        HTTP/3): accept it with `__await ws.accept()`, which checks the
        handshake and sends the 101 (over HTTP/2 and HTTP/3 the 200) (see
        `mojo_http/http/websocket.mojo`)."""
        return WebSocket(self._h, self._g)

__async def produce_registered(res: Response) -> Int:
    """For a handler that runs as a task and has just called a synchronous
    one (a middleware that waits, around it), which registered a producer
    for its body (`Response.stream`; `Response._produces`): the head goes
    out, with any body set so far, and the producer is awaited here, in
    this task, as the server runs it after a synchronous handler returns.
    What the task's handler is to return: 0, or nonzero to abort the
    response. A HEAD request's response, a 204 and a 304 have no body: the
    producer does not run for them."""
    var a = _live(res._h, res._g)
    if a == 0:
        return 1
    var c = _conn(a)
    if not c[].produce:
        return 0
    c[].produce = False
    var code = c[].status
    if code == 204 or code == 304:
        return 0
    var producer = c[].streamer
    if __await res.send("") != 0:
        return 1
    a = _live(res._h, res._g)
    if a == 0:
        return 1
    if _conn(a)[].stream_quiet:
        return 0
    return __await producer(Stream(res._h, res._g))


@fieldwise_init
struct Stream(TrivialRegisterPassable):
    """Handle given to a streaming producer (see `Response.stream`)."""

    var _h: Int
    var _g: Int

    def send(self, text: StringSpan) -> StreamSend:
        """Awaitable: send `text` as the next piece of the body (copied
        before the call can wait). Returns 0, or a negative error (e.g. the
        client went away): stop producing then."""
        return StreamSend(self._h, self._g, Int(text.unsafe_ptr()), text.byte_length())

    def send_bytes(self, b: Span[UInt8, _]) -> StreamSend:
        return StreamSend(self._h, self._g, Int(b.unsafe_ptr()), len(b))

    def send_bytes(self, addr: Int, n: Int) -> StreamSend:
        return StreamSend(self._h, self._g, addr, n)

    def request(self) -> Request:
        """The request being answered (valid until the producer returns)."""
        return Request(self._h, self._g)

struct StreamSend:
    var h: Int
    var g: Int
    var data: Int
    var n: Int
    var first: Int
    """The first step's result: it copies the bytes into the connection.
    It runs here, when `send` is called, while the caller's bytes surely
    live: a temporary passed to `send` is destroyed before the await
    (runtime finding R3), so the copy can't wait for it."""

    def __init__(out self, h: Int, g: Int, data: Int, n: Int):
        self.h = h
        self.g = g
        self.data = data
        self.n = n
        self.first = _send_step(h, g, data, n, False)

    @always_inline
    def __await__(self) -> Int:
        var code = self.first
        while code == IO_PENDING:
            suspend_into(io_slot(_ctl(self.h)[].ex))
            code = _send_step(self.h, self.g, self.data, self.n, True)
        return code

struct SharedSend:
    """Awaitable for `Response.send_shared`: the bytes sent, or an error."""

    var h: Int
    var g: Int
    var block: Int
    var offset: Int
    var n: Int

    def __init__(out self, h: Int, g: Int, block: Int, offset: Int, n: Int):
        self.h = h
        self.g = g
        self.block = block
        self.offset = offset
        self.n = n

    @always_inline
    def __await__(self) -> Int:
        var code = _shared_send_step(self.h, self.g, self.block, self.offset, self.n, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_ctl(self.h)[].ex))
            code = _shared_send_step(self.h, self.g, self.block, self.offset, self.n, True)
        return code

struct FileSend:
    """Awaitable for `Response.send_file`: the bytes sent, or an error."""

    var h: Int
    var g: Int
    var fd: Int
    var offset: Int
    var n: Int

    def __init__(out self, h: Int, g: Int, fd: Int, offset: Int, n: Int):
        self.h = h
        self.g = g
        self.fd = fd
        self.offset = offset
        self.n = n

    @always_inline
    def __await__(self) -> Int:
        var code = _file_send_step(self.h, self.g, self.fd, self.offset, self.n, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_ctl(self.h)[].ex))
            code = _file_send_step(self.h, self.g, self.fd, self.offset, self.n, True)
        return code

comptime _BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]

@always_inline
def _buf(addr: Int) -> _BufPtr:
    return _BufPtr(unsafe_from_address=addr)


# --------------------------------------------------------------------------
# Socket helpers (synchronous; used only inside the step function)
# --------------------------------------------------------------------------
