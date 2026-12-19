"""A gRPC client for tasks, over the HTTP/2 client
(mojo_http/client/h2.mojo): unary calls, and streams either way or both.

    var channel = GrpcChannel("http://127.0.0.1:50051")   # once; copy freely
    ...                                                    # in a task, on any worker
    var w = ProtoWriter()
    w.int32(1, 7)
    var o = __await channel.unary("/pkg.Service/Method", w)
    if o.is_success():
        var reply = o.take_value()        # reply.reader(), reply.bytes()
    else:
        ...                               # grpc_status(o.error.code), o.error.message

`GrpcChannel` is a handle, as `Redis` and `Upstream` are: make it once,
copy it freely, use it from any worker. Each worker has its own HTTP/2
connections to the server (one, until it carries all the streams the
server allows), opened when first needed. `http://` is HTTP/2 with prior
knowledge; `https://` is TLS 1.3 with ALPN `h2`, the certificate verified
against the system's roots or `ca_file`'s.

**A unary call** sends one message and gives the reply's (`GrpcReply`),
or fails with the call's status: `ERR_GRPC + status` as the outcome's
code (`grpc_status` takes it back out) and the server's message as its
text. What isn't the server's answer becomes the status gRPC gives it:
UNAVAILABLE for a server that can't be reached, DEADLINE_EXCEEDED for the
caller's deadline. A task cancelled while it waits gets a cancelled
outcome, as from any awaited call here (the call itself is cancelled).

**A streaming call** is a `GrpcClientCall`:

    var call = channel.call("/pkg.Service/Chat", deadline_ns)
    _ = call.metadata("x-request-id", "7") # before anything is sent
    _ = __await call.send(w)               # a message; 0, or the call is over
    call.finish()                          # no more of ours
    var got = __await call.recv()          # 1: a message (call.reader()),
    ...                                    # 0: over with OK, -1: over with call.status()

Sending and receiving don't wait for each other: one task may send while
another receives. A call dropped before it is over is cancelled
(RST_STREAM), which is how the server's handler learns its client left.

**Deadlines** are absolute, on the executor's clock (-1: none): sent as
`grpc-timeout`, so the server keeps it too, and kept here by every wait.

**Compression.** A server may send its messages gzip- or deflate-coded
(`grpc-accept-encoding` says this client reads both); each is decoded,
within `max_message`. Ours go as they are unless the channel's
`compress` (or a call's `compress(...)`) names a coding: then the call
says so (`grpc-encoding`) and each message of 64 bytes or more that codes
smaller is sent coded. A server that doesn't read that coding answers
UNIMPLEMENTED.

Not done: retries, load balancing over several addresses, keepalive
pings.

The frames of the awaiting functions hold Ints only (the async envelope);
the work is in `@no_inline` helpers over heap records.
"""

from std.atomic import Atomic, Ordering
from std.ffi import c_int, external_call
from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc

from mojo_http.client.h2 import (
    ERR_H2_CONNECT,
    ERR_H2_REFUSED,
    ERR_H2_RESET,
    H2_NEXT,
    H2_SENT,
    H2Fields,
    H2Origin,
    H2Wait,
    h2_cancel,
    h2_code,
    h2_head,
    h2_message,
    h2_piece,
    h2_piece_len,
    h2_pool_close,
    h2_pool_new,
    h2_pool_release,
    h2_release,
    h2_request,
    h2_reset_code,
    h2_send,
    h2_status,
    h2_trailers,
)
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import URL
from mojo_http.compress.gzip import Gzip
from mojo_http.http.buffer import ByteBuf
from mojo_http.platform.tls import pthread_key_t
from mojo_http.runtime.executor import RawTask, current_executor, exec_at, raw_cancel, spawn
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT
from mojo_http.runtime.ops import wait_drain
from mojo_http.runtime.task import rec_at
from mojo_http.tls.client import VERIFY_FULL, TlsIdentity
from mojo_http.tls.x509 import TrustStore

from .call import (
    ACCEPT_ENCODING,
    COMPRESS_MIN,
    GRPC_CANCELLED,
    GRPC_DEADLINE_EXCEEDED,
    GRPC_INTERNAL,
    GRPC_OK,
    GRPC_PERMISSION_DENIED,
    GRPC_RESOURCE_EXHAUSTED,
    GRPC_UNAUTHENTICATED,
    GRPC_UNAVAILABLE,
    GRPC_UNIMPLEMENTED,
    GRPC_UNKNOWN,
    MAX_MESSAGE,
    _DEFLATE,
    _GZIP,
    _IDENTITY,
    _UNKNOWN,
    _adler32,
    _decode,
)
from .proto import ProtoReader, ProtoWriter

comptime ERR_GRPC = 7800
"""A call that ended with a status other than OK fails with `ERR_GRPC +
status` (7801 CANCELLED ... 7816 UNAUTHENTICATED)."""

comptime _MORE = -1000
"""More of the response is needed: wait for its next piece."""
comptime _FIRST = -1001
"""Nothing has been waited for yet."""


