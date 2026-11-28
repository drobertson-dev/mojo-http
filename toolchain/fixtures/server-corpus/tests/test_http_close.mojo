"""HTTP close drains are conditional, byte/deadline bounded and cancellable."""
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true, assert_false
from std.time import perf_counter_ns
from platform.socket import socket_pair, send, shutdown, recv, EAGAIN
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from net.tcp import TcpStream
from net.buffer import ByteBuffer
from http.connection import (
    Connection,
    ConnectionRef,
    WorkerState,
    Settings,
    Request,
    BodyReader,
    ResponseWriter,
    CLOSE_DRAIN_BYTES,
)


__async def unused_handler(
    request: Request,
    body: BodyReader,
    response: ResponseWriter,
    context: TaskContext[Int],
) -> Int:
    return 0


struct CloseJob(TaskJob):
    comptime Result = Int
    var connection: Connection[unused_handler]

    def __init__(out self, var connection: Connection[unused_handler]):
        self.connection = connection^

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        self.connection.state.pointer[].task = context.task
        return __await self.connection.finish(context)


struct FloodJob(TaskJob):
    comptime Result = Int
    var stream: TcpStream[Int]

    def __init__(out self, stream: TcpStream[Int]):
        self.stream = stream

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var buffer = ByteBuffer(16384)
        var sent = 0
        var deadline = perf_counter_ns() + 2_000_000_000
        while sent < 2 * CLOSE_DRAIN_BYTES:
            var result = __await self.stream.write_all(
                context, buffer, deadline=deadline
            )
            sent += result.n
            if result.err:
                break
        return TaskOutcome[Int].success(sent)


def check_close(mode: Int) raises:
    # 0: clean; 1: EOF after unread bytes; 2: quiet peer; 3: drain cap;
    # 4: cancellation while draining. Socketpair makes data availability exact.
    var ex = Executor[Int](real_time=True, operation_budget=4)
    ex.enable_io()
    ex.worker[].io.value().metrics_enabled = True
    var a = -1
    var b = -1
    assert_equal(socket_pair(a, b), 0)
    var stream = TcpStream(ex.worker, ex.worker[].io.value().adopt(a))
    var peer = TcpStream(ex.worker, ex.worker[].io.value().adopt(b))
    var owner = OwnedPointer(WorkerState())
    # The owner stays live until every task and retained reference is released.
    var worker = Pointer[WorkerState, MutUntrackedOrigin](
        unsafe_from_address=Int(owner.ptr())
    )
    worker[].active = 1
    var now = perf_counter_ns()
    var deadline = now + (2_000_000_000 if mode == 3 else 100_000_000)
    var connection = Connection[unused_handler](
        stream,
        worker,
        Settings(
            deadline,
            deadline,
            1_000_000_000,
            1_000_000_000,
            1_000_000_000,
            1_000_000_000,
        ),
    )
    var reference = connection.state
    reference.pointer[].response_error = mode >= 2
    if mode == 1:
        var bytes = Array[UInt8, 32](fill=65)
        assert_equal(send(peer.fd(), Int(bytes.unsafe_ptr()), 32), 32)
        assert_equal(shutdown(peer.fd()), 0)
        _ = bytes^
    var task = ex.spawn(CloseJob(connection^))
    if mode == 3:
        var flood = ex.spawn(FloodJob(peer))
        assert_true(ex.run())
        var sent = ex.take_result(flood)
        assert_true(sent.is_success())
        assert_true(sent.take_value() >= CLOSE_DRAIN_BYTES)
    elif mode == 4:
        assert_equal(ex.turn(perf_counter_ns(), 1), 1)
        assert_false(reference.valid())
        assert_true(ex.cancel(task))
        assert_true(ex.run())
    else:
        assert_true(ex.run())
    var elapsed = perf_counter_ns() - now
    var result = ex.take_result(task)
    assert_true(result.is_success())
    assert_equal(result.take_value(), 0)
    assert_equal(worker[].active, 0)
    assert_equal(stream.fd(), -1)
    assert_false(reference.valid())
    assert_false(reference.pointer[].input.busy())
    if mode == 0:
        assert_equal(ex.worker[].io.value().operation_records, 0)
    elif mode == 1:
        assert_equal(worker[].bytes_read, 32)
    elif mode == 2:
        assert_true(elapsed >= 90_000_000)
        assert_true(elapsed < 500_000_000)
    elif mode == 3:
        assert_equal(worker[].bytes_read, CLOSE_DRAIN_BYTES)
        assert_true(elapsed < 1_000_000_000)
    elif mode == 4:
        assert_true(elapsed < 100_000_000)
    ex.close()
    _ = reference^
    _ = peer^
    _ = owner^


def main() raises:
    for mode in range(5):
        check_close(mode)
    print(
        "PASS conditional HTTP close, unread EOF, deadline, byte cap and"
        " cancellation"
    )
