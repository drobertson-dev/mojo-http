"""Native request views, bounded body reads and explicit response progress.

Connection-local handles retain a stable state allocation. Request generations
invalidate views when a persistent connection advances; body generations also
invalidate a chunk when the next read starts. Raw buffer addresses are used only
by synchronous parser/copy calls while their retained buffers are unleased.
"""

from std.collections import List, Optional, Span, ImmSpan
from std.memory import OwnedPointer
from std.os import abort
from std.time import perf_counter_ns
from platform.socket import peek, EINTR, PeerAddress
from runtime.executor import TaskContext, TaskJob, RUNNING
from runtime.outcome import TaskOutcome
from runtime.resources import ResourceLink, ResourceRegistry
from runtime.scheduling import TaskId
from runtime.scope import ChildScope
from runtime.signal import WakeSignal
from net.buffer import ByteBuffer
from net.tcp import (
    TcpStream,
    Transfer,
    IoResult,
    ERR_TIMED_OUT,
    ERR_INTERRUPTED,
)
from net.stream import ByteStream
from net.transport import WANT_AGAIN
from net.tcp import ERR_TRANSPORT_BUSY, ERR_ARGUMENT
from http.parser import (
    HeadParser,
    BodyParser,
    Limits,
    ByteRange,
    NEED_MORE,
    COMPLETE,
    ERROR,
    DATA,
    BODY_NONE,
    BODY_LENGTH,
    BODY_CHUNKED,
    range_equal,
    error_status,
)
from http.storage import BoundedBuffer
from http.date import DateCache, reason
from http.fields import valid_response_lines_bytes, valid_field_value

comptime _NEED_INPUT = -100
comptime _INVALID = -101
comptime CLOSE_DRAIN_BYTES = 1_048_576
comptime CLOSE_DRAIN_NS = 1_000_000_000


@fieldwise_init
struct Settings(TrivialRegisterPassable):
    var admission_deadline: Int
    var drain_deadline: Int
    var head_ns: Int
    var body_ns: Int
    var write_ns: Int
    var idle_ns: Int


struct WorkerState:
    # Optional upper-layer state, owned by the service wrapper until all
    # connection jobs join. The HTTP core never dereferences this pointer.
    var application: Int
    # Optional upper-layer observer for rejected/unfinished request heads.
    # Service owns the application until all connection callbacks have joined.
    var on_rejected: Optional[
        def(Int, TaskContext[Int], Int, Int, Bool) thin -> None
    ]
    var date: DateCache
    var accepted: Int
    var active: Int
    var requests: Int
    var bytes_read: Int
    var bytes_written: Int
    var parser_bytes: Int
    var allocations: Int
    var allocations_complete: Bool
    var draining: Bool
    var drain_deadline: Int
    var drain_connections: ResourceRegistry

    def __init__(out self):
        self.application = 0
        self.on_rejected = None
        self.date = DateCache()
        self.accepted = 0
        self.active = 0
        self.requests = 0
        self.bytes_read = 0
        self.bytes_written = 0
        self.parser_bytes = 0
        # WorkerState plus the combined date buffer allocation.
        self.allocations = 2
        self.allocations_complete = True
        self.draining = False
        self.drain_deadline = 0
        self.drain_connections = ResourceRegistry()

    @staticmethod
    def begin_drain(worker: Pointer[Self, MutUntrackedOrigin], deadline: Int):
        if worker[].draining:
            worker[].drain_deadline = min(worker[].drain_deadline, deadline)
            return
        worker[].draining = True
        worker[].drain_deadline = deadline
        ResourceRegistry.close(
            Pointer(to=worker[].drain_connections).unsafe_origin_cast[
                MutUntrackedOrigin
            ]()
        )


# Optional scoped output driver for duplex transports. The adapter retains its
# state until every callback returns and clears the hook before request exit.
comptime OutputDriver = __async def(
    Int, TaskContext[Int], ByteBuffer, Int, Int, Int
) thin -> IoResult


