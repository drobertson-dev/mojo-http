"""Transport direction changes, retained callback state and failure ownership."""

from std.collections import Optional
from std.testing import assert_equal, assert_true, assert_false
from std.time import perf_counter_ns
from platform.socket import socket_pair, send, recv, EINTR
from runtime.executor import Executor, TaskContext, TaskJob, NOTIFIED
from runtime.outcome import TaskOutcome
from runtime.executor import TaskHandle
from runtime.storage import RawPtr
from net.buffer import ByteBuffer
from net.tcp import (
    TcpStream,
    Transfer,
    ERR_CANCELLED,
    ERR_CLOSED,
    ERR_TIMED_OUT,
    ERR_TRANSPORT_BUSY,
    ERR_TRANSPORT_RESULT,
    ERR_WRONG_WORKER,
)
from net.stream import ByteStream
from net.transport import (
    ByteTransport,
    TransportStep,
    WANT_READ,
    WANT_WRITE,
    WANT_AGAIN,
    TRANSPORT_OPEN,
    TRANSPORT_SHUTDOWN,
)


struct Fake(Movable):
    var stats: ByteBuffer
    var mode: Int
    var stage: Int
    var scratch: Array[UInt8, 1]

    def __init__(out self, stats: ByteBuffer, mode: Int):
        self.stats = stats
        self.mode = mode
        self.stage = 0
        self.scratch = Array[UInt8, 1](fill=0)

    def __deinit__(deinit self):
        _ = self.stats.set(0, self.stats.get(0) + 1)


@no_inline
def fake_poll(
    raw: RawPtr, fd: Int, mode: Int, address: Int, count: Int
) -> TransportStep:
    var size = count
    var state = raw.unsafe_bitcast[Fake]()
    _ = state[].stats.set(1, state[].stats.get(1) + 1)
    if state[].mode == 0:
        if state[].stage == 0:
            state[].stage = 1
            return TransportStep(0, 0, WANT_WRITE)
        if state[].stage == 1:
            state[].stage = 2
            return TransportStep(0, 0, WANT_READ)
    elif state[].mode == 1:
        if state[].stage == 0:
            state[].stage = 1
            return TransportStep(0, 0, WANT_READ)
        if state[].stage == 1:
            var n = recv(fd, Int(state[].scratch.unsafe_ptr()), 1)
            if n < 0:
                return TransportStep(0, 0, WANT_READ)
            if n != 1 or state[].scratch[0] != 77:
                return TransportStep(0, 99)
            state[].stage = 2
        size = min(count, 3)
    elif state[].mode == 2:
        return TransportStep(0, 0, WANT_READ)
    elif state[].mode == 3:
        return TransportStep(count + 1, 0)
    elif state[].mode == 4:
        return TransportStep(0, 0)
    elif state[].mode == 5 and state[].stage == 0:
        state[].stage = 1
        return TransportStep(0, EINTR)
    elif state[].mode == 6:
        return TransportStep(1, 0, WANT_READ)
    elif state[].mode == 7:
        return TransportStep(0, 0, 99)
    elif state[].mode == 8:
        if state[].stage == 0:
            state[].stage = 1
            return ByteTransport().poll(fd, mode, address, 3)
        return TransportStep(0, 0, WANT_READ)
    elif state[].mode == 9:
        return TransportStep(0, 0, WANT_AGAIN)
    elif state[].mode == 10:
        if address != 0 or count != 0:
            return TransportStep(0, 99)
        state[].stage += 1
        if mode == TRANSPORT_OPEN:
            if state[].stage <= 3:
                return TransportStep(0, 0, WANT_AGAIN)
            if state[].stage == 4:
                return TransportStep(0, 0, WANT_READ)
            if state[].stage == 5:
                return TransportStep(0, 0, WANT_WRITE)
        elif mode == TRANSPORT_SHUTDOWN:
            if state[].stage == 7:
                return TransportStep(0, 0, WANT_AGAIN)
        else:
            return TransportStep(0, 99)
        return TransportStep(0, 0)
    return ByteTransport().poll(fd, mode, address, size)


