"""Shared listener ownership, concurrent native echo and stop during idle I/O."""

from std.collections import List, Optional
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns
from platform.socket import (
    descriptor_flags,
    FD_CLOEXEC,
    set_option_int,
    get_option_int,
    SOL_SOCKET,
    SO_REUSEADDR,
    SO_SNDBUF,
    SO_RCVBUF,
)
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from runtime.executor import TaskHandle
from runtime.workers import WorkerGroup
from net.shared_listener import SharedListener
from net.buffer import ByteBuffer
from net.tcp import TcpStream, connect, IoResult, ERR_TIMED_OUT
from examples.worker_echo import EchoConfig, echo_entry
from bench.worker_tcp_client import EchoLoad, Samples


struct HoldConnection(TaskJob):
    comptime Result = Int
    var port: Int
    var store: Pointer[List[TcpStream[Int]], MutUntrackedOrigin]
    var stream: Optional[TcpStream[Int]]
    var buffer: ByteBuffer

    def __init__(
        out self,
        port: Int,
        store: Pointer[List[TcpStream[Int]], MutUntrackedOrigin],
    ):
        self.port = port
        self.store = store
        self.stream = None
        self.buffer = ByteBuffer(1)
        _ = self.buffer.set(0, 42)

    @no_inline
    def connected(mut self, var outcome: TaskOutcome[TcpStream[Int]]) -> Bool:
        if not outcome.is_success():
            return False
        self.stream = outcome.take_value()
        return True

    @no_inline
    def retain_connection(self, received: IoResult) -> TaskOutcome[Int]:
        if received.err or received.n != 1 or self.buffer.get(0) != 42:
            return TaskOutcome[Int].failed(1, "held connection echo failed")
        self.store[].append(self.stream.value())
        return TaskOutcome[Int].success(1)

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        if not self.connected(
            __await connect(
                context, self.port, perf_counter_ns() + 2_000_000_000
            )
        ):
            return TaskOutcome[Int].failed(1, "held connection failed")
        _ = __await self.stream.value().write_all(context, self.buffer)
        return self.retain_connection(
            __await self.stream.value().read(
                context, self.buffer, deadline=perf_counter_ns() + 2_000_000_000
            )
        )


struct ExpectEof(TaskJob):
    comptime Result = Int
    var stream: TcpStream[Int]
    var buffer: ByteBuffer

    def __init__(out self, stream: TcpStream[Int]):
        self.stream = stream
        self.buffer = ByteBuffer(1)

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var result = __await self.stream.read(
            context, self.buffer, deadline=perf_counter_ns() + 2_000_000_000
        )
        return TaskOutcome[Int].success(result.err if result.err else result.n)


struct SlowConnection(TaskJob):
    comptime Result = Int
    var port: Int
    var stream: Optional[TcpStream[Int]]
    var buffer: ByteBuffer

    def __init__(out self, port: Int):
        self.port = port
        self.stream = None
        self.buffer = ByteBuffer(1_048_576)
        _ = self.buffer.fill(71)

    @no_inline
    def connected(mut self, var outcome: TaskOutcome[TcpStream[Int]]) -> Bool:
        if not outcome.is_success():
            return False
        self.stream = outcome.take_value()
        if self.stream.value().set_send_buffer(4096) != 0:
            return False
        if (
            set_option_int(
                self.stream.value().fd(), SOL_SOCKET, SO_RCVBUF, 4096
            )
            != 0
        ):
            return False
        return True

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        if not self.connected(
            __await connect(
                context, self.port, perf_counter_ns() + 2_000_000_000
            )
        ):
            return TaskOutcome[Int].failed(1, "slow connection failed")
        # Send substantially more than the restricted socket buffers, never
        # read the echo, and retain the socket until the job is reclaimed.
        var written = __await self.stream.value().write_all(
            context, self.buffer, deadline=perf_counter_ns() + 50_000_000
        )
        if (
            written.err != ERR_TIMED_OUT
            or written.n <= 0
            or written.n >= self.buffer.size()
        ):
            return TaskOutcome[Int].failed(
                1, "slow reader did not force partial backpressure"
            )
        return TaskOutcome[Int].success(written.n)


