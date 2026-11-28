"""One duplex I/O task per HTTP/2 connection; native tasks per active stream.

The codec owns framing and flow control. This driver owns transport readiness,
deadlines and child joins. It never lets blocked output stop input processing.
"""
from std.memory import OwnedPointer
from std.time import perf_counter_ns
from runtime.executor import TaskJob, TaskContext
from runtime.outcome import TaskOutcome
from runtime.scheduling import TaskId
from net.stream import ByteStream
from net.pump import BytePump
from net.packet import Packet
from net.transport import TransportStep, WANT_READ, WANT_WRITE, WANT_AGAIN
from http.connection import Settings, WorkerState
from .stream import Stream, ConnectionRef, Handler
from .codec import MAX_STREAMS, STREAM_WINDOW, OUTPUT_BATCH_FRAMES
from .frame import (
    Frame,
    PREFACE,
    MAX_FRAME,
    NEED_MORE,
    PROTOCOL_ERROR,
    SETTINGS_TIMEOUT,
    CANCEL,
)

comptime AGAIN = 4
comptime DONE = 8
comptime INPUT_BATCH_FRAMES = 16


def readiness(step: TransportStep) -> Int:
    return (
        1 if step.want
        == WANT_READ else 2 if step.want
        == WANT_WRITE else AGAIN if step.want
        == WANT_AGAIN else 0
    )


trait StreamJob(Deinitable, Movable):
    """Prepared stream dispatch, owned until its poll completes or child joins.

    poll runs synchronously on the connection task and must not suspend. A false
    result transfers this same prepared job into a child; run receives its new
    context. Escaped stream handles still check their stream generation.
    """

    def __init__(out self, stream: Stream, context: TaskContext[Int]):
        ...

    def poll(mut self, context: TaskContext[Int]) -> Bool:
        ...

    __async def run(mut self, context: TaskContext[Int]) -> Int:
        ...


struct HandlerJob[handler: Handler](StreamJob):
    comptime Result = Int
    var stream: Stream

    def __init__(out self, stream: Stream, context: TaskContext[Int]):
        self.stream = stream

    def poll(mut self, context: TaskContext[Int]) -> Bool:
        return False

    __async def run(mut self, context: TaskContext[Int]) -> Int:
        var result = __await Self.handler(self.stream, context)
        self.stream.handler_finished(result)
        return result


@fieldwise_init
struct SpawnedStream[J: StreamJob](TaskJob):
    comptime Result = Int
    var job: Self.J

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return TaskOutcome[Int].success(__await self.job.run(context))


