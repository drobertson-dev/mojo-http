"""Resource churn and callback-driven removal must not grow scope storage."""
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.scheduling import TaskId
from runtime.channel import Channel
from runtime.outcome import TaskOutcome
from runtime.storage import ErasedOwned


struct Value(Movable):
    var nested: Channel[Int, Int]
    var drops: Pointer[Int, MutUntrackedOrigin]

    def __init__(
        out self,
        nested: Channel[Int, Int],
        drops: Pointer[Int, MutUntrackedOrigin],
    ):
        self.nested = nested
        self.drops = drops

    def __deinit__(deinit self):
        self.drops[] += 1


struct Sender(TaskJob):
    comptime Result = Int
    var channel: Channel[Int, Value]
    var nested: Channel[Int, Int]
    var drops: Pointer[Int, MutUntrackedOrigin]

    def __init__(
        out self,
        channel: Channel[Int, Value],
        nested: Channel[Int, Int],
        drops: Pointer[Int, MutUntrackedOrigin],
    ):
        self.channel = channel
        self.nested = nested
        self.drops = drops

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var sent = __await self.channel.send(
            context, Value(self.nested, self.drops)
        )
        return TaskOutcome[Int].success(1 if sent.is_success() else 0)


def test_churn() raises:
    var ex = Executor[Int]()
    for _ in range(20_000):
        var channel = Channel[Int, Int](ex, 1)
        var retained = channel
        channel.close()
        _ = channel^
        assert_equal(len(ex.worker[].resources), 1)
        assert_equal(retained._state[].references, 1)
        _ = retained^
        assert_equal(len(ex.worker[].resources), 0)
        assert_equal(ex.worker[].references, 1)
    ex.close()


def test_unawaited_operation_retains_state() raises:
    var ex = Executor[Int]()
    var channel = Channel[Int, Int](ex, 1)
    var operation = channel.send(TaskContext(ex.worker, TaskId()), 42)
    _ = channel^
    assert_equal(len(ex.worker[].resources), 1)
    _ = operation^
    assert_equal(len(ex.worker[].resources), 0)
    assert_equal(ex.worker[].references, 1)
    ex.close()


def test_payload_cascade(shutdown: Bool) raises:
    var drops = OwnedPointer(Int(0))
    var ptr = drops.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var ex = Executor[Int]()
    # The outer node is the registry head. Its payload owns the last reference
    # to the inner node, exercising removal of the next node from a callback.
    var inner = Channel[Int, Int](ex, 1)
    var outer = Channel[Int, Value](ex, 1)
    var task = ex.spawn(Sender(outer, inner, ptr))
    assert_true(ex.run())
    var result = ex.take_result(task)
    assert_equal(result.take_value(), 1)
    _ = inner^
    assert_equal(drops[], 0)
    assert_equal(len(ex.worker[].resources), 2)
    if shutdown:
        ex.close()
        assert_equal(outer.size(), 0)
        outer.close()
    else:
        _ = outer^
    assert_equal(drops[], 1)
    assert_equal(len(ex.worker[].resources), 0)
    ex.close()
    _ = drops^


struct Cycle(TaskJob):
    comptime Result = Int
    var channel: Channel[Int, ErasedOwned]

    def __init__(out self, channel: Channel[Int, ErasedOwned]):
        self.channel = channel

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var sent = __await self.channel.send(context, ErasedOwned(self.channel))
        return TaskOutcome[Int].success(1 if sent.is_success() else 0)


def test_shutdown_breaks_payload_cycle() raises:
    var ex = Executor[Int]()
    var channel = Channel[Int, ErasedOwned](ex, 1)
    var task = ex.spawn(Cycle(channel))
    assert_true(ex.run())
    assert_true(ex.take_result(task).is_success())
    _ = task^
    _ = channel^
    assert_equal(len(ex.worker[].resources), 1)
    ex.close()
    assert_equal(len(ex.worker[].resources), 0)
    assert_equal(ex.worker[].references, 1)
    _ = ex^


def main() raises:
    test_churn()
    test_unawaited_operation_retains_state()
    test_payload_cascade(False)
    test_payload_cascade(True)
    test_shutdown_breaks_payload_cycle()
    print(
        "PASS resource lifetimes: 20000 channels, operation retention, payload"
        " cascades, shutdown"
    )
