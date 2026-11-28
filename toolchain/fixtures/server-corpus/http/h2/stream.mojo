"""Retained HTTP/2 stream handles and worker-local handler ownership.

Handles retain the connection allocation, not a slot pointer. Each access checks
its slot generation. All raw pointers are used synchronously; no slot borrow or
whole-worker borrow spans a callback or suspension.
"""
from std.memory import OwnedPointer
from std.collections import Optional
from std.os import abort
from std.time import perf_counter_ns
from platform.socket import PeerAddress
from runtime.executor import (
    TaskContext,
    Worker,
    RUNNING,
    TIMED_OUT,
    CLOSED,
)
from runtime.scheduling import TaskId
from runtime.signal import WakeSignal
from runtime.outcome import TaskOutcome
from runtime.scope import ChildScope
from runtime.resources import ResourceLink, ResourceRegistry
from net.buffer import ByteBuffer
from .codec import Codec, MAX_STREAMS, STREAM_WINDOW, WOULD_BLOCK, INVALID
from .hpack import equal, Field
from .frame import INTERNAL_ERROR, CANCEL
from http.connection import Settings, WorkerState

comptime TIMEOUT = -3
comptime CANCELLED = -4


def wake_error(var outcome: TaskOutcome[Int]) -> Int:
    if outcome.kind == TaskOutcome[Int].CANCELLED:
        return CANCELLED
    if not outcome.is_success():
        return INVALID
    var reason = outcome.take_value()
    return (
        TIMEOUT if reason == TIMED_OUT else INVALID if reason == CLOSED else 0
    )


def path_matches(bytes: List[UInt8], path: StringSpan) -> Bool:
    var count = 0
    while count < len(bytes) and bytes[count] != 63:
        count += 1
    if count != path.byte_length():
        return False
    for i in range(count):
        if bytes[i] != path.as_bytes()[i]:
            return False
    return True


struct State:
    var refs: Int
    var codec: Codec
    var signal: WakeSignal[Int]
    var children: ChildScope[Int]
    var tasks: List[TaskId]
    var body_deadlines: List[Int]
    var write_deadlines: List[Int]
    var settings: Settings
    var closed: Bool
    # Borrowed descriptor for connection metadata only, never I/O ownership.
    # Driver sets it while alive and clears it before closing its transport.
    var peer_fd: Int
    var peer: PeerAddress
    var application_deadlines: Bool
    var buffered_body_bytes: Int
    # Highest END_STREAM sequence fully flushed by the byte transport.
    # Codec wire_end alone means plaintext was accepted by that transport.
    var flushed_completed: Int
    var service: Optional[Pointer[WorkerState, MutUntrackedOrigin]]
    var drain_link: ResourceLink

    def __init__(
        out self,
        context: TaskContext[Int],
        settings: Settings,
        secure: Bool,
        initial_window: Int = STREAM_WINDOW,
    ):
        self.refs = 1
        self.codec = Codec(secure, initial_window)
        self.signal = WakeSignal(context.worker)
        self.children = ChildScope(context)
        self.tasks = List[TaskId](length=MAX_STREAMS, fill=TaskId())
        self.body_deadlines = List[Int](length=MAX_STREAMS, fill=0)
        self.write_deadlines = List[Int](length=MAX_STREAMS, fill=0)
        self.settings = settings
        self.closed = False
        self.peer_fd = -1
        self.peer = PeerAddress()
        self.application_deadlines = False
        self.buffered_body_bytes = 0
        self.flushed_completed = 0
        self.service = None
        self.drain_link = ResourceLink()

    def __deinit__(deinit self):
        if self.drain_link.registered:
            ResourceRegistry.remove(
                Pointer(
                    to=self.service.value()[].drain_connections
                ).unsafe_origin_cast[MutUntrackedOrigin](),
                Pointer(to=self.drain_link).unsafe_origin_cast[
                    MutUntrackedOrigin
                ](),
            )
        for task in self.tasks:
            if task.slot >= 0:
                abort("HTTP/2 state reclaimed before handler join")