struct _State:
    var refs: Int
    var task: TaskId
    var stream: ByteStream[Int]
    var worker: Pointer[WorkerState, MutUntrackedOrigin]
    var settings: Settings
    var head: BoundedBuffer
    var input: ByteBuffer
    var output: BoundedBuffer
    var position: Int
    var end: Int
    var parser: HeadParser
    var body_parser: BodyParser
    var generation: UInt64
    var body_generation: UInt64
    var closed: Bool
    var finishing: Bool
    var fatal: Bool
    var head_deadline: Int
    var idle_deadline: Int
    var body_deadline: Int
    var request_began: Int
    var peer: PeerAddress
    var write_deadline: Int
    var queued_bytes: Int
    var queued_deadline: Int
    var body_finished: Bool
    var continued: Bool
    var started: Bool
    var finished: Bool
    var upgraded: Bool
    var close_after: Bool
    var response_error: Bool
    var suppress: Bool
    var response_kind: Int
    var response_length: Int
    var response_sent: Int
    var response_status: Int
    var drain_link: ResourceLink
    var reading_head: Bool
    var drain_rejected: Bool
    var pending_read: Optional[Transfer[Int]]
    var pending_write: Optional[Transfer[Int]]
    var output_driver: Optional[OutputDriver]
    var output_state: Int
    # Lazy per-connection observer, reused across async requests. The connection
    # joins it before finish; the observer retains this allocation independently.
    var departure_children: Optional[ChildScope[Int]]
    var departure_changed: Optional[WakeSignal[Int]]
    var departure_generation: UInt64
    var peer_departed: Bool

    def __init__(
        out self,
        stream: ByteStream[Int],
        worker: Pointer[WorkerState, MutUntrackedOrigin],
        settings: Settings,
    ):
        self.refs = 1
        self.task = TaskId()
        self.stream = stream
        self.worker = worker
        self.settings = settings
        self.head = BoundedBuffer(16384, initial=1024)
        self.input = ByteBuffer(16384)
        self.output = BoundedBuffer(32768, initial=1024)
        self.position = 0
        self.end = 0
        self.parser = HeadParser()
        self.body_parser = BodyParser(BODY_NONE, 0)
        self.generation = 0
        self.body_generation = 0
        self.closed = False
        self.finishing = False
        self.fatal = False
        self.head_deadline = 0
        self.idle_deadline = 0
        self.body_deadline = 0
        self.request_began = 0
        self.peer = PeerAddress()
        self.write_deadline = 0
        self.queued_bytes = 0
        self.queued_deadline = 0
        self.body_finished = True
        self.continued = False
        self.started = False
        self.finished = False
        self.upgraded = False
        self.close_after = False
        self.response_error = False
        self.suppress = False
        self.response_kind = 0
        self.response_length = 0
        self.response_sent = 0
        self.response_status = 0
        self.drain_link = ResourceLink()
        self.reading_head = False
        self.drain_rejected = False
        self.pending_read = None
        self.pending_write = None
        self.output_driver = None
        self.output_state = 0
        self.departure_children = None
        self.departure_changed = None
        self.departure_generation = 0
        self.peer_departed = False
        worker[].allocations += 4  # state + three combined buffers

    def __deinit__(deinit self):
        # Service owns WorkerState until this connection job has joined. Escaped
        # request handles see an unregistered node after finish and never follow
        # the retired worker-state pointer during final destruction.
        if self.drain_link.registered:
            ResourceRegistry.remove(
                Pointer(to=self.worker[].drain_connections).unsafe_origin_cast[
                    MutUntrackedOrigin
                ](),
                Pointer(to=self.drain_link).unsafe_origin_cast[
                    MutUntrackedOrigin
                ](),
            )

    @no_inline
    def next_request(mut self) -> Bool:
        var now = perf_counter_ns()
        if (
            self.fatal
            or self.closed
            or self.finishing
            or self.worker[].draining
            or now >= self.settings.admission_deadline
        ):
            return False
        if self.generation == ~UInt64(0):
            return False
        self.generation += 1
        self.reading_head = True
        self.head.clear()
        self.parser.reset()
        self.head_deadline = 0
        # Service drain retires idle connections at admission close. Capping
        # this read at admission would expire an already queued/partial head
        # before the drain observer can admit it within the grace interval.
        self.idle_deadline = min(
            now + self.settings.idle_ns,
            self.settings.drain_deadline,
        )
        self.started = False
        self.finished = False
        self.continued = False
        self.upgraded = False
        self.close_after = False
        self.response_error = False
        self.suppress = False
        self.response_kind = 0
        self.response_sent = 0
        self.response_status = 0
        self.request_began = 0
        self.peer_departed = False
        return True

    @no_inline
    def parse_head(mut self) -> Int:
        if self.position == self.end:
            return _NEED_INPUT
        if self.head_deadline == 0:
            self.request_began = perf_counter_ns()
            self.head_deadline = min(
                self.request_began + self.settings.head_ns,
                self.settings.drain_deadline,
            )
        var previous = self.head.length
        var copied = min(self.end - self.position, self.head.limit - previous)
        if previous and not self.head.append_raw(
            self.input._address(self.position), copied
        ):
            return 431
        var scanned = self.parser.scan_bytes
        # On the first fragment, parse the retained input before copying it.
        # A complete head needs only its own bytes, not a coalesced body or
        # subsequent requests. The parser stores offsets, never input pointers.
        var result = self.parser.parse(
            self.head.bytes._address(0) if previous else self.input._address(
                self.position
            ),
            previous + copied,
        )
        if not previous:
            var retained = result.consumed if result.status == COMPLETE else copied
            if not self.head.append_raw(
                self.input._address(self.position), retained
            ):
                return 431
        self.worker[].parser_bytes += self.parser.scan_bytes - scanned
        if result.status == ERROR:
            return error_status(result.error)
        if result.status == COMPLETE:
            self.reading_head = False
            self.position += result.consumed - previous
            self.head.length = result.consumed
            self.body_parser.reset(
                self.parser.head.framing, self.parser.head.content_length
            )
            self.body_finished = self.parser.head.framing == BODY_NONE or (
                self.parser.head.framing == BODY_LENGTH
                and self.parser.head.content_length == 0
            )
            self.request_began = perf_counter_ns()
            self.body_deadline = min(
                self.request_began + self.settings.body_ns,
                self.settings.drain_deadline,
            )
            self.close_after = (
                self.worker[].draining or not self.parser.head.keep_alive
            )
            self.suppress = range_equal(
                self.head.bytes._address(0), self.parser.head.method, "HEAD"
            )
            return 0
        self.position += copied
        if self.head.length == self.head.limit:
            return 431
        return _NEED_INPUT

    @no_inline
    def received(mut self, result: IoResult, body: Bool = False) -> Int:
        if self.closed:
            return _INVALID
        if result.err:
            if (
                result.err == ERR_TIMED_OUT
                and not body
                and self.head.length > 0
            ):
                return 408
            return 408 if body and result.err == ERR_TIMED_OUT else result.err
        self.position = 0
        self.end = result.n
        self.worker[].bytes_read += result.n
        if result.n == 0:
            return 400 if body else -2
        return 0

    @no_inline
    def head_timeout(self) -> Int:
        return self.head_deadline if self.head_deadline else self.idle_deadline

    @no_inline
    def complete_request(self) -> Bool:
        if self.finished:
            self.worker[].requests += 1
        return (
            self.finished
            and self.body_finished
            and not self.close_after
            and not self.fatal
        )

    @no_inline
    def needs_close_drain(self) -> Bool:
        if (
            self.response_error
            or not self.body_finished
            or self.position < self.end
        ):
            return True
        var pending = peek(self.stream.fd())
        # An interrupted check cannot establish that the input queue is empty.
        return pending > 0 or pending == -EINTR

    @no_inline
    def finish_connection(mut self):
        if self.closed:
            return
        self.closed = True
        if self.drain_link.registered:
            ResourceRegistry.remove(
                Pointer(to=self.worker[].drain_connections).unsafe_origin_cast[
                    MutUntrackedOrigin
                ](),
                Pointer(to=self.drain_link).unsafe_origin_cast[
                    MutUntrackedOrigin
                ](),
            )
        # Each growth allocates a combined byte block and retained control.
        self.worker[].allocations += self.head.growths + self.output.growths
        _ = self.stream.close()
        self.worker[].active -= 1


