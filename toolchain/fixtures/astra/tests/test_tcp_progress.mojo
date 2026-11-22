"""Partial-write counts, zero-length fairness and single-use awaitables."""

from std.collections import Optional
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns
from platform.socket import socket_pair
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from net.buffer import ByteBuffer
from net.tcp import (
    TcpStream,
    IoResult,
    Transfer,
    ERR_TIMED_OUT,
    ERR_CANCELLED,
    ERR_CLOSED,
    ERR_ALREADY_AWAITED,
)


struct PartialWriter(TaskJob):
    comptime Result = IoResult
    var stream: TcpStream[IoResult]
    var buffer: ByteBuffer
    var deadline: Optional[Int]
    var stall_ns: Int

    def __init__(
        out self,
        stream: TcpStream[IoResult],
        buffer: ByteBuffer,
        deadline: Optional[Int],
        stall_ns: Int = 0,
    ):
        self.stream = stream
        self.buffer = buffer
        self.deadline = deadline
        self.stall_ns = stall_ns

    __async def run(
        mut self, context: TaskContext[IoResult]
    ) -> TaskOutcome[IoResult]:
        var operation = self.stream.write_all(
            context, self.buffer, deadline=self.deadline
        )
        operation.stall_timeout(self.stall_ns)
        return TaskOutcome[IoResult].success(__await operation)


struct PacedReader(TaskJob):
    comptime Result = IoResult
    var stream: TcpStream[IoResult]
    var count: Int

    def __init__(out self, stream: TcpStream[IoResult], count: Int):
        self.stream = stream
        self.count = count

    __async def run(
        mut self, context: TaskContext[IoResult]
    ) -> TaskOutcome[IoResult]:
        var buffer = ByteBuffer(4096)
        var read = 0
        while read < self.count:
            var result = __await self.stream.read(
                context, buffer, deadline=perf_counter_ns() + 1_000_000_000
            )
            if result.err or result.n == 0:
                return TaskOutcome[IoResult].success(IoResult(read, result.err))
            read += result.n
            _ = __await context.sleep_until(perf_counter_ns() + 2_000_000)
        return TaskOutcome[IoResult].success(IoResult(read, 0))


def test_stall_renewal() raises:
    var ex = Executor[IoResult](real_time=True)
    ex.enable_io()
    var a = -1
    var b = -1
    assert_equal(socket_pair(a, b), 0)
    var writer = TcpStream(ex.worker, ex.worker[].io.value().adopt(a))
    var reader = TcpStream(ex.worker, ex.worker[].io.value().adopt(b))
    assert_equal(writer.set_send_buffer(4096), 0)
    var buffer = ByteBuffer(262144)
    assert_true(buffer.fill(97))
    var began = perf_counter_ns()
    var writing = ex.spawn(
        PartialWriter(writer, buffer, began + 2_000_000_000, 40_000_000)
    )
    var reading = ex.spawn(PacedReader(reader, buffer.size()))
    assert_true(ex.run())
    var writing_result = ex.take_result(writing)
    var reading_result = ex.take_result(reading)
    var sent = writing_result.take_value()
    var received = reading_result.take_value()
    assert_equal(sent.err, 0)
    assert_equal(sent.n, buffer.size())
    assert_equal(received.n, buffer.size())
    assert_true(perf_counter_ns() - began > 40_000_000)
    # Readiness and elapsed time alone cannot extend the absolute ceiling.
    var bounded = ex.spawn(
        PartialWriter(
            writer, buffer, perf_counter_ns() + 15_000_000, 1_000_000_000
        )
    )
    assert_true(ex.run())
    var bounded_result = ex.take_result(bounded)
    assert_equal(bounded_result.take_value().err, ERR_TIMED_OUT)
    ex.close()
    _ = reader^
    _ = writer^