@fieldwise_init
struct Read(TaskJob):
    comptime Result = Int
    var stream: ByteStream[Int]
    var buffer: ByteBuffer
    var deadline: Optional[Int]

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var got = __await self.stream.read(
            context, self.buffer, deadline=self.deadline
        )
        return TaskOutcome[Int].success(got.err if got.err else got.n)


@fieldwise_init
struct Write(TaskJob):
    comptime Result = Int
    var stream: ByteStream[Int]
    var buffer: ByteBuffer
    var deadline: Optional[Int]

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var got = __await self.stream.write_all(
            context, self.buffer, deadline=self.deadline
        )
        # Preserve partial progress for the partial-write timeout test.
        if got.err == ERR_TIMED_OUT and got.n:
            return TaskOutcome[Int].success(1000 + got.n)
        return TaskOutcome[Int].success(got.err if got.err else got.n)


def pair(ex: Executor[Int]) raises -> Tuple[TcpStream[Int], TcpStream[Int]]:
    var a = -1
    var b = -1
    assert_equal(socket_pair(a, b), 0)
    return (
        TcpStream(ex.worker, ex.worker[].io.value().adopt(a)),
        TcpStream(ex.worker, ex.worker[].io.value().adopt(b)),
    )


def result(ex: Executor[Int], task: TaskHandle[Int]) raises -> Int:
    var outcome = ex.take_result(task)
    assert_true(outcome.is_success())
    return outcome.take_value()


def test_direction_changes(persistent: Bool) raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    if persistent:
        ex.worker[].io.value().use_persistent_filters()
    var ends = pair(ex)
    var stats = ByteBuffer(2)
    var stream = ByteStream(ends[0], Fake(stats, 0), fake_poll)
    var buffer = ByteBuffer(5)
    var task = ex.spawn(Read(stream, buffer, perf_counter_ns() + 1_000_000_000))
    _ = ex.turn(perf_counter_ns(), 1)
    var first = ex.wait_token(task).value()
    var first_ticket = ex.worker[].record(task.id)[].io_ticket
    assert_true(
        ex.worker[]
        .io.value()
        .registration(ex.worker[].record(task.id)[].io_source, first_ticket)
        .value()
        .write
    )
    _ = ex.turn(perf_counter_ns(), 1)
    var next_ticket = ex.worker[].record(task.id)[].io_ticket
    assert_true(first_ticket != next_ticket)
    assert_false(
        ex.worker[]
        .io.value()
        .registration(ex.worker[].record(task.id)[].io_source, next_ticket)
        .value()
        .write
    )
    assert_false(ex.wake(first))
    assert_true(buffer.busy())
    var output = Array[UInt8, 5](fill=38)
    assert_equal(send(ends[1].fd(), Int(output.unsafe_ptr()), 5), 5)
    assert_true(ex.run())
    assert_equal(result(ex, task), 5)
    assert_false(buffer.busy())
    for i in range(5):
        assert_equal(buffer.get(i), 38)
    assert_equal(stats.get(0), 0)
    assert_equal(stats.get(1), 3)
    assert_equal(ex.worker[].io.value().active_waits, 0)
    _ = stream^
    assert_equal(stats.get(0), 1)
    _ = output^
    ex.close()
    # Keep socket owners through raw-fd calls and peer-side activity.
    _ = ends^