def _drain_connection(address: Int):
    var state = Pointer[_State, MutUntrackedOrigin](unsafe_from_address=address)
    if state[].closed or state[].finishing:
        return
    state[].settings.drain_deadline = min(
        state[].settings.drain_deadline, state[].worker[].drain_deadline
    )
    state[].close_after = True
    if state[].upgraded and state[].pending_read:
        _ = state[].pending_read.value().interrupt_read()
    if state[].reading_head:
        # Snapshot admission once. A partial current head or the first queued
        # request may finish; future pipeline entries cannot extend the drain.
        var pending = state[].head.length > 0 or state[].position < state[].end
        if not pending:
            var peeked = peek(state[].stream.fd())
            pending = peeked > 0
        state[].drain_rejected = not pending
        if not pending and state[].pending_read:
            _ = state[].pending_read.value().interrupt_read()


struct ConnectionRef(ImplicitlyCopyable):
    var pointer: Pointer[_State, MutUntrackedOrigin]
    var generation: UInt64

    def __init__(
        out self,
        stream: ByteStream[Int],
        worker: Pointer[WorkerState, MutUntrackedOrigin],
        settings: Settings,
    ):
        var owner = OwnedPointer(_State(stream, worker, settings))
        self.pointer = owner^.unsafe_take_allocation().unsafe_leak()
        self.pointer[].drain_link = ResourceLink(
            Int(self.pointer), _drain_connection
        )
        if worker[].draining:
            _drain_connection(Int(self.pointer))
        else:
            ResourceRegistry.insert(
                Pointer(to=worker[].drain_connections).unsafe_origin_cast[
                    MutUntrackedOrigin
                ](),
                Pointer(to=self.pointer[].drain_link).unsafe_origin_cast[
                    MutUntrackedOrigin
                ](),
            )
        self.generation = 0

    def __init__(
        out self,
        stream: TcpStream[Int],
        worker: Pointer[WorkerState, MutUntrackedOrigin],
        settings: Settings,
    ):
        self = Self(ByteStream(stream), worker, settings)

    def __init__(out self, *, copy: Self):
        self.pointer = copy.pointer
        self.generation = copy.generation
        if self.pointer[].refs >= (1 << 62):
            abort("HTTP reference count exhausted")
        self.pointer[].refs += 1

    def __deinit__(deinit self):
        self.pointer[].refs -= 1
        if self.pointer[].refs == 0:
            _ = OwnedPointer[_State](unsafe_from_raw_pointer=self.pointer)

    def valid(self) -> Bool:
        return (
            not self.pointer[].closed
            and not self.pointer[].finishing
            and self.generation == self.pointer[].generation
        )

    def valid_context(self, context: TaskContext[Int]) -> Bool:
        return (
            self.valid()
            and context.worker == self.pointer[].stream.socket.worker
            and context.task == self.pointer[].task
            and not context.worker[].closed
            and context.worker[].valid(context.task)
            and context.worker[].record(context.task)[].state == RUNNING
        )

    def request(self) -> Self:
        var result = self
        result.generation = self.pointer[].generation
        return result

    def watch_departure(self, context: TaskContext[Int]):
        if not self.valid_context(context):
            return
        self.pointer[].departure_generation = self.generation
        if not self.pointer[].departure_children:
            self.pointer[].departure_changed = WakeSignal(context.worker)
            self.pointer[].departure_children = ChildScope(context)
            _ = (
                self.pointer[]
                .departure_children.value()
                .spawn(context, DepartureWatch(self, context))
            )
        self.pointer[].departure_changed.value().notify()

    def unwatch_departure(self):
        if self.pointer[].departure_generation == self.generation:
            self.pointer[].departure_generation = 0
            if self.pointer[].departure_changed:
                self.pointer[].departure_changed.value().notify()

    __async def write(
        self,
        context: TaskContext[Int],
        buffer: ByteBuffer,
        count: Int,
        deadline: Int,
    ) -> IoResult:
        if self.pointer[].output_driver:
            return __await self.pointer[].output_driver.value()(
                self.pointer[].output_state, context, buffer, count, deadline, 0
            )
        return __await self.pointer[].stream.write_all(
            context, buffer, count, deadline=deadline
        )


struct RequestView(ImplicitlyCopyable):
    """Borrowed bytes in retained head storage, invalid after the next request.
    """

    var _ref: ConnectionRef
    var _range: ByteRange

    def __init__(out self, reference: ConnectionRef, span: ByteRange):
        self._ref = reference
        self._range = span

    def valid(self) -> Bool:
        return self._ref.valid()

    def size(self) -> Int:
        return self._range.length if self.valid() else -1

    def get(self, index: Int) -> Int:
        if not self.valid() or index < 0 or index >= self._range.length:
            return -1
        return self._ref.pointer[].head.bytes.get(self._range.start + index)

    def equal(self, text: StringSpan, ignore_case: Bool = False) -> Bool:
        return self.valid() and range_equal(
            self._ref.pointer[].head.bytes._address(0),
            self._range,
            text,
            ignore_case,
        )