def test_attachment_ownership() raises:
    var listener = SharedListener()
    var original = listener.borrowed_fd()
    var reuse = 0
    assert_equal(get_option_int(original, SOL_SOCKET, SO_REUSEADDR, reuse), 0)
    assert_true(reuse != 0)  # Darwin returns the enabled option bit, Linux 1.
    var rejected = False
    try:
        var duplicate = SharedListener(listener.local_port())
        _ = duplicate^
    except:
        rejected = True
    assert_true(rejected)
    var first = Executor[Int](real_time=True)
    var second = Executor[Int](real_time=True)
    var left = listener.attach(first)
    var right = listener.attach(second)
    assert_true(left.stream.fd() != right.stream.fd())
    assert_true(left.stream.fd() != original)
    assert_true((descriptor_flags(left.stream.fd()) & FD_CLOEXEC) != 0)
    assert_true((descriptor_flags(right.stream.fd()) & FD_CLOEXEC) != 0)
    assert_equal(left.local_port(), listener.local_port())
    assert_equal(right.local_port(), listener.local_port())
    assert_equal(left.close(), 0)
    assert_equal(right.local_port(), listener.local_port())
    assert_true(descriptor_flags(original) >= 0)
    first.close()
    second.close()
    assert_equal(right.stream.fd(), -1)
    assert_true(descriptor_flags(original) >= 0)
    _ = listener^


def test_shared_worker_echo() raises:
    var listener = SharedListener()
    # Accepted sockets inherit these limits. Bound the server queues as well
    # as the client queues so a stalled peer cannot buffer the full payload.
    assert_equal(
        set_option_int(listener.borrowed_fd(), SOL_SOCKET, SO_SNDBUF, 4096), 0
    )
    assert_equal(
        set_option_int(listener.borrowed_fd(), SOL_SOCKET, SO_RCVBUF, 4096), 0
    )
    var port = listener.local_port()
    var config = OwnedPointer(
        EchoConfig(
            listener.borrowed_fd(),
            perf_counter_ns() + 10_000_000_000,
            8,
            5_000_000_000,
        )
    )
    var group = WorkerGroup.start[echo_entry](2, Int(config.ptr()))
    var client = Executor[Int](real_time=True)
    client.enable_io()
    var samples = OwnedPointer(Samples(16 * 8))
    var results = samples.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var tasks = List[TaskHandle[Int]]()
    # Parent-owned client handles remain on this thread. These verified open
    # connections force stop to cancel worker tasks parked inside read.
    var held = OwnedPointer(List[TcpStream[Int]]())
    var held_ptr = held.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    tasks.clear()
    for _ in range(4):
        tasks.append(client.spawn(HoldConnection(port, held_ptr)))
    assert_true(client.run())
    for task in tasks:
        var connected = client.take_result(task)
        assert_true(connected.is_success())
    assert_equal(len(held_ptr[]), 4)
    var slow = client.spawn(SlowConnection(port))
    assert_true(client.run())
    var slow_result = client.take_result(slow)
    assert_true(slow_result.is_success())
    assert_true(slow_result.take_value() > 0)
    tasks.clear()
    for i in range(16):
        tasks.append(
            client.spawn(
                EchoLoad(
                    port, i, 8, 257, results, perf_counter_ns() + 5_000_000_000
                )
            )
        )
    assert_true(client.run())
    for task in tasks:
        var result = client.take_result(task)
        assert_true(result.is_success())
        assert_equal(result.take_value(), 8)
    assert_equal(results[].completed, 128)
    group.stop()
    group.stop()
    assert_equal(group.join(), 0)
    assert_true(group.result(0).thread != group.result(1).thread)
    assert_true(group.result(0).thread != 0)
    assert_true(group.result(1).thread != 0)
    # Root + all accepted connection roots were reclaimed before join returns.
    for i in range(2):
        assert_true(group.result(i).roots_reclaimed >= 1)
    tasks.clear()
    for stream in held_ptr[]:
        tasks.append(client.spawn(ExpectEof(stream)))
    assert_true(client.run())
    for task in tasks:
        var eof = client.take_result(task)
        assert_equal(eof.take_value(), 0)
    client.close()
    assert_true(descriptor_flags(listener.borrowed_fd()) >= 0)
    assert_equal(listener.close(), 0)
    # Server-initiated closure above leaves completed connections in TIME_WAIT.
    # Rebind immediately, with no sleep or kernel setting change.
    var restarted = SharedListener(port)
    assert_equal(restarted.local_port(), port)
    _ = restarted^
    _ = group^
    _ = samples^
    _ = held^
    _ = config^
    _ = listener^


def main() raises:
    test_attachment_ownership()
    for _ in range(3):
        test_shared_worker_echo()
    print(
        "PASS shared listener isolation, 384 worker echoes and active shutdown"
    )
