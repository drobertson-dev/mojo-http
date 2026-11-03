"""gRPC's unary calls over mojo_http's HTTP/2 (and HTTP/3) server: the
request's message unframed, the reply framed, `grpc-status` in the
trailers ("gRPC over HTTP2", grpc/grpc's PROTOCOL-HTTP2.md).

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
uncompressed message (a compressed one is UNIMPLEMENTED: this server
accepts `identity` only, and says so), at most `MAX_MESSAGE` bytes. A
failure is "Trailers-Only": the status in the response's fields, no body.
"""

from mojo_http.http.server import Request, Response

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


@always_inline
def _b(p: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)[])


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

    def __init__(out self, req: Request, res: Response):
        self.req = req
        self.res = res
        self._start = -1
        self._len = 0
        self._done = False
        var ct = req.header("content-type")
        if not ct.startswith("application/grpc"):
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
        if flag != 0:
            self.fail(GRPC_UNIMPLEMENTED, "compressed messages aren't accepted (grpc-encoding identity only)")
            return
        if n > MAX_MESSAGE:
            self.fail(GRPC_RESOURCE_EXHAUSTED, "the message is larger than the server takes")
            return
        if len(body) != 5 + n:
            self.fail(GRPC_INTERNAL, "a unary call takes exactly one whole message")
            return
        self._start = 5
        self._len = n

    def ok(self) -> Bool:
        """Whether the request holds a message to answer."""
        return self._start >= 0 and not self._done

    def message(self) -> Span[UInt8, ImmUntrackedOrigin]:
        """The request message's bytes (empty if refused)."""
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

    def _head(self):
        self.res.header("Content-Type", "application/grpc")
        self.res.header("grpc-accept-encoding", "identity")

    def reply(mut self, m: ProtoWriter):
        """Answer with `m` and status OK."""
        self.reply_bytes(Span(m.buf))

    def reply_bytes(mut self, m: Span[UInt8, _]):
        """Answer with an already encoded message and status OK."""
        if self._done:
            return
        self._done = True
        var n = len(m)
        var prefix = List[UInt8](capacity=5)
        prefix.append(0)
        prefix.append(UInt8((n >> 24) & 0xFF))
        prefix.append(UInt8((n >> 16) & 0xFF))
        prefix.append(UInt8((n >> 8) & 0xFF))
        prefix.append(UInt8(n & 0xFF))
        self._head()
        self.res.write_bytes(Span(prefix))
        self.res.write_bytes(m)
        self.res.trailer("grpc-status", "0")

    def fail(mut self, code: Int, message: StringSpan = ""):
        """Answer with an error status (Trailers-Only: no message)."""
        if self._done:
            return
        self._done = True
        self._head()
        self.res.header("grpc-status", String(code))
        if message.byte_length() > 0:
            self.res.header("grpc-message", grpc_message_text(message))