struct Request(ImplicitlyCopyable):
    var _ref: ConnectionRef

    def __init__(out self, reference: ConnectionRef):
        self._ref = reference

    def method_is(self, text: StringSpan) -> Bool:
        return self._ref.valid() and range_equal(
            self._ref.pointer[].head.bytes._address(0),
            self._ref.pointer[].parser.head.method,
            text,
        )

    def path_is(self, text: StringSpan) -> Bool:
        return self._ref.valid() and range_equal(
            self._ref.pointer[].head.bytes._address(0),
            self._ref.pointer[].parser.head.path,
            text,
        )

    def query_is(self, text: StringSpan) -> Bool:
        return self._ref.valid() and range_equal(
            self._ref.pointer[].head.bytes._address(0),
            self._ref.pointer[].parser.head.query,
            text,
        )

    def method(self) -> RequestView:
        return RequestView(self._ref, self._ref.pointer[].parser.head.method)

    def target(self) -> RequestView:
        return RequestView(self._ref, self._ref.pointer[].parser.head.target)

    def path(self) -> RequestView:
        return RequestView(self._ref, self._ref.pointer[].parser.head.path)

    def authority(self) -> RequestView:
        return RequestView(self._ref, self._ref.pointer[].parser.head.authority)

    def header_count(self) -> Int:
        return (
            self._ref.pointer[].parser.head.count if self._ref.valid() else -1
        )

    def header_name(self, index: Int) -> RequestView:
        if index < 0 or index >= self.header_count():
            return RequestView(self._ref, ByteRange())
        return RequestView(
            self._ref, self._ref.pointer[].parser.head.headers[index].name
        )

    def header_value(self, index: Int) -> RequestView:
        if index < 0 or index >= self.header_count():
            return RequestView(self._ref, ByteRange())
        return RequestView(
            self._ref, self._ref.pointer[].parser.head.headers[index].value
        )

    def content_length(self) -> Int:
        if not self._ref.valid():
            return -1
        return (
            self._ref.pointer[]
            .parser.head.content_length if self._ref.pointer[]
            .parser.head.framing
            == BODY_LENGTH else -1
        )


struct BodyChunk(ImplicitlyCopyable):
    var _ref: ConnectionRef
    var _view: UInt64
    var _start: Int
    var n: Int
    var done: Bool
    var err: Int

    def __init__(
        out self,
        reference: ConnectionRef,
        start: Int,
        n: Int,
        done: Bool,
        err: Int,
    ):
        self._ref = reference
        self._view = reference.pointer[].body_generation
        self._start = start
        self.n = n
        self.done = done
        self.err = err

    def valid(self) -> Bool:
        return (
            self._ref.valid()
            and self._view == self._ref.pointer[].body_generation
        )

    def get(self, index: Int) -> Int:
        if not self.valid() or index < 0 or index >= self.n:
            return -1
        return self._ref.pointer[].input.get(self._start + index)


struct BodyReader(ImplicitlyCopyable):
    var _ref: ConnectionRef

    def __init__(out self, reference: ConnectionRef):
        self._ref = reference

    @no_inline
    def poll(self) -> BodyChunk:
        var state = self._ref.pointer
        if not self._ref.valid() or state[].fatal:
            return BodyChunk(self._ref, 0, 0, False, _INVALID)
        if state[].body_generation == ~UInt64(0):
            state[].fatal = True
            return BodyChunk(self._ref, 0, 0, False, _INVALID)
        state[].body_generation += 1
        if state[].body_finished:
            return BodyChunk(self._ref, 0, 0, True, 0)
        var available = state[].end - state[].position
        var scanned = state[].body_parser.scan_bytes
        var result = state[].body_parser.parse(
            state[].input._address(state[].position), available
        )
        var begin = state[].position
        state[].position += result.consumed
        state[].worker[].parser_bytes += (
            state[].body_parser.scan_bytes - scanned
        )
        if result.status == ERROR:
            state[].fatal = True
            return BodyChunk(self._ref, 0, 0, False, error_status(result.error))
        if result.status == COMPLETE:
            state[].body_finished = True
            if state[].departure_changed:
                state[].departure_changed.value().notify()
            return BodyChunk(self._ref, 0, 0, True, 0)
        if result.status == DATA:
            if state[].body_parser.complete():
                state[].body_finished = True
                if state[].departure_changed:
                    state[].departure_changed.value().notify()
            return BodyChunk(
                self._ref,
                begin + result.data.start,
                result.data.length,
                False,
                0,
            )
        return BodyChunk(self._ref, 0, 0, False, _NEED_INPUT)

    @no_inline
    def continue_head(self) -> Int:
        var state = self._ref.pointer
        if (
            state[].body_finished
            or state[].continued
            or not state[].parser.head.expect_continue
        ):
            return 0
        if state[].started:
            return -1
        state[].continued = True
        state[].output.clear()
        _ = state[].output.append("HTTP/1.1 100 Continue\r\n\r\n")
        state[].write_deadline = min(
            perf_counter_ns() + state[].settings.write_ns,
            state[].settings.drain_deadline,
        )
        return 1

    __async def read(
        self, context: TaskContext[Int], idle_ns: Int = 0
    ) -> BodyChunk:
        if not self._ref.valid_context(context):
            return BodyChunk(self._ref, 0, 0, False, _INVALID)
        # A client can wait for an earlier response before sending this body.
        # Deliver that prefix before 100 Continue or any body-input wait.
        if self._ref.pointer[].queued_bytes:
            var code = __await ResponseWriter(self._ref).flush(context)
            if code:
                return BodyChunk(self._ref, 0, 0, False, code)
        var interim = self.continue_head()
        if interim < 0:
            return BodyChunk(self._ref, 0, 0, False, 400)
        if interim:
            var interim_result = __await ResponseWriter(self._ref).flush(
                context
            )
            if interim_result:
                return BodyChunk(self._ref, 0, 0, False, interim_result)
        var idle_deadline = perf_counter_ns() + idle_ns
        while True:
            var chunk = self.poll()
            if chunk.err != _NEED_INPUT:
                return chunk
            var input = self._ref.pointer[].stream.read(
                context,
                self._ref.pointer[].input,
                deadline=min(
                    self._ref.pointer[].body_deadline, idle_deadline
                ) if idle_ns
                > 0 else self._ref.pointer[].body_deadline,
            )
            # An input deadline stops this body but still permits an HTTP
            # error response (including over TLS). Keep cancellation and
            # transport failures fatal; only this read deadline is nonfatal.
            _ = input.interrupt_on_timeout()
            var result = __await input
            if result.err == ERR_INTERRUPTED:
                result.err = ERR_TIMED_OUT
            if not self._ref.valid_context(context):
                return BodyChunk(self._ref, 0, 0, False, _INVALID)
            # EOF during a body is distinct from malformed framing. Preserve
            # the transport error here so facade callers can distinguish it.
            if result.err or result.n == 0:
                self._ref.pointer[].fatal = True
                return BodyChunk(
                    self._ref, 0, 0, False, result.err if result.err else -2
                )
            var error = self._ref.pointer[].received(result, True)
            if error:
                self._ref.pointer[].fatal = True
                return BodyChunk(self._ref, 0, 0, False, error)