def grpc_status(code: Int) -> Int:
    """The gRPC status in a failed outcome's code (GRPC_UNKNOWN for a code
    that isn't a call's)."""
    if code > ERR_GRPC and code <= ERR_GRPC + 16:
        return code - ERR_GRPC
    return GRPC_UNKNOWN


def _b(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


def _span(addr: Int, n: Int) -> Span[UInt8, ImmUntrackedOrigin]:
    return Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr), length=n)


def _hex(c: Int) -> Int:
    if c >= 48 and c <= 57:
        return c - 48
    if c >= 65 and c <= 70:
        return c - 55
    if c >= 97 and c <= 102:
        return c - 87
    return -1


def grpc_message_decode(s: StringSpan) -> String:
    """A `grpc-message` as it was before `grpc_message_text` (%XX back to
    its byte; what isn't valid is kept as it came)."""
    var b = s.as_bytes()
    var out = List[UInt8](capacity=len(b))
    var i = 0
    while i < len(b):
        if b[i] == 0x25 and i + 2 < len(b) and _hex(Int(b[i + 1])) >= 0 and _hex(Int(b[i + 2])) >= 0:
            out.append(UInt8(_hex(Int(b[i + 1])) * 16 + _hex(Int(b[i + 2]))))
            i += 3
        else:
            out.append(b[i])
            i += 1
    return String(from_utf8_lossy=Span(out))


