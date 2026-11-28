"""Bounded transport tests: real TCP, ownership, cancellation and backpressure."""

from std.collections import Optional
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns
from platform.socket import socket_pair, EBUSY
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from net.buffer import ByteBuffer
from net.tcp import (
    TcpStream,
    TcpListener,
    IoResult,
    connect,
    ERR_CANCELLED,
    ERR_CLOSED,
    ERR_TIMED_OUT,
    ERR_BUFFER_BUSY,
    ERR_WRONG_WORKER,
    ERR_ALREADY_AWAITED,
    Transfer,
)


@no_inline
def io_value(result: IoResult) -> TaskOutcome[Int]:
    return TaskOutcome[Int].success(result.err if result.err else result.n)


struct ReadJob(TaskJob):
    comptime Result = Int
    var stream: TcpStream[Int]
    var buffer: ByteBuffer
    var deadline: Optional[Int]

    def __init__(
        out self,
        stream: TcpStream[Int],
        buffer: ByteBuffer,
        deadline: Optional[Int] = None,
    ):
        self.stream = stream
        self.buffer = buffer
        self.deadline = deadline

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return io_value(
            __await self.stream.read(
                context, self.buffer, deadline=self.deadline
            )
        )


struct WriteJob(TaskJob):
    comptime Result = Int
    var stream: TcpStream[Int]
    var buffer: ByteBuffer
    var deadline: Optional[Int]

    def __init__(
        out self,
        stream: TcpStream[Int],
        buffer: ByteBuffer,
        deadline: Optional[Int] = None,
    ):
        self.stream = stream
        self.buffer = buffer
        self.deadline = deadline

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return io_value(
            __await self.stream.write_all(
                context, self.buffer, deadline=self.deadline
            )
        )


struct TemporaryRead(TaskJob):
    comptime Result = Int
    var stream: TcpStream[Int]

    def __init__(out self, stream: TcpStream[Int]):
        self.stream = stream

    @no_inline
    def operation(self, context: TaskContext[Int]) -> Transfer[Int]:
        # The local handle dies before the operation is awaited. The operation
        # alone owns its buffer across the subsequent nonblocking read wait.
        var temporary = ByteBuffer(5)
        return self.stream.read(
            context, temporary, deadline=perf_counter_ns() + 1_000_000_000
        )

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return io_value(__await self.operation(context))


def pair(ex: Executor[Int]) -> Tuple[TcpStream[Int], TcpStream[Int]]:
    var a = -1
    var b = -1
    if socket_pair(a, b) != 0:
        return (
            TcpStream(ex.worker, SourceId()),
            TcpStream(ex.worker, SourceId()),
        )
    return (
        TcpStream(ex.worker, ex.worker[].io.value().adopt(a)),
        TcpStream(ex.worker, ex.worker[].io.value().adopt(b)),
    )


from runtime.reactor import SourceId


def result(ex: Executor[Int], task: TaskHandle[Int]) raises -> Int:
    var value = ex.take_result(task)
    assert_true(value.is_success())
    return value.take_value()


from runtime.executor import TaskHandle


def test_read_lifecycle() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var ends = pair(ex)
    var input = ByteBuffer(32)
    var output = ByteBuffer(32)
    assert_true(output.fill(173))
    var reader = ex.spawn(ReadJob(ends[0], input))
    _ = ex.turn(perf_counter_ns())
    assert_true(input.busy())
    assert_equal(input.get(0), -1)
    assert_true(not input.fill(3))
    var competing = ex.spawn(ReadJob(ends[0], input))
    _ = ex.turn(perf_counter_ns())
    assert_equal(result(ex, competing), ERR_BUFFER_BUSY)
    var second_buffer = ByteBuffer(32)
    var second_reader = ex.spawn(ReadJob(ends[0], second_buffer))
    _ = ex.turn(perf_counter_ns())
    assert_equal(result(ex, second_reader), EBUSY)
    assert_true(not second_buffer.busy())
    assert_true(Bool(ex.wait_token(reader)))
    var writer = ex.spawn(WriteJob(ends[1], output))
    assert_true(ex.run())
    assert_equal(result(ex, reader), 32)
    assert_equal(result(ex, writer), 32)
    assert_true(not input.busy())
    for i in range(32):
        assert_equal(input.get(i), 173)
    var temporary = ex.spawn(TemporaryRead(ends[0]))
    _ = ex.turn(perf_counter_ns())
    var five = ByteBuffer(5)
    assert_true(five.fill(55))
    var five_writer = ex.spawn(WriteJob(ends[1], five))
    assert_true(ex.run())
    assert_equal(result(ex, temporary), 5)
    assert_equal(result(ex, five_writer), 5)

    var timed = ex.spawn(ReadJob(ends[0], input, perf_counter_ns() + 2_000_000))
    assert_true(ex.run())
    assert_equal(result(ex, timed), ERR_TIMED_OUT)
    assert_true(not input.busy())
    var cancelled = ex.spawn(ReadJob(ends[0], input))
    _ = ex.turn(perf_counter_ns())
    assert_true(ex.cancel(cancelled))
    assert_true(ex.run())
    assert_equal(result(ex, cancelled), ERR_CANCELLED)
    assert_true(not input.busy())

    var closing = ex.spawn(ReadJob(ends[0], input))
    _ = ex.turn(perf_counter_ns())
    _ = ends[0].close()
    assert_true(ex.run())
    assert_equal(result(ex, closing), ERR_CLOSED)
    assert_true(not input.busy())
    var stale = ex.spawn(ReadJob(ends[0], input))
    assert_true(ex.run())
    assert_equal(result(ex, stale), ERR_CLOSED)
    ex.close()
    assert_equal(ends[1].fd(), -1)
    # Keep socket owners through raw-fd calls and peer-side activity.
    _ = ends^