struct ResponseWriter(ImplicitlyCopyable):
    var _ref: ConnectionRef

    def __init__(out self, reference: ConnectionRef):
        self._ref = reference

    @no_inline
    def prepare(
        self,
        status: Int,
        length: Int,
        content_type: StringSpan,
        extra_headers: StringSpan = "",
    ) -> Int:
        return self.prepare_bytes(
            status, length, content_type, extra_headers.as_bytes()
        )

    @no_inline
    def prepare_bytes(
        self,
        status: Int,
        length: Int,
        content_type: StringSpan,
        extra_headers: ImmSpan[UInt8, _],
    ) -> Int:
        if not self._ref.valid():
            return _INVALID
        var state = self._ref.pointer
        if state[].started or status < 200 or status > 599 or length < -1:
            return _INVALID
        if not valid_response_lines_bytes(extra_headers):
            return _INVALID
        if not valid_field_value(content_type.as_bytes()):
            return _INVALID
        state[].started = True
        state[].response_error = status >= 400
        state[].suppress = state[].suppress or status == 204 or status == 304
        state[].response_length = length
        state[].response_sent = 0
        var now = perf_counter_ns()
        state[].write_deadline = min(
            now + state[].settings.write_ns,
            state[].settings.drain_deadline,
        )
        state[].close_after = (
            state[].close_after or now >= state[].settings.admission_deadline
        )
        state[].response_kind = 1 if length >= 0 else 2
        if length < 0 and state[].parser.head.version_minor == 0:
            state[].response_kind = 3
            state[].close_after = True
        if not state[].queued_bytes:
            state[].output.clear()
        var ok = state[].output.append("HTTP/1.1 ")
        ok &= state[].output.number(status)
        ok &= state[].output.byte(32)
        ok &= state[].output.append(reason(status))
        ok &= state[].output.append("\r\n")
        state[].worker[].date.refresh(now)
        ok &= state[].output.append_raw(
            state[].worker[].date.line.bytes._address(0),
            state[].worker[].date.line.length,
        )
        if status != 204 and status != 304:
            if state[].response_kind == 1:
                ok &= state[].output.append("Content-Length: ")
                ok &= state[].output.number(length)
                ok &= state[].output.append("\r\n")
            elif state[].response_kind == 2:
                ok &= state[].output.append("Transfer-Encoding: chunked\r\n")
        if content_type.byte_length():
            ok &= state[].output.append("Content-Type: ")
            ok &= state[].output.append(content_type)
            ok &= state[].output.append("\r\n")
        ok &= state[].output.append_raw(
            Int(extra_headers.unsafe_ptr()), len(extra_headers)
        )
        if state[].close_after:
            ok &= state[].output.append("Connection: close\r\n")
        elif state[].parser.head.version_minor == 0:
            ok &= state[].output.append("Connection: keep-alive\r\n")
        ok &= state[].output.append("\r\n")
        if not ok:
            state[].fatal = True
            return _INVALID
        state[].response_status = status
        return 0

    @no_inline
    def prepare_body(
        self, address: Int, count: Int, append: Bool = False
    ) -> Int:
        if not self._ref.valid():
            return _INVALID
        var state = self._ref.pointer
        if (
            not state[].started
            or state[].finished
            or count < 0
            or count > 16384
        ):
            return _INVALID
        if not append:
            if state[].queued_bytes:
                return _INVALID
            state[].output.clear()
        if state[].suppress:
            return 0
        if (
            state[].response_kind == 1
            and count > state[].response_length - state[].response_sent
        ):
            state[].fatal = True
            return _INVALID
        if count == 0:
            return 0
        var ok = True
        if state[].response_kind == 2:
            ok &= state[].output.number(count, 16)
            ok &= state[].output.append("\r\n")
        ok &= state[].output.append_raw(address, count)
        if state[].response_kind == 2:
            ok &= state[].output.append("\r\n")
        state[].response_sent += count
        if not ok:
            state[].fatal = True
            return _INVALID
        return 0

    @no_inline
    def flush_deadline(self) -> Int:
        var state = self._ref.pointer
        return (
            min(state[].queued_deadline, state[].write_deadline) if state[]
            .queued_bytes else state[]
            .write_deadline
        )

    @no_inline
    def discard_unfinished(self):
        # Only complete responses in this prefix may survive a later handler
        # failure. No partial head/body may be sent as a successful response.
        self._ref.pointer[].output.length = self._ref.pointer[].queued_bytes

    @always_inline
    __async def flush(
        self, context: TaskContext[Int], stall_ns: Int = 0
    ) -> Int:
        """Deliver prepared bytes, including earlier buffered responses.

        Call before an application wait that needs the peer to have received a
        response. Streaming entry points and input waits flush automatically.
        """
        if not self._ref.valid_context(context):
            return _INVALID
        var state = self._ref.pointer
        var deadline = state[].settings.drain_deadline if stall_ns > 0 else (
            self.flush_deadline()
        )
        if state[].output_driver:
            var result = __await state[].output_driver.value()(
                state[].output_state,
                context,
                state[].output.bytes,
                state[].output.length,
                deadline,
                stall_ns,
            )
            state[].worker[].bytes_written += result.n
            state[].output.clear()
            state[].queued_bytes = 0
            state[].queued_deadline = 0
            if result.err:
                state[].fatal = True
            return result.err
        if state[].pending_write:
            if (
                not state[]
                .pending_write.value()
                .write_again(
                    context,
                    state[].output.bytes,
                    state[].output.length,
                    deadline=deadline,
                )
            ):
                return -1 if context.is_cancelled() else _INVALID
        else:
            state[].pending_write = state[].stream.write_all(
                context,
                state[].output.bytes,
                state[].output.length,
                deadline=deadline,
            )
        state[].pending_write.value().stall_timeout(stall_ns)
        # The retained connection owns the operation throughout suspension;
        # reset only follows a completed await with both leases released.
        var result = __await state[].pending_write.value()
        if not self._ref.valid_context(context):
            return _INVALID
        self._ref.pointer[].worker[].bytes_written += result.n
        # A partial/error write must never be retried from byte zero by close.
        self._ref.pointer[].output.clear()
        self._ref.pointer[].queued_bytes = 0
        self._ref.pointer[].queued_deadline = 0
        if result.err:
            self._ref.pointer[].fatal = True
        return result.err

    __async def start(
        self,
        context: TaskContext[Int],
        status: Int,
        length: Int = -1,
        content_type: StringSpan = "application/octet-stream",
    ) -> Int:
        if not self._ref.valid_context(context):
            return _INVALID
        if self._ref.pointer[].queued_bytes:
            var pending = __await self.flush(context)
            if pending:
                return pending
        var error = self.prepare(status, length, content_type)
        if error:
            return error
        return __await self.flush(context)

    @no_inline
    def prepare_with_chunk(
        self,
        status: Int,
        chunk: BodyChunk,
        length: Int,
        content_type: StringSpan,
    ) -> Int:
        if not self._ref.valid() or not chunk.valid() or chunk.err:
            return _INVALID
        var error = self.prepare(status, length, content_type)
        if error:
            return error
        # Both buffers are retained and unleased during this synchronous copy.
        # The later write owns only output storage, so a body view need not
        # remain valid while the transport operation is suspended.
        return self.prepare_body(
            chunk._ref.pointer[].input._address(chunk._start), chunk.n, True
        )

    __async def start_with_chunk(
        self,
        context: TaskContext[Int],
        status: Int,
        chunk: BodyChunk,
        length: Int = -1,
        content_type: StringSpan = "application/octet-stream",
    ) -> Int:
        """Send the head and an already available first chunk in one write.

        Later writes and finish keep the same streaming contract as start.
        The chunk is copied into the bounded output before any suspension.
        """
        if not self._ref.valid_context(context):
            return _INVALID
        if self._ref.pointer[].queued_bytes:
            var pending = __await self.flush(context)
            if pending:
                return pending
        var error = self.prepare_with_chunk(status, chunk, length, content_type)
        if error:
            return error
        return __await self.flush(context)

    __async def send(
        self,
        context: TaskContext[Int],
        status: Int,
        text: StringSpan,
        content_type: StringSpan = "text/plain",
    ) -> Int:
        """Accept a bounded fixed response, coalescing buffered pipeline input.

        Bytes are owned by the connection when this returns. Use flush before
        application-level waits that depend on their delivery to the peer.
        """
        if not self._ref.valid_context(context):
            return _INVALID
        # Reserve a conservative head bound before appending to the committed
        # prefix. Oversized/invalid responses still take prepare's error path.
        if self._ref.pointer[].queued_bytes and (
            256
            + min(text.byte_length(), 32768)
            + min(content_type.byte_length(), 32768)
            > self._ref.pointer[].output.limit
            - self._ref.pointer[].output.length
        ):
            var pending = __await self.flush(context)
            if pending:
                return pending
        var error = self.prepare(status, text.byte_length(), content_type)
        if error:
            self.discard_unfinished()
            return error
        error = self.prepare_body(
            Int(text.unsafe_ptr()), text.byte_length(), True
        )
        if error:
            self.discard_unfinished()
            return error
        return __await self.accept_buffered(context)

    @always_inline
    __async def accept_buffered(
        self, context: TaskContext[Int], stall_ns: Int = 0
    ) -> Int:
        """Finish an already prepared complete body, retaining coalescing.

        The caller has copied the head and exact fixed-length body into output.
        This shared path keeps facade and native handlers under the same output
        ownership, fairness and pipeline rules.
        """
        if not self._ref.valid_context(context):
            return _INVALID
        if (
            not self._ref.pointer[].started
            or self._ref.pointer[].finished
            or self._ref.pointer[].response_kind != 1
        ):
            return _INVALID
        if (
            not self._ref.pointer[].suppress
            and self._ref.pointer[].response_sent
            != self._ref.pointer[].response_length
        ):
            return _INVALID
        if (
            self._ref.pointer[].body_finished
            and not self._ref.pointer[].close_after
            and self._ref.pointer[].position < self._ref.pointer[].end
            and self._ref.pointer[].output.length
            < self._ref.pointer[].output.limit
        ):
            # Use the existing zero-byte transport check: fd/context, cancel,
            # deadline and exclusive buffer lease checks, plus one budget unit.
            # No operation record or syscall is needed on this immediate path.
            var immediate = self._ref.pointer[].stream.try_write_empty(
                context,
                self._ref.pointer[].output.bytes,
                deadline=self.flush_deadline(),
            )
            if immediate:
                var error = immediate.value().err
                if error:
                    self.discard_unfinished()
                    self._ref.pointer[].fatal = True
                    return error
                self._ref.pointer[].queued_deadline = self.flush_deadline()
                self._ref.pointer[].queued_bytes = (
                    self._ref.pointer[].output.length
                )
                self._ref.pointer[].finished = True
                return 0
            # Budget exhausted: Transfer retains the output through its yield,
            # then flushes this batch before the next handler can run.
        var error = __await self.flush(context, stall_ns)
        if error:
            return error
        self._ref.pointer[].finished = True
        return 0

    __async def write(self, context: TaskContext[Int], chunk: BodyChunk) -> Int:
        if (
            not self._ref.valid_context(context)
            or not chunk.valid()
            or chunk.err
        ):
            return _INVALID
        var error = self.prepare_body(
            chunk._ref.pointer[].input._address(chunk._start), chunk.n
        )
        if error:
            return error
        return __await self.flush(context)

    __async def write_text(
        self, context: TaskContext[Int], text: StringSpan
    ) -> Int:
        if not self._ref.valid_context(context):
            return _INVALID
        var error = self.prepare_body(
            Int(text.unsafe_ptr()), text.byte_length()
        )
        if error:
            return error
        return __await self.flush(context)

    @no_inline
    def prepare_finish(self) -> Int:
        if not self._ref.valid():
            return _INVALID
        var state = self._ref.pointer
        if not state[].started or state[].finished:
            return _INVALID
        if (
            not state[].suppress
            and state[].response_kind == 1
            and state[].response_sent != state[].response_length
        ):
            state[].fatal = True
            return _INVALID
        state[].output.clear()
        if not state[].suppress and state[].response_kind == 2:
            _ = state[].output.append("0\r\n\r\n")
        return 0

    __async def finish(
        self, context: TaskContext[Int], stall_ns: Int = 0
    ) -> Int:
        if not self._ref.valid_context(context):
            return _INVALID
        var error = self.prepare_finish()
        if error:
            return error
        if self._ref.pointer[].output.length == 0:
            # Streaming callers bound each I/O stall, not the total response
            # duration. Their final empty write follows the same policy as
            # their body writes, while the service drain remains absolute.
            var deadline = (
                min(
                    perf_counter_ns() + stall_ns,
                    self._ref.pointer[].settings.drain_deadline,
                ) if stall_ns
                > 0 else self._ref.pointer[].write_deadline
            )
            var immediate = self._ref.pointer[].stream.try_write_empty(
                context,
                self._ref.pointer[].output.bytes,
                deadline=deadline,
            )
            if immediate:
                error = immediate.value().err
                if error:
                    self._ref.pointer[].fatal = True
                else:
                    self._ref.pointer[].finished = True
                return error
            # With no callback between the short lease and flush, the existing
            # Transfer now holds the same buffer across the required yield.
        error = __await self.flush(context, stall_ns)
        if not error:
            self._ref.pointer[].finished = True
        return error