def test_partial_progress() raises:
    var ex = Executor[IoResult](real_time=True)
    ex.enable_io()
    var a = -1
    var b = -1
    assert_equal(socket_pair(a, b), 0)
    var writer = TcpStream(ex.worker, ex.worker[].io.value().adopt(a))
    var reader = TcpStream(ex.worker, ex.worker[].io.value().adopt(b))
    assert_equal(writer.set_send_buffer(4096), 0)
    var buffer = ByteBuffer(1_048_576)
    assert_true(buffer.fill(97))
    var task = ex.spawn(
        PartialWriter(writer, buffer, perf_counter_ns() + 2_000_000)
    )
    assert_true(ex.run())
    var outcome = ex.take_result(task)
    var partial = outcome.take_value()
    assert_equal(partial.err, ERR_TIMED_OUT)
    assert_true(partial.n > 0)
    assert_true(partial.n < buffer.size())
    assert_true(not buffer.busy())
    var cancelled = ex.spawn(PartialWriter(writer, buffer, None))
    _ = ex.turn(perf_counter_ns())
    assert_true(ex.cancel(cancelled))
    assert_true(ex.run())
    var stopped = ex.take_result(cancelled)
    assert_equal(stopped.take_value().err, ERR_CANCELLED)
    var closed = ex.spawn(PartialWriter(writer, buffer, None))
    _ = ex.turn(perf_counter_ns())
    _ = writer.close()
    assert_true(ex.run())
    var closing = ex.take_result(closed)
    assert_equal(closing.take_value().err, ERR_CLOSED)
    assert_true(not buffer.busy())
    _ = reader.close()
    ex.close()


struct EmptyLoop(TaskJob):
    comptime Result = Int
    var stream: TcpStream[Int]
    var empty: ByteBuffer
    var counter: Pointer[Int, MutUntrackedOrigin]

    def __init__(
        out self,
        stream: TcpStream[Int],
        counter: Pointer[Int, MutUntrackedOrigin],
    ):
        self.stream = stream
        self.empty = ByteBuffer(0)
        self.counter = counter

    @no_inline
    def step(self, result: IoResult) -> Bool:
        if result.err:
            return False
        self.counter[] += 1
        return self.counter[] < 200

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        while True:
            var result = __await self.stream.write_all(context, self.empty)
            if not self.step(result):
                return TaskOutcome[Int].success(200)


struct Observe(TaskJob):
    comptime Result = Int
    var counter: Pointer[Int, MutUntrackedOrigin]

    def __init__(out self, counter: Pointer[Int, MutUntrackedOrigin]):
        self.counter = counter

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        _ = context
        return TaskOutcome[Int].success(self.counter[])


struct Repeat(TaskJob):
    comptime Result = Int
    var stream: TcpStream[Int]
    var empty: ByteBuffer

    def __init__(out self, stream: TcpStream[Int]):
        self.stream = stream
        self.empty = ByteBuffer(0)

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var operation = self.stream.read(context, self.empty)
        _ = __await operation
        var second = __await operation
        return TaskOutcome[Int].success(second.err)


def test_empty_fairness_and_reuse() raises:
    var ex = Executor[Int](real_time=True, operation_budget=4)
    ex.enable_io()
    var a = -1
    var b = -1
    assert_equal(socket_pair(a, b), 0)
    var stream = TcpStream(ex.worker, ex.worker[].io.value().adopt(a))
    var peer = TcpStream(ex.worker, ex.worker[].io.value().adopt(b))
    var owner = OwnedPointer(Int(0))
    var counter = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var loop = ex.spawn(EmptyLoop(stream, counter))
    var observer = ex.spawn(Observe(counter))
    assert_true(ex.run())
    var observed = ex.take_result(observer)
    var amount = observed.take_value()
    assert_true(amount > 0 and amount < 200)
    var done = ex.take_result(loop)
    assert_equal(done.take_value(), 200)
    var repeated = ex.spawn(Repeat(stream))
    assert_true(ex.run())
    var result = ex.take_result(repeated)
    assert_equal(result.take_value(), ERR_ALREADY_AWAITED)
    ex.close()
    _ = peer
    _ = owner^
    # Keep socket owners through raw-fd calls and peer-side activity.
    _ = peer^


def test_closed_peer_does_not_signal() raises:
    var ex = Executor[IoResult](real_time=True)
    ex.enable_io()
    var a = -1
    var b = -1
    assert_equal(socket_pair(a, b), 0)
    var stream = TcpStream(ex.worker, ex.worker[].io.value().adopt(a))
    var peer = TcpStream(ex.worker, ex.worker[].io.value().adopt(b))
    _ = peer.close()
    var buffer = ByteBuffer(8)
    var task = ex.spawn(
        PartialWriter(stream, buffer, perf_counter_ns() + 1_000_000_000)
    )
    assert_true(ex.run())
    var outcome = ex.take_result(task)
    var failed = outcome.take_value()
    assert_true(failed.err > 0)
    assert_equal(failed.n, 0)
    assert_true(not buffer.busy())
    ex.close()
    # Keep socket owners through raw-fd calls and peer-side activity.
    _ = peer^


def main() raises:
    test_partial_progress()
    test_stall_renewal()
    test_empty_fairness_and_reuse()
    test_closed_peer_does_not_signal()
    print(
        "PASS partial-write counts, zero-length fairness and single-use waits"
    )