struct Driver[handler: Handler, J: StreamJob = HandlerJob[handler]]:
    var reference: ConnectionRef
    var pump: BytePump[Int]
    var input: Packet
    var incoming: Frame
    var preface: Int
    var worker: Pointer[WorkerState, MutUntrackedOrigin]
    var head_deadline: Int
    var idle_deadline: Int
    var write_deadline: Int
    var block_deadline: Int
    var close_deadline: Int
    var discarded: Int
    var shutdown: Bool
    var closed: Bool

    def __init__(
        out self,
        stream: ByteStream[Int],
        context: TaskContext[Int],
        worker: Pointer[WorkerState, MutUntrackedOrigin],
        settings: Settings,
        secure: Bool,
        initial_window: Int = STREAM_WINDOW,
    ):
        self.reference = ConnectionRef(
            context, settings, secure, initial_window
        )
        self.reference.register_service(worker)
        self.reference.pointer[].peer_fd = stream.fd()
        self.pump = BytePump(stream, context)
        self.input = Packet(MAX_FRAME + 9, MAX_FRAME + 9)
        self.incoming = Frame()
        self.preface = 0
        self.worker = worker
        # H1's hand-counted allocations do not cover growable H2 stream state.
        # Mark this metric unavailable for a worker that serves any H2 traffic.
        worker[].allocations_complete = False
        self.head_deadline = min(
            perf_counter_ns() + settings.head_ns, settings.drain_deadline
        )
        self.idle_deadline = min(
            perf_counter_ns() + settings.idle_ns, settings.drain_deadline
        )
        self.write_deadline = 0
        self.block_deadline = 0
        self.close_deadline = 0
        self.discarded = 0
        self.shutdown = False
        self.closed = self.pump.error() != 0

    @no_inline
    def launch(self, context: TaskContext[Int]):
        var state = self.reference.pointer
        for active_at in range(len(state[].codec.active_slots)):
            var i = state[].codec.active_slots[active_at]
            if (
                state[].codec.slots[i].id
                and state[].tasks[i].slot < 0
                and not state[].codec.slots[i].joined
            ):
                if state[].codec.slots[i].reset or state[].codec.fatal:
                    state[].codec.slots[i].joined = True
                else:
                    state[].body_deadlines[
                        i
                    ] = 0 if state[].application_deadlines else min(
                        perf_counter_ns() + state[].settings.body_ns,
                        state[].settings.drain_deadline,
                    )
                    # The temporary binding is valid only during this poll.
                    # No whole-state borrow crosses application callbacks.
                    state[].tasks[i] = context.task
                    var job = Self.J(Stream(self.reference, i), context)
                    var done = job.poll(context)
                    state[].tasks[i] = TaskId()
                    if done:
                        state[].codec.slots[i].joined = True
                    else:
                        state[].tasks[i] = (
                            state[]
                            .children.spawn(context, SpawnedStream(job^), i)
                            .id
                        )
        _ = self.reference.reap(context)

    @no_inline
    def parse(mut self) -> Bool:
        var state = self.reference.pointer
        while self.preface < PREFACE.byte_length() and self.input.readable():
            var ptr = Pointer[UInt8, ImmUntrackedOrigin](
                unsafe_from_address=self.input.read_ptr()
            )
            if ptr[] != PREFACE.as_bytes()[self.preface]:
                self.closed = True
                return False
            self.preface += 1
            self.input.consume(1)
        if self.preface != PREFACE.byte_length():
            return False
        var count = 0
        while count < INPUT_BATCH_FRAMES and not state[].codec.fatal:
            var code = self.incoming.decode(self.input)
            if code == NEED_MORE:
                break
            if code:
                state[].codec.fail(code)
                break
            state[].codec.receive(self.incoming)
            count += 1
        # Waiters cannot run during this synchronous batch. One epoch change
        # covers all DATA, window, reset and control updates before returning.
        if count:
            state[].signal.notify()
        return count == INPUT_BATCH_FRAMES

    def deadline(self) -> Int:
        var state = self.reference.pointer
        var result = state[].settings.drain_deadline
        if not self.has_active_stream():
            result = min(result, self.idle_deadline)
        if not state[].codec.draining:
            result = min(result, state[].settings.admission_deadline)
        if self.preface < PREFACE.byte_length() or (
            not state[].codec.settings_acked and not state[].codec.fatal
        ):
            result = min(result, self.head_deadline)
        if self.write_deadline:
            result = min(result, self.write_deadline)
        if self.block_deadline:
            result = min(result, self.block_deadline)
        if self.close_deadline:
            result = min(result, self.close_deadline)
        for active_at in range(len(state[].codec.active_slots)):
            var i = state[].codec.active_slots[active_at]
            if (
                not state[].application_deadlines
                and state[].codec.slots[i].id
                and not state[].codec.slots[i].reset
            ):
                if (
                    not state[].codec.slots[i].remote_end
                    and state[].body_deadlines[i]
                ):
                    result = min(result, state[].body_deadlines[i])
                if (
                    not state[].codec.slots[i].wire_end
                    and state[].write_deadlines[i]
                ):
                    result = min(result, state[].write_deadlines[i])
        return result

    def has_active_stream(self) -> Bool:
        for active_at in range(
            len(self.reference.pointer[].codec.active_slots)
        ):
            var i = self.reference.pointer[].codec.active_slots[active_at]
            if (
                self.reference.pointer[].codec.slots[i].id
                and not self.reference.pointer[].codec.slots[i].reset
            ):
                return True
        return False

    @no_inline
    def turn(mut self, context: TaskContext[Int]) -> Int:
        var state = self.reference.pointer
        var now = perf_counter_ns()
        state[].codec.advance(now)
        if (
            self.closed
            or context.is_cancelled()
            or now >= state[].settings.drain_deadline
        ):
            return DONE
        if now >= state[].settings.admission_deadline:
            state[].codec.goaway()
        if (
            (not self.has_active_stream() and now >= self.idle_deadline)
            or (self.write_deadline and now >= self.write_deadline)
            or (self.block_deadline and now >= self.block_deadline)
            or (self.close_deadline and now >= self.close_deadline)
        ):
            return DONE
        if now >= self.head_deadline:
            if self.preface < PREFACE.byte_length():
                return DONE
            if not state[].codec.settings_acked and not state[].codec.fatal:
                state[].codec.fail(SETTINGS_TIMEOUT)
        for active_at in range(len(state[].codec.active_slots)):
            var i = state[].codec.active_slots[active_at]
            if (
                not state[].application_deadlines
                and state[].codec.slots[i].id
                and not state[].codec.slots[i].reset
            ):
                if (
                    not state[].codec.slots[i].remote_end
                    and state[].body_deadlines[i]
                    and now >= state[].body_deadlines[i]
                ) or (
                    not state[].codec.slots[i].wire_end
                    and state[].write_deadlines[i]
                    and now >= state[].write_deadlines[i]
                ):
                    state[].codec.reset(state[].codec.slots[i].id, CANCEL)
                    state[].signal.notify()
        var flags = 0
        if state[].flushed_completed != state[].codec.completed:
            # A previous flush can have sent the final bytes but requested
            # AGAIN, or been deferred by the pump's operation budget. Observe
            # its completion before a new read sees the peer's subsequent EOF
            # and closes the driver. A blocked flush still permits input.
            var prior = self.pump.flush()
            if prior.err:
                return DONE
            if not prior.want:
                state[].flushed_completed = state[].codec.completed
                state[].signal.notify()
            flags |= readiness(prior)
        flags |= AGAIN if not self.shutdown and self.parse() else 0
        if self.closed:
            return DONE
        self.launch(context)
        if state[].codec.block_stream and self.block_deadline == 0:
            self.block_deadline = min(
                now + state[].settings.head_ns, state[].settings.drain_deadline
            )
        elif not state[].codec.block_stream:
            self.block_deadline = 0
        if not state[].codec.fatal and not self.shutdown:
            var room = self.input.limit - self.input.readable()
            if room > 0:
                if not self.input.reserve(room):
                    return DONE
                var step = self.pump.poll(
                    False,
                    self.input.storage,
                    self.input.writable(),
                    self.input.end,
                )
                if step.err or (step.want == 0 and step.n == 0):
                    return DONE
                if step.n:
                    self.input.commit(step.n)
                    self.worker[].bytes_read += step.n
                    self.idle_deadline = min(
                        now + state[].settings.idle_ns,
                        state[].settings.drain_deadline,
                    )
                    flags |= AGAIN
                flags |= readiness(step)
        var pending = state[].codec.next_output(OUTPUT_BATCH_FRAMES)
        if pending:
            var step = self.pump.poll(
                True,
                state[].codec.output.storage,
                state[].codec.output.readable(),
                state[].codec.output.pos,
            )
            if step.err:
                return DONE
            if step.n:
                self.write_deadline = min(
                    now + state[].settings.write_ns,
                    state[].settings.drain_deadline,
                )
                var completed = state[].codec.completed
                state[].codec.written(step.n)
                self.worker[].requests += state[].codec.completed - completed
                self.worker[].bytes_written += step.n
                self.idle_deadline = min(
                    now + state[].settings.idle_ns,
                    state[].settings.drain_deadline,
                )
                state[].signal.notify()
                flags |= AGAIN
            flags |= readiness(step)
        var flush = self.pump.flush()
        if flush.err:
            return DONE
        if (
            not flush.want
            and state[].flushed_completed != state[].codec.completed
        ):
            state[].flushed_completed = state[].codec.completed
            state[].signal.notify()
        flags |= readiness(flush)
        if state[].codec.output.readable() or flush.want:
            if not self.write_deadline:
                self.write_deadline = min(
                    now + state[].settings.write_ns,
                    state[].settings.drain_deadline,
                )
        else:
            self.write_deadline = 0
        if (
            not state[].codec.output.readable()
            and not len(state[].codec.control)
            and (
                state[].codec.fatal
                or (state[].codec.draining and state[].codec.active() == 0)
            )
        ):
            if not self.shutdown:
                var step = self.pump.shutdown()
                if step.err:
                    return DONE
                flags |= readiness(step) | AGAIN
                self.shutdown = step.want == 0
            elif not flush.want:
                # Let the peer observe GOAWAY and the write-side close before
                # reclaiming a socket with unread input. Deadlines and a byte
                # cap bound the drain; no new requests are parsed here.
                if not self.close_deadline:
                    self.close_deadline = min(
                        now + state[].settings.write_ns,
                        state[].settings.drain_deadline,
                    )
                    self.discarded = self.input.readable()
                self.input.clear()
                if self.discarded >= 65536:
                    return DONE
                var step = self.pump.poll(
                    False,
                    self.input.storage,
                    min(self.input.storage.size(), 65536 - self.discarded),
                )
                if step.err or (step.want == 0 and step.n == 0):
                    return DONE
                self.discarded += step.n
                flags |= readiness(step) | (AGAIN if step.n else 0)
        return flags

    @no_inline
    def begin_close(self):
        self.reference.unregister_service()
        self.reference.pointer[].closed = True
        self.reference.pointer[].peer_fd = -1
        self.reference.pointer[].codec.discard_output()
        for i in range(MAX_STREAMS):
            if self.reference.pointer[].codec.slots[i].id:
                self.reference.pointer[].codec.discard(i)
        self.reference.pointer[].signal.notify()
        self.pump.close()


