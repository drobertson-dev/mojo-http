"""gRPC over mojo_http's HTTP/2 (and HTTP/3) server: unary calls
(`GrpcCall`) and streaming ones (`GrpcStream`), the request's messages
unframed, the replies framed, `grpc-status` in the trailers ("gRPC over
HTTP2", grpc/grpc's PROTOCOL-HTTP2.md).

    def get_sum(req: Request, res: Response):
        var call = GrpcCall(req, res)
        if not call.ok():
            return                        # refused: the answer is set
        var r = call.reader()
        ...
        var w = ProtoWriter()
        w.int32(1, a + b)
        call.reply(w)                     # or call.fail(GRPC_INVALID_ARGUMENT, "...")

    router.post("/benchmark.BenchmarkService/GetSum", get_sum)

A route per method: the path is `/package.Service/Method`. A method that
isn't routed gets HTTP 404, which clients read as UNIMPLEMENTED. The
handler here is synchronous, its body read before it runs; an
`__async def` one awaits `req.read_body()` first, then does the same.

The request must say `application/grpc` (else HTTP 415) and hold one
message, at most `MAX_MESSAGE` bytes, compressed or not (`grpc-encoding`
gzip or deflate, which this server decodes, and says it takes to a client
whose request has `grpc-encoding` or `grpc-accept-encoding`). Replies
are compressed as the request was, if the client takes that encoding back
(`grpc-accept-encoding`, or none said), as grpc-go's servers answer; a
handler can ask for one the client lists (`compress_replies("gzip")`), or
for none (`compress_replies("identity")`). A reply message under
`COMPRESS_MIN` bytes, or one that codes no smaller, goes as it is (its
flag 0). A failure is "Trailers-Only": the status in the response's
fields, no body.

`grpc-timeout` is the call's deadline (`deadline_ns`). In an async
handler it is kept for the handler: when it passes, the call is answered
DEADLINE_EXCEEDED there and then (in the trailers, after whatever a
stream had sent) and the handler's task is cancelled, so whatever it was
waiting on returns and it unwinds; what it replies after that is dropped.
Until then the request's context carries the deadline
(`req.context().deadline_ns()`), which ends its sleeps and caps the
outbound calls made through it; give it to the waits that take one (a
query, a mailbox). A synchronous handler can't be stopped: its reply
after the deadline is DEADLINE_EXCEEDED.

Streaming calls (server, client and bidirectional) are `__async def`
handlers with a `GrpcStream`:

    __async def sums(req: Request, res: Response) -> Int:
        var call = GrpcStream(req, res)
        if not call.ok():
            return 0
        while True:
            var got = __await call.recv()   # 1: a message, 0: no more, < 0: over
            if got != 1:
                break
            ...                             # call.reader()
            if __await call.send(w) != 0:
                return 1                    # the client went away
        call.finish()                       # or call.fail(code, "...")
        return 0
"""

from std.memory import alloc, dealloc, Layout, ThinAllocation, unsafe_memcpy

from mojo_http.compress.gzip import Gunzip
from mojo_http.compress.inflate import INFLATE_OK, INFLATE_TOO_LARGE, Inflater
from mojo_http.http.ascii import same_ascii
from mojo_http.http.buffer import ByteBuf
from mojo_http.http.compress import code_message
from mojo_http.http.server import (
    Request,
    Response,
    _body_step,
    _ctl,
)
from mojo_http.http.handles import ERR_TOO_LARGE, StreamSend, _live
from mojo_http.runtime._coro import suspend_into
from mojo_http.runtime.executor import RawTask, current_executor, raw_cancel, spawn
from mojo_http.runtime.io import IO_PENDING
from mojo_http.runtime.io_wait import io_budget_yield, io_slot
from mojo_http.runtime.ops import sleep_until
from mojo_http.runtime.task import rec_at

from mojo_http.platform.clock import deadline_after, scaled
from .proto import ProtoReader, ProtoWriter

