"""Socket owners, views and suspended operations have distinct lifetimes."""
from std.collections import Optional
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from runtime.scheduling import TaskId
from net.tcp import TcpListener, TcpStream


struct AcceptOnly(TaskJob):
    comptime Result = Int
    var listener: Optional[TcpListener[Int]]

    def __init__(out self, var listener: TcpListener[Int]):
        self.listener = listener^

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var operation = self.listener.value().accept(
            context, perf_counter_ns() + 2_000_000_000
        )
        self.listener = None
        var result = __await operation
        if result.kind == TaskOutcome[TcpStream[Int]].CANCELLED:
            return TaskOutcome[Int].cancelled()
        return TaskOutcome[Int].failed(1, "unexpected accept result")


def test_owner_and_view() raises:
    var ex = Executor[Int](real_time=True)
    var listener = TcpListener(ex)
    var view = listener.stream.borrow()
    var copy = listener
    _ = listener^
    assert_true(view.fd() >= 0)
    assert_equal(ex.worker[].io.value().open_count, 1)
    var retained = view.retain()
    _ = copy^
    assert_true(view.fd() >= 0)
    _ = retained^
    assert_equal(view.fd(), -1)
    assert_equal(ex.worker[].io.value().open_count, 0)
    assert_equal(view.retain().fd(), -1)
    ex.close()
    _ = ex^
    assert_equal(view.fd(), -1)


def test_operation_owner() raises:
    var ex = Executor[Int](real_time=True)
    var listener = TcpListener(ex)
    var view = listener.stream.borrow()
    var operation = listener.accept(TaskContext(ex.worker, TaskId()))
    _ = listener^
    assert_true(view.fd() >= 0)
    assert_equal(ex.worker[].io.value().open_count, 1)
    _ = operation^
    assert_equal(view.fd(), -1)
    assert_equal(ex.worker[].io.value().open_count, 0)
    ex.close()


def test_suspended_operation_owner() raises:
    var ex = Executor[Int](real_time=True)
    var listener = TcpListener(ex)
    var view = listener.stream.borrow()
    var task = ex.spawn(AcceptOnly(listener^))
    _ = ex.turn(perf_counter_ns())
    assert_true(view.fd() >= 0)
    assert_equal(ex.worker[].io.value().open_count, 1)
    assert_true(ex.cancel(task))
    assert_true(ex.run())
    assert_equal(ex.take_result(task).kind, TaskOutcome[Int].CANCELLED)
    assert_equal(view.fd(), -1)
    assert_equal(ex.worker[].io.value().open_count, 0)
    assert_equal(ex.worker[].io.value().active_waits, 0)
    ex.close()


def test_close_and_generation_reuse() raises:
    var ex = Executor[Int](real_time=True)
    var old = TcpListener(ex)
    var copy = old
    var view = old.stream.borrow()
    var source = old.stream.source
    assert_equal(old.close(), 0)
    var fresh = TcpListener(ex)
    assert_equal(fresh.stream.source.slot, source.slot)
    assert_true(fresh.stream.source.generation != source.generation)
    _ = old^
    _ = copy^
    assert_equal(view.fd(), -1)
    assert_true(fresh.stream.fd() >= 0)
    assert_equal(ex.worker[].io.value().open_count, 1)
    ex.close()
    assert_equal(fresh.stream.fd(), -1)
    assert_equal(fresh.close(), -2)


def test_churn() raises:
    var ex = Executor[Int](real_time=True)
    for _ in range(2_000):
        var listener = TcpListener(ex)
        _ = listener^
        assert_equal(ex.worker[].io.value().open_count, 0)
    assert_equal(len(ex.worker[].io.value().sources), 1)
    assert_equal(ex.worker[].references, 1)
    ex.close()


def main() raises:
    test_owner_and_view()
    test_operation_owner()
    test_suspended_operation_owner()
    test_close_and_generation_reuse()
    test_churn()
    print(
        "PASS socket ownership: final drop, borrowed views, operation leases,"
        " cancellation, generation reuse, churn"
    )