def test_short_write_and_busy(persistent: Bool) raises:
    var ex = Executor[Int](real_time=True, operation_budget=2)
    ex.enable_io()
    if persistent:
        ex.worker[].io.value().use_persistent_filters()
    var ends = pair(ex)
    var stats = ByteBuffer(2)
    var stream = ByteStream(ends[0], Fake(stats, 1), fake_poll)
    var output = ByteBuffer(17)
    assert_true(output.fill(95))
    var task = ex.spawn(
        Write(stream, output, perf_counter_ns() + 1_000_000_000)
    )
    _ = ex.turn(perf_counter_ns(), 1)
    var ticket = ex.worker[].record(task.id)[].io_ticket
    assert_false(
        ex.worker[]
        .io.value()
        .registration(ex.worker[].record(task.id)[].io_source, ticket)
        .value()
        .write
    )
    var other = ByteBuffer(8)
    var busy = ex.spawn(Read(stream, other, None))
    _ = ex.turn(perf_counter_ns(), 1)
    assert_equal(result(ex, busy), ERR_TRANSPORT_BUSY)
    assert_false(other.busy())
    assert_true(output.busy())
    assert_true(stream.fd() >= 0)
    var signal = Array[UInt8, 1](fill=77)
    assert_equal(send(ends[1].fd(), Int(signal.unsafe_ptr()), 1), 1)
    assert_true(ex.run())
    assert_equal(result(ex, task), 17)
    var input = Array[UInt8, 17](fill=0)
    assert_equal(recv(ends[1].fd(), Int(input.unsafe_ptr()), 17), 17)
    for i in range(17):
        assert_equal(input[i], UInt8(95))
    assert_true(stats.get(1) >= 7)
    assert_false(output.busy())
    assert_equal(ex.worker[].io.value().active_waits, 0)
    _ = stream^
    assert_equal(stats.get(0), 1)
    _ = signal^
    _ = input^
    ex.close()
    # Keep socket owners through raw-fd calls and peer-side activity.
    _ = ends^


@fieldwise_init
struct Temporary(TaskJob):
    comptime Result = Int
    var socket: TcpStream[Int]
    var stats: ByteBuffer

    @no_inline
    def operation(self, context: TaskContext[Int]) -> Transfer[Int]:
        var stream = ByteStream(self.socket, Fake(self.stats, 2), fake_poll)
        return stream.read(context, ByteBuffer(9))

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var got = __await self.operation(context)
        return TaskOutcome[Int].success(got.err)


def test_temporary_and_cancellation() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var ends = pair(ex)
    var stats = ByteBuffer(2)
    var task = ex.spawn(Temporary(ends[0], stats))
    _ = ex.turn(perf_counter_ns(), 1)
    assert_equal(stats.get(0), 0)
    var old = ex.wait_token(task).value()
    assert_true(ex.cancel(task))
    assert_true(ex.run())
    assert_equal(result(ex, task), ERR_CANCELLED)
    assert_equal(stats.get(0), 1)
    assert_equal(ends[0].fd(), -1)
    assert_false(ex.wake(old))
    # Reuse the same source slot and a task slot. The old token remains dead.
    var replacement = pair(ex)
    assert_equal(replacement[0].source.slot, ends[0].source.slot)
    assert_true(replacement[0].source != ends[0].source)
    var buffer = ByteBuffer(1)
    var next = ex.spawn(Read(ByteStream(replacement[0]), buffer, None))
    _ = ex.turn(perf_counter_ns(), 1)
    assert_false(ex.wake(old))
    assert_true(buffer.busy())
    _ = replacement[0].close()
    assert_true(ex.run())
    assert_equal(result(ex, next), ERR_CLOSED)
    assert_false(buffer.busy())
    ex.close()
    # Keep socket owners through raw-fd calls and peer-side activity.
    _ = ends^
    _ = replacement^