def _timeout_text(left_ns: Int) -> String:
    """`grpc-timeout` for what is left: at most eight digits and a unit."""
    var ms = max(left_ns // 1_000_000, 1)
    if ms < 100_000_000:
        return String(ms, "m")
    var s = ms // 1000
    if s < 100_000_000:
        return String(s, "S")
    return String(min(s // 3600, 99_999_999), "H")


def _encoding_named(name: StringSpan) -> Int:
    """A coding by its `grpc-encoding` name (_UNKNOWN for one this client
    doesn't have)."""
    if name.byte_length() == 0 or name == "identity":
        return _IDENTITY
    if name == "gzip":
        return _GZIP
    if name == "deflate":
        return _DEFLATE
    return _UNKNOWN


def _metadata_ok(name: StringSpan, value: StringSpan) -> Bool:
    """Whether a caller may send this field with a call: a name of
    letters, digits, `_`, `-` and `.` that neither HTTP/2 nor gRPC keeps
    for itself, and a value of visible ASCII and spaces."""
    var nb = name.as_bytes()
    if len(nb) == 0:
        return False
    for i in range(len(nb)):
        var c = Int(nb[i])
        var letter = (c >= 97 and c <= 122) or (c >= 65 and c <= 90)
        if not (letter or (c >= 48 and c <= 57) or c == 95 or c == 45 or c == 46):
            return False
    var lower = String(name).lower()
    if lower.startswith("grpc-"):
        return False
    for kept in ["te", "content-type", "content-length", "host", "connection", "transfer-encoding", "upgrade", "keep-alive", "proxy-connection"]:
        if lower == kept:
            return False
    var vb = value.as_bytes()
    for i in range(len(vb)):
        if vb[i] < 32 or vb[i] > 126:
            return False
    return True


def _status_of_http(status: Int) -> Int:
    """What an HTTP status that isn't 200 means for a call (gRPC's
    http-grpc-status-mapping.md)."""
    if status == 400:
        return GRPC_INTERNAL
    if status == 401:
        return GRPC_UNAUTHENTICATED
    if status == 403:
        return GRPC_PERMISSION_DENIED
    if status == 404:
        return GRPC_UNIMPLEMENTED
    if status == 429 or status == 502 or status == 503 or status == 504:
        return GRPC_UNAVAILABLE
    return GRPC_UNKNOWN


# --------------------------------------------------------------- shared handle


struct GrpcChannelConfig(Copyable, Movable):
    var url: String
    """`http://host:port` (HTTP/2 with prior knowledge) or `https://`."""
    var max_conns: Int
    """HTTP/2 connections per worker (another opens only when each
    carries all the streams the server allows)."""
    var max_message: Int
    """The longest message taken from the server (4 MiB), decoded."""
    var compress: String
    """How this channel's messages are sent: "gzip", "deflate", or "" for
    as they are (a call may choose its own: `GrpcClientCall.compress`)."""
    var connect_timeout_ms: Int
    var ca_file: String
    """The roots an `https://` server is verified against ("": the
    system's)."""
    var verify: Int
    """VERIFY_FULL (the default), VERIFY_CA or VERIFY_NONE."""
    var cert_file: String
    var key_file: String
    """A client certificate and its key (PEM), for a server that asks for
    one; "" for none."""

    def __init__(out self, url: StringSpan):
        self.url = String(url)
        self.max_conns = 4
        self.max_message = MAX_MESSAGE
        self.compress = String()
        self.connect_timeout_ms = 5000
        self.ca_file = String()
        self.verify = VERIFY_FULL
        self.cert_file = String()
        self.key_file = String()


struct _Shared(Movable):
    var refs: Atomic[Int]
    var key: pthread_key_t
    var origin: H2Origin
    var scheme: String
    var authority: String
    var max_message: Int
    var send_enc: Int
    """How messages are sent (_IDENTITY, _GZIP, _DEFLATE)."""
    var trust: TrustStore
    var identity: TlsIdentity

    def __init__(
        out self,
        key: pthread_key_t,
        var origin: H2Origin,
        var scheme: String,
        var authority: String,
        max_message: Int,
        send_enc: Int,
        trust: TrustStore,
        identity: TlsIdentity,
    ):
        self.refs = Atomic[Int](1)
        self.key = key
        self.origin = origin^
        self.scheme = scheme^
        self.authority = authority^
        self.max_message = max_message
        self.send_enc = send_enc
        self.trust = trust
        self.identity = identity


comptime _SharedPtr = Pointer[_Shared, MutUntrackedOrigin]
comptime _GONE = 1


def _hold(shared: Int):
    _ = _SharedPtr(unsafe_from_address=shared)[].refs.fetch_add[ordering=Ordering.acquire_release](1)


def _release_shared(shared: Int):
    var s = _SharedPtr(unsafe_from_address=shared)
    if s[].refs.fetch_sub[ordering=Ordering.acquire_release](1) == 1:
        _ = external_call["pthread_key_delete", c_int](s[].key)
        s.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=s).unsafe_with_layout(Layout[_Shared].single()))


def _slot(shared: Int) -> Int:
    return external_call["pthread_getspecific", Int](_SharedPtr(unsafe_from_address=shared)[].key)


def _set_slot(shared: Int, value: Int):
    _ = external_call["pthread_setspecific", c_int](_SharedPtr(unsafe_from_address=shared)[].key, value)


# ----------------------------------------------------- a worker's connections


struct _Worker(Movable):
    var shared: Int
    var executor: Int
    var pool: Int
    var watcher: RawTask
    var closed: Bool
    var coder: Int
    """The worker's coder for messages sent compressed (a `Gzip`, made
    when first needed), or 0."""

    def __init__(out self, shared: Int, executor: Int, pool: Int):
        self.shared = shared
        self.executor = executor
        self.pool = pool
        self.watcher = RawTask(0, 0)
        self.closed = False
        self.coder = 0


comptime _WorkerPtr = Pointer[_Worker, MutUntrackedOrigin]


def _worker(addr: Int) -> _WorkerPtr:
    return _WorkerPtr(unsafe_from_address=addr)


@no_inline
def _watch_begin(addr: Int):
    var w = _worker(addr)
    var ex = exec_at(w[].executor)
    w[].watcher = RawTask(ex[].current, rec_at(ex[].current)[].gen)


@no_inline
def _watch_end(addr: Int, code: Int):
    """The worker is stopping (`code` 0: the calls under way finish, and
    the connections close once they carry none), or the channel was closed
    here (the connections go now)."""
    var w = _worker(addr)
    var shared = w[].shared
    if code == 0 and not w[].closed:
        h2_pool_release(w[].pool)
        if _slot(shared) == addr:
            _set_slot(shared, 0)
    else:
        h2_pool_close(w[].pool)
        h2_pool_release(w[].pool)
        if _slot(shared) == addr:
            _set_slot(shared, _GONE)
    if w[].coder != 0:
        var z = Pointer[Gzip, MutUntrackedOrigin](unsafe_from_address=w[].coder)
        z.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=z).unsafe_with_layout(Layout[Gzip].single()))
    w.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=w).unsafe_with_layout(Layout[_Worker].single()))
    _release_shared(shared)


__async def _watch(addr: Int) -> Int:
    _watch_begin(addr)
    var st = __await wait_drain()
    _watch_end(addr, st.code)
    return 0


def _pool_for(shared: Int) -> Int:
    """This worker's HTTP/2 connections to the server, made if they weren't
    (0 outside a worker, or once the channel was closed here)."""
    var ex = current_executor()
    if Int(ex) == 0:
        return 0
    var slot = _slot(shared)
    if slot == _GONE:
        return 0
    if slot != 0 and _worker(slot)[].executor == Int(ex):
        return _worker(slot)[].pool if not _worker(slot)[].closed else 0
    var sh = _SharedPtr(unsafe_from_address=shared)
    var pool = h2_pool_new(sh[].origin)
    if pool == 0:
        return 0
    var p = unsafe_alloc[_Worker](1)
    p.unsafe_write(_Worker(shared, Int(ex), pool))
    _hold(shared)
    _set_slot(shared, Int(p))
    spawn(_watch(Int(p))).detach()
    return pool


def _coder(shared: Int) -> Int:
    """This worker's coder (a `Gzip`'s address), made if it wasn't; 0
    outside a worker, or once the channel was closed here."""
    if _pool_for(shared) == 0:
        return 0
    var w = _worker(_slot(shared))
    if w[].coder == 0:
        var z = unsafe_alloc[Gzip](1)
        z.unsafe_write(Gzip(2))
        w[].coder = Int(z)
    return w[].coder