comptime GRPC_OK = 0
comptime GRPC_CANCELLED = 1
comptime GRPC_UNKNOWN = 2
comptime GRPC_INVALID_ARGUMENT = 3
comptime GRPC_DEADLINE_EXCEEDED = 4
comptime GRPC_NOT_FOUND = 5
comptime GRPC_ALREADY_EXISTS = 6
comptime GRPC_PERMISSION_DENIED = 7
comptime GRPC_RESOURCE_EXHAUSTED = 8
comptime GRPC_FAILED_PRECONDITION = 9
comptime GRPC_ABORTED = 10
comptime GRPC_OUT_OF_RANGE = 11
comptime GRPC_UNIMPLEMENTED = 12
comptime GRPC_INTERNAL = 13
comptime GRPC_UNAVAILABLE = 14
comptime GRPC_DATA_LOSS = 15
comptime GRPC_UNAUTHENTICATED = 16

comptime MAX_MESSAGE = 4 * 1024 * 1024
"""gRPC's usual receive limit."""
comptime ACCEPT_ENCODING = "identity,deflate,gzip"
"""What this server decodes (`grpc-accept-encoding`)."""

comptime COMPRESS_MIN = 64
"""Reply messages shorter than this go uncompressed."""

comptime _IDENTITY = 0
comptime _GZIP = 1
comptime _DEFLATE = 2
comptime _UNKNOWN = 3


def _encoding(e: StringSpan) -> Int:
    if e.byte_length() == 0 or e == "identity":
        return _IDENTITY
    if e == "gzip":
        return _GZIP
    if e == "deflate":
        return _DEFLATE
    return _UNKNOWN


def _accepts(a: StringSpan, encoding: Int) -> Bool:
    """The client takes replies in `encoding` (its grpc-accept-encoding
    lists it)."""
    var name = "gzip" if encoding == _GZIP else "deflate"
    var p = Int(a.unsafe_ptr())
    var n = a.byte_length()
    var i = 0
    while i < n:
        while i < n and (_b(p + i) == 32 or _b(p + i) == 44):
            i += 1
        var j = i
        while j < n and _b(p + j) != 44 and _b(p + j) != 32:
            j += 1
        if j - i == name.byte_length() and a[byte = i : j] == name:
            return True
        i = j
    return False


def _pick(req: Request, name: StringSpan) -> Int:
    """`compress_replies`' choice: gzip or deflate if the client lists it,
    else identity."""
    if name == "gzip" and _accepts(req.header("grpc-accept-encoding"), _GZIP):
        return _GZIP
    if name == "deflate" and _accepts(req.header("grpc-accept-encoding"), _DEFLATE):
        return _DEFLATE
    return _IDENTITY


@always_inline
def _plain_prefix(n: Int) -> Array[UInt8, 5]:
    """No compression, then a four-byte length in network order."""
    return [
        0,
        UInt8((n >> 24) & 0xFF),
        UInt8((n >> 16) & 0xFF),
        UInt8((n >> 8) & 0xFF),
        UInt8(n & 0xFF),
    ]


def _frame(req: Request, encoding: Int, m: Int, n: Int, mut out: ByteBuf):
    """A reply message's gRPC framing, after what `out` holds: compressed
    (flag 1) if the reply encoding is on, the message long enough, and its
    coding smaller; else as it is."""
    var at = out.readable()
    if encoding != _IDENTITY and n >= COMPRESS_MIN:
        out.append_byte(1)
        for _ in range(4):
            out.append_byte(0)  # the length, once known
        if code_message(req, encoding == _DEFLATE, m, n, out):
            var coded = out.readable() - at - 5
            if coded < n:
                var p = out.read_ptr() + at
                Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p + 1)[] = UInt8((coded >> 24) & 0xFF)
                Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p + 2)[] = UInt8((coded >> 16) & 0xFF)
                Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p + 3)[] = UInt8((coded >> 8) & 0xFF)
                Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p + 4)[] = UInt8(coded & 0xFF)
                return
        out.end = out.start + at  # no smaller (or no coder): as it is
    var prefix = _plain_prefix(n)
    out.append(Int(prefix.unsafe_ptr()), 5)
    _ = prefix^
    out.append(m, n)


def grpc_timeout_ns(v: StringSpan) -> Int:
    """A `grpc-timeout` value (1-8 digits, then H, M, S, m, u or n) in
    nanoseconds; 0 if there is none or it's malformed (no deadline)."""
    var b = v.as_bytes()
    var n = len(b)
    if n < 2 or n > 9:
        return 0
    var value = 0
    for i in range(n - 1):
        var c = Int(b[i])
        if c < 48 or c > 57:
            return 0
        value = value * 10 + (c - 48)
    var unit = Int(b[n - 1])
    if unit == 72:  # H
        return scaled(value, 3600 * 1_000_000_000)
    if unit == 77:  # M
        return scaled(value, 60 * 1_000_000_000)
    if unit == 83:  # S
        return value * 1_000_000_000
    if unit == 109:  # m
        return value * 1_000_000
    if unit == 117:  # u
        return value * 1_000
    if unit == 110:  # n
        return value
    return 0