struct Connection[handler: Handler, J: StreamJob = HandlerJob[handler]](
    TaskJob
):
    comptime Result = Int
    var stream: ByteStream[Int]
    var worker: Pointer[WorkerState, MutUntrackedOrigin]
    var settings: Settings
    var secure: Bool
    var opened: Bool
    var initial_window: Int

    def __init__(
        out self,
        stream: ByteStream[Int],
        worker: Pointer[WorkerState, MutUntrackedOrigin],
        settings: Settings,
        secure: Bool = False,
        opened: Bool = False,
        initial_window: Int = STREAM_WINDOW,
    ):
        self.stream = stream
        self.worker = worker
        self.settings = settings
        self.secure = secure
        self.opened = opened
        self.initial_window = initial_window

    @no_inline
    def complete(self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        _ = self.stream.close()
        self.worker[].active -= 1
        return TaskOutcome[Int].success(0)

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        if not self.opened and self.stream.transport.custom():
            var result = __await self.stream.open(
                context,
                min(
                    self.settings.drain_deadline,
                    perf_counter_ns() + self.settings.head_ns,
                ),
            )
            if result.err:
                return self.complete(context)
        var driver = OwnedPointer(
            Driver[Self.handler, Self.J](
                self.stream,
                context,
                self.worker,
                self.settings,
                self.secure,
                self.initial_window,
            )
        )
        while True:
            var epoch = driver[].reference.pointer[].signal.epoch()
            var flags = driver[].turn(context)
            if flags & DONE:
                break
            if not __await context.checkpoint():
                break
            if not (flags & AGAIN):
                var wake = (
                    __await driver[]
                    .reference.pointer[]
                    .signal.wait(
                        context,
                        epoch,
                        driver[].deadline(),
                        self.stream.socket.source,
                        Bool(flags & 1),
                        Bool(flags & 2),
                    )
                )
                if not wake.is_success():
                    break
        driver[].begin_close()
        while driver[].reference.reap(context):
            _ = (
                __await driver[]
                .reference.pointer[]
                .children.cleanup_wait(context)
            )
        driver[].reference.pointer[].signal.close()
        _ = driver^
        return self.complete(context)
