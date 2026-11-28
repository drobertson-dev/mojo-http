"""Thread-local task construction, message wakeups and structured worker cleanup."""

from std.memory import OwnedPointer
from std.os import abort
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns, sleep
from platform.threads import Mutex, MutexHandle, current_thread
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.mailbox import Message, OK, FULL, CLOSED
from runtime.outcome import TaskOutcome
from runtime.executor import TaskHandle
from runtime.workers import (
    WorkerGroup,
    WorkerContext,
    RECEIVE_CANCELLED,
    RECEIVE_TIMED_OUT,
    RECEIVE_ALREADY_AWAITED,
)


struct Ring(TaskJob):
    comptime Result = Int
    var worker: WorkerContext
    var rounds: Int

    def __init__(out self, worker: WorkerContext, rounds: Int):
        self.worker = worker
        self.rounds = rounds

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var worker = self.worker
        var id = worker.id()
        var n = worker.size()
        var thread = current_thread()
        var checksum = 0
        var i = 0
        while i < self.rounds:
            var item = __await worker.receive(
                context, perf_counter_ns() + 5_000_000_000
            )
            if (
                not item.ok()
                or item.message.a != i * n + id
                or current_thread() != thread
            ):
                return TaskOutcome[Int].failed(
                    10, "ring order or worker affinity"
                )
            checksum += item.message.a
            i += 1
            if i < self.rounds or id != n - 1:
                var status = worker.send(
                    (id + 1) % n, Message(1, item.message.a + 1)
                )
                while status == FULL:
                    if not __await context.yield_now():
                        return TaskOutcome[Int].cancelled()
                    status = worker.send(
                        (id + 1) % n, Message(1, item.message.a + 1)
                    )
                if status != OK:
                    return TaskOutcome[Int].failed(
                        11, "ring destination closed"
                    )
        return TaskOutcome[Int].success(checksum)


def ring_entry(
    worker: WorkerContext, executor: Executor[Int], rounds: Int
) raises -> TaskHandle[Int]:
    return executor.spawn(Ring(worker, rounds))