@always_inline
def _named(name: StringSpan, lower: StaticString) -> Bool:
    var n = name.byte_length()
    return n == lower.byte_length() and same_ascii[True](name.unsafe_ptr(), lower.unsafe_ptr(), n)


struct _CallHead(Movable):
    """Read the call's metadata in one pass. Use the first field with
    each name, including an empty one, as Request.header does."""

    var grpc: Bool
    var timeout_ns: Int
    var encoding: Int
    var reply_encoding: Int
    var mentions_coding: Bool

    def __init__(out self, req: Request):
        var content = -1
        var timeout = -1
        var encoding = -1
        var accepted = -1
        for i in range(req.header_count()):
            var name = req.header_name(i)
            if content < 0 and _named(name, "content-type"):
                content = i
            elif timeout < 0 and _named(name, "grpc-timeout"):
                timeout = i
            elif encoding < 0 and _named(name, "grpc-encoding"):
                encoding = i
            elif accepted < 0 and _named(name, "grpc-accept-encoding"):
                accepted = i
        self.grpc = content >= 0 and req.header_value(content).startswith("application/grpc")
        self.timeout_ns = grpc_timeout_ns(req.header_value(timeout)) if timeout >= 0 else 0
        self.mentions_coding = encoding >= 0 or accepted >= 0
        self.encoding = _encoding(req.header_value(encoding)) if encoding >= 0 else _IDENTITY
        self.reply_encoding = _IDENTITY
        if self.encoding == _GZIP or self.encoding == _DEFLATE:
            # As for grpc-go, reply with the request's encoding if the
            # client takes it back or lists nothing.
            if accepted < 0:
                self.reply_encoding = self.encoding
            else:
                var names = req.header_value(accepted)
                if names.byte_length() == 0 or _accepts(names, self.encoding):
                    self.reply_encoding = self.encoding

    def deadline(self, req: Request) -> Int:
        """The worker's monotonic deadline, or 0 for none."""
        return deadline_after(req.context().now_ns(), self.timeout_ns) if self.timeout_ns > 0 else 0


# --------------------------------------------------------------------------
# A call's deadline, kept for an async handler
# --------------------------------------------------------------------------


struct _Watch(Movable):
    """A call with a deadline, in an async handler: its handler's task, and
    the task that waits for the deadline. Held by both."""

    var handler: RawTask
    var watcher: RawTask
    var h: Int
    var g: Int
    """The request's handles."""
    var deadline: Int
    var stream: Int
    """A streaming call's state (0: a unary call)."""
    var answered: Bool
    """The handler has answered (a unary call's reply or failure)."""
    var fired: Bool
    """The deadline passed first: the call is answered DEADLINE_EXCEEDED."""
    var stopped: Bool
    """The call is over (its object was dropped)."""
    var refs: Int

    def __init__(out self, h: Int, g: Int, deadline: Int, stream: Int):
        self.handler = RawTask(0, 0)
        self.watcher = RawTask(0, 0)
        self.h = h
        self.g = g
        self.deadline = deadline
        self.stream = stream
        self.answered = False
        self.fired = False
        self.stopped = False
        self.refs = 2


comptime _WatchPtr = Pointer[_Watch, MutUntrackedOrigin]


def _watch_release(addr: Int):
    var w = _WatchPtr(unsafe_from_address=addr)
    w[].refs -= 1
    if w[].refs == 0:
        w.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=w).unsafe_with_layout(Layout[_Watch].single()))


@no_inline
def _watch_start(req: Request, res: Response, deadline: Int, stream: Int) -> Int:
    """Keep the call's deadline, if it has one and its handler is a task
    that can be stopped: the watch's address, or 0."""
    if deadline == 0 or not res.in_task():
        return 0
    var ex = current_executor()
    if Int(ex) == 0:
        return 0
    var mem = alloc(Layout[_Watch].single())
    mem.unsafe_ptr().unsafe_write(_Watch(req._h, req._g, deadline, stream))
    var addr = Int(mem^.unsafe_leak())
    var w = _WatchPtr(unsafe_from_address=addr)
    w[].handler = RawTask(ex[].current, rec_at(ex[].current)[].gen)
    # The request's context ends its waits there too, and says so.
    _ctl(req._h)[].deadline = deadline
    var task = spawn(_watch(addr))
    w[].watcher = RawTask(task.rec, task.gen)
    task^.detach()
    return addr