# ---------------------------------------------------------------------- a call


struct _Call(Movable):
    var shared: Int
    var stream: Int
    """The HTTP/2 stream, once the call has started (0 before)."""
    var path: String
    var deadline: Int
    var extra: H2Fields
    """The caller's metadata, until the call starts."""
    var max_message: Int
    var send_enc: Int
    """How our messages are sent (_IDENTITY, _GZIP, _DEFLATE)."""
    var recv_enc: Int
    """How the server says its coded messages are coded (`grpc-encoding`)."""
    var plain: ByteBuf
    """The message last received, decoded, if it came coded (`msg_coded`)."""
    var msg_coded: Bool
    var sent_end: Bool
    """`finish` was called: no more of ours."""
    var sending: Bool
    """A message was given to the stream and its going is still to be
    waited for."""
    var inbuf: List[UInt8]
    """The response's bytes not yet handed out as messages."""
    var at: Int
    var msg_at: Int
    var msg_len: Int
    """The message last received: where it is in `inbuf`."""
    var over: Bool
    var status: Int
    var message: String
    var head_checked: Bool
    var reply: List[UInt8]
    """A unary call's reply, kept while the rest of the response is read."""
    var has_reply: Bool
    var task_cancelled: Bool
    """The caller's task was cancelled while it waited (CANCELLED, and a
    unary call's outcome says so as every awaited call's does)."""

    def __init__(out self, shared: Int, path: StringSpan, deadline: Int, max_message: Int, send_enc: Int):
        self.shared = shared
        self.stream = 0
        self.path = String(path)
        self.deadline = deadline
        self.extra = H2Fields()
        self.max_message = max_message
        self.send_enc = send_enc
        self.recv_enc = _IDENTITY
        self.plain = ByteBuf(0)
        self.msg_coded = False
        self.sent_end = False
        self.sending = False
        self.inbuf = List[UInt8]()
        self.at = 0
        self.msg_at = 0
        self.msg_len = 0
        self.over = False
        self.status = GRPC_OK
        self.message = String()
        self.head_checked = False
        self.reply = List[UInt8]()
        self.has_reply = False
        self.task_cancelled = False


comptime _CallPtr = Pointer[_Call, MutUntrackedOrigin]


def _call(addr: Int) -> _CallPtr:
    return _CallPtr(unsafe_from_address=addr)


def _end(c: _CallPtr, status: Int, message: StringSpan):
    """The call is over, with that status: an unfinished stream is given
    up."""
    if c[].over:
        return
    c[].over = True
    c[].status = status
    c[].message = String(message)
    if c[].stream != 0 and status != GRPC_OK:
        h2_cancel(c[].stream)


@no_inline
def _call_new(shared: Int, path: StringSpan, deadline_ns: Int) -> Int:
    var mem = unsafe_alloc[_Call](1)
    var sh = _SharedPtr(unsafe_from_address=shared)
    mem.unsafe_write(_Call(shared, path, deadline_ns, sh[].max_message, sh[].send_enc))
    _hold(shared)
    return Int(mem)


@no_inline
def _call_free(addr: Int):
    """Let go of the call: a stream that isn't finished is reset."""
    if addr == 0:
        return
    var c = _call(addr)
    var shared = c[].shared
    if c[].stream != 0:
        h2_release(c[].stream)
    c.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[_Call].single()))
    _release_shared(shared)


def _put_len(mut out: ByteBuf, n: Int):
    out.append_byte(UInt8((n >> 24) & 255))
    out.append_byte(UInt8((n >> 16) & 255))
    out.append_byte(UInt8((n >> 8) & 255))
    out.append_byte(UInt8(n & 255))


def _frame(c: _CallPtr, message: Span[UInt8, _], mut out: ByteBuf):
    """A message as gRPC sends it, into `out` (empty): a flag, its length
    in four bytes, the message. Coded (flag 1) if the call's coding is on,
    the message long enough and its coding smaller; else as it is (flag
    0), which a call that names a coding may still send."""
    var n = len(message)
    var src = Int(message.unsafe_ptr())
    if c[].send_enc != _IDENTITY and n >= COMPRESS_MIN:
        var coder = _coder(c[].shared)
        if coder != 0:
            var z = Pointer[Gzip, MutUntrackedOrigin](unsafe_from_address=coder)
            out.append_byte(1)
            _put_len(out, 0)  # the length, once known
            if c[].send_enc == _GZIP:
                z[].compress(src, n, out)
            else:
                # zlib (RFC 1950), which is what gRPC's "deflate" names.
                out.append_byte(0x78)
                out.append_byte(0x01)
                z[].deflater.compress(src, n, out)
                var adler = Int(_adler32(src, n))
                _put_len(out, adler)
            var coded = out.readable() - 5
            if coded < n:
                var p = out.read_ptr()
                for k in range(4):
                    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p + 1 + k)[] = UInt8((coded >> (8 * (3 - k))) & 255)
                return
            out.clear()  # no smaller: as it is
    out.append_byte(0)
    _put_len(out, n)
    out.append(src, n)