def test_eof_wrong_worker_and_scope_lifetime() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var ends = pair(ex)
    var buffer = ByteBuffer(8)
    var other = Executor[Int](real_time=True)
    other.enable_io()
    var wrong = other.spawn(ReadJob(ends[0], buffer))
    assert_true(other.run())
    assert_equal(result(other, wrong), ERR_WRONG_WORKER)
    assert_true(not buffer.busy())
    _ = ends[1].shutdown_write()
    var eof = ex.spawn(ReadJob(ends[0], buffer))
    assert_true(ex.run())
    assert_equal(result(ex, eof), 0)
    var waiting = ex.spawn(ReadJob(ends[1], buffer))
    _ = ex.turn(perf_counter_ns())
    assert_true(buffer.busy())
    ex.close()
    assert_true(not buffer.busy())
    assert_equal(ends[0].fd(), -1)
    _ = ex^
    assert_equal(ends[0].fd(), -1)
    assert_true(buffer.fill(42))
    _ = waiting
    # Keep socket owners through raw-fd calls and peer-side activity.
    _ = ends^


struct DrainJob(TaskJob):
    comptime Result = Int
    var stream: TcpStream[Int]
    var buffer: ByteBuffer
    var remaining: Int
    var expected: Int
    var deadline: Int

    def __init__(out self, stream: TcpStream[Int], count: Int, expected: Int):
        self.stream = stream
        self.buffer = ByteBuffer(4096)
        self.remaining = count
        self.expected = expected
        self.deadline = perf_counter_ns() + 5_000_000_000

    @no_inline
    def step(mut self, received: IoResult) -> Int:
        if received.err or received.n == 0:
            return -1
        for i in range(received.n):
            if self.buffer.get(i) != self.expected:
                return -2
        self.remaining -= received.n
        return self.remaining

    @no_inline
    def operation(self, context: TaskContext[Int]) -> Transfer[Int]:
        return self.stream.read(
            context,
            self.buffer,
            min(self.remaining, self.buffer.size()),
            deadline=self.deadline,
        )

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        while True:
            var remaining = self.step(__await self.operation(context))
            if remaining <= 0:
                return TaskOutcome[Int].success(remaining)


def test_partial_write_and_fairness() raises:
    var ex = Executor[Int](real_time=True, operation_budget=2)
    ex.enable_io()
    var slow = pair(ex)
    var fast = pair(ex)
    assert_equal(slow[0].set_send_buffer(4096), 0)
    var large = ByteBuffer(1_048_576)
    assert_true(large.fill(91))
    var writer = ex.spawn(
        WriteJob(slow[0], large, perf_counter_ns() + 5_000_000_000)
    )
    _ = ex.turn(perf_counter_ns(), 8)
    assert_true(large.busy())
    assert_true(Bool(ex.wait_token(writer)))
    var fast_in = ByteBuffer(7)
    var fast_out = ByteBuffer(7)
    assert_true(fast_out.fill(24))
    var fast_read = ex.spawn(ReadJob(fast[0], fast_in))
    var fast_write = ex.spawn(WriteJob(fast[1], fast_out))
    _ = ex.turn(perf_counter_ns(), 16)
    _ = ex.turn(perf_counter_ns(), 16)
    assert_equal(result(ex, fast_read), 7)
    assert_equal(result(ex, fast_write), 7)
    assert_true(large.busy())
    var drain = ex.spawn(DrainJob(slow[1], large.size(), 91))
    assert_true(ex.run())
    assert_equal(result(ex, writer), large.size())
    assert_equal(result(ex, drain), 0)
    assert_true(not large.busy())

    var blocked = ex.spawn(
        WriteJob(slow[0], large, perf_counter_ns() + 2_000_000)
    )
    assert_true(ex.run())
    assert_equal(result(ex, blocked), ERR_TIMED_OUT)
    assert_true(not large.busy())
    var cancelled = ex.spawn(WriteJob(slow[0], large))
    _ = ex.turn(perf_counter_ns())
    assert_true(ex.cancel(cancelled))
    assert_true(ex.run())
    assert_equal(result(ex, cancelled), ERR_CANCELLED)
    assert_true(not large.busy())
    # Keep socket owners through raw-fd calls and peer-side activity.
    _ = slow^
    _ = fast^


@no_inline
def retained_buffer(size: Int) -> ByteBuffer:
    var original = ByteBuffer(size)
    _ = original.fill(173)
    var retained = original
    return retained^


def test_buffer_retention() raises:
    var sizes: Array[Int, 4] = [0, 1, 63, 65537]
    for size in sizes:
        var bytes = retained_buffer(size)
        var copy = bytes
        assert_equal(copy.size(), size)
        if size:
            assert_equal(copy.get(size - 1), 173)
        assert_equal(copy.get(size), -1)
        # Even zero-length buffers preserve exclusive leases across copies.
        assert_true(bytes._acquire())
        assert_true(copy.busy())
        assert_true(not copy._acquire())
        assert_true(not copy.fill(19))
        bytes._release()
        assert_true(copy.fill(19))
        if size:
            assert_equal(bytes.get(size - 1), 19)


def main() raises:
    test_buffer_retention()
    test_read_lifecycle()
    test_eof_wrong_worker_and_scope_lifetime()
    test_partial_write_and_fairness()
    print(
        "PASS transport lifetime, EOF, timeout, cancellation and backpressure"
    )