def test_ring_and_affinity() raises:
    var group = WorkerGroup.start[ring_entry](4, 500, mailbox_capacity=2)
    # Deliberately send immediately, potentially before the recipient publishes
    # its poller. The queue is the source of truth; wake notifications coalesce.
    assert_equal(group.send(0, Message(1, 0)), OK)
    assert_equal(group.join(), 0)
    assert_equal(group.join(), 0)
    for i in range(4):
        var report = group.result(i)
        assert_equal(report.value, 4 * 499 * 500 // 2 + 500 * i)
        assert_true(report.thread != current_thread())
        assert_true(report.cpu_ns > 0)
        assert_equal(report.roots_reclaimed, 1)
        for j in range(i):
            assert_true(report.thread != group.result(j).thread)
            assert_true(
                report.executor_address != group.result(j).executor_address
            )
    assert_equal(group.send(0, Message()), CLOSED)
    _ = group^


struct TimedReceive(TaskJob):
    comptime Result = Int
    var worker: WorkerContext

    def __init__(out self, worker: WorkerContext):
        self.worker = worker

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var worker = self.worker
        var timed = worker.receive(context, perf_counter_ns() + 1_000_000)
        var first = __await timed
        var reused = __await timed
        if (
            first.err != RECEIVE_TIMED_OUT
            or reused.err != RECEIVE_ALREADY_AWAITED
        ):
            return TaskOutcome[Int].failed(
                20, "receive deadline/single-use contract"
            )
        var next_item = __await worker.receive(context)
        return TaskOutcome[Int].success(next_item.err)


def timed_entry(
    worker: WorkerContext, executor: Executor[Int], arg: Int
) raises -> TaskHandle[Int]:
    _ = arg
    return executor.spawn(TimedReceive(worker))


def test_deadline_then_cancel() raises:
    var group = WorkerGroup.start[timed_entry](2)
    sleep(0.03)
    group.stop()
    group.stop()
    assert_equal(group.join(), 0)
    assert_equal(group.result(0).value, RECEIVE_CANCELLED)
    assert_equal(group.result(1).value, RECEIVE_CANCELLED)
    _ = group^


struct Sleeping(TaskJob):
    comptime Result = Int

    def __init__(out self):
        pass

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        _ = __await context.sleep_until(perf_counter_ns() + 60_000_000_000)
        return TaskOutcome[Int].success(42 if context.is_cancelled() else 0)


def sleeping_entry(
    worker: WorkerContext, executor: Executor[Int], arg: Int
) raises -> TaskHandle[Int]:
    _ = worker
    _ = arg
    return executor.spawn(Sleeping())


def test_stop_full_and_before_publish() raises:
    for _ in range(30):
        var group = WorkerGroup.start[sleeping_entry](2, mailbox_capacity=1)
        for i in range(2):
            assert_equal(group.send(i, Message(1)), OK)
            assert_equal(group.send(i, Message(2)), FULL)
        group.stop()  # Stop is out-of-band; it never needs free queue capacity.
        assert_equal(group.join(), 0)
        for i in range(2):
            assert_equal(group.result(i).value, 42)
        _ = group^


struct Lifetime:
    var mutex: MutexHandle
    var created: Int
    var destroyed: Int

    def __init__(out self, mutex: MutexHandle):
        self.mutex = mutex
        self.created = 0
        self.destroyed = 0


@no_inline
def count_lifetime(
    state: Pointer[Lifetime, MutUntrackedOrigin], destroyed: Bool
):
    if state[].mutex.lock() != 0:
        abort("lifetime lock")
    if destroyed:
        state[].destroyed += 1
    else:
        state[].created += 1
    if state[].mutex.unlock() != 0:
        abort("lifetime unlock")


struct Counted(TaskJob):
    comptime Result = Int
    var state: Pointer[Lifetime, MutUntrackedOrigin]

    def __init__(out self, state: Pointer[Lifetime, MutUntrackedOrigin]):
        self.state = state
        count_lifetime(state, False)

    def __deinit__(deinit self):
        count_lifetime(self.state, True)

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        _ = __await context.sleep_until(perf_counter_ns() + 60_000_000_000)
        return TaskOutcome[Int].success(42)


def counted_entry(
    worker: WorkerContext, executor: Executor[Int], arg: Int
) raises -> TaskHandle[Int]:
    _ = worker
    return executor.spawn(
        Counted(Pointer[Lifetime, MutUntrackedOrigin](unsafe_from_address=arg))
    )


def throwing_entry(
    worker: WorkerContext, executor: Executor[Int], arg: Int
) raises -> TaskHandle[Int]:
    _ = worker
    _ = executor.spawn(
        Counted(Pointer[Lifetime, MutUntrackedOrigin](unsafe_from_address=arg))
    )
    raise Error("entry fails after spawning a child")


def test_partial_start_and_factory_cleanup() raises:
    var mutex = Mutex()
    var owner = OwnedPointer(Lifetime(mutex.handle()))
    var state = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var failed = False
    try:
        var group = WorkerGroup.start[counted_entry](
            4, Int(state), _fail_after=2
        )
        _ = group^
    except:
        failed = True
    assert_true(failed)
    assert_equal(state[].created, 2)
    assert_equal(state[].destroyed, 2)
    var group = WorkerGroup.start[throwing_entry](2, Int(state))
    assert_equal(group.join(), 2)
    assert_equal(group.result(0).error, -12)
    assert_equal(state[].created, 4)
    assert_equal(state[].destroyed, 4)
    _ = group^
    _ = owner^
    _ = mutex^


def test_owner_stop_preserves_result() raises:
    var executor = Executor[Int](real_time=True)
    var task = executor.spawn(Sleeping())
    executor.request_stop()
    executor.request_stop()
    assert_true(executor.run())
    var result = executor.take_result(task)
    assert_equal(result.take_value(), 42)
    executor.close()


struct Immediate(TaskJob):
    comptime Result = Int

    def __init__(out self):
        pass

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        _ = context
        return TaskOutcome[Int].success(42)


struct RootConsumer(TaskJob):
    comptime Result = Int
    var root: TaskHandle[Int]

    def __init__(out self, root: TaskHandle[Int]):
        self.root = root

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var result = __await context.join(self.root)
        return result^


def consumed_root_entry(
    worker: WorkerContext, executor: Executor[Int], arg: Int
) raises -> TaskHandle[Int]:
    _ = worker
    _ = arg
    var root = executor.spawn(Immediate())
    _ = executor.spawn(RootConsumer(root))
    _ = executor.spawn(Sleeping())
    return root


def test_consumed_root_does_not_strand_children() raises:
    var group = WorkerGroup.start[consumed_root_entry](1)
    assert_equal(group.join(), 1)
    assert_equal(group.result(0).error, -13)
    assert_equal(group.result(0).roots_reclaimed, 3)
    _ = group^


def main() raises:
    test_ring_and_affinity()
    test_deadline_then_cancel()
    test_stop_full_and_before_publish()
    test_partial_start_and_factory_cleanup()
    test_owner_stop_preserves_result()
    test_consumed_root_does_not_strand_children()
    print(
        "PASS 6 worker groups: affinity, messages, deadlines and structured"
        " cleanup"
    )