def _start(c: _CallPtr, body: Int, body_len: Int, end: Bool):
    """Begin the call's stream: its head, and `body` (framed already)."""
    var sh = _SharedPtr(unsafe_from_address=c[].shared)
    var ex = current_executor()
    var f = H2Fields()
    f.add(":method", "POST")
    f.add(":scheme", sh[].scheme)
    f.add(":authority", sh[].authority)
    f.add(":path", c[].path)
    f.add("content-type", "application/grpc")
    f.add("te", "trailers")
    f.add("grpc-accept-encoding", ACCEPT_ENCODING)
    if c[].send_enc == _GZIP:
        f.add("grpc-encoding", "gzip")
    elif c[].send_enc == _DEFLATE:
        f.add("grpc-encoding", "deflate")
    if c[].deadline >= 0 and Int(ex) != 0:
        f.add("grpc-timeout", _timeout_text(c[].deadline - ex[].now()))
    for i in range(c[].extra.count()):
        f.add_bytes(c[].extra.name(i), c[].extra.value_bytes(i))
    c[].extra.clear()
    c[].stream = h2_request(_pool_for(c[].shared), f, body, body_len, end)
    c[].sent_end = end


@no_inline
def _send_begin(addr: Int, message: Span[UInt8, _]):
    """A message of ours, framed and given to the stream (which starts
    with it, if it hadn't)."""
    var c = _call(addr)
    c[].sending = False
    if c[].over or c[].sent_end:
        return
    var framed = ByteBuf(len(message) + 5)
    _frame(c, message, framed)
    if c[].stream == 0:
        _start(c, framed.read_ptr(), framed.readable(), False)
    else:
        h2_send(c[].stream, framed.read_ptr(), framed.readable(), False)
    c[].sending = True
    _ = framed^


@no_inline
def _send_writer(addr: Int, message: ProtoWriter):
    _send_begin(addr, Span(message.buf))


@no_inline
def _finish(addr: Int):
    """No more messages of ours (the request's END_STREAM)."""
    var c = _call(addr)
    if c[].over or c[].sent_end:
        return
    if c[].stream == 0:
        _start(c, 0, 0, True)
    else:
        h2_send(c[].stream, 0, 0, True)
    c[].sent_end = True


def _failed(c: _CallPtr, wait: Int):
    """A wait on the stream ended badly: what that is to the call."""
    if wait == ERR_TIMED_OUT:
        _end(c, GRPC_DEADLINE_EXCEEDED, "the call's deadline passed")
    elif wait == ERR_CANCELLED:
        c[].task_cancelled = True
        _end(c, GRPC_CANCELLED, "the task was cancelled")
    else:
        var code = h2_code(c[].stream)
        var why = h2_message(c[].stream)
        if code == ERR_H2_RESET:
            # The server's own reset: CANCEL is its cancellation, anything
            # else a failure of its.
            _end(c, GRPC_CANCELLED if h2_reset_code(c[].stream) == 8 else GRPC_INTERNAL, why)
        else:
            # Never reached, refused unprocessed, or the connection lost.
            _end(c, GRPC_UNAVAILABLE, why)


@no_inline
def _sent(addr: Int, wait: Int) -> Int:
    """The message has gone (0); or no more can be sent (-1): the call is
    over, or the server has answered in full and takes no more (`recv`
    then tells how it ended)."""
    var c = _call(addr)
    if c[].over or not c[].sending:
        return -1  # (nothing was given to the stream: over already, or after `finish`)
    c[].sending = False
    if wait == 0:
        return 0
    if wait < 0:
        _failed(c, wait)
    return -1


def _check_head(c: _CallPtr) -> Bool:
    """The response's head, once: it must be gRPC's."""
    if c[].head_checked or h2_status(c[].stream) == 0:
        return True
    c[].head_checked = True
    var status = h2_status(c[].stream)
    if status != 200:
        _end(c, _status_of_http(status), String("the server answered with HTTP ", status))
        return False
    var kind = String(h2_head(c[].stream)[].get("content-type"))
    if not kind.startswith("application/grpc"):
        _end(c, GRPC_UNKNOWN, String("the server's answer isn't gRPC (", kind, ")"))
        return False
    # (A coding this client doesn't read fails the call only if a message
    # comes coded: the server may name one and still send them as they are.)
    var coding = String(h2_head(c[].stream)[].get("grpc-encoding"))
    if coding.byte_length() == 0 or coding == "identity":
        c[].recv_enc = _IDENTITY
    elif coding == "gzip":
        c[].recv_enc = _GZIP
    elif coding == "deflate":
        c[].recv_enc = _DEFLATE
    else:
        c[].recv_enc = _UNKNOWN
    return True