@no_inline
def _watch_deadline(addr: Int) -> Int:
    return _WatchPtr(unsafe_from_address=addr)[].deadline


@no_inline
def _watch_fire(addr: Int, code: Int):
    """The wait is over. At the deadline, with the call still open and
    unanswered: answer DEADLINE_EXCEEDED, and stop the handler."""
    var w = _WatchPtr(unsafe_from_address=addr)
    if code == 0 and not w[].stopped and not w[].answered and _live(w[].h, w[].g) != 0:
        var res = Response(w[].h, w[].g)
        var open = True
        if w[].stream != 0:
            var st = _StatePtr(unsafe_from_address=w[].stream)
            open = not st[].done
            if open:
                st[].done = True
                res.trailer("grpc-status", "4")
                res.trailer("grpc-message", "the call's deadline passed")
        else:
            res.reset()
            res.header("Content-Type", "application/grpc")
            res.header("grpc-status", "4")
            res.header("grpc-message", "the call's deadline passed")
        if open:
            w[].fired = True
            res.settle()
            raw_cancel(w[].handler)
    _watch_release(addr)


__async def _watch(addr: Int) -> Int:
    var st = __await sleep_until(_watch_deadline(addr))
    _watch_fire(addr, st.code)
    return 0


def _watch_stop(addr: Int):
    """The call is over: the wait for its deadline is too."""
    if addr == 0:
        return
    var w = _WatchPtr(unsafe_from_address=addr)
    w[].stopped = True
    if not w[].fired:
        raw_cancel(w[].watcher)
    if _live(w[].h, w[].g) != 0:
        _ctl(w[].h)[].deadline = 0
    _watch_release(addr)


def _watch_fired(addr: Int) -> Bool:
    return addr != 0 and _WatchPtr(unsafe_from_address=addr)[].fired


def _watch_answered(addr: Int):
    if addr != 0:
        _WatchPtr(unsafe_from_address=addr)[].answered = True


def _adler32(p: Int, n: Int) -> UInt32:
    var a: UInt32 = 1
    var b: UInt32 = 0
    var i = 0
    while i < n:
        var stop = min(n, i + 5552)  # no overflow before the modulo (zlib's NMAX)
        while i < stop:
            a += UInt32(_b(p + i))
            b += a
            i += 1
        a %= 65521
        b %= 65521
    return (b << 16) | a


def _decode(encoding: Int, src: Int, n: Int, mut out: ByteBuf, limit: Int = MAX_MESSAGE) -> Int:
    """A compressed message (`grpc-encoding` gzip, or deflate: zlib's
    format) decoded into `out`: GRPC_OK, RESOURCE_EXHAUSTED past
    `limit`, INTERNAL if it doesn't decode."""
    out.clear()
    if encoding == _GZIP:
        var g = Gunzip()  # not `Gzip()`: its encoder's tables cost 50 us a message to make
        var err = g.decompress(src, n, out, limit)
        if err == INFLATE_TOO_LARGE:
            return GRPC_RESOURCE_EXHAUSTED
        return GRPC_OK if err == INFLATE_OK else GRPC_INTERNAL
    # zlib (RFC 1950): CMF and FLG, the deflate stream, its Adler-32.
    if n < 6:
        return GRPC_INTERNAL
    var cmf = _b(src)
    var flg = _b(src + 1)
    if (cmf & 15) != 8 or (cmf >> 4) > 7 or (cmf * 256 + flg) % 31 != 0 or (flg & 0x20) != 0:
        return GRPC_INTERNAL
    var inf = Inflater()
    var used = 0
    var err = inf.inflate(src + 2, n - 6, out, limit, used)
    if err == INFLATE_TOO_LARGE:
        return GRPC_RESOURCE_EXHAUSTED
    if err != INFLATE_OK or used != n - 6:
        return GRPC_INTERNAL
    var want = (UInt32(_b(src + n - 4)) << 24) | (UInt32(_b(src + n - 3)) << 16) | (UInt32(_b(src + n - 2)) << 8) | UInt32(_b(src + n - 1))
    return GRPC_OK if _adler32(out.read_ptr(), out.readable()) == want else GRPC_INTERNAL