comptime Handler = __async def(
    Request, BodyReader, ResponseWriter, TaskContext[Int]
) thin -> Int


struct DepartureWatch(TaskJob):
    comptime Result = Int
    var owner: ConnectionRef
    var parent: TaskContext[Int]

    def __init__(out self, owner: ConnectionRef, parent: TaskContext[Int]):
        self.owner = owner
        self.parent = parent

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        # ConnectionRef and the parent context retain both stable allocations
        # through every await. The enclosing connection joins us before close.
        var state = self.owner.pointer
        var deferred = UInt64(0)
        while not context.is_cancelled() and not self.parent.is_cancelled():
            var signal = state[].departure_changed.value()
            var epoch = signal.epoch()
            var generation = state[].departure_generation
            if (
                not generation
                or generation != state[].generation
                or deferred == generation
                or not state[].body_finished
                or state[].upgraded
            ):
                _ = __await signal.wait(context, epoch)
                continue
            if state[].position < state[].end:
                deferred = generation
                continue
            var step = state[].stream.peek(context)
            if step.n:
                # A later request takes precedence over orderly EOF. Preserve
                # both H1 input and transport-owned plaintext for its parser.
                deferred = generation
                continue
            if step.want == WANT_AGAIN:
                _ = __await context.checkpoint()
                continue
            if (
                step.err != ERR_TRANSPORT_BUSY
                and step.err != ERR_ARGUMENT
                and (step.err or not step.want)
            ):
                # Keep the cause before waking the cancelled parent. Otherwise
                # its blocked writer can mistake peer loss for service stop.
                state[].peer_departed = True
                _ = self.parent.handle().cancel()
                break
            # TLS transfers can need either readiness direction. A short timer
            # avoids installing a second wait on their socket or leasing their
            # driver across suspension. Plain TCP can wait directly for input.
            var timed = state[].stream.transport.custom() or Bool(step.err)
            _ = __await signal.wait(
                context,
                epoch,
                deadline=Optional[Int](
                    perf_counter_ns() + 50_000_000
                ) if timed else None,
                source=state[].stream.socket.source,
                want_read=not timed,
            )
        return TaskOutcome[Int].success(0)