def _take(c: _CallPtr) -> Int:
    """The next whole message in hand: 1 (`msg_at`, `msg_len`), `_MORE`,
    or -1 once the call has failed."""
    if c[].over:
        return -1 if c[].status != GRPC_OK else 0
    var have = len(c[].inbuf) - c[].at
    if have < 5:
        return _MORE
    var p = Int(c[].inbuf.unsafe_ptr()) + c[].at
    var n = _b(p + 1) << 24 | _b(p + 2) << 16 | _b(p + 3) << 8 | _b(p + 4)
    var flag = _b(p)
    if flag > 1:
        _end(c, GRPC_INTERNAL, "a message with a flag gRPC doesn't have")
        return -1
    if n > c[].max_message:
        _end(c, GRPC_RESOURCE_EXHAUSTED, "a message larger than the client takes")
        return -1
    if have < 5 + n:
        return _MORE
    c[].msg_at = c[].at + 5
    c[].msg_len = n
    c[].msg_coded = False
    c[].at += 5 + n
    if flag == 1:
        if c[].recv_enc != _GZIP and c[].recv_enc != _DEFLATE:
            _end(c, GRPC_INTERNAL, "a compressed message, in no coding this client reads")
            return -1
        var status = _decode(c[].recv_enc, p + 5, n, c[].plain, c[].max_message)
        if status != GRPC_OK:
            _end(
                c,
                status,
                "a message larger than the client takes, once decoded"
                if status == GRPC_RESOURCE_EXHAUSTED
                else "a compressed message that doesn't decode",
            )
            return -1
        c[].msg_coded = True
        c[].msg_len = c[].plain.readable()
    return 1


def _msg(c: _CallPtr) -> Span[UInt8, ImmUntrackedOrigin]:
    """The message last received (decoded, if it came coded)."""
    if c[].msg_coded:
        return _span(c[].plain.read_ptr(), c[].msg_len)
    return _span(Int(c[].inbuf.unsafe_ptr()) + c[].msg_at, c[].msg_len)


def _finished(c: _CallPtr):
    """The stream ended: the call's status, from its trailers (or from its
    head, when the response was nothing else)."""
    if len(c[].inbuf) - c[].at > 0:
        _end(c, GRPC_INTERNAL, "the response ended part way through a message")
        return
    var t = h2_trailers(c[].stream)
    var i = t[].find("grpc-status")
    if i < 0:
        t = h2_head(c[].stream)
        i = t[].find("grpc-status")
    if i < 0:
        _end(c, GRPC_UNKNOWN, "the response ended without a status")
        return
    var status = 0
    var digits = t[].value_bytes(i)
    for k in range(len(digits)):
        var d = Int(digits[k]) - 48
        if d < 0 or d > 9 or status > 1000:
            status = GRPC_UNKNOWN
            break
        status = status * 10 + d
    if len(digits) == 0:
        status = GRPC_UNKNOWN
    c[].over = True
    c[].status = status
    c[].message = grpc_message_decode(t[].get("grpc-message"))


@no_inline
def _recv_step(addr: Int, wait: Int) -> Int:
    """`recv`'s turn: `wait` is what the wait for the stream's next piece
    gave (`_FIRST` before any). 1: a message; 0: over, with OK; -1: over,
    with `status`; `_MORE`: wait for more."""
    var c = _call(addr)
    if c[].stream == 0 and not c[].over:
        _end(c, GRPC_INTERNAL, "nothing was sent: a call begins with `send` or `finish`")
    if not c[].over and wait != _FIRST:
        if wait > 0:
            # What has been handed out goes; what is part of a message stays.
            if c[].at == len(c[].inbuf):
                c[].inbuf.clear()
                c[].at = 0
            elif c[].at > 0:
                var rest = List[UInt8](capacity=len(c[].inbuf) - c[].at + h2_piece_len(c[].stream))
                rest.extend(_span(Int(c[].inbuf.unsafe_ptr()) + c[].at, len(c[].inbuf) - c[].at))
                c[].inbuf = rest^
                c[].at = 0
            c[].inbuf.extend(_span(h2_piece(c[].stream), h2_piece_len(c[].stream)))
        elif wait == 0:
            if _check_head(c):
                # (What was in hand is given out first.)
                var last = _take(c)
                if last == 1:
                    return 1
                if last == _MORE:
                    _finished(c)
        else:
            _failed(c, wait)
    if not c[].over and not _check_head(c):
        return -1
    return _take(c)


@no_inline
def _call_stream(addr: Int) -> Int:
    return _call(addr)[].stream


@no_inline
def _call_deadline(addr: Int) -> Int:
    return _call(addr)[].deadline


struct GrpcReply(Movable):
    """A unary call's reply: its message."""

    var data: List[UInt8]

    def __init__(out self, var data: List[UInt8]):
        self.data = data^

    def bytes(ref self) -> type_of(Span(self.data)):
        return Span(self.data)

    def reader(ref self) -> ProtoReader[type_of(Span(self.data)).origin]:
        """A reader over the message (it keeps the reply alive)."""
        return ProtoReader(Span(self.data))