@always_inline
def _b(p: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)[])


def grpc_body_failed(res: Response, code: Int) -> Int:
    """An async unary handler's `req.read_body()` failed with `code`: the
    handler's return. A body past the server's `max_body` is the call's
    failure (RESOURCE_EXHAUSTED, and 0); anything else is the client's
    going (1)."""
    if code != ERR_TOO_LARGE:
        return 1
    res.header("Content-Type", "application/grpc")
    res.header("grpc-status", String(GRPC_RESOURCE_EXHAUSTED))
    res.header("grpc-message", "the message is larger than the server takes")
    return 0


def grpc_message_text(s: StringSpan) -> String:
    """`grpc-message`'s encoding: bytes outside printable ASCII, and `%`,
    as %XX."""
    var b = s.as_bytes()
    var digits = "0123456789ABCDEF".as_bytes()
    var out = List[UInt8](capacity=len(b))
    for i in range(len(b)):
        var c = b[i]
        if c >= 0x20 and c <= 0x7E and c != 0x25:
            out.append(c)
        else:
            out.append(0x25)
            out.append(digits[Int(c >> 4)])
            out.append(digits[Int(c & 15)])
    return String(unsafe_from_utf8=Span(out))


struct GrpcCall:
    """One unary call: its request message, then its answer."""

    var req: Request
    var res: Response
    var _start: Int
    """The message's offset in the body, or -1 if the call was refused."""
    var _len: Int
    var _done: Bool
    var _plain: ByteBuf
    """A compressed message, decoded (`_coded`)."""
    var _coded: Bool
    var _deadline: Int
    var _reply_enc: Int
    var _mentions_coding: Bool
    var _watch: Int
    """The deadline's watch (an async handler's call with a deadline), or 0."""

    def __init__(out self, req: Request, res: Response):
        self.req = req
        self.res = res
        self._watch = 0
        self._start = -1
        self._len = 0
        self._done = False
        self._plain = ByteBuf(0)
        self._coded = False
        var head = _CallHead(req)
        self._deadline = head.deadline(req)
        self._reply_enc = head.reply_encoding
        self._mentions_coding = head.mentions_coding
        if not head.grpc:
            res.status(415)
            res.header("Content-Type", "text/plain")
            res.text("gRPC wants content-type application/grpc\n")
            self._done = True
            return
        var body = req.body_bytes()
        if len(body) < 5:
            self.fail(GRPC_INTERNAL, "the request has no message")
            return
        var p = Int(body.unsafe_ptr())
        var flag = _b(p)
        var n = (_b(p + 1) << 24) | (_b(p + 2) << 16) | (_b(p + 3) << 8) | _b(p + 4)
        if flag > 1:
            self.fail(GRPC_INTERNAL, "a message flag other than 0 or 1")
            return
        if n > MAX_MESSAGE:
            self.fail(GRPC_RESOURCE_EXHAUSTED, "the message is larger than the server takes")
            return
        if len(body) != 5 + n:
            self.fail(GRPC_INTERNAL, "a unary call takes exactly one whole message")
            return
        if flag == 1:
            var enc = head.encoding
            if enc == _IDENTITY:
                self.fail(GRPC_INTERNAL, "a compressed message without a grpc-encoding")
                return
            if enc == _UNKNOWN:
                self.fail(GRPC_UNIMPLEMENTED, "grpc-encoding not taken (identity, deflate, gzip)")
                return
            var code = _decode(enc, p + 5, n, self._plain)
            if code != GRPC_OK:
                self.fail(code, "the compressed message doesn't decode" if code == GRPC_INTERNAL else "the message is larger than the server takes")
                return
            self._coded = True
        self._start = 5
        self._len = n
        self._watch = _watch_start(req, res, self._deadline, 0)

    def __deinit__(deinit self):
        _watch_stop(self._watch)

    def ok(self) -> Bool:
        """Whether the request holds a message to answer (and, in an async
        handler, its deadline hasn't already answered for it)."""
        return self._start >= 0 and not self._done and not _watch_fired(self._watch)

    def message(self) -> Span[UInt8, ImmUntrackedOrigin]:
        """The request message's bytes, decoded if they came compressed
        (empty if refused)."""
        if self._coded:
            return Span[UInt8, ImmUntrackedOrigin](
                unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=self._plain.read_ptr()),
                length=self._plain.readable(),
            )
        var body = self.req.body_bytes()
        var at = max(self._start, 0)
        return Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(body.unsafe_ptr()) + at),
            length=self._len,
        )

    def reader(self) -> ProtoReader[ImmUntrackedOrigin]:
        return ProtoReader(self.message())

    def metadata(self, name: StringSpan) -> StringSpan[ImmUntrackedOrigin]:
        """A request field (custom metadata: lowercase names, `-bin` ones
        base64), or ""."""
        return self.req.header(name)

    def deadline_ns(self) -> Int:
        """The call's deadline (`grpc-timeout`) on the worker's clock
        (`req.context().now_ns()`), or 0 for none."""
        return self._deadline

    def expired(self) -> Bool:
        return self._deadline != 0 and self.req.context().now_ns() >= self._deadline

    def compress_replies(mut self, encoding: StringSpan):
        """Compress the reply with "gzip" or "deflate" if the client lists
        it in grpc-accept-encoding (else it goes as it is); "identity" for
        none, whatever the request was."""
        self._reply_enc = _pick(self.req, encoding)

    def _head(self):
        self.res.header("Content-Type", "application/grpc")
        if self._mentions_coding:
            self.res.header("grpc-accept-encoding", ACCEPT_ENCODING)
        if self._reply_enc == _GZIP:
            self.res.header("grpc-encoding", "gzip")
        elif self._reply_enc == _DEFLATE:
            self.res.header("grpc-encoding", "deflate")

    def reply(mut self, m: ProtoWriter):
        """Answer with `m` and status OK."""
        self.reply_bytes(Span(m.buf))

    def reply_bytes(mut self, m: Span[UInt8, _]):
        """Answer with an already encoded message and status OK."""
        if self._done or _watch_fired(self._watch):
            return
        if self.expired():
            self.fail(GRPC_DEADLINE_EXCEEDED, "the call's deadline passed")
            return
        self._done = True
        _watch_answered(self._watch)
        var n = len(m)
        self._head()
        if self._reply_enc == _IDENTITY or n < COMPRESS_MIN:
            var prefix = _plain_prefix(n)
            self.res.write_bytes(Span(prefix))
            self.res.write_bytes(m)
        else:
            var out = ByteBuf(n // 2 + 64)
            _frame(self.req, self._reply_enc, Int(m.unsafe_ptr()), n, out)
            self.res.write_bytes(Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=out.read_ptr()), length=out.readable()))
            _ = out^
        self.res.trailer("grpc-status", "0")

    def fail(mut self, code: Int, message: StringSpan = ""):
        """Answer with an error status (Trailers-Only: no message)."""
        if self._done or _watch_fired(self._watch):
            return
        self._done = True
        _watch_answered(self._watch)
        self._head()
        self.res.header("grpc-status", String(code))
        if message.byte_length() > 0:
            self.res.header("grpc-message", grpc_message_text(message))


