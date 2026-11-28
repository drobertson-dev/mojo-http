"""Portable application handles over the native HTTP drivers (contract v1.1).

Each active request owns a reference-counted control allocation. Handles retain
it; finalization marks it inactive before the driver reuses a request or stream
slot. Only the last handle can return a control to its worker-local cache.
Cached controls retain neither connection/stream nor task ownership.
Raw byte views are borrowed until the next documented invalidation point.
No mutable application/worker borrow is held across a callback or await.
"""
from std.collections import List, Optional, Span, ImmSpan
from std.memory import OwnedPointer
from std.os import abort
from std.time import perf_counter_ns
from runtime.executor import TaskContext
from runtime.storage import ErasedOwned
from http.compression import Gzip
from http.compression.negotiation import (
    coding_q,
    compressible,
    token as coding_token,
)
from net.byte_queue import ByteBuf
from .context_state import _CallRef
from net.buffer import ByteBuffer
from net.tcp import ERR_INTERRUPTED
from http.storage import BoundedBuffer
from http.connection import ConnectionRef as H1Ref, BodyReader, ResponseWriter
from http.h2.stream import Stream as H2Stream
from http.h3.stream import Stream as H3Stream
from http.h2.hpack import Field
from http.h2.codec import STREAM_WINDOW
from http.parser import ABSOLUTE_FORM
from http.fields import valid_response_field_bytes as valid_header_bytes
from http.fields import ascii_equal_fold
from http.websocket import (
    Decoder,
    WS_TEXT,
    WS_BINARY,
    WS_CLOSE,
    WS_PING,
    WS_PONG,
    accept_value,
    key_ok,
    token_ok,
    has_token,
    close_code_ok,
)

comptime ERR_CANCELLED = -1
comptime ERR_CLOSED = -2
comptime ERR_TIMED_OUT = -3
comptime ERR_MALFORMED = -20
comptime ERR_TOO_LARGE = -21
comptime ERR_BUSY = -22
comptime MAX_RESPONSE_BODY = 64 * 1024 * 1024
comptime MAX_RESPONSE_FIELDS = 8192
comptime MAX_RESPONSE_FIELD_COUNT = 126  # H2 reserves :status and content-length.
comptime MAX_CACHED_CONTROLS = 64
comptime MAX_CACHED_CONTROL_BYTES = 32768

# Internal finalization callback. The adapter transfers its owned payload out
# of Control before awaiting it; the request driver joins before slot reuse.
comptime Finalize = __async def(
    Int, Ref, TaskContext[Int], Int, Bool, Int
) thin -> Int


@fieldwise_init
struct Status(Equatable, TrivialRegisterPassable):
    var value: Int
    comptime OK = Self(0)
    comptime CANCELLED = Self(1)

    def ok(self) -> Bool:
        return self.value == 0

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value


def byte_view(address: Int, count: Int) -> Span[UInt8, ImmUntrackedOrigin]:
    return Span[UInt8, ImmUntrackedOrigin](
        unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](
            unsafe_from_address=address
        ),
        length=count,
    )


def text_view(address: Int, count: Int) -> StringSpan[ImmUntrackedOrigin]:
    return StringSpan[ImmUntrackedOrigin](
        unsafe_from_utf8=byte_view(address, count)
    )


def empty_text() -> StringSpan[ImmUntrackedOrigin]:
    return text_view(Int("".ptr()), 0)


def valid_utf8(address: Int, count: Int) -> Bool:
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=address)
    var i = 0
    while i < count:
        # ASCII headers take the common bounded vector path. A non-ASCII byte
        # returns to the scalar decoder, including sequences crossing a block.
        while count - i >= 16:
            var block = p.unsafe_offset(i).unsafe_load[width=16, alignment=1]()
            if block.ge(128).reduce_or():
                break
            i += 16
        if i == count:
            break
        var lead = Int(p[unsafe_offset=i])
        i += 1
        if lead < 128:
            continue
        var tails = (
            1 if 194
            <= lead
            <= 223 else 2 if 224
            <= lead
            <= 239 else 3 if 240
            <= lead
            <= 244 else -1
        )
        if tails < 0 or tails > count - i:
            return False
        var first = Int(p[unsafe_offset=i])
        if (
            (lead == 224 and first < 160)
            or (lead == 237 and first >= 160)
            or (lead == 240 and first < 144)
            or (lead == 244 and first >= 144)
        ):
            return False
        for _ in range(tails):
            var b = Int(p[unsafe_offset=i])
            if b < 128 or b > 191:
                return False
            i += 1
    return True


def checked_text(address: Int, count: Int) -> StringSpan[ImmUntrackedOrigin]:
    return text_view(address, count) if valid_utf8(
        address, count
    ) else empty_text()


struct Options(ImplicitlyCopyable, TrivialRegisterPassable):
    var max_body: Int
    var body_idle_ns: Int
    var body_deadline_ns: Int
    var request_ns: Int
    var ws_max_message: Int
    var ws_message_ns: Int
    var cleanup_timeout_ms: Int

    def __init__(
        out self,
        max_body: Int,
        body_idle_ns: Int,
        body_deadline_ns: Int,
        request_ns: Int,
        ws_max_message: Int = 1_048_576,
        ws_message_ns: Int = 30_000_000_000,
        cleanup_timeout_ms: Int = 10000,
    ):
        self.max_body = max_body
        self.body_idle_ns = body_idle_ns
        self.body_deadline_ns = body_deadline_ns
        self.request_ns = request_ns
        self.ws_max_message = ws_max_message
        self.ws_message_ns = ws_message_ns
        self.cleanup_timeout_ms = cleanup_timeout_ms


@fieldwise_init
struct _Param(Movable):
    var name: String
    var value: String


struct WebSocketState:
    var decoder: Decoder
    var output: BoundedBuffer
    var output_deadline: Int
    var sent_close: Bool
    var received_close: Bool
    var failed: Bool
    var read_busy: Bool
    var write_busy: Bool
    var message_deadline: Int
    var close_deadline: Int
    var peer_code: Int
    var peer_reason: String
    var protocol: String
    var kind: Int

    def __init__(out self, maximum: Int, protocol: StringSpan):
        self.decoder = Decoder(maximum)
        # At most 64 KiB can be queued before appending one complete frame.
        # Copy that frame before a possible wait, even when it exceeds the
        # queue target. No caller's message view survives an output wait.
        self.output = BoundedBuffer(max(maximum, 125) + 65536 + 10, initial=0)
        self.output_deadline = 0
        self.sent_close = False
        self.received_close = False
        self.failed = False
        self.read_busy = False
        self.write_busy = False
        self.message_deadline = 0
        self.close_deadline = 0
        self.peer_code = 1006
        self.peer_reason = String()
        self.protocol = String(protocol)
        self.kind = 0


struct Control:
    var refs: Int
    var active: Bool
    var observing: Bool
    # Borrowed only while active; the worker root owns the App through dispatch.
    var application_state: Int
    # Borrowed from a Static App through the request join.
    var static_files: Int
    var middleware: List[ErasedOwned]
    # Borrowed immutable Api metadata and manager. The stable worker App
    # owns all three until requests and their cleanup children have joined.
    var api_route: Int
    var api_overrides: Int
    var api_uploads: Int
    var await_response_flush: Bool
    var finalizer: Optional[ErasedOwned]
    var finalize: Optional[Finalize]
    var pool: Optional[Pointer[_ControlPool, MutUntrackedOrigin]]
    var next: Optional[Pointer[Self, MutUntrackedOrigin]]
    var context: Optional[TaskContext[Int]]
    var h1: Optional[H1Ref]
    var h2: Optional[H2Stream]
    var h3: Optional[H3Stream]
    var options: Options
    var began: Int
    var admission_deadline: Int
    # Ordinary H1/H2 controls borrow the immutable parsed head through their
    # retained connection/stream until dispatch ends. Empty or synthetic
    # controls keep these owned fields; body input uses separate storage.
    var method: String
    var target: String
    var fields: List[Field]
    var params: List[OwnedPointer[_Param]]
    var version: Int
    var body: BoundedBuffer
    var chunk: Optional[ByteBuffer]
    var chunk_length: Int
    var buffered: Bool
    var buffered_read: Bool
    var read_busy: Bool
    var send_busy: Bool
    var sync_body: Bool
    var body_charge: Int
    var continued: Bool
    var collecting: Bool
    var status: Int
    var declared_length: Int
    var response: BoundedBuffer
    var response_fields: List[Field]
    var response_field_count: Int
    var response_head: BoundedBuffer
    var field_bytes: Int
    var overflow: Bool
    var committed: Bool
    var ws: Optional[OwnedPointer[WebSocketState]]
    var io_error: Int
    # Borrowed from the stable worker App through dispatch and cleanup joins.
    # All compressor access is synchronous; CRC/length belong to this request.
    var compressor: Int
    var compress_min: Int
    var compress_checked: Bool
    var compress_active: Bool
    var compress_started: Bool
    var compress_crc: UInt32
    var compress_size: UInt32

    def __init__(
        out self, context: TaskContext[Int], options: Options, began: Int
    ):
        self.refs = 1
        self.active = True
        self.observing = False
        self.application_state = 0
        self.static_files = 0
        self.middleware = List[ErasedOwned]()
        self.api_uploads = 0
        self.api_route = 0
        self.api_overrides = 0
        self.await_response_flush = False
        self.finalizer = None
        self.finalize = None
        self.pool = None
        self.next = None
        self.context = context
        self.h1 = None
        self.h2 = None
        self.h3 = None
        self.options = options
        self.began = began
        self.admission_deadline = self.began + options.request_ns
        self.method = String()
        self.target = String()
        self.fields = List[Field]()
        self.params = List[OwnedPointer[_Param]]()
        self.version = 1
        self.body = BoundedBuffer(options.max_body, initial=0)
        self.chunk = None
        self.chunk_length = 0
        self.buffered = False
        self.buffered_read = False
        self.read_busy = False
        self.send_busy = False
        self.sync_body = False
        self.body_charge = 0
        self.continued = False
        self.collecting = False
        self.status = 200
        self.declared_length = -1
        self.response = BoundedBuffer(MAX_RESPONSE_BODY, initial=0)
        self.response_fields = List[Field]()
        self.response_field_count = 0
        self.response_head = BoundedBuffer(MAX_RESPONSE_FIELDS, initial=0)
        self.field_bytes = 0
        self.overflow = False
        self.committed = False
        self.ws = None
        self.io_error = 0
        self.compressor = 0
        self.compress_min = 0
        self.compress_checked = False
        self.compress_active = False
        self.compress_started = False
        self.compress_crc = 0
        self.compress_size = 0