@no_inline
def _unary_begin(shared: Int, path: StringSpan, message: Span[UInt8, _], deadline_ns: Int) -> Int:
    """A unary call begun: its message and the request's end go with its
    head."""
    var addr = _call_new(shared, path, deadline_ns)
    var framed = ByteBuf(len(message) + 5)
    _frame(_call(addr), message, framed)
    _start(_call(addr), framed.read_ptr(), framed.readable(), True)
    _ = framed^
    return addr


@no_inline
def _unary_begin_writer(shared: Int, path: StringSpan, message: ProtoWriter, deadline_ns: Int) -> Int:
    return _unary_begin(shared, path, Span(message.buf), deadline_ns)


@no_inline
def _unary_step(addr: Int, wait: Int) -> Int:
    """Read the reply through to the call's end, keeping its message:
    `_MORE` to wait for the stream's next piece, else done."""
    var c = _call(addr)
    var r = _recv_step(addr, wait)
    while r == 1:
        if c[].has_reply:
            _end(c, GRPC_INTERNAL, "more than one reply to a unary call")
            return -1
        c[].reply = List[UInt8](capacity=c[].msg_len)
        c[].reply.extend(_msg(c))
        c[].has_reply = True
        r = _recv_step(addr, _FIRST)
    return r


@no_inline
def _unary_finish(addr: Int) -> TaskOutcome[GrpcReply]:
    var c = _call(addr)
    var outcome: TaskOutcome[GrpcReply]
    if c[].task_cancelled:
        outcome = TaskOutcome[GrpcReply].cancelled()
    elif c[].status != GRPC_OK:
        outcome = TaskOutcome[GrpcReply].failed(ERR_GRPC + c[].status, c[].message.copy())
    elif not c[].has_reply:
        outcome = TaskOutcome[GrpcReply].failed(ERR_GRPC + GRPC_INTERNAL, "the call ended with OK and no reply")
    else:
        var data = List[UInt8]()
        swap(data, c[].reply)
        outcome = TaskOutcome[GrpcReply].success(GrpcReply(data^))
    _call_free(addr)
    return outcome^


# ------------------------------------------------------------------ the handles


struct GrpcClientCall(Movable):
    """A streaming call (module docs), on the worker that made it. Dropped
    before it is over, it is cancelled."""

    var _c: Int

    def __init__(out self, call: Int):
        self._c = call

    def __deinit__(deinit self):
        _call_free(self._c)

    def metadata(self, name: StringSpan, value: StringSpan) -> Bool:
        """A field to send with the call's head (`-bin` names carry
        base64, as gRPC has it). Before the first `send` or `finish`.
        False, and nothing added, for a name that isn't the caller's to
        set (one beginning `:` or `grpc-`, or a field HTTP/2 and gRPC use
        themselves: `te`, `content-type`, `host`...), for a name or value
        with bytes a field can't hold, or once the call has begun."""
        var c = _call(self._c)
        if c[].stream != 0 or c[].over or not _metadata_ok(name, value):
            return False
        c[].extra.add(name, value)
        return True

    def compress(self, encoding: StringSpan):
        """How this call's messages are sent, whatever the channel's
        `compress` says: "gzip", "deflate", or "identity" for as they are.
        Before the first `send` or `finish`."""
        var c = _call(self._c)
        if c[].stream != 0 or c[].over:
            return
        var enc = _encoding_named(encoding)
        if enc != _UNKNOWN:
            c[].send_enc = enc

    @always_inline
    __async def send(self, message: ProtoWriter) -> Int:
        """Send a message: 0 once it has gone into frames (a server slow
        to read holds this back), or -1 if no more can be sent: the call
        is over, or the server has answered already (`recv` tells)."""
        _send_writer(self._c, message)
        var wait = __await H2Wait(_call_stream(self._c), H2_SENT, _call_deadline(self._c))
        return _sent(self._c, wait)

    @always_inline
    __async def send_bytes(self, message: Span[UInt8, _]) -> Int:
        _send_begin(self._c, message)
        var wait = __await H2Wait(_call_stream(self._c), H2_SENT, _call_deadline(self._c))
        return _sent(self._c, wait)

    def finish(self):
        """No more messages of ours: the server's handler sees the end of
        its input."""
        _finish(self._c)

    @always_inline
    __async def recv(self) -> Int:
        """The server's next message: 1 (`message()`, `reader()`, until the
        next `recv`), 0 once the call is over with OK, -1 once it is over
        with another `status()`."""
        var r = _recv_step(self._c, _FIRST)
        while r == _MORE:
            var wait = __await H2Wait(_call_stream(self._c), H2_NEXT, _call_deadline(self._c))
            r = _recv_step(self._c, wait)
        return r

    def message(self) -> Span[UInt8, ImmUntrackedOrigin]:
        """The message `recv` gave: valid until the next `recv`."""
        return _msg(_call(self._c))

    def reader(self) -> ProtoReader[ImmUntrackedOrigin]:
        return ProtoReader(self.message())

    def is_over(self) -> Bool:
        return _call(self._c)[].over

    def status(self) -> Int:
        """The call's status, once it is over (GRPC_OK before)."""
        return _call(self._c)[].status

    def status_message(self) -> String:
        return _call(self._c)[].message.copy()

    def header(self, name: StringSpan) -> String:
        """A field of the response's head (the server's initial metadata),
        or "": there once a message or the end has come."""
        var c = _call(self._c)
        if c[].stream == 0:
            return String()
        return String(h2_head(c[].stream)[].get(name))

    def trailer(self, name: StringSpan) -> String:
        """A field of the response's trailers (the server's trailing
        metadata), or "": there once the call is over."""
        var c = _call(self._c)
        if c[].stream == 0:
            return String()
        return String(h2_trailers(c[].stream)[].get(name))

    def cancel(self):
        """Give the call up now (CANCELLED)."""
        _end(_call(self._c), GRPC_CANCELLED, "the call was cancelled")