# --------------------------------------------------------------------------
# Streaming calls
# --------------------------------------------------------------------------


struct _StreamState(Movable):
    var inbox: ByteBuf
    """Request bytes read, not yet a whole message."""
    var msg: ByteBuf
    """The message `recv` gave last."""
    var out: ByteBuf
    """A reply being framed."""
    var ended: Bool
    """The request's body is over."""
    var reading: Bool
    """A body read waits (the next step resumes it)."""
    var encoding: Int
    var deadline: Int
    var done: Bool
    """finish or fail was called."""
    var reply_enc: Int
    var head_said: Bool
    """grpc-encoding is in the response's fields (at the first send)."""
    var watch: Int
    """The deadline's watch, or 0."""

    def __init__(out self, encoding: Int, deadline: Int, reply_enc: Int):
        self.watch = 0
        self.inbox = ByteBuf(1024)
        self.msg = ByteBuf(256)
        self.out = ByteBuf(256)
        self.ended = False
        self.reading = False
        self.encoding = encoding
        self.deadline = deadline
        self.done = False
        self.reply_enc = reply_enc
        self.head_said = False


comptime _StatePtr = Pointer[_StreamState, MutUntrackedOrigin]


struct GrpcStream(Movable):
    """A streaming call (server, client or bidirectional), in an async
    handler: `recv` the client's messages as they come, `send` replies as
    they're made, then `finish` (OK) or `fail`. The status goes in the
    trailers, after whatever was sent. Its state is on the heap, so a
    handler's frame holds only the handles across its awaits."""

    var req: Request
    var res: Response
    var _st: Int

    def __init__(out self, req: Request, res: Response):
        self.req = req
        self.res = res
        self._st = 0
        var head = _CallHead(req)
        if not head.grpc:
            res.status(415)
            res.header("Content-Type", "text/plain")
            res.text("gRPC wants content-type application/grpc\n")
            return
        var mem = alloc(Layout[_StreamState].single())
        mem.unsafe_ptr().unsafe_write(_StreamState(head.encoding, head.deadline(req), head.reply_encoding))
        self._st = Int(mem^.unsafe_leak())
        res.header("Content-Type", "application/grpc")
        if head.mentions_coding:
            res.header("grpc-accept-encoding", ACCEPT_ENCODING)
        var st = _StatePtr(unsafe_from_address=self._st)
        st[].watch = _watch_start(req, res, st[].deadline, self._st)

    def __deinit__(deinit self):
        if self._st != 0:
            var p = _StatePtr(unsafe_from_address=self._st)
            _watch_stop(p[].watch)
            p.unsafe_deinit_pointee()
            dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_StreamState].single()))

    def ok(self) -> Bool:
        """Whether the call goes on (it was refused: HTTP 415, answered)."""
        return self._st != 0 and not _StatePtr(unsafe_from_address=self._st)[].done

    def recv(self) -> GrpcRecv:
        """Awaitable: 1 when the client's next message is in (`message`,
        `reader`), 0 when it has sent its last, or a negative error: the
        client went away or reset the call (an `ERR_` code), or its
        messages were malformed, too large or undecodable (then the call
        has failed already, with INTERNAL, RESOURCE_EXHAUSTED or
        UNIMPLEMENTED). A message that is already in counts against the
        task's budget like any operation that doesn't wait: after 128 in
        one turn the worker's other tasks run first."""
        return GrpcRecv(self.req._h, self.req._g, self._st, Int(Pointer(to=self.res)))

    def message(self) -> Span[UInt8, ImmUntrackedOrigin]:
        """The message the last `recv` gave (valid until the next one)."""
        if self._st == 0:
            return Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int("".ptr())), length=0)
        var st = _StatePtr(unsafe_from_address=self._st)
        return Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=st[].msg.read_ptr()),
            length=st[].msg.readable(),
        )

    def reader(self) -> ProtoReader[ImmUntrackedOrigin]:
        return ProtoReader(self.message())

    def metadata(self, name: StringSpan) -> StringSpan[ImmUntrackedOrigin]:
        return self.req.header(name)

    def deadline_ns(self) -> Int:
        """As `GrpcCall.deadline_ns`."""
        return _StatePtr(unsafe_from_address=self._st)[].deadline if self._st != 0 else 0

    def expired(self) -> Bool:
        var d = self.deadline_ns()
        return d != 0 and self.req.context().now_ns() >= d

    def send(self, m: ProtoWriter) -> StreamSend:
        """Awaitable: a reply message, framed and sent (0, or an error: the
        client went away). The first one sends the head."""
        return self.send_bytes(Span(m.buf))

    def compress_replies(self, encoding: StringSpan):
        """As `GrpcCall.compress_replies`; before the first `send`."""
        if self._st != 0:
            var st = _StatePtr(unsafe_from_address=self._st)
            if not st[].head_said:
                st[].reply_enc = _pick(self.req, encoding)

    def send_bytes(self, m: Span[UInt8, _]) -> StreamSend:
        var st = _StatePtr(unsafe_from_address=self._st)
        if st[].done:
            # The call is over (its deadline answered for it): nothing more goes.
            return self.res.send_bytes(st[].out.read_ptr(), 0)
        var n = len(m)
        if not st[].head_said:
            st[].head_said = True
            if st[].reply_enc == _GZIP:
                self.res.header("grpc-encoding", "gzip")
            elif st[].reply_enc == _DEFLATE:
                self.res.header("grpc-encoding", "deflate")
        st[].out.clear()
        _frame(self.req, st[].reply_enc, Int(m.unsafe_ptr()), n, st[].out)
        # StreamSend copies the bytes when it's made: `out` is free after.
        return self.res.send_bytes(st[].out.read_ptr(), st[].out.readable())

    def finish(self):
        """The call is done: status OK (DEADLINE_EXCEEDED past its
        deadline), in the trailers."""
        if self.expired():
            self.fail(GRPC_DEADLINE_EXCEEDED, "the call's deadline passed")
            return
        if not self.ok():
            return
        _StatePtr(unsafe_from_address=self._st)[].done = True
        self.res.trailer("grpc-status", "0")

    def fail(self, code: Int, message: StringSpan = ""):
        """The call fails with `code` (and a message), in the trailers."""
        if not self.ok():
            return
        _StatePtr(unsafe_from_address=self._st)[].done = True
        self.res.trailer("grpc-status", String(code))
        if message.byte_length() > 0:
            self.res.trailer("grpc-message", grpc_message_text(message))