struct Connection[handler: Handler](TaskJob):
    comptime Result = Int
    var state: ConnectionRef

    def __init__(
        out self,
        stream: ByteStream[Int],
        worker: Pointer[WorkerState, MutUntrackedOrigin],
        settings: Settings,
    ):
        self.state = ConnectionRef(stream, worker, settings)

    def __init__(
        out self,
        stream: TcpStream[Int],
        worker: Pointer[WorkerState, MutUntrackedOrigin],
        settings: Settings,
    ):
        self = Self(ByteStream(stream), worker, settings)

    __async def finish(self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        if self.state.pointer[].departure_children:
            self.state.pointer[].departure_generation = 0
            _ = (
                __await self.state.pointer[]
                .departure_children.value()
                .join_all(context, cancel=True)
            )
            self.state.pointer[].departure_changed.value().close()
            self.state.pointer[].departure_children = None
            self.state.pointer[].departure_changed = None
        if self.state.pointer[].queued_bytes:
            var writer = ResponseWriter(self.state.request())
            writer.discard_unfinished()
            _ = __await writer.flush(context)
        # No handler views remain valid while shutdown can suspend or the
        # bounded drain reuses input storage. The connection still owns state.
        self.state.pointer[].finishing = True
        if self.state.pointer[].stream.transport.custom():
            _ = __await self.state.pointer[].stream.shutdown(
                context,
                min(
                    self.state.pointer[].settings.drain_deadline,
                    perf_counter_ns() + self.state.pointer[].settings.write_ns,
                ),
            )
        if self.state.pointer[].needs_close_drain():
            var deadline = min(
                self.state.pointer[].settings.drain_deadline,
                perf_counter_ns() + CLOSE_DRAIN_NS,
            )
            var error = self.state.pointer[].stream.socket.shutdown_write()
            while (
                error == EINTR
                and perf_counter_ns() < deadline
                and not context.is_cancelled()
            ):
                _ = __await context.checkpoint()
                error = self.state.pointer[].stream.socket.shutdown_write()
            if not error:
                var discarded = (
                    self.state.pointer[].end - self.state.pointer[].position
                )
                # The retained connection owns the scratch buffer throughout
                # each read. HTTP is finished; TLS has sent close_notify. Only
                # discard raw TCP bytes here, without parsing or decrypting.
                while discarded < CLOSE_DRAIN_BYTES:
                    var result = (
                        __await self.state.pointer[].stream.socket.read(
                            context,
                            self.state.pointer[].input,
                            min(
                                self.state.pointer[].input.size(),
                                CLOSE_DRAIN_BYTES - discarded,
                            ),
                            deadline=deadline,
                        )
                    )
                    if result.err or result.n == 0:
                        break
                    discarded += result.n
                    self.state.pointer[].worker[].bytes_read += result.n
        self.state.pointer[].finish_connection()
        return TaskOutcome[Int].success(0)

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        self.state.pointer[].task = context.task
        if self.state.pointer[].stream.transport.custom():
            var opened = __await self.state.pointer[].stream.open(
                context,
                min(
                    self.state.pointer[].settings.drain_deadline,
                    perf_counter_ns() + self.state.pointer[].settings.head_ns,
                ),
            )
            if opened.err:
                return __await self.finish(context)
        while self.state.pointer[].next_request():
            var code = self.state.pointer[].parse_head()
            while code == _NEED_INPUT:
                if self.state.pointer[].queued_bytes:
                    code = __await ResponseWriter(self.state.request()).flush(
                        context
                    )
                    if code:
                        return __await self.finish(context)
                if self.state.pointer[].drain_rejected:
                    return __await self.finish(context)
                if self.state.pointer[].pending_read:
                    if (
                        not self.state.pointer[]
                        .pending_read.value()
                        .read_again(
                            context, self.state.pointer[].head_timeout()
                        )
                    ):
                        return __await self.finish(context)
                else:
                    self.state.pointer[].pending_read = (
                        self.state.pointer[].stream.read(
                            context,
                            self.state.pointer[].input,
                            deadline=self.state.pointer[].head_timeout(),
                        )
                    )
                _ = (
                    self.state.pointer[]
                    .pending_read.value()
                    .interrupt_on_timeout()
                )
                var result = __await self.state.pointer[].pending_read.value()
                if (
                    result.err == ERR_INTERRUPTED
                    and perf_counter_ns() >= self.state.pointer[].head_timeout()
                ):
                    result.err = ERR_TIMED_OUT
                code = self.state.pointer[].received(result)
                if code == 0:
                    code = self.state.pointer[].parse_head()
            var reference = self.state.request()
            if code:
                if code > 0:
                    self.state.pointer[].close_after = True
                    _ = __await ResponseWriter(reference).send(
                        context, code, ""
                    )
                if (
                    self.state.pointer[].head.length
                    and self.state.pointer[].worker[].on_rejected
                ):
                    # Copy the callback and POD arguments before entering the
                    # application; no WorkerState borrow spans this callback.
                    var callback = (
                        self.state.pointer[].worker[].on_rejected.value()
                    )
                    var application = self.state.pointer[].worker[].application
                    var status = self.state.pointer[].response_status
                    var began = self.state.pointer[].request_began
                    var complete = (
                        self.state.pointer[].finished
                        and not self.state.pointer[].fatal
                        and not context.is_cancelled()
                    )
                    callback(application, context, status, began, complete)
                return __await self.finish(context)
            if (
                not self.state.pointer[].worker[].draining
                and self.state.pointer[].settings.admission_deadline
                != 0x7FFFFFFFFFFFFFFF
                and perf_counter_ns()
                >= self.state.pointer[].settings.admission_deadline
            ):
                return __await self.finish(context)
            code = __await Self.handler(
                Request(reference),
                BodyReader(reference),
                ResponseWriter(reference),
                context,
            )
            if code or not self.state.pointer[].finished:
                if (
                    not self.state.pointer[].started
                    and not context.is_cancelled()
                    and code != -1
                    and code != -2
                ):
                    self.state.pointer[].close_after = True
                    _ = __await ResponseWriter(reference).send(
                        context,
                        code if code >= 400 and code <= 599 else 500,
                        "",
                    )
                return __await self.finish(context)
            if not self.state.pointer[].complete_request():
                return __await self.finish(context)
        return __await self.finish(context)