struct _ControlPool:
    var refs: Int
    var closed: Bool
    var count: Int
    var head: Optional[Pointer[Control, MutUntrackedOrigin]]

    def __init__(out self):
        self.refs = 1
        self.closed = False
        self.count = 0
        self.head = None


def _release_pool(pool: Pointer[_ControlPool, MutUntrackedOrigin]):
    pool[].refs -= 1
    if pool[].refs == 0:
        _ = OwnedPointer[_ControlPool](unsafe_from_raw_pointer=pool)


def _close_pool(pool: Pointer[_ControlPool, MutUntrackedOrigin]):
    pool[].closed = True
    while pool[].head:
        var p = pool[].head.value()
        pool[].head = p[].next
        _ = OwnedPointer[Control](unsafe_from_raw_pointer=p)
    pool[].count = 0


def _cache_control(p: Pointer[Control, MutUntrackedOrigin]):
    # The final Ref retains both allocations through this entire function.
    # Active controls own one pool reference; cached controls own none. The
    # independent pool therefore survives escaped handles without retaining
    # Local, the executor or a connection after the worker closes the cache.
    if p[].finalizer or p[].finalize:
        abort("request control reclaimed before finalization")
    if not p[].pool:
        _ = OwnedPointer[Control](unsafe_from_raw_pointer=p)
        return
    var pool = p[].pool.value()
    p[].active = False
    p[].application_state = 0
    p[].static_files = 0
    p[].compressor = 0
    p[].api_route = 0
    p[].api_overrides = 0
    p[].context = None
    p[].h1 = None
    p[].h2 = None
    p[].h3 = None
    if pool[].closed or pool[].count >= MAX_CACHED_CONTROLS:
        _ = OwnedPointer[Control](unsafe_from_raw_pointer=p)
        _release_pool(pool)
        return
    p[].pool = None
    p[].method = String()
    p[].target = String()
    p[].fields.clear()
    p[].params.clear()
    p[].middleware.clear()
    p[].chunk = None
    p[].ws = None
    p[].body.clear()
    p[].response.clear()
    p[].response_head.clear()
    p[].response_field_count = 0
    # Bound the aggregate retained byte capacity, including every inactive
    # header slot. Many requests with different large fields cannot grow the
    # cache by accumulating a large allocation at each slot.
    var capacity = (
        p[].body.bytes.size()
        + p[].response.bytes.size()
        + p[].response_head.bytes.size()
    )
    for field in p[].response_fields:
        capacity += field.name.capacity() + field.value.capacity()
    if capacity > MAX_CACHED_CONTROL_BYTES:
        p[].body = BoundedBuffer(p[].options.max_body, initial=0)
        p[].response = BoundedBuffer(MAX_RESPONSE_BODY, initial=0)
        p[].response_head = BoundedBuffer(MAX_RESPONSE_FIELDS, initial=0)
        p[].response_fields = List[Field]()
    p[].next = pool[].head
    pool[].head = p
    pool[].count += 1
    _release_pool(pool)


struct ControlPool(Movable):
    var p: Pointer[_ControlPool, MutUntrackedOrigin]

    def __init__(out self):
        var owner = OwnedPointer(_ControlPool())
        self.p = owner^.unsafe_take_allocation().unsafe_leak()

    def close(self):
        _close_pool(self.p)

    def __deinit__(deinit self):
        _close_pool(self.p)
        _release_pool(self.p)

    def acquire(
        self, context: TaskContext[Int], options: Options, began: Int
    ) -> Ref:
        if self.p[].closed:
            abort("request control acquired from a closed worker")
        var p: Pointer[Control, MutUntrackedOrigin]
        if self.p[].head:
            p = self.p[].head.value()
            self.p[].head = p[].next
            self.p[].count -= 1
            p[].refs = 1
            p[].active = True
            p[].observing = False
            p[].application_state = 0
            p[].static_files = 0
            p[].api_uploads = 0
            p[].api_route = 0
            p[].api_overrides = 0
            p[].await_response_flush = False
            p[].context = context
            p[].options = options
            p[].began = began
            p[].admission_deadline = began + options.request_ns
            p[].version = 1
            p[].body.limit = options.max_body
            p[].chunk_length = 0
            p[].buffered = False
            p[].buffered_read = False
            p[].read_busy = False
            p[].send_busy = False
            p[].sync_body = False
            p[].body_charge = 0
            p[].continued = False
            p[].collecting = False
            p[].status = 200
            p[].declared_length = -1
            p[].field_bytes = 0
            p[].overflow = False
            p[].committed = False
            p[].io_error = 0
            p[].compressor = 0
            p[].compress_min = 0
            p[].compress_checked = False
            p[].compress_active = False
            p[].compress_started = False
            p[].compress_crc = 0
            p[].compress_size = 0
        else:
            var owner = OwnedPointer(Control(context, options, began))
            p = owner^.unsafe_take_allocation().unsafe_leak()
        if self.p[].refs >= (1 << 62):
            abort("application pool reference count exhausted")
        self.p[].refs += 1
        p[].pool = self.p
        p[].next = None
        return Ref(OwnedPointer[Control](unsafe_from_raw_pointer=p))


struct Ref(ImplicitlyCopyable):
    var p: Pointer[Control, MutUntrackedOrigin]

    def __init__(out self, var owner: OwnedPointer[Control]):
        self.p = owner^.unsafe_take_allocation().unsafe_leak()

    def __init__(out self, *, copy: Self):
        self.p = copy.p
        if self.p[].refs == (1 << 62):
            abort("application handle reference count exhausted")
        self.p[].refs += 1

    def __deinit__(deinit self):
        self.p[].refs -= 1
        if self.p[].refs == 0:
            _cache_control(self.p)

    def live(self) -> Bool:
        if not self.p[].active:
            return False
        if self.p[].observing:
            return True
        return (
            self.p[]
            .h1.value()
            .valid() if self.p[]
            .h1 else self.p[]
            .h2.value()
            .valid() if self.p[]
            .h2 else self.p[]
            .h3.value()
            .valid() if self.p[]
            .h3 else False
        )


