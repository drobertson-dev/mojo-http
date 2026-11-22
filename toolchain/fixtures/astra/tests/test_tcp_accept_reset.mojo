"""A reset in the accept backlog must not retire the worker's listener.

Handoff 21 supplied the macOS race: accept succeeds, but options on the
already-reset socket fail with EINVAL. The next healthy peer must still work.
"""
from std.ffi import external_call
from std.sys import CompilationTarget, argv
from std.testing import assert_equal, assert_true
from std.time import sleep, perf_counter_ns
from platform.socket import (
    open_stream,
    connect_loopback,
    send,
    close,
    set_option_int,
    socket_pair,
    SOL_SOCKET,
    SO_NOSIGPIPE,
    ECONNRESET,
    EPIPE,
    EINPROGRESS,
)
from runtime.executor import Executor, TaskJob, TaskContext
from runtime.outcome import TaskOutcome
from net.tcp import TcpListener
from net.buffer import ByteBuffer


struct AcceptHealthy(TaskJob):
    comptime Result = Int
    var listener: TcpListener[Int]

    def __init__(out self, listener: TcpListener[Int]):
        self.listener = listener

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var buffer = ByteBuffer(32)
        for _ in range(4):
            var accepted = __await self.listener.accept(
                context, perf_counter_ns() + 1_000_000_000
            )
            if not accepted.is_success():
                return TaskOutcome[Int].success(accepted.error.code)
            var stream = accepted.take_value()
            var received = __await stream.read(
                context, buffer, deadline=perf_counter_ns() + 1_000_000_000
            )
            _ = stream.close()
            if not received.err and received.n > 0 and buffer.get(0) == 103:
                return TaskOutcome[Int].success(42)
        return TaskOutcome[Int].success(-99)


def backlog_reset() raises:
    var executor = Executor[Int](real_time=True)
    var listener = TcpListener(executor)
    var reset = open_stream()
    assert_true(reset >= 0)
    var connected = connect_loopback(reset, listener.local_port())
    assert_true(connected == 0 or connected == EINPROGRESS)
    sleep(0.02)
    var bad = String("bad")
    assert_equal(
        send(reset, Int(bad.unsafe_ptr()), bad.byte_length()), bad.byte_length()
    )
    var linger: Array[Int32, 2] = [1, 0]
    assert_equal(
        external_call["setsockopt", Int32](
            Int32(reset),
            Int32(SOL_SOCKET),
            Int32(13 if CompilationTarget.is_linux() else 0x1080),
            Int(linger.unsafe_ptr()),
            UInt32(8),
        ),
        Int32(0),
    )
    _ = close(reset)
    sleep(0.05)
    var healthy = open_stream()
    assert_true(healthy >= 0)
    connected = connect_loopback(healthy, listener.local_port())
    assert_true(connected == 0 or connected == EINPROGRESS)
    sleep(0.02)
    var good = String("good")
    assert_equal(
        send(healthy, Int(good.unsafe_ptr()), good.byte_length()),
        good.byte_length(),
    )
    var task = executor.spawn(AcceptHealthy(listener))
    assert_true(executor.run())
    var result = executor.take_result(task)
    var value = result.take_value()
    _ = close(healthy)
    _ = listener.close()
    executor.close()
    _ = bad^
    _ = good^
    _ = linger^
    assert_equal(value, 42)


def send_without_socket_option() raises:
    var a = -1
    var b = -1
    assert_equal(socket_pair(a, b), 0)
    comptime if CompilationTarget.is_macos():
        assert_equal(set_option_int(a, SOL_SOCKET, SO_NOSIGPIPE, 0), 0)
    _ = close(b)
    var byte = UInt8(42)
    var result = send(a, Int(Pointer(to=byte)), 1)
    _ = close(a)
    _ = byte
    assert_true(result == -EPIPE or result == -ECONNRESET)


def main() raises:
    var args = argv()
    if len(args) > 1 and args[1] == "signal":
        send_without_socket_option()
    else:
        backlog_reset()
        send_without_socket_option()
    print("PASS reset backlog preserves acceptance; send suppresses SIGPIPE")