def _drain_connection(address: Int):
    var state = Pointer[State, MutUntrackedOrigin](unsafe_from_address=address)
    if state[].closed:
        return
    state[].settings.drain_deadline = min(
        state[].settings.drain_deadline,
        state[].service.value()[].drain_deadline,
    )
    state[].settings.admission_deadline = perf_counter_ns()
    state[].codec.goaway()
    state[].signal.notify()


struct ConnectionRef(ImplicitlyCopyable):
    var pointer: Pointer[State, MutUntrackedOrigin]

    def __init__(
        out self,
        context: TaskContext[Int],
        settings: Settings,
        secure: Bool,
        initial_window: Int = STREAM_WINDOW,
    ):
        var owner = OwnedPointer(
            State(context, settings, secure, initial_window)
        )
        self.pointer = owner^.unsafe_take_allocation().unsafe_leak()

    def register_service(
        self, service: Pointer[WorkerState, MutUntrackedOrigin]
    ):
        self.pointer[].service = service
        self.pointer[].application_deadlines = service[].application != 0
        self.pointer[].drain_link = ResourceLink(
            Int(self.pointer), _drain_connection
        )
        if service[].draining:
            _drain_connection(Int(self.pointer))
        else:
            ResourceRegistry.insert(
                Pointer(to=service[].drain_connections).unsafe_origin_cast[
                    MutUntrackedOrigin
                ](),
                Pointer(to=self.pointer[].drain_link).unsafe_origin_cast[
                    MutUntrackedOrigin
                ](),
            )

    def unregister_service(self):
        if self.pointer[].drain_link.registered:
            ResourceRegistry.remove(
                Pointer(
                    to=self.pointer[].service.value()[].drain_connections
                ).unsafe_origin_cast[MutUntrackedOrigin](),
                Pointer(to=self.pointer[].drain_link).unsafe_origin_cast[
                    MutUntrackedOrigin
                ](),
            )

    def __init__(out self, *, copy: Self):
        self.pointer = copy.pointer
        if self.pointer[].refs >= (1 << 62):
            abort("HTTP/2 reference count exhausted")
        self.pointer[].refs += 1

    def __deinit__(deinit self):
        self.pointer[].refs -= 1
        if self.pointer[].refs == 0:
            _ = OwnedPointer[State](unsafe_from_raw_pointer=self.pointer)

    @no_inline
    def reap(self, context: TaskContext[Int]) -> Int:
        var state = self.pointer
        while True:
            var ready = state[].children.take_ready()
            if not ready:
                break
            var child = ready.take()
            var slot = child.tag
            if (
                slot < 0
                or slot >= MAX_STREAMS
                or state[].tasks[slot] != child.task.id
            ):
                abort("completed HTTP/2 child has no matching stream slot")
            state[].tasks[slot] = TaskId()
            state[].codec.slots[slot].joined = True
        var at = 0
        while at < len(state[].codec.active_slots):
            var i = state[].codec.active_slots[at]
            var task = state[].tasks[i]
            if task.slot >= 0 and (
                state[].closed
                or state[].codec.fatal
                or state[].codec.slots[i].reset
            ):
                _ = context.worker[].cancel(task)
            if state[].codec.slots[i].joined:
                # A completed response may deliberately stop an unread request.
                if (
                    state[].codec.slots[i].wire_end
                    and not state[].codec.slots[i].remote_end
                    and not state[].codec.slots[i].reset
                ):
                    state[].codec.reset(state[].codec.slots[i].id, 0)
                if state[].codec.release(i):
                    state[].body_deadlines[i] = 0
                    state[].write_deadlines[i] = 0
                    # Release swaps the final active slot into this position.
                    continue
            at += 1
        return state[].children.pending()