struct GrpcRecv:
    var h: Int
    var g: Int
    var st: Int
    var res: Int

    def __init__(out self, h: Int, g: Int, st: Int, res: Int):
        self.h = h
        self.g = g
        self.st = st
        self.res = res

    @always_inline
    def __await__(self) -> Int:
        # A message that is already in still counts against the task's
        # budget: a client's burst of small messages is read with the
        # worker's other tasks getting their turns.
        if io_budget_yield(_ctl(self.h)[].ex):
            suspend_into(io_slot(_ctl(self.h)[].ex))
        var code = _recv_step(self.h, self.g, self.st, self.res, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_ctl(self.h)[].ex))
            code = _recv_step(self.h, self.g, self.st, self.res, True)
        return code


comptime _RECV_FAILED = -100
"""`recv`'s answer when the messages were wrong: the call has failed."""


@no_inline
def _recv_step(h: Int, g: Int, st_addr: Int, res_addr: Int, resumed: Bool) -> Int:
    """`GrpcStream.recv`'s step: a whole message out of what's been read,
    else read more (IO_PENDING to wait)."""
    if st_addr == 0:
        return _RECV_FAILED
    var st = _StatePtr(unsafe_from_address=st_addr)
    if st[].done:
        return _RECV_FAILED
    var resume = resumed and st[].reading
    while True:
        var have = st[].inbox.readable()
        if have >= 5:
            var p = st[].inbox.read_ptr()
            var flag = _b(p)
            var n = (_b(p + 1) << 24) | (_b(p + 2) << 16) | (_b(p + 3) << 8) | _b(p + 4)
            if flag > 1:
                return _recv_fail(st, res_addr, GRPC_INTERNAL, "a message flag other than 0 or 1")
            if n > MAX_MESSAGE:
                return _recv_fail(st, res_addr, GRPC_RESOURCE_EXHAUSTED, "the message is larger than the server takes")
            if have >= 5 + n:
                if flag == 0:
                    st[].msg.clear()
                    st[].msg.append(p + 5, n)
                else:
                    if st[].encoding == _IDENTITY:
                        return _recv_fail(st, res_addr, GRPC_INTERNAL, "a compressed message without a grpc-encoding")
                    if st[].encoding == _UNKNOWN:
                        return _recv_fail(st, res_addr, GRPC_UNIMPLEMENTED, "grpc-encoding not taken (identity, deflate, gzip)")
                    var code = _decode(st[].encoding, p + 5, n, st[].msg)
                    if code != GRPC_OK:
                        return _recv_fail(st, res_addr, code, "the compressed message doesn't decode")
                st[].inbox.consume(5 + n)
                return 1
        if st[].ended:
            if have > 0:
                return _recv_fail(st, res_addr, GRPC_INTERNAL, "the request ends inside a message")
            return 0
        var got = _body_step(h, g, False, resume)
        resume = False
        if got == IO_PENDING:
            st[].reading = True
            return IO_PENDING
        st[].reading = False
        if got < 0:
            return got  # the client went away, or the call is over
        if got == 0:
            st[].ended = True
            continue
        var r = Request(h, g)
        var chunk = r.chunk_bytes()
        st[].inbox.append(Int(chunk.unsafe_ptr()), len(chunk))


def _recv_fail(st: _StatePtr, res_addr: Int, code: Int, message: StringSpan) -> Int:
    st[].done = True
    var res = Pointer[Response, MutUntrackedOrigin](unsafe_from_address=res_addr)
    res[].trailer("grpc-status", String(code))
    res[].trailer("grpc-message", grpc_message_text(message))
    return _RECV_FAILED
