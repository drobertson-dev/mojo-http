"""Empty HTTP completion preserves transport checks and cooperative yields."""

from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true, assert_false
from std.time import perf_counter_ns
from platform.socket import socket_pair, recv, EAGAIN
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from net.buffer import ByteBuffer
from net.tcp import (
    TcpStream,
    ERR_CANCELLED,
    ERR_CLOSED,
    ERR_TIMED_OUT,
    ERR_BUFFER_BUSY,
    ERR_WRONG_WORKER,
)
from http.connection import ConnectionRef, WorkerState, Settings, ResponseWriter


comptime CANCEL = 1
comptime EXPIRED = 2
comptime BUSY = 4
comptime CLOSED = 8
comptime YIELD = 16
comptime REPEAT = 32
comptime CHUNKED = 64
comptime HEAD = 128
comptime SHORT = 256
comptime YIELD_DEADLINE = 512


struct FinishJob(TaskJob):
    comptime Result = Int
    var reference: ConnectionRef
    var flags: Int

    def __init__(out self, reference: ConnectionRef, flags: Int):
        self.reference = reference
        self.flags = flags

    @no_inline
    def setup(self, context: TaskContext[Int]):
        self.reference.pointer[].task = context.task
        if self.flags & YIELD:
            context.worker[].record(context.task)[].budget = 0
        if self.flags & YIELD_DEADLINE:
            self.reference.pointer[].write_deadline = (
                perf_counter_ns() + 20_000_000
            )

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        self.setup(context)
        var writer = ResponseWriter(self.reference)
        var code = __await writer.finish(context)
        if self.flags & REPEAT and code == 0:
            code = __await writer.finish(context)
        return TaskOutcome[Int].success(code)


def check_finish(flags: Int, expected: Int, after_yield: Int = 0) raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    ex.worker[].io.value().metrics_enabled = True
    var a = -1
    var b = -1
    assert_equal(socket_pair(a, b), 0)
    var stream = TcpStream(ex.worker, ex.worker[].io.value().adopt(a))
    var peer = TcpStream(ex.worker, ex.worker[].io.value().adopt(b))
    var owner = OwnedPointer(WorkerState())
    # Kept until reference and its task have completed; no pointer escapes.
    var worker = Pointer[WorkerState, MutUntrackedOrigin](
        unsafe_from_address=Int(owner.ptr())
    )
    worker[].active = 1
    var now = perf_counter_ns()
    var reference = ConnectionRef(
        stream,
        worker,
        Settings(
            now + 10_000_000_000,
            now + 11_000_000_000,
            1_000_000_000,
            1_000_000_000,
            1_000_000_000,
            1_000_000_000,
        ),
    )
    assert_true(reference.pointer[].next_request())
    reference = reference.request()
    reference.pointer[].parser.head.version_minor = 1
    reference.pointer[].suppress = Bool(flags & HEAD)
    var length = -1 if flags & CHUNKED else (1 if flags & SHORT else 0)
    assert_equal(
        ResponseWriter(reference).prepare(200, length, "text/plain"), 0
    )
    if flags & EXPIRED:
        reference.pointer[].write_deadline = 0
    if flags & BUSY:
        assert_true(reference.pointer[].output.bytes._acquire())
    if flags & CLOSED:
        assert_equal(stream.close(), 0)
    var task = ex.spawn(FinishJob(reference, flags))
    if flags & CANCEL:
        assert_true(ex.cancel(task))
    assert_equal(ex.turn(perf_counter_ns(), 1), 1)
    var suspended = Bool(flags & YIELD) and not Bool(flags & EXPIRED)
    if suspended:
        # The fast attempt cannot complete without a budget. Its immediate
        # Transfer fallback owns the lease before any other task can run.
        assert_false(reference.pointer[].finished)
        assert_true(reference.pointer[].output.bytes.busy())
        assert_equal(ex.worker[].io.value().operation_records, 1)
        if after_yield == CANCEL:
            assert_true(ex.cancel(task))
        elif after_yield == EXPIRED:
            # Transfer captured the deadline before suspension. Let that
            # absolute deadline pass without modifying the operation itself.
            while perf_counter_ns() < reference.pointer[].write_deadline:
                pass
        elif after_yield == CLOSED:
            assert_equal(stream.close(), 0)
        assert_true(ex.run())
    if expected == 0 or flags & REPEAT:
        assert_equal(
            ex.worker[].record(task.id)[].budget,
            ex.worker[].operation_budget - 1,
        )
    var outcome = ex.take_result(task)
    assert_true(outcome.is_success())
    assert_equal(outcome.take_value(), expected)
    assert_equal(
        reference.pointer[].finished, expected == 0 or Bool(flags & REPEAT)
    )
    assert_equal(reference.pointer[].output.bytes.busy(), Bool(flags & BUSY))
    var expected_records = (
        1 if suspended or flags & CHUNKED and not flags & HEAD else 0
    )
    assert_equal(ex.worker[].io.value().operation_records, expected_records)
    if flags & BUSY:
        reference.pointer[].output.bytes._release()
    var bytes = ByteBuffer(8)
    var received = recv(peer.fd(), bytes._address(0), bytes.size())
    if flags & CHUNKED and not flags & HEAD:
        assert_equal(received, 5)
        assert_equal(bytes.get(0), 48)
        assert_equal(bytes.get(1), 13)
        assert_equal(bytes.get(2), 10)
        assert_equal(bytes.get(3), 13)
        assert_equal(bytes.get(4), 10)
        assert_equal(worker[].bytes_written, 5)
    elif flags & CLOSED or after_yield == CLOSED:
        assert_equal(received, 0)
    else:
        assert_equal(received, -EAGAIN)
        assert_equal(worker[].bytes_written, 0)
    reference.pointer[].finish_connection()
    ex.close()
    _ = reference^
    _ = owner^
    # Keep socket owners through raw-fd calls and peer-side activity.
    _ = peer^