def test_timeout_scope_and_invalid() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var ends = pair(ex)
    var stats = ByteBuffer(2)
    var stream = ByteStream(ends[0], Fake(stats, 2), fake_poll)
    var buffer = ByteBuffer(7)
    var wrong = Executor[Int](real_time=True)
    wrong.enable_io()
    var other = wrong.spawn(Read(stream, buffer, None))
    assert_true(wrong.run())
    assert_equal(result(wrong, other), ERR_WRONG_WORKER)
    assert_equal(stats.get(1), 0)
    var task = ex.spawn(Read(stream, buffer, perf_counter_ns() + 2_000_000))
    assert_true(ex.run())
    assert_equal(result(ex, task), ERR_TIMED_OUT)
    assert_equal(stream.fd(), -1)
    assert_false(buffer.busy())
    assert_equal(len(ex.worker[].timers), 0)
    var stale = ex.spawn(Read(stream, buffer, None))
    assert_true(ex.run())
    assert_equal(result(ex, stale), ERR_CLOSED)
    _ = stream^
    assert_equal(stats.get(0), 1)
    var scoped_ends = pair(ex)
    var scoped = ByteStream(scoped_ends[0], Fake(stats, 2), fake_poll)
    _ = ex.spawn(Read(scoped, buffer, None))
    _ = ex.turn(perf_counter_ns(), 1)
    ex.close()
    assert_false(buffer.busy())
    assert_equal(scoped.fd(), -1)
    _ = scoped^
    assert_equal(stats.get(0), 2)

    for mode in range(3, 8):
        var check = Executor[Int](real_time=True)
        check.enable_io()
        var sockets = pair(check)
        var transport = ByteStream(sockets[0], Fake(stats, mode), fake_poll)
        var write = check.spawn(Write(transport, buffer, None))
        assert_true(check.run())
        var expected = ERR_TRANSPORT_RESULT
        if mode == 4:
            expected = ERR_CLOSED
        elif mode == 5:
            expected = 7
        assert_equal(result(check, write), expected)
        assert_false(buffer.busy())
        if mode != 5:
            assert_equal(transport.fd(), -1)
        check.close()
        _ = sockets^
    # Keep socket owners through raw-fd calls and peer-side activity.
    _ = ends^
    _ = scoped_ends^


def test_partial_timeout() raises:
    var ex = Executor[Int](real_time=True, operation_budget=1)
    ex.enable_io()
    var ends = pair(ex)
    var stats = ByteBuffer(2)
    var stream = ByteStream(ends[0], Fake(stats, 8), fake_poll)
    var buffer = ByteBuffer(17)
    assert_true(buffer.fill(90))
    var task = ex.spawn(Write(stream, buffer, perf_counter_ns() + 2_000_000))
    assert_true(ex.run())
    assert_equal(result(ex, task), 1003)
    assert_false(buffer.busy())
    assert_equal(stream.fd(), -1)
    assert_equal(len(ex.worker[].timers), 0)
    assert_equal(ex.worker[].io.value().active_waits, 0)
    ex.close()
    # Keep socket owners through raw-fd calls and peer-side activity.
    _ = ends^


@fieldwise_init
struct Control(TaskJob):
    comptime Result = Int
    var stream: ByteStream[Int]
    var shutdown: Bool
    var deadline: Optional[Int]

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        if self.shutdown:
            var got = __await self.stream.shutdown(context, self.deadline)
            return TaskOutcome[Int].success(got.err)
        var got = __await self.stream.open(context, self.deadline)
        return TaskOutcome[Int].success(got.err)


def test_buffered_progress_budget_and_cancel() raises:
    var ex = Executor[Int](real_time=True, operation_budget=1)
    ex.enable_io()
    var ends = pair(ex)
    var stats = ByteBuffer(2)
    var stream = ByteStream(ends[0], Fake(stats, 9), fake_poll)
    var task = ex.spawn(Control(stream, False, None))
    _ = ex.turn(perf_counter_ns(), 1)
    assert_equal(stats.get(1), 1)
    assert_equal(ex.worker[].io.value().active_waits, 0)
    assert_equal(len(ex.worker[].timers), 0)
    var buffer = ByteBuffer(1)
    var busy = ex.spawn(Read(stream, buffer, None))
    _ = ex.turn(perf_counter_ns(), 2)
    assert_equal(result(ex, busy), ERR_TRANSPORT_BUSY)
    assert_false(buffer.busy())
    assert_true(ex.cancel(task))
    assert_true(ex.run())
    assert_equal(result(ex, task), ERR_CANCELLED)
    assert_equal(stream.fd(), -1)
    _ = stream^
    assert_equal(stats.get(0), 1)
    ex.close()
    # Keep socket owners through raw-fd calls and peer-side activity.
    _ = ends^