struct Stream(ImplicitlyCopyable):
    var reference: ConnectionRef
    var slot: Int
    var generation: UInt64

    def __init__(out self, reference: ConnectionRef, slot: Int):
        self.reference = reference
        self.slot = slot
        self.generation = reference.pointer[].codec.slots[slot].generation

    def valid(self) -> Bool:
        return (
            not self.reference.pointer[].closed
            and self.reference.pointer[].codec.valid(self.slot, self.generation)
        )

    def valid_context(self, context: TaskContext[Int]) -> Bool:
        return (
            self.valid()
            and context.worker
            == self.reference.pointer[].signal._state[].worker
            and context.worker[].valid(context.task)
            and self.reference.pointer[].tasks[self.slot] == context.task
            and context.worker[].record(context.task)[].state == RUNNING
            and not context.is_cancelled()
        )

    def path_is(self, path: StringSpan) -> Bool:
        return self.valid() and path_matches(
            self.reference.pointer[].codec.slots[self.slot].request.path, path
        )

    def method_is(self, method: StringSpan) -> Bool:
        return self.valid() and equal(
            self.reference.pointer[].codec.slots[self.slot].request.method,
            method,
        )

    def content_length(self) -> Int:
        return (
            self.reference.pointer[]
            .codec.slots[self.slot]
            .request.content_length if self.valid() else -1
        )

    def deadline(self, body: Bool) -> Int:
        var stored = (
            self.reference.pointer[]
            .body_deadlines[self.slot] if body else self.reference.pointer[]
            .write_deadlines[self.slot]
        )
        if stored:
            return stored
        return min(
            self.reference.pointer[].settings.drain_deadline,
            perf_counter_ns()
            + (
                self.reference.pointer[]
                .settings.body_ns if body else self.reference.pointer[]
                .settings.write_ns
            ),
        )

    @no_inline
    def poll_read(
        self, context: TaskContext[Int], buffer: ByteBuffer, credit: Bool = True
    ) -> Int:
        if not self.valid_context(context):
            return CANCELLED if context.is_cancelled() else INVALID
        var result = self.reference.pointer[].codec.read(
            self.slot, buffer._address(0), buffer.size(), credit
        )
        if result > 0:
            self.reference.pointer[].signal.notify()
        return result

    __async def read(
        self, context: TaskContext[Int], buffer: ByteBuffer, credit: Bool = True
    ) -> Int:
        if buffer.size() == 0 or not buffer._acquire():
            return INVALID
        var deadline = self.deadline(True)
        while True:
            var epoch = self.reference.pointer[].signal.epoch()
            var result = self.poll_read(context, buffer, credit)
            if result != WOULD_BLOCK:
                buffer._release()
                return result
            var wake = __await self.reference.pointer[].signal.wait(
                context, epoch, deadline
            )
            var error = wake_error(wake^)
            if error:
                buffer._release()
                return error

    @no_inline
    def poll_start(
        self,
        context: TaskContext[Int],
        status: Int,
        length: Int,
        content_type: StringSpan,
        extra: List[Field] = List[Field](),
    ) -> Int:
        if not self.valid_context(context):
            return CANCELLED if context.is_cancelled() else INVALID
        var result = self.reference.pointer[].codec.start(
            self.slot, status, length, content_type, extra
        )
        if result == 0:
            self.reference.pointer[].write_deadlines[self.slot] = self.deadline(
                False
            )
            self.reference.pointer[].signal.notify()
        return result

    __async def start(
        self,
        context: TaskContext[Int],
        status: Int,
        length: Int = -1,
        content_type: StringSpan = "text/plain",
        extra: List[Field] = List[Field](),
    ) -> Int:
        var deadline = self.deadline(False)
        while True:
            var epoch = self.reference.pointer[].signal.epoch()
            var result = self.poll_start(
                context, status, length, content_type, extra
            )
            if result != WOULD_BLOCK:
                return result
            var wake = __await self.reference.pointer[].signal.wait(
                context, epoch, deadline
            )
            var error = wake_error(wake^)
            if error:
                return error

    @no_inline
    def poll_write(
        self,
        context: TaskContext[Int],
        buffer: ByteBuffer,
        count: Int,
        offset: Int,
    ) -> Int:
        if not self.valid_context(context):
            return CANCELLED if context.is_cancelled() else INVALID
        var result = self.reference.pointer[].codec.write(
            self.slot, buffer._address(offset), count
        )
        if result >= 0:
            self.reference.pointer[].signal.notify()
        return result

    __async def write(
        self,
        context: TaskContext[Int],
        buffer: ByteBuffer,
        count: Int = -1,
        stall_ns: Int = 0,
    ) -> Int:
        var size = buffer.size() if count < 0 else count
        if (
            count < -1
            or size < 0
            or size > buffer.size()
            or not buffer._acquire()
        ):
            return INVALID
        var deadline = self.deadline(False)
        if stall_ns > 0:
            deadline = min(
                perf_counter_ns() + stall_ns,
                self.reference.pointer[].settings.drain_deadline,
            )
        var offset = 0
        while offset < size:
            var epoch = self.reference.pointer[].signal.epoch()
            var result = self.poll_write(context, buffer, size - offset, offset)
            if result == WOULD_BLOCK:
                var wake = __await self.reference.pointer[].signal.wait(
                    context, epoch, deadline
                )
                var error = wake_error(wake^)
                if error:
                    buffer._release()
                    return error
            elif result < 0:
                buffer._release()
                return result
            else:
                offset += result
                if stall_ns > 0 and result > 0:
                    deadline = min(
                        perf_counter_ns() + stall_ns,
                        self.reference.pointer[].settings.drain_deadline,
                    )
                if not __await context.checkpoint():
                    buffer._release()
                    return CANCELLED
        buffer._release()
        return 0

    @no_inline
    def finish(self, context: TaskContext[Int]) -> Int:
        if not self.valid_context(context):
            return CANCELLED if context.is_cancelled() else INVALID
        var result = self.reference.pointer[].codec.finish(self.slot)
        self.reference.pointer[].signal.notify()
        return result

    def response_flushed(self) -> Bool:
        # Completion is historical, not permission for more I/O. The client
        # can close/reset after receiving END_STREAM but before this task runs.
        # Keep the generation check so a later slot can never satisfy the wait.
        if (
            self.slot < 0
            or self.slot >= MAX_STREAMS
            or self.reference.pointer[].codec.slots[self.slot].id == 0
            or self.reference.pointer[].codec.slots[self.slot].generation
            != self.generation
        ):
            return False
        var order = self.reference.pointer[].codec.slots[self.slot].wire_order
        return order > 0 and order <= self.reference.pointer[].flushed_completed

    __async def flush_response(self, context: TaskContext[Int]) -> Int:
        """Wait for this stream's final frame and pending transport bytes.

        The handler task retains its slot until this generation-checked wait
        returns. Other streams keep running; no connection lease is borrowed.
        """
        var deadline = self.deadline(False)
        while True:
            var epoch = self.reference.pointer[].signal.epoch()
            if (
                context.worker
                != self.reference.pointer[].signal._state[].worker
                or not context.worker[].valid(context.task)
                or self.reference.pointer[].tasks[self.slot] != context.task
            ):
                return INVALID
            if self.response_flushed():
                return 0
            if not self.valid_context(context):
                return CANCELLED if context.is_cancelled() else INVALID
            var wake = __await self.reference.pointer[].signal.wait(
                context, epoch, deadline
            )
            var error = wake_error(wake^)
            if error:
                return 0 if self.response_flushed() else error

    @no_inline
    def handler_finished(self, code: Int):
        if self.valid() and (
            code or not self.reference.pointer[].codec.slots[self.slot].finished
        ):
            self.reference.pointer[].codec.reset(
                self.reference.pointer[].codec.slots[self.slot].id,
                CANCEL if code == TIMEOUT
                or code == CANCELLED else INTERNAL_ERROR,
            )
        self.reference.pointer[].signal.notify()

    __async def send(
        self, context: TaskContext[Int], status: Int, text: StringSpan
    ) -> Int:
        var buffer = ByteBuffer(text.byte_length())
        for i in range(text.byte_length()):
            _ = buffer.set(i, Int(text.as_bytes()[i]))
        var result = __await self.start(context, status, buffer.size())
        if not result:
            result = __await self.write(context, buffer)
        if not result:
            result = self.finish(context)
        return result


comptime Handler = __async def(Stream, TaskContext[Int]) thin -> Int
