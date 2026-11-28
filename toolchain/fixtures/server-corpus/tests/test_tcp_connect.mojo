"""Actual IPv4 TCP establishment and bounded terminal paths."""

from std.collections import Optional
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from runtime.executor import TaskHandle
from net.tcp import (
    TcpStream,
    TcpListener,
    connect,
    ERR_CANCELLED,
    ERR_CLOSED,
    ERR_TIMED_OUT,
    ERR_ARGUMENT,
    ERR_ALREADY_AWAITED,
)


@no_inline
def established(var outcome: TaskOutcome[TcpStream[Int]]) -> TaskOutcome[Int]:
    if outcome.is_success():
        var stream = outcome.take_value()
        var port = stream.local_port()
        _ = stream.close()
        return TaskOutcome[Int].success(port)
    if outcome.kind == TaskOutcome[TcpStream[Int]].CANCELLED:
        return TaskOutcome[Int].success(ERR_CANCELLED)
    return TaskOutcome[Int].success(outcome.error.code)


struct AcceptJob(TaskJob):
    comptime Result = Int
    var listener: TcpListener[Int]
    var deadline: Optional[Int]

    def __init__(
        out self, listener: TcpListener[Int], deadline: Optional[Int] = None
    ):
        self.listener = listener
        self.deadline = deadline

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return established(__await self.listener.accept(context, self.deadline))


struct ConnectJob(TaskJob):
    comptime Result = Int
    var port: Int
    var deadline: Optional[Int]

    def __init__(out self, port: Int, deadline: Optional[Int] = None):
        self.port = port
        self.deadline = deadline

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return established(__await connect(context, self.port, self.deadline))


def result(ex: Executor[Int], task: TaskHandle[Int]) raises -> Int:
    var outcome = ex.take_result(task)
    assert_true(outcome.is_success())
    return outcome.take_value()


def test_establishment() raises:
    var ex = Executor[Int](real_time=True, operation_budget=1)
    var listener = TcpListener(ex)
    assert_true(listener.local_port() > 0)
    var server = ex.spawn(
        AcceptJob(listener, perf_counter_ns() + 1_000_000_000)
    )
    _ = ex.turn(perf_counter_ns(), 4)
    assert_true(Bool(ex.wait_token(server)))
    var client = ex.spawn(
        ConnectJob(listener.local_port(), perf_counter_ns() + 1_000_000_000)
    )
    assert_true(ex.run())
    assert_equal(result(ex, server), listener.local_port())
    assert_true(result(ex, client) > 0)
    # This retained listener is the only remaining descriptor owner.
    assert_equal(ex.worker[].io.value().open_count, 1)
    _ = listener^
    assert_equal(ex.worker[].io.value().open_count, 0)
    ex.close()


def test_accept_terminal_paths() raises:
    var ex = Executor[Int](real_time=True)
    var listener = TcpListener(ex)
    var timed = ex.spawn(AcceptJob(listener, perf_counter_ns() + 2_000_000))
    assert_true(ex.run())
    assert_equal(result(ex, timed), ERR_TIMED_OUT)
    var cancelled = ex.spawn(AcceptJob(listener))
    _ = ex.turn(perf_counter_ns())
    assert_true(ex.cancel(cancelled))
    assert_true(ex.run())
    assert_equal(result(ex, cancelled), ERR_CANCELLED)
    var closing = ex.spawn(AcceptJob(listener))
    _ = ex.turn(perf_counter_ns())
    _ = listener.close()
    assert_true(ex.run())
    assert_equal(result(ex, closing), ERR_CLOSED)
    assert_equal(ex.worker[].io.value().open_count, 0)
    ex.close()


def test_connect_terminal_paths() raises:
    var ex = Executor[Int](real_time=True)
    var listener = TcpListener(ex)
    var port = listener.local_port()
    var expired = ex.spawn(ConnectJob(port, perf_counter_ns() - 1))
    assert_true(ex.run())
    assert_equal(result(ex, expired), ERR_TIMED_OUT)
    assert_equal(ex.worker[].io.value().open_count, 1)
    var cancelled = ex.spawn(ConnectJob(port))
    assert_true(ex.cancel(cancelled))
    assert_true(ex.run())
    assert_equal(result(ex, cancelled), ERR_CANCELLED)
    assert_equal(ex.worker[].io.value().open_count, 1)
    var invalid = ex.spawn(ConnectJob(70000))
    assert_true(ex.run())
    assert_equal(result(ex, invalid), ERR_ARGUMENT)
    _ = listener.close()
    var refused = ex.spawn(ConnectJob(port, perf_counter_ns() + 1_000_000_000))
    assert_true(ex.run())
    assert_true(result(ex, refused) > 0)
    assert_equal(ex.worker[].io.value().open_count, 0)
    ex.close()


def main() raises:
    test_establishment()
    test_accept_terminal_paths()
    test_connect_terminal_paths()
    print("PASS native TCP establishment and accept/connect terminal paths")