struct GrpcChannel(ImplicitlyCopyable):
    """A gRPC server's handle (module docs): each worker that calls through
    it has its own connections."""

    var _shared: Int

    def __init__(out self, config: GrpcChannelConfig) raises:
        var u = URL(config.url)
        if u.target != "/":
            raise Error("grpc: the channel's URL is an origin, with no path")
        var send_enc = _encoding_named(config.compress)
        if send_enc == _UNKNOWN:
            raise Error("grpc: `compress` is \"gzip\", \"deflate\" or \"\"")
        var identity = TlsIdentity()
        if config.cert_file.byte_length() > 0 or config.key_file.byte_length() > 0:
            if config.cert_file.byte_length() == 0 or config.key_file.byte_length() == 0:
                raise Error("grpc: cert_file and key_file go together")
            identity = TlsIdentity.from_files(config.cert_file, config.key_file)
        var key: pthread_key_t = 0
        if external_call["pthread_key_create", c_int](Pointer(to=key), 0) != 0:
            raise Error("grpc: no thread-specific key left")
        var trust = TrustStore(config.ca_file) if u.secure else TrustStore(unloaded=True)
        var origin = H2Origin(u.host, u.port, u.secure, trust.store, identity.addr)
        origin.verify = config.verify
        origin.connect_timeout_ms = config.connect_timeout_ms
        origin.max_conns = max(config.max_conns, 1)
        var p = unsafe_alloc[_Shared](1)
        p.unsafe_write(
            _Shared(
                key,
                origin^,
                String("https") if u.secure else String("http"),
                u.authority.copy(),
                config.max_message,
                send_enc,
                trust,
                identity,
            )
        )
        self._shared = Int(p)

    def __init__(out self, url: StringSpan) raises:
        self = GrpcChannel(GrpcChannelConfig(url))

    def __init__(out self, *, copy: Self):
        self._shared = copy._shared
        _hold(self._shared)

    def __deinit__(deinit self):
        _release_shared(self._shared)

    def close(self):
        """Close this worker's connections now, with the calls on them
        (UNAVAILABLE); calls made here later fail the same way."""
        var ex = current_executor()
        if Int(ex) == 0:
            return
        var slot = _slot(self._shared)
        if slot == 0:
            _set_slot(self._shared, _GONE)
            return
        if slot == _GONE or _worker(slot)[].executor != Int(ex):
            return
        _worker(slot)[].closed = True
        if _worker(slot)[].watcher.rec != 0:
            raw_cancel(_worker(slot)[].watcher)

    def call(self, path: StringSpan, deadline_ns: Int = -1) -> GrpcClientCall:
        """A call to `path` (`/package.Service/Method`), not yet begun:
        `metadata`, then `send` or `finish` begins it. `deadline_ns` is
        absolute, on the executor's clock (-1: none)."""
        return GrpcClientCall(_call_new(self._shared, path, deadline_ns))

    @always_inline
    __async def unary(self, path: StringSpan, message: ProtoWriter, deadline_ns: Int = -1) -> TaskOutcome[GrpcReply]:
        """A unary call: `message` there, the reply's back; or the failure
        the call's status is (`grpc_status(outcome.error.code)`)."""
        var c = _unary_begin_writer(self._shared, path, message, deadline_ns)
        var r = _unary_step(c, _FIRST)
        while r == _MORE:
            var wait = __await H2Wait(_call_stream(c), H2_NEXT, _call_deadline(c))
            r = _unary_step(c, wait)
        return _unary_finish(c)

    @always_inline
    __async def unary_bytes(self, path: StringSpan, message: Span[UInt8, _], deadline_ns: Int = -1) -> TaskOutcome[GrpcReply]:
        """`unary`, with the message's bytes as they are."""
        var c = _unary_begin(self._shared, path, message, deadline_ns)
        var r = _unary_step(c, _FIRST)
        while r == _MORE:
            var wait = __await H2Wait(_call_stream(c), H2_NEXT, _call_deadline(c))
            r = _unary_step(c, wait)
        return _unary_finish(c)