struct Context(ImplicitlyCopyable):
    var _ref: Optional[Ref]
    var _call: Optional[_CallRef]

    def __init__(out self, request_ref: Ref):
        self._ref = request_ref
        self._call = None

    def __init__(out self, call: _CallRef):
        self._ref = None
        self._call = call

    def _native(self) -> TaskContext[Int]:
        # Callers check cancellation first and retain Context across the await.
        if self._call:
            return self._call.value().p[].task
        return self._ref.value().p[].context.value()

    def _limit(self, deadline: Int) -> Int:
        if self._call and self._call.value().p[].deadline != 0:
            return min(deadline, self._call.value().p[].deadline)
        return deadline

    def now_ns(self) -> Int:
        return perf_counter_ns()

    def cancelled(self) -> Bool:
        if self._call:
            return self._call.value().cancelled()
        return (
            not self._ref.value().live()
            or self._ref.value().p[].context.value().is_cancelled()
        )

    __async def sleep_until(self, deadline_ns: Int) -> Status:
        if self.cancelled():
            return Status.CANCELLED
        var result = __await self._native().sleep_until(
            self._limit(deadline_ns)
        )
        return (
            Status.OK if result and not self.cancelled() else Status.CANCELLED
        )

    __async def sleep_ms(self, ms: Int) -> Status:
        var now = self.now_ns()
        var delay = min(max(0, ms), (0x7FFFFFFFFFFFFFFF - now) // 1_000_000)
        return __await self.sleep_until(now + delay * 1_000_000)


@fieldwise_init
struct Request(ImplicitlyCopyable):
    var _ref: Ref

    def is_live(self) -> Bool:
        return self._ref.live()

    def context(self) -> Context:
        return Context(self._ref)

    def method(self) -> StringSpan[ImmUntrackedOrigin]:
        if not self.is_live():
            return empty_text()
        if self._ref.p[].h1:
            var state = self._ref.p[].h1.value().pointer
            var part = state[].parser.head.method
            return text_view(
                state[].head.bytes._address(part.start), part.length
            )
        if self._ref.p[].h2:
            var native = self._ref.p[].h2.value()
            ref bytes = (
                native.reference.pointer[]
                .codec.slots[native.slot]
                .request.method
            )
            return text_view(Int(bytes.unsafe_ptr()), len(bytes))
        if self._ref.p[].h3:
            var native = self._ref.p[].h3.value()
            ref bytes = (
                native.reference.pointer[]
                .codec.slots[native.slot]
                .request.method
            )
            return text_view(Int(bytes.unsafe_ptr()), len(bytes))
        return text_view(
            Int(self._ref.p[].method.unsafe_ptr()),
            self._ref.p[].method.byte_length(),
        )

    def target(self) -> StringSpan[ImmUntrackedOrigin]:
        if not self.is_live():
            return empty_text()
        if self._ref.p[].h1:
            var state = self._ref.p[].h1.value().pointer
            var part = state[].parser.head.target
            return text_view(
                state[].head.bytes._address(part.start), part.length
            )
        if self._ref.p[].h2:
            var native = self._ref.p[].h2.value()
            ref bytes = (
                native.reference.pointer[].codec.slots[native.slot].request.path
            )
            return text_view(Int(bytes.unsafe_ptr()), len(bytes))
        if self._ref.p[].h3:
            var native = self._ref.p[].h3.value()
            ref bytes = (
                native.reference.pointer[].codec.slots[native.slot].request.path
            )
            return text_view(Int(bytes.unsafe_ptr()), len(bytes))
        return text_view(
            Int(self._ref.p[].target.unsafe_ptr()),
            self._ref.p[].target.byte_length(),
        )

    def path(self) -> StringSpan[ImmUntrackedOrigin]:
        if not self.is_live():
            return empty_text()
        if self._ref.p[].h1:
            var state = self._ref.p[].h1.value().pointer
            var part = state[].parser.head.path
            # An absolute URI with no path denotes the root. The original
            # authority and spelling remain available through target().
            if (
                not part.length
                and state[].parser.head.target_form == ABSOLUTE_FORM
            ):
                return text_view(Int("/".ptr()), 1)
            return text_view(
                state[].head.bytes._address(part.start), part.length
            )
        var target = self.target()
        var n = 0
        while n < target.byte_length() and target.as_bytes()[n] != 63:
            n += 1
        return text_view(Int(target.unsafe_ptr()), n)

    def query(self) -> StringSpan[ImmUntrackedOrigin]:
        if not self.is_live():
            return empty_text()
        if self._ref.p[].h1:
            var state = self._ref.p[].h1.value().pointer
            var part = state[].parser.head.query
            return text_view(
                state[].head.bytes._address(part.start), part.length
            )
        var target = self.target()
        var n = self.path().byte_length()
        return (
            text_view(
                Int(target.unsafe_ptr()) + n + 1, target.byte_length() - n - 1
            ) if n
            < target.byte_length() else empty_text()
        )

    def version_minor(self) -> Int:
        return self._ref.p[].version if self.is_live() else 1

    def is_websocket(self) -> Bool:
        return (
            self.is_live()
            and not self.is_http2()
            and not self.is_http3()
            and self.version_minor() == 1
            and self.method() == "GET"
            and request_token(self, "connection", "upgrade")
            and request_token(self, "upgrade", "websocket")
        )

    def is_http2(self) -> Bool:
        return self.is_live() and Bool(self._ref.p[].h2)

    def is_http3(self) -> Bool:
        return self.is_live() and Bool(self._ref.p[].h3)

    def header_count(self) -> Int:
        if not self.is_live():
            return 0
        if self._ref.p[].h1:
            return self._ref.p[].h1.value().pointer[].parser.head.count
        if self._ref.p[].h2:
            var native = self._ref.p[].h2.value()
            ref head = (
                native.reference.pointer[].codec.slots[native.slot].request
            )
            return len(head.fields) - head.regular_start
        if self._ref.p[].h3:
            var native = self._ref.p[].h3.value()
            ref head = (
                native.reference.pointer[].codec.slots[native.slot].request
            )
            return len(head.fields) - head.regular_start
        return len(self._ref.p[].fields)

    def header_name(self, i: Int) -> StringSpan[ImmUntrackedOrigin]:
        if not 0 <= i < self.header_count():
            return empty_text()
        if self._ref.p[].h1:
            var state = self._ref.p[].h1.value().pointer
            var part = state[].parser.head.headers[i].name
            return text_view(
                state[].head.bytes._address(part.start), part.length
            )
        if self._ref.p[].h2:
            var native = self._ref.p[].h2.value()
            ref head = (
                native.reference.pointer[].codec.slots[native.slot].request
            )
            ref bytes = head.fields[head.regular_start + i].name
            return text_view(Int(bytes.unsafe_ptr()), len(bytes))
        if self._ref.p[].h3:
            var native = self._ref.p[].h3.value()
            ref head = (
                native.reference.pointer[].codec.slots[native.slot].request
            )
            ref bytes = head.fields[head.regular_start + i].name
            return text_view(Int(bytes.unsafe_ptr()), len(bytes))
        return text_view(
            Int(self._ref.p[].fields[i].name.unsafe_ptr()),
            len(self._ref.p[].fields[i].name),
        )

    def header_value_bytes(self, i: Int) -> Span[UInt8, ImmUntrackedOrigin]:
        if not 0 <= i < self.header_count():
            return byte_view(Int("".ptr()), 0)
        if self._ref.p[].h1:
            var state = self._ref.p[].h1.value().pointer
            var part = state[].parser.head.headers[i].value
            return byte_view(
                state[].head.bytes._address(part.start), part.length
            )
        if self._ref.p[].h2:
            var native = self._ref.p[].h2.value()
            ref head = (
                native.reference.pointer[].codec.slots[native.slot].request
            )
            ref bytes = head.fields[head.regular_start + i].value
            return byte_view(Int(bytes.unsafe_ptr()), len(bytes))
        if self._ref.p[].h3:
            var native = self._ref.p[].h3.value()
            ref head = (
                native.reference.pointer[].codec.slots[native.slot].request
            )
            ref bytes = head.fields[head.regular_start + i].value
            return byte_view(Int(bytes.unsafe_ptr()), len(bytes))
        return byte_view(
            Int(self._ref.p[].fields[i].value.unsafe_ptr()),
            len(self._ref.p[].fields[i].value),
        )

    def header_value(self, i: Int) -> StringSpan[ImmUntrackedOrigin]:
        var value = self.header_value_bytes(i)
        return checked_text(Int(value.unsafe_ptr()), len(value))

    def header_bytes(self, name: StringSpan) -> Span[UInt8, ImmUntrackedOrigin]:
        for i in range(self.header_count()):
            if ascii_equal_fold(self.header_name(i), name):
                return self.header_value_bytes(i)
        return byte_view(Int("".ptr()), 0)

    def header(self, name: StringSpan) -> StringSpan[ImmUntrackedOrigin]:
        var value = self.header_bytes(name)
        return checked_text(Int(value.unsafe_ptr()), len(value))

    def has_header(self, name: StringSpan) -> Bool:
        for i in range(self.header_count()):
            if ascii_equal_fold(self.header_name(i), name):
                return True
        return False

    def add_param(self, name: StringSpan, value: StringSpan):
        if self.is_live() and len(self._ref.p[].params) < 32:
            self._ref.p[].params.append(
                OwnedPointer(_Param(String(name), String(value)))
            )

    def param(self, name: StringSpan) -> StringSpan[ImmUntrackedOrigin]:
        if self.is_live():
            for i in range(len(self._ref.p[].params)):
                if self._ref.p[].params[i][].name == name:
                    return text_view(
                        Int(self._ref.p[].params[i][].value.unsafe_ptr()),
                        self._ref.p[].params[i][].value.byte_length(),
                    )
        return empty_text()

    def body_bytes(self) -> Span[UInt8, ImmUntrackedOrigin]:
        return byte_view(
            self._ref.p[].body.bytes._address(0), self._ref.p[].body.length
        ) if self.is_live() else byte_view(Int("".ptr()), 0)

    def body(self) -> StringSpan[ImmUntrackedOrigin]:
        var b = self.body_bytes()
        return checked_text(Int(b.unsafe_ptr()), len(b))

    def body_len(self) -> Int:
        return len(self.body_bytes())

    def body_ptr(self) -> Int:
        return Int(self.body_bytes().unsafe_ptr())

    def chunk_bytes(self) -> Span[UInt8, ImmUntrackedOrigin]:
        if not self.is_live():
            return byte_view(Int("".ptr()), 0)
        if self._ref.p[].buffered:
            return byte_view(
                self._ref.p[].body.bytes._address(0), self._ref.p[].chunk_length
            )
        return byte_view(
            self._ref.p[].chunk.value()._address(0), self._ref.p[].chunk_length
        ) if self._ref.p[].chunk else byte_view(Int("".ptr()), 0)

    def chunk(self) -> StringSpan[ImmUntrackedOrigin]:
        var b = self.chunk_bytes()
        return checked_text(Int(b.unsafe_ptr()), len(b))

    __async def read(self) -> Int:
        if not self.is_live() or self._ref.p[].ws:
            return ERR_CLOSED
        if self._ref.p[].read_busy:
            return ERR_BUSY
        self._ref.p[].read_busy = True
        var n = __await read_piece(self._ref)
        self._ref.p[].read_busy = False
        return n

    __async def read_body(self) -> Int:
        if not self.is_live() or self._ref.p[].ws:
            return ERR_CLOSED
        if self._ref.p[].read_busy:
            return ERR_BUSY
        if self._ref.p[].buffered:
            return 0
        self._ref.p[].read_busy = True
        self._ref.p[].collecting = True
        var result: Int
        while True:
            var n = __await read_piece(self._ref)
            if n <= 0:
                result = n
                break
            if not reserve_body(
                self._ref, n
            ) or not self._ref.p[].body.append_raw(
                self._ref.p[].chunk.value()._address(0), n
            ):
                result = ERR_TOO_LARGE
                break
        self._ref.p[].chunk_length = 0
        self._ref.p[].buffered = result == 0
        self._ref.p[].read_busy = False
        self._ref.p[].collecting = False
        return result


def reserve_body(handle: Ref, count: Int) -> Bool:
    if count > handle.p[].body.limit - handle.p[].body.length:
        return False
    if handle.p[].h2:
        var native = handle.p[].h2.value()
        if (
            count
            > handle.p[].options.max_body
            - native.reference.pointer[].buffered_body_bytes
        ):
            return False
        native.reference.pointer[].buffered_body_bytes += count
        handle.p[].body_charge += count
        var slot = native.slot
        var codec = Pointer(
            to=native.reference.pointer[].codec
        ).unsafe_origin_cast[MutUntrackedOrigin]()
        # One extra byte distinguishes an exactly-full body from overflow.
        # Collected bytes do not reopen an unbounded streaming window.
        var room = min(
            STREAM_WINDOW,
            handle.p[].options.max_body + 1 - handle.p[].body.length - count,
        )
        var increment = (
            room
            - codec[].slots[slot].input.readable()
            - codec[].slots[slot].recv_window
            - codec[].slots[slot].credit
        )
        if increment > 0:
            codec[].slots[slot].credit += increment
            native.reference.pointer[].signal.notify()
    if handle.p[].h3:
        var native = handle.p[].h3.value()
        if (
            count
            > handle.p[].options.max_body
            - native.reference.pointer[].buffered_body_bytes
        ):
            return False
        native.reference.pointer[].buffered_body_bytes += count
        handle.p[].body_charge += count
    return True


def body_complete(handle: Ref) -> Bool:
    """True only when a valid body has ended and no input remains unread."""
    if handle.p[].h1:
        return handle.p[].h1.value().pointer[].body_finished
    if handle.p[].h2:
        var native = handle.p[].h2.value()
        return (
            native.valid_context(handle.p[].context.value())
            and native.reference.pointer[].codec.slots[native.slot].remote_end
            and not native.reference.pointer[].codec.slots[native.slot].reset
            and not native.reference.pointer[]
            .codec.slots[native.slot]
            .input.readable()
        )
    if handle.p[].h3:
        var native = handle.p[].h3.value()
        return (
            native.valid_context(handle.p[].context.value())
            and native.reference.pointer[].codec.slots[native.slot].remote_end
            and not native.reference.pointer[].codec.slots[native.slot].reset
            and not native.reference.pointer[]
            .codec.slots[native.slot]
            .input.readable()
        )
    return False


__async def read_piece(handle: Ref) -> Int:
    handle.p[].chunk_length = 0
    if handle.p[].context.value().is_cancelled():
        return ERR_CANCELLED
    if handle.p[].buffered:
        if not handle.p[].buffered_read:
            handle.p[].buffered_read = True
            handle.p[].chunk_length = handle.p[].body.length
        return handle.p[].chunk_length
    var deadline = (
        handle.p[]
        .admission_deadline if handle.p[]
        .sync_body else handle.p[]
        .began
        + handle.p[]
        .options.body_deadline_ns if handle.p[]
        .options.body_deadline_ns
        > 0 else 0x7FFFFFFFFFFFFFFF
    )
    var result: Int
    if handle.p[].h1:
        var native = handle.p[].h1.value()
        native.pointer[].body_deadline = min(
            deadline, native.pointer[].settings.drain_deadline
        )
        var piece = __await BodyReader(native).read(
            handle.p[].context.value(),
            0 if handle.p[].sync_body else handle.p[].options.body_idle_ns,
        )
        result = piece.err
        if result > 0:
            # The native layer uses positive HTTP status codes for framing
            # errors and positive errno values for failed transport calls.
            result = (
                ERR_TIMED_OUT if result
                == 408 else ERR_MALFORMED if result
                >= 400 else ERR_CLOSED
            )
        elif result == -101:
            result = (
                ERR_CANCELLED if handle.p[]
                .context.value()
                .is_cancelled() else ERR_CLOSED
            )
        if not result:
            result = piece.n
            if piece.n and not handle.p[].chunk:
                handle.p[].chunk = ByteBuffer(16384)
            for i in range(piece.n):
                _ = handle.p[].chunk.value().set(i, piece.get(i))
    elif handle.p[].h2:
        var native = handle.p[].h2.value()
        # END_STREAM can arrive with the head, or after the final DATA chunk.
        # Observe it before allocating scratch storage or sending 100 Continue.
        # Pending DATA, reset and stale generations must still use native.read.
        if body_complete(handle):
            return 0
        if not handle.p[].continued:
            handle.p[].continued = True
            if (
                String(Request(handle).header("expect")).lower()
                == "100-continue"
            ):
                if native.reference.pointer[].codec.continue_request(
                    native.slot
                ):
                    return ERR_CLOSED
                native.reference.pointer[].signal.notify()
        native.reference.pointer[].body_deadlines[native.slot] = min(
            deadline, perf_counter_ns() + handle.p[].options.body_idle_ns
        ) if not handle.p[].sync_body else deadline
        if not handle.p[].chunk:
            handle.p[].chunk = ByteBuffer(16384)
        result = __await native.read(
            handle.p[].context.value(),
            handle.p[].chunk.value(),
            not handle.p[].collecting,
        )
        if result == -4:
            result = (
                ERR_CLOSED if native.reference.pointer[]
                .codec.slots[native.slot]
                .peer_reset else ERR_CANCELLED
            )
    else:
        var native = handle.p[].h3.value()
        # END_STREAM can arrive with the head, or after the final DATA chunk.
        # Observe it before allocating scratch storage or sending 100 Continue.
        # Pending DATA, reset and stale generations must still use native.read.
        if body_complete(handle):
            return 0
        if not handle.p[].continued:
            handle.p[].continued = True
            if (
                String(Request(handle).header("expect")).lower()
                == "100-continue"
            ):
                if native.reference.pointer[].codec.continue_request(
                    native.slot
                ):
                    return ERR_CLOSED
                native.reference.pointer[].signal.notify()
        native.reference.pointer[].body_deadlines[native.slot] = min(
            deadline, perf_counter_ns() + handle.p[].options.body_idle_ns
        ) if not handle.p[].sync_body else deadline
        if not handle.p[].chunk:
            handle.p[].chunk = ByteBuffer(16384)
        result = __await native.read(
            handle.p[].context.value(),
            handle.p[].chunk.value(),
            not handle.p[].collecting,
        )
        if result == -4:
            result = (
                ERR_CLOSED if native.reference.pointer[]
                .codec.slots[native.slot]
                .peer_reset else ERR_CANCELLED
            )
    if result > 0:
        handle.p[].chunk_length = result
    elif result < 0 and result != ERR_TOO_LARGE:
        handle.p[].io_error = result
    return result


@fieldwise_init
struct Response(ImplicitlyCopyable):
    var _ref: Ref

    def is_live(self) -> Bool:
        return self._ref.live()

    def websocket(self) -> WebSocket:
        return WebSocket(self._ref)

    def committed(self) -> Bool:
        return not self.is_live() or self._ref.p[].committed

    def status_code(self) -> Int:
        return self._ref.p[].status if self.is_live() else 0

    def header_value(self, name: StringSpan) -> String:
        var result = String()
        if self.is_live():
            for i in range(self._ref.p[].response_field_count):
                ref field = self._ref.p[].response_fields[i]
                if ascii_equal_fold(
                    StringSpan(unsafe_from_utf8=Span(field.name)), name
                ):
                    if result.byte_length():
                        result += ", "
                    result += String(from_utf8_lossy=Span(field.value))
        return result

    def remove_header(self, name: StringSpan):
        if self.committed():
            return
        var i = 0
        while i < self._ref.p[].response_field_count:
            ref field = self._ref.p[].response_fields[i]
            if ascii_equal_fold(
                StringSpan(unsafe_from_utf8=Span(field.name)), name
            ):
                self._ref.p[].field_bytes -= (
                    len(field.name) + len(field.value) + 4
                )
                _ = self._ref.p[].response_fields.pop(i)
                self._ref.p[].response_field_count -= 1
            else:
                i += 1

    def set_header(self, name: StringSpan, value: StringSpan):
        if self.committed() or not valid_header_bytes(name, value.as_bytes()):
            return
        self.remove_header(name)
        self.header(name, value)

    def content_length(self, n: Int):
        if not self.committed() and n >= 0:
            self._ref.p[].declared_length = n

    def status(self, code: Int):
        if not self.committed() and 200 <= code <= 599:
            self._ref.p[].status = code

    def header(self, name: StringLiteral, value: StringLiteral):
        comptime key = StaticString(type_of(name)())
        comptime text = StaticString(type_of(value)())
        comptime if valid_header_bytes(key, text.as_bytes()):
            if not self.committed():
                self._append_header(key, text.as_bytes())

    def header(self, name: StringSpan, value: StringSpan):
        self.header_bytes(name, value.as_bytes())

    def header_bytes(self, name: StringSpan, value: ImmSpan[UInt8, _]):
        if self.committed() or not valid_header_bytes(name, value):
            return
        self._append_header(name, value)

    def _append_header(self, name: StringSpan, value: ImmSpan[UInt8, _]):
        var n = name.byte_length() + len(value) + 4
        if (
            n > MAX_RESPONSE_FIELDS - self._ref.p[].field_bytes
            or self._ref.p[].response_field_count >= MAX_RESPONSE_FIELD_COUNT
        ):
            self._ref.p[].overflow = True
            return
        self._ref.p[].field_bytes += n
        var index = self._ref.p[].response_field_count
        if index == len(self._ref.p[].response_fields):
            self._ref.p[].response_fields.append(Field())
        # Each slot keeps its byte capacity across requests. Only the logical
        # prefix is emitted; inactive slots cannot leak a previous header.
        ref field = self._ref.p[].response_fields[index]
        field.name.clear()
        field.value.clear()
        field.never_index = False
        field.name.reserve(name.byte_length())
        for b in name.as_bytes():
            field.name.append(b + 32 if 65 <= Int(b) <= 90 else b)
        field.value.extend(value)
        self._ref.p[].response_field_count += 1

    def text(self, value: StringSpan):
        if not self.committed():
            self._ref.p[].response.clear()
            self.write(value)

    def text(self, value: Int):
        if not self.committed():
            self._ref.p[].response.clear()
            if not self._ref.p[].response.append_int(value):
                self._ref.p[].overflow = True

    def write(self, value: StringSpan):
        self.write_bytes(Int(value.unsafe_ptr()), value.byte_length())

    def write_bytes(self, value: Span[UInt8, _]):
        self.write_bytes(Int(value.unsafe_ptr()), len(value))

    def write_bytes(self, address: Int, count: Int):
        if not self.committed():
            if not self._ref.p[].response.append_raw(address, count):
                self._ref.p[].overflow = True

    __async def send(self, value: StringSpan) -> Int:
        return __await self.send_bytes(
            Int(value.unsafe_ptr()), value.byte_length()
        )

    __async def send_bytes(self, value: Span[UInt8, _]) -> Int:
        return __await self.send_bytes(Int(value.unsafe_ptr()), len(value))

    __async def send_bytes(self, address: Int, count: Int) -> Int:
        if not self.is_live() or self._ref.p[].ws:
            return ERR_CLOSED
        if self._ref.p[].send_busy:
            return ERR_BUSY
        if count < 0 or count > MAX_RESPONSE_BODY:
            return ERR_TOO_LARGE
        if self._ref.p[].declared_length >= 0 and not body_suppressed(
            self._ref
        ):
            var accepted = (
                response_bytes(self._ref) if self._ref.p[]
                .committed else self._ref.p[]
                .response.length
            )
            if (
                accepted > self._ref.p[].declared_length
                or count > self._ref.p[].declared_length - accepted
            ):
                return ERR_TOO_LARGE
        self._ref.p[].send_busy = True
        # Own the caller's bytes before any transport or flow-control wait.
        var copied = BoundedBuffer(count)
        _ = copied.append_raw(address, count)
        var result = 0
        if not self._ref.p[].committed:
            prepare_compression(self._ref, True)
            result = __await begin_response(
                self._ref, self._ref.p[].declared_length
            )
            if not result:
                result = __await write_response(
                    self._ref,
                    self._ref.p[].response.bytes,
                    self._ref.p[].response.length,
                )
        if not result:
            result = __await write_response(self._ref, copied.bytes, count)
        self._ref.p[].send_busy = False
        if result:
            self._ref.p[].io_error = result
        _ = copied^
        return result


def prepare_compression(handle: Ref, streaming: Bool):
    if not handle.p[].compressor or handle.p[].compress_checked:
        return
    handle.p[].compress_checked = True
    var res = Response(handle)
    if (
        handle.p[].overflow
        or handle.p[].ws
        or handle.p[].status in (204, 206, 304)
    ):
        return
    if streaming and handle.p[].declared_length >= 0:
        return
    if not streaming and handle.p[].response.length < handle.p[].compress_min:
        return
    if (
        res.header_value("content-encoding").byte_length()
        or res.header_value("content-range").byte_length()
        or coding_token(res.header_value("cache-control"), "no-transform")
    ):
        return
    if not compressible(res.header_value("content-type")):
        return
    var vary = res.header_value("vary")
    if not coding_token(vary, "*") and not coding_token(
        vary, "accept-encoding"
    ):
        if vary.byte_length():
            vary += ", "
        vary += "Accept-Encoding"
        res.set_header("vary", vary)
    var accepted = String()
    var req = Request(handle)
    for i in range(req.header_count()):
        if ascii_equal_fold(req.header_name(i), "accept-encoding"):
            if accepted.byte_length():
                accepted += ", "
            accepted += req.header_value(i)
    if coding_q(accepted, "gzip") <= 0:
        return
    if streaming:
        handle.p[].compress_active = True
    else:
        var output = ByteBuf(64)
        Pointer[Gzip, MutUntrackedOrigin](
            unsafe_from_address=handle.p[].compressor
        )[].compress(
            handle.p[].response.bytes._address(0),
            handle.p[].response.length,
            output,
        )
        if output.readable() >= handle.p[].response.length:
            return
        handle.p[].response.clear()
        if not handle.p[].response.append_raw(
            output.read_ptr(), output.readable()
        ):
            handle.p[].overflow = True
            return
        _ = output^
        if handle.p[].declared_length >= 0:
            handle.p[].declared_length = handle.p[].response.length
    res.header("content-encoding", "gzip")
    var etag = res.header_value("etag")
    if etag.startswith('"'):
        res.set_header("etag", String("W/", etag))


__async def write_response(handle: Ref, bytes: ByteBuffer, count: Int) -> Int:
    if not handle.p[].compress_active:
        return __await write_response_raw(handle, bytes, count)
    var at = 0
    while at < count or not handle.p[].compress_started:
        var n = min(32768, count - at)
        var output = ByteBuf(64)
        if not handle.p[].compress_started:
            Gzip.start_stream(output)
            handle.p[].compress_started = True
        if n:
            handle.p[].compress_crc = Pointer[Gzip, MutUntrackedOrigin](
                unsafe_from_address=handle.p[].compressor
            )[].piece(bytes._address(at), n, handle.p[].compress_crc, output)
            handle.p[].compress_size += UInt32(n)
        var copied = BoundedBuffer(output.readable())
        _ = copied.append_raw(output.read_ptr(), output.readable())
        _ = output^
        var code = __await write_response_raw(
            handle, copied.bytes, copied.length
        )
        _ = copied^
        if code:
            return code
        at += n
    return 0


__async def end_compression(handle: Ref) -> Int:
    if not handle.p[].compress_active:
        return 0
    var output = ByteBuf(32)
    if not handle.p[].compress_started:
        Gzip.start_stream(output)
    Gzip.end_stream(
        handle.p[].compress_crc, Int(handle.p[].compress_size), output
    )
    handle.p[].compress_active = False
    var copied = BoundedBuffer(output.readable())
    _ = copied.append_raw(output.read_ptr(), output.readable())
    _ = output^
    var code = __await write_response_raw(handle, copied.bytes, copied.length)
    _ = copied^
    return code


def body_suppressed(handle: Ref) -> Bool:
    return (
        handle.p[].status == 204
        or handle.p[].status == 304
        or Request(handle).method() == "HEAD"
    )


def response_bytes(handle: Ref) -> Int:
    if handle.p[].h1:
        return handle.p[].h1.value().pointer[].response_sent
    if handle.p[].h2:
        var native = handle.p[].h2.value()
        return native.reference.pointer[].codec.slots[native.slot].sent
    if handle.p[].h3:
        var native = handle.p[].h3.value()
        return native.reference.pointer[].codec.slots[native.slot].sent
    return 0


def map_output(handle: Ref, code: Int) -> Int:
    if handle.p[].h1 and handle.p[].h1.value().pointer[].peer_departed:
        return ERR_CLOSED
    if (
        handle.p[].h2
        and handle.p[]
        .h2.value()
        .reference.pointer[]
        .codec.slots[handle.p[].h2.value().slot]
        .peer_reset
    ):
        return ERR_CLOSED
    if (
        handle.p[].h3
        and handle.p[]
        .h3.value()
        .reference.pointer[]
        .codec.slots[handle.p[].h3.value().slot]
        .peer_reset
    ):
        return ERR_CLOSED
    if (
        handle.p[].context.value().is_cancelled()
        or code == -4
        and (Bool(handle.p[].h2) or Bool(handle.p[].h3))
    ):
        return ERR_CANCELLED
    if code == 0 or code == ERR_TIMED_OUT:
        return code
    if code == ERR_CANCELLED and handle.p[].h1:
        return ERR_CANCELLED
    # errno and private transport/codec failures never escape as public
    # positive values (which read callers would mistake for byte counts).
    return ERR_CLOSED


def response_header_bytes(handle: Ref) -> Span[UInt8, ImmUntrackedOrigin]:
    handle.p[].response_head.clear()
    for index in range(handle.p[].response_field_count):
        ref field = handle.p[].response_fields[index]
        _ = handle.p[].response_head.append_raw(
            Int(field.name.unsafe_ptr()), len(field.name)
        )
        _ = handle.p[].response_head.append(": ")
        _ = handle.p[].response_head.append_raw(
            Int(field.value.unsafe_ptr()), len(field.value)
        )
        _ = handle.p[].response_head.append("\r\n")
    # The caller retains handle through the native writer's synchronous copy.
    return byte_view(
        handle.p[].response_head.bytes._address(0),
        handle.p[].response_head.length,
    )


__async def begin_response(handle: Ref, var length: Int) -> Int:
    if handle.p[].overflow:
        handle.p[].status = 500
        handle.p[].response.clear()
        handle.p[].response_field_count = 0
        handle.p[].declared_length = -1
        length = 0
    handle.p[].committed = True
    var result = 0
    if handle.p[].h1:
        var native = handle.p[].h1.value()
        var writer = ResponseWriter(native)
        if native.pointer[].queued_bytes:
            result = __await writer.flush(
                handle.p[].context.value(),
                handle.p[].h1.value().pointer[].settings.write_ns,
            )
        if not result:
            var fields = response_header_bytes(handle)
            result = writer.prepare_bytes(handle.p[].status, length, "", fields)
            if not result:
                result = __await writer.flush(
                    handle.p[].context.value(),
                    handle.p[].h1.value().pointer[].settings.write_ns,
                )
    elif handle.p[].h2:
        # The H2 interface takes a List. Trim only its inactive tail; active
        # slots retain their buffers. H1 needs no List length adjustment.
        handle.p[].response_fields.shrink(handle.p[].response_field_count)
        result = (
            __await handle.p[]
            .h2.value()
            .start(
                handle.p[].context.value(),
                handle.p[].status,
                length,
                "",
                handle.p[].response_fields,
            )
        )
    else:
        # The H2 interface takes a List. Trim only its inactive tail; active
        # slots retain their buffers. H1 needs no List length adjustment.
        handle.p[].response_fields.shrink(handle.p[].response_field_count)
        result = (
            __await handle.p[]
            .h3.value()
            .start(
                handle.p[].context.value(),
                handle.p[].status,
                length,
                "",
                handle.p[].response_fields,
            )
        )
    return map_output(handle, result)


__async def write_response_raw(
    handle: Ref, bytes: ByteBuffer, count: Int
) -> Int:
    var result = 0
    if handle.p[].h1:
        var writer = ResponseWriter(handle.p[].h1.value())
        var at = 0
        while at < count:
            var n = min(16384, count - at)
            result = writer.prepare_body(bytes._address(at), n)
            if not result:
                result = __await writer.flush(
                    handle.p[].context.value(),
                    handle.p[].h1.value().pointer[].settings.write_ns,
                )
            if result:
                break
            at += n
    elif handle.p[].h2:
        result = (
            __await handle.p[]
            .h2.value()
            .write(
                handle.p[].context.value(),
                bytes,
                count,
                handle.p[].h2.value().reference.pointer[].settings.write_ns,
            )
        )
    else:
        result = (
            __await handle.p[]
            .h3.value()
            .write(
                handle.p[].context.value(),
                bytes,
                count,
                handle.p[].h3.value().reference.pointer[].settings.write_ns,
            )
        )
    return map_output(handle, result)


@always_inline
__async def buffered_h1(handle: Ref) -> Int:
    var native = handle.p[].h1.value()
    var writer = ResponseWriter(native)
    if handle.p[].overflow:
        handle.p[].status = 500
        handle.p[].response.clear()
        handle.p[].response_field_count = 0
    var fields = response_header_bytes(handle)
    var n = handle.p[].response.length
    var length = (
        handle.p[].declared_length if handle.p[].declared_length >= 0
        and not handle.p[].overflow else n
    )
    if (
        native.pointer[].queued_bytes
        and 256 + len(fields) + n
        > native.pointer[].output.limit - native.pointer[].output.length
    ):
        var code = __await writer.flush(
            handle.p[].context.value(), native.pointer[].settings.write_ns
        )
        if code:
            return map_output(handle, code)
    handle.p[].committed = True
    var code = writer.prepare_bytes(handle.p[].status, length, "", fields)
    if not code:
        code = writer.prepare_body(
            handle.p[].response.bytes._address(0), n, True
        )
    if code:
        writer.discard_unfinished()
        return map_output(handle, code)
    return map_output(
        handle,
        __await writer.accept_buffered(
            handle.p[].context.value(), native.pointer[].settings.write_ns
        ),
    )


@always_inline
__async def finish_response(handle: Ref) -> Int:
    # An internal adapter may flush its final send before returning to dispatch.
    # Finalization must not emit a second terminator or reject that response.
    if handle.p[].h1 and handle.p[].h1.value().pointer[].finished:
        return 0
    if handle.p[].h2:
        var native = handle.p[].h2.value()
        if (
            native.valid()
            and native.reference.pointer[].codec.slots[native.slot].finished
        ):
            return 0
    if handle.p[].h3:
        var native = handle.p[].h3.value()
        if (
            native.valid()
            and native.reference.pointer[].codec.slots[native.slot].finished
        ):
            return 0
    var result = 0
    if not handle.p[].committed:
        if (
            handle.p[].declared_length >= 0
            and not body_suppressed(handle)
            and handle.p[].response.length != handle.p[].declared_length
        ):
            handle.p[].overflow = True
        prepare_compression(handle, False)
        if handle.p[].h1 and (
            handle.p[].response.length <= 16384 or handle.p[].overflow
        ):
            return __await buffered_h1(handle)
        if handle.p[].overflow:
            handle.p[].response.clear()
        var length = (
            handle.p[].declared_length if handle.p[].declared_length
            >= 0 else handle.p[].response.length
        )
        result = __await begin_response(handle, length)
        if not result:
            result = __await write_response(
                handle, handle.p[].response.bytes, handle.p[].response.length
            )
    if not result:
        result = __await end_compression(handle)
    if not result:
        if handle.p[].h1:
            result = __await ResponseWriter(handle.p[].h1.value()).finish(
                handle.p[].context.value(),
                handle.p[].h1.value().pointer[].settings.write_ns,
            )
        elif handle.p[].h2:
            result = handle.p[].h2.value().finish(handle.p[].context.value())
        else:
            result = handle.p[].h3.value().finish(handle.p[].context.value())
    return map_output(handle, result)


comptime Handler = def(Request, Response) thin -> None
comptime AsyncHandler = __async def(Request, Response) thin -> Int


def _empty_handler(req: Request, res: Response):
    pass


__async def _empty_task(req: Request, res: Response) -> Int:
    return 0


@fieldwise_init
struct Endpoint(ImplicitlyCopyable, TrivialRegisterPassable):
    var _call: Handler
    var _task: AsyncHandler
    var _async: Bool
    # The optional ASGI adapter already owns its duplex input/disconnect loop.
    var _manages_departure: Bool

    @staticmethod
    def call(h: Handler) -> Self:
        return Self(h, _empty_task, False, False)

    @staticmethod
    def task[h: AsyncHandler]() -> Self:
        return Self(_empty_handler, h, True, False)

    def is_task(self) -> Bool:
        return self._async


@fieldwise_init
struct ResponseInfo(ImplicitlyCopyable, TrivialRegisterPassable):
    var status: Int
    var body_bytes: Int
    var duration_ns: Int
    var complete: Bool


trait App(Copyable, Deinitable, Movable):
    def endpoint(mut self, req: Request) -> Endpoint:
        ...

    def start(mut self, worker: Int):
        pass

    def stop(mut self):
        pass

    def on_response(mut self, req: Request, info: ResponseInfo):
        pass


@fieldwise_init
struct FnApp(App):
    var handler: Handler

    def endpoint(mut self, req: Request) -> Endpoint:
        return Endpoint.call(self.handler)


struct Async[h: AsyncHandler](App):
    def __init__(out self):
        pass

    def endpoint(mut self, req: Request) -> Endpoint:
        return Endpoint.task[Self.h]()


def request_token(req: Request, name: StringSpan, token: StringSpan) -> Bool:
    for i in range(req.header_count()):
        if ascii_equal_fold(req.header_name(i), name) and has_token(
            req.header_value(i), token
        ):
            return True
    return False


def offered_protocol(req: Request, protocol: StringSpan) -> Bool:
    # Subprotocols are case-sensitive tokens, unlike Upgrade/Connection.
    for i in range(req.header_count()):
        if not ascii_equal_fold(req.header_name(i), "sec-websocket-protocol"):
            continue
        var values = String(req.header_value(i)).split(",")
        for value in values:
            if value.strip() == protocol:
                return True
    return False


def protocol_offers(req: Request) -> Optional[List[String]]:
    """Owned, ordered tokens; None for malformed, duplicate or excessive offers.
    """
    var seen = List[String]()
    for i in range(req.header_count()):
        if not ascii_equal_fold(req.header_name(i), "sec-websocket-protocol"):
            continue
        var values = String(req.header_value(i)).split(",")
        for value in values:
            var token = String(value.strip())
            if not token_ok(token) or len(seen) == 128:
                return None
            for previous in seen:
                if previous == token:
                    return None
            seen.append(token^)
    return Optional(seen^)


def valid_protocol_offer(req: Request) -> Bool:
    return Bool(protocol_offers(req))


def websocket_handshake_status(handle: Ref) -> Int:
    """No I/O: zero for a valid upgrade, an HTTP refusal status, or ERR_CLOSED.
    """
    if not handle.live() or handle.p[].committed or handle.p[].ws:
        return ERR_CLOSED
    var req = Request(handle)
    var keys = 0
    var versions = 0
    for i in range(req.header_count()):
        if ascii_equal_fold(req.header_name(i), "sec-websocket-key"):
            keys += 1
        if ascii_equal_fold(req.header_name(i), "sec-websocket-version"):
            versions += 1
    if (
        not req.is_websocket()
        or keys != 1
        or versions != 1
        or not key_ok(req.header("sec-websocket-key"))
        or not valid_protocol_offer(req)
        or req.has_header("transfer-encoding")
        or (
            handle.p[].h1
            and handle.p[].h1.value().pointer[].parser.head.content_length != 0
        )
        or handle.p[].overflow
    ):
        return 400
    if not req.header("sec-websocket-version") == "13":
        return 426
    if handle.p[].h1.value().pointer[].worker[].draining:
        return 503
    return 0


def valid_websocket_selection(req: Request, selected: StringSpan) -> Bool:
    return (
        not selected.byte_length()
        or token_ok(selected)
        and offered_protocol(req, selected)
    )


def valid_websocket_close(code: Int, reason: StringSpan) -> Bool:
    return (
        close_code_ok(code)
        and reason.byte_length() <= 123
        and valid_utf8(Int(reason.unsafe_ptr()), reason.byte_length())
    )


@fieldwise_init
struct WebSocket(ImplicitlyCopyable):
    """A retained request-task handle. Use only inside its async endpoint.

    receive() returns WS_TEXT/WS_BINARY or a negative error; ping/pong and
    close are handled internally. Message views expire at the next receive.
    The handle remains safe, but inactive, after its endpoint returns.
    """

    var _ref: Ref

    def is_open(self) -> Bool:
        return (
            self._ref.live()
            and Bool(self._ref.p[].ws)
            and not self._ref.p[].ws.value()[].sent_close
            and not self._ref.p[].ws.value()[].received_close
            and not self._ref.p[].ws.value()[].failed
        )

    def check(self) -> Int:
        """Check without committing: 0, HTTP 400/426/503, or ERR_CLOSED."""
        return websocket_handshake_status(self._ref)

    def offered(self) -> List[String]:
        """Owned valid subprotocol tokens; empty for a stale or invalid offer.
        """
        if not self._ref.live():
            return List[String]()
        var result = protocol_offers(Request(self._ref))
        return result.take() if result else List[String]()

    __async def accept(self, protocol: StringSpan = "") -> Int:
        return __await accept_websocket(self._ref, protocol)

    def message_bytes(self) -> Span[UInt8, ImmUntrackedOrigin]:
        if not self._ref.live() or not self._ref.p[].ws:
            return byte_view(Int("".ptr()), 0)
        var ws = self._ref.p[].ws.value().ptr()
        return byte_view(
            ws[].decoder.message.bytes._address(0),
            ws[].decoder.message.length if ws[].kind else 0,
        )

    def message(self) -> StringSpan[ImmUntrackedOrigin]:
        var data = self.message_bytes()
        return checked_text(Int(data.unsafe_ptr()), len(data))

    def close_code(self) -> Int:
        return (
            self._ref.p[].ws.value()[].peer_code if self._ref.p[].ws else 1006
        )

    def close_reason(self) -> StringSpan[ImmUntrackedOrigin]:
        if not self._ref.p[].ws:
            return empty_text()
        var ws = self._ref.p[].ws.value().ptr()
        return text_view(
            Int(ws[].peer_reason.unsafe_ptr()), ws[].peer_reason.byte_length()
        )

    def protocol(self) -> StringSpan[ImmUntrackedOrigin]:
        if not self._ref.p[].ws:
            return empty_text()
        var ws = self._ref.p[].ws.value().ptr()
        return text_view(
            Int(ws[].protocol.unsafe_ptr()), ws[].protocol.byte_length()
        )

    __async def receive(self) -> Int:
        if not self._ref.live() or not self._ref.p[].ws:
            return ERR_CLOSED
        if self._ref.p[].ws.value()[].read_busy:
            return ERR_BUSY
        self._ref.p[].ws.value()[].read_busy = True
        var result = __await receive_websocket(self._ref)
        self._ref.p[].ws.value()[].read_busy = False
        return result

    __async def send_text(self, text: StringSpan, *, buffered: Bool = False) -> Int:
        if not valid_utf8(Int(text.unsafe_ptr()), text.byte_length()):
            return ERR_MALFORMED
        return __await send_websocket(
            self._ref, WS_TEXT, Int(text.unsafe_ptr()), text.byte_length(), buffered
        )

    __async def send_binary(self, data: Span[UInt8, _], *, buffered: Bool = False) -> Int:
        return __await send_websocket(
            self._ref, WS_BINARY, Int(data.unsafe_ptr()), len(data), buffered
        )

    __async def flush(self) -> Int:
        """Deliver buffered frames before waiting on unrelated application work."""
        return __await flush_websocket(self._ref)

    __async def ping(self, data: StringSpan = "") -> Int:
        return __await send_websocket(
            self._ref, WS_PING, Int(data.unsafe_ptr()), data.byte_length()
        )

    __async def close(self, code: Int = 1000, reason: StringSpan = "") -> Int:
        if not valid_websocket_close(code, reason):
            return ERR_MALFORMED
        var data = BoundedBuffer(125)
        _ = data.byte(Int(code >> 8))
        _ = data.byte(Int(code & 255))
        _ = data.append(reason)
        var result = __await send_websocket(
            self._ref, WS_CLOSE, data.bytes._address(0), data.length
        )
        _ = data^
        return result


__async def accept_websocket(var handle: Ref, selected: StringSpan) -> Int:
    if not handle.live() or handle.p[].committed or handle.p[].ws:
        return ERR_CLOSED
    if handle.p[].read_busy or handle.p[].send_busy:
        return ERR_BUSY
    var req = Request(handle)
    var status = websocket_handshake_status(handle)
    if not status and not valid_websocket_selection(req, selected):
        status = 400
    if status:
        handle.p[].status = status
        handle.p[].response.clear()
        if status == 426:
            Response(handle).header("Sec-WebSocket-Version", "13")
        if handle.p[].h1:
            handle.p[].h1.value().pointer[].close_after = True
        var result = __await finish_response(handle)
        return result if result else ERR_MALFORMED
    # All owners (Ref, native connection, output) survive every suspension.
    # No caller string or mutable worker borrow is retained across the write.
    var protocol = String(selected)
    var head = BoundedBuffer(MAX_RESPONSE_FIELDS + protocol.byte_length() + 512)
    _ = head.append(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection:"
        " Upgrade\r\nSec-WebSocket-Accept: "
    )
    _ = head.append(accept_value(req.header("sec-websocket-key")))
    _ = head.append("\r\n")
    if protocol.byte_length():
        _ = head.append("Sec-WebSocket-Protocol: ")
        _ = head.append(protocol)
        _ = head.append("\r\n")
    for index in range(handle.p[].response_field_count):
        ref field = handle.p[].response_fields[index]
        var name = text_view(Int(field.name.unsafe_ptr()), len(field.name))
        if (
            name == "upgrade"
            or name == "connection"
            or name == "content-length"
            or name == "transfer-encoding"
            or (name.byte_length() >= 14 and name[byte=:14] == "sec-websocket-")
        ):
            continue
        _ = head.append(name)
        _ = head.append(": ")
        _ = head.append_raw(Int(field.value.unsafe_ptr()), len(field.value))
        _ = head.append("\r\n")
    _ = head.append("\r\n")
    var native = handle.p[].h1.value()
    var result = 0
    handle.p[].committed = True
    if native.pointer[].queued_bytes:
        result = __await ResponseWriter(native).flush(
            handle.p[].context.value()
        )
    if not result:
        # A partially written 101 must never be followed by an HTTP error.
        native.pointer[].started = True
        native.pointer[].close_after = True
        var sent = __await native.write(
            handle.p[].context.value(),
            head.bytes,
            head.length,
            deadline=min(
                native.pointer[].settings.drain_deadline,
                perf_counter_ns() + native.pointer[].settings.write_ns,
            ),
        )
        native.pointer[].worker[].bytes_written += sent.n
        result = map_output(handle, sent.err)
    _ = head^
    if result:
        handle.p[].io_error = result
        return result
    handle.p[].ws = OwnedPointer(
        WebSocketState(handle.p[].options.ws_max_message, protocol)
    )
    native.pointer[].upgraded = True
    native.unwatch_departure()
    native.pointer[].started = True
    native.pointer[].finished = True
    native.pointer[].close_after = True
    _ = protocol^
    _ = native^
    _ = handle^
    return 0


@always_inline
__async def send_websocket(
    var handle: Ref, op: Int, address: Int, count: Int, buffered: Bool = False
) -> Int:
    var result = __await _send_websocket(handle, op, address, count, buffered)
    _ = handle^
    return result


__async def _send_websocket(
    handle: Ref, op: Int, address: Int, count: Int, buffered: Bool
) -> Int:
    if not handle.live() or not handle.p[].ws:
        return ERR_CLOSED
    var ws = handle.p[].ws.value().ptr()
    if ws[].failed or ws[].sent_close or ws[].received_close and op != WS_CLOSE:
        return ERR_CLOSED
    if ws[].write_busy:
        return ERR_BUSY
    if handle.p[].context.value().is_cancelled():
        return ERR_CANCELLED
    if (
        count < 0
        or (op < 8 and count > handle.p[].options.ws_max_message)
        or (op >= 8 and count > 125)
    ):
        return ERR_TOO_LARGE
    ws[].write_busy = True
    if op == WS_CLOSE:
        ws[].sent_close = True
        if not ws[].close_deadline:
            ws[].close_deadline = perf_counter_ns() + 2_000_000_000
    # The retained WebSocket owns this buffer between sends. The local handle
    # owns any replacement while it grows and throughout the transport wait;
    # write_busy excludes another sender until the completed lease is released.
    var output = ws[].output
    if output.length == 0:
        ws[].output_deadline = (
            perf_counter_ns() + handle.p[].h1.value().pointer[].settings.write_ns
        )
    _ = output.byte(Int(128 | op))
    if count < 126:
        _ = output.byte(Int(count))
    elif count <= 65535:
        _ = output.byte(126)
        _ = output.byte(Int(count >> 8))
        _ = output.byte(Int(count & 255))
    else:
        _ = output.byte(127)
        for i in range(8):
            _ = output.byte(Int((count >> (56 - 8 * i)) & 255))
    _ = output.append_raw(address, count)
    ws[].output = output^
    var result = 0
    if not buffered or op >= 8 or ws[].output.length >= 65536:
        result = __await _flush_websocket(handle)
    elif not __await handle.p[].context.value().checkpoint():
        result = ERR_CANCELLED
    ws[].write_busy = False
    return result


@always_inline
__async def flush_websocket(var handle: Ref) -> Int:
    if not handle.live() or not handle.p[].ws:
        return ERR_CLOSED
    var ws = handle.p[].ws.value().ptr()
    if ws[].failed:
        return ERR_CLOSED
    if ws[].write_busy:
        return ERR_BUSY
    ws[].write_busy = True
    var result = __await _flush_websocket(handle)
    ws[].write_busy = False
    _ = handle^
    return result


__async def _flush_websocket(handle: Ref) -> Int:
    # The caller owns the write gate, and handle retains the WebSocket and
    # connection through this await. Reuse begins only after lease release.
    var ws = handle.p[].ws.value().ptr()
    if not ws[].output.length:
        return ERR_CANCELLED if handle.p[].context.value().is_cancelled() else 0
    var native = handle.p[].h1.value()
    var deadline = min(
        native.pointer[].settings.drain_deadline,
        ws[].output_deadline,
    )
    if ws[].sent_close:
        deadline = min(deadline, ws[].close_deadline)
    var result = __await native.write(
        handle.p[].context.value(),
        ws[].output.bytes,
        ws[].output.length,
        deadline=deadline,
    )
    native.pointer[].worker[].bytes_written += result.n
    # A partial/error write must never be retried from its beginning.
    ws[].output.clear()
    ws[].output_deadline = 0
    if result.err:
        ws[].failed = True
        handle.p[].io_error = map_output(handle, result.err)
    return map_output(handle, result.err)


@always_inline
__async def receive_websocket(var handle: Ref) -> Int:
    var result = __await _receive_websocket(handle)
    _ = handle^
    return result


__async def _receive_websocket(handle: Ref) -> Int:
    var ws = handle.p[].ws.value().ptr()
    var native = handle.p[].h1.value()
    ws[].kind = 0
    while not ws[].failed and not ws[].received_close:
        if handle.p[].context.value().is_cancelled():
            return ERR_CANCELLED
        if native.pointer[].worker[].draining and not ws[].sent_close:
            if __await WebSocket(handle).close(1001):
                return ERR_CLOSED
        var deadline = native.pointer[].settings.drain_deadline
        if ws[].sent_close:
            deadline = min(deadline, ws[].close_deadline)
        if ws[].message_deadline:
            deadline = min(deadline, ws[].message_deadline)
        if perf_counter_ns() >= deadline:
            if not ws[].sent_close:
                _ = __await WebSocket(handle).close(1008, "message timeout")
            ws[].failed = True
            return ERR_TIMED_OUT
        if native.pointer[].position < native.pointer[].end:
            if not ws[].message_deadline:
                ws[].message_deadline = (
                    perf_counter_ns() + handle.p[].options.ws_message_ns
                )
            var event = ws[].decoder.feed(
                native.pointer[].input._address(native.pointer[].position),
                native.pointer[].end - native.pointer[].position,
            )
            native.pointer[].position += ws[].decoder.used
            if event < 0:
                if not ws[].sent_close:
                    _ = __await WebSocket(handle).close(-event)
                ws[].failed = True
                return ERR_TOO_LARGE if event == -1009 else ERR_MALFORMED
            if event == WS_CLOSE:
                var data = ws[].decoder.control.bytes._address(0)
                var count = ws[].decoder.control.length
                ws[].peer_code = 1005
                if count >= 2:
                    var p = Pointer[UInt8, ImmUntrackedOrigin](
                        unsafe_from_address=data
                    )
                    ws[].peer_code = (Int(p[]) << 8) | Int(p[unsafe_offset=1])
                    ws[].peer_reason = String(text_view(data + 2, count - 2))
                ws[].received_close = True
                if not ws[].sent_close:
                    _ = __await send_websocket(handle, WS_CLOSE, data, count)
                return ERR_CLOSED
            if event == WS_PING and not ws[].sent_close:
                var sent = __await send_websocket(
                    handle,
                    WS_PONG,
                    ws[].decoder.control.bytes._address(0),
                    ws[].decoder.control.length,
                )
                if sent:
                    return sent
            if event == WS_TEXT or event == WS_BINARY:
                ws[].message_deadline = 0
                if not ws[].sent_close:
                    ws[].kind = event
                    return event
            elif event and not ws[].decoder.message_op:
                ws[].message_deadline = 0
            if not __await handle.p[].context.value().checkpoint():
                return ERR_CANCELLED
            continue
        if ws[].output.length:
            var sent = __await flush_websocket(handle)
            if sent:
                return sent
        if native.pointer[].pending_read:
            if (
                not native.pointer[]
                .pending_read.value()
                .read_again(handle.p[].context.value(), deadline)
            ):
                ws[].failed = True
                return ERR_CLOSED
        else:
            native.pointer[].pending_read = native.pointer[].stream.read(
                handle.p[].context.value(),
                native.pointer[].input,
                deadline=deadline,
            )
        # A message deadline ends WebSocket input but still permits its close
        # frame and TLS close_notify. Ordinary transport timeouts stay fatal.
        _ = native.pointer[].pending_read.value().interrupt_on_timeout()
        var result = __await native.pointer[].pending_read.value()
        if result.err == ERR_INTERRUPTED and native.pointer[].worker[].draining:
            continue
        var timeout = (
            result.err == ERR_INTERRUPTED and perf_counter_ns() >= deadline
        )
        if result.err or result.n == 0:
            if timeout and not ws[].sent_close:
                _ = __await WebSocket(handle).close(1008, "message timeout")
            ws[].failed = True
            return ERR_TIMED_OUT if timeout else map_output(
                handle, result.err
            ) if result.err else ERR_CLOSED
        native.pointer[].position = 0
        native.pointer[].end = result.n
        native.pointer[].worker[].bytes_read += result.n
    return ERR_CLOSED


@always_inline
__async def finish_websocket(var handle: Ref, code: Int) -> Int:
    var result = __await _finish_websocket(handle, code)
    _ = handle^
    return result


__async def _finish_websocket(handle: Ref, code: Int) -> Int:
    var ws = handle.p[].ws.value().ptr()
    if (
        not ws[].failed
        and not ws[].sent_close
        and not handle.p[].context.value().is_cancelled()
    ):
        _ = __await WebSocket(handle).close(
            1001 if handle.p[]
            .h1.value()
            .pointer[]
            .worker[]
            .draining else 1011 if code else 1000
        )
    if ws[].sent_close and not ws[].failed and not ws[].received_close:
        _ = __await WebSocket(handle).receive()
    return code