def test_control_direction_changes(persistent: Bool) raises:
    var ex = Executor[Int](real_time=True, operation_budget=1)
    ex.enable_io()
    if persistent:
        ex.worker[].io.value().use_persistent_filters()
    var ends = pair(ex)
    var stats = ByteBuffer(2)
    var stream = ByteStream(ends[0], Fake(stats, 10), fake_poll)
    var task = ex.spawn(
        Control(stream, False, perf_counter_ns() + 1_000_000_000)
    )
    for _ in range(4):
        _ = ex.turn(perf_counter_ns(), 1)
    assert_equal(stats.get(1), 4)
    var first = ex.wait_token(task).value()
    var ticket = ex.worker[].record(task.id)[].io_ticket
    assert_false(
        ex.worker[]
        .io.value()
        .registration(ex.worker[].record(task.id)[].io_source, ticket)
        .value()
        .write
    )
    var signal = Array[UInt8, 1](fill=77)
    assert_equal(send(ends[1].fd(), Int(signal.unsafe_ptr()), 1), 1)
    _ = ex.turn(perf_counter_ns(), 1)
    ticket = ex.worker[].record(task.id)[].io_ticket
    assert_true(
        ex.worker[]
        .io.value()
        .registration(ex.worker[].record(task.id)[].io_source, ticket)
        .value()
        .write
    )
    assert_false(ex.wake(first))
    assert_true(ex.run())
    assert_equal(result(ex, task), 0)
    assert_equal(stats.get(1), 6)
    var stop = ex.spawn(
        Control(stream, True, perf_counter_ns() + 1_000_000_000)
    )
    assert_true(ex.run())
    assert_equal(result(ex, stop), 0)
    assert_equal(stats.get(1), 8)
    assert_true(stream.fd() >= 0)
    assert_equal(ex.worker[].io.value().active_waits, 0)
    assert_equal(len(ex.worker[].timers), 0)
    _ = stream^
    assert_equal(stats.get(0), 1)
    _ = signal^
    ex.close()
    # Keep socket owners through raw-fd calls and peer-side activity.
    _ = ends^


def test_control_wait_cancel_and_deadline() raises:
    for timeout in range(2):
        var ex = Executor[Int](real_time=True)
        ex.enable_io()
        var ends = pair(ex)
        var stats = ByteBuffer(2)
        var stream = ByteStream(ends[0], Fake(stats, 2), fake_poll)
        var deadline = Optional[Int](
            perf_counter_ns() + 2_000_000
        ) if timeout else Optional[Int](None)
        var task = ex.spawn(Control(stream, True, deadline))
        _ = ex.turn(perf_counter_ns(), 1)
        var old = ex.wait_token(task).value()
        if not timeout:
            assert_true(ex.cancel(task))
        assert_true(ex.run())
        assert_equal(
            result(ex, task), ERR_TIMED_OUT if timeout else ERR_CANCELLED
        )
        assert_equal(stream.fd(), -1)
        assert_false(ex.wake(old))
        assert_equal(ex.worker[].io.value().active_waits, 0)
        assert_equal(len(ex.worker[].timers), 0)
        _ = stream^
        assert_equal(stats.get(0), 1)
        ex.close()
        # Keep socket owners through raw-fd calls and peer-side activity.
        _ = ends^


def main() raises:
    test_direction_changes(False)
    test_direction_changes(True)
    test_short_write_and_busy(False)
    test_short_write_and_busy(True)
    test_temporary_and_cancellation()
    test_timeout_scope_and_invalid()
    test_partial_timeout()
    test_buffered_progress_budget_and_cancel()
    test_control_direction_changes(False)
    test_control_direction_changes(True)
    test_control_wait_cancel_and_deadline()
    print(
        "PASS transport cross-direction waits, leases, short writes,"
        " cancellation, stale generations and retained state"
    )