struct ForeignJob(TaskJob):
    comptime Result = Int
    var stream: TcpStream[Int]
    var buffer: ByteBuffer

    def __init__(out self, stream: TcpStream[Int], buffer: ByteBuffer):
        self.stream = stream
        self.buffer = buffer

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var result = self.stream.try_write_empty(context, self.buffer, 0)
        return TaskOutcome[Int].success(result.value().err)


def test_transport_context() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var a = -1
    var b = -1
    assert_equal(socket_pair(a, b), 0)
    var stream = TcpStream(ex.worker, ex.worker[].io.value().adopt(a))
    var peer = TcpStream(ex.worker, ex.worker[].io.value().adopt(b))
    var buffer = ByteBuffer(0)
    var other = Executor[Int](real_time=True)
    other.enable_io()
    var task = other.spawn(ForeignJob(stream, buffer))
    assert_true(other.cancel(task))
    assert_true(other.run())
    var result = other.take_result(task)
    assert_true(result.is_success())
    assert_equal(result.take_value(), ERR_WRONG_WORKER)
    assert_false(buffer.busy())
    # A closed worker is checked before looking up the stale task record.
    other.close()
    var expired_context = TaskContext(other.worker, task.id)
    assert_equal(
        stream.try_write_empty(expired_context, buffer).value().err,
        ERR_WRONG_WORKER,
    )
    ex.close()
    var closed_context = TaskContext(ex.worker, task.id)
    assert_equal(
        stream.try_write_empty(closed_context, buffer).value().err, ERR_CLOSED
    )
    # Keep both owners live until the raw-pointer constructors have retained
    # their control blocks, even though the executor scopes are already closed.
    _ = peer^
    _ = other^
    _ = ex^


def main() raises:
    check_finish(0, 0)
    check_finish(REPEAT, -101)
    check_finish(EXPIRED, ERR_TIMED_OUT)
    check_finish(BUSY | EXPIRED, ERR_BUFFER_BUSY)
    check_finish(CANCEL | BUSY | EXPIRED, ERR_CANCELLED)
    check_finish(CLOSED | BUSY | EXPIRED, ERR_CLOSED)
    check_finish(SHORT, -101)
    check_finish(HEAD | SHORT, 0)
    check_finish(CHUNKED, 0)
    check_finish(HEAD | CHUNKED, 0)
    check_finish(YIELD, 0)
    check_finish(YIELD | EXPIRED, ERR_TIMED_OUT)
    check_finish(YIELD, ERR_CANCELLED, CANCEL)
    check_finish(YIELD, ERR_CLOSED, CLOSED)
    check_finish(YIELD | YIELD_DEADLINE, ERR_TIMED_OUT, EXPIRED)
    test_transport_context()
    print(
        "PASS empty finish validation, completion, chunked bytes and budget"
        " lease"
    )
