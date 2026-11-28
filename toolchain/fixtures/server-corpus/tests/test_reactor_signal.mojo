"""Signal/I/O/timer arbitration, rollback, reuse and retained ownership."""
from std.collections import Optional
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from platform.socket import socket_pair, send, recv, close, EAGAIN
from runtime.executor import (
    Executor,
    TaskJob,
    TaskContext,
    NOTIFIED,
    TIMED_OUT,
    CLOSED,
)
from runtime.reactor import SourceId
from runtime.scheduling import TaskId, WaitToken
from runtime.signal import WakeSignal, SIGNAL_INVALID, SIGNAL_IO_ERROR
from runtime.outcome import TaskOutcome


struct Job(TaskJob):
    comptime Result = Int
    var signal: WakeSignal[Int]
    var source: SourceId
    var want_read: Bool
    var want_write: Bool
    var deadline: Optional[Int]
    var observed: UInt64
    var rounds: Int

    def __init__(
        out self,
        signal: WakeSignal[Int],
        source: SourceId = SourceId(),
        want_read: Bool = False,
        want_write: Bool = False,
        deadline: Optional[Int] = None,
        rounds: Int = 1,
    ):
        self.signal = signal
        self.source = source
        self.want_read = want_read
        self.want_write = want_write
        self.deadline = deadline
        self.observed = signal.epoch()
        self.rounds = rounds

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var left = self.rounds
        var observed = self.observed
        while left > 0:
            var result = __await self.signal.wait(
                context,
                observed,
                self.deadline,
                self.source,
                self.want_read,
                self.want_write,
            )
            if not result.is_success():
                return result^
            var reason = result.take_value()
            if reason != NOTIFIED or left == 1:
                return TaskOutcome[Int].success(reason)
            left -= 1
            observed = self.signal.epoch()
        return TaskOutcome[Int].failed(100, "unreachable")


def pair(ex: Executor[Int], mut peer: Int) raises -> SourceId:
    var fd = -1
    assert_equal(socket_pair(fd, peer), 0)
    return ex.worker[].io.value().adopt(fd)


def clean(ex: Executor[Int], signal: WakeSignal[Int]) raises:
    assert_equal(signal.waiting(), 0)
    assert_equal(len(ex.worker[].timers), 0)
    if ex.worker[].io:
        assert_equal(ex.worker[].io.value().active_waits, 0)


def test_signal() raises:
    var ex = Executor[Int]()
    var signal = WakeSignal(ex)
    # Notification between condition inspection and registration is remembered.
    var task = ex.spawn(Job(signal))
    signal.notify()
    assert_true(ex.run())
    var immediate = ex.take_result(task)
    assert_equal(immediate.take_value(), NOTIFIED)
    var first = ex.spawn(Job(signal, deadline=100))
    var second = ex.spawn(Job(signal, deadline=100))
    _ = ex.turn(0)
    assert_equal(signal.waiting(), 2)
    signal.notify()
    assert_true(ex.run())
    var a = ex.take_result(first)
    var b = ex.take_result(second)
    assert_equal(a.take_value(), NOTIFIED)
    assert_equal(b.take_value(), NOTIFIED)
    clean(ex, signal)
    var timeout = ex.spawn(Job(signal, deadline=100))
    assert_true(ex.run())
    var timed = ex.take_result(timeout)
    assert_equal(timed.take_value(), TIMED_OUT)
    var closing = ex.spawn(Job(signal))
    _ = ex.turn(100)
    signal.close()
    assert_true(ex.run())
    var closed = ex.take_result(closing)
    assert_equal(closed.take_value(), CLOSED)
    clean(ex, signal)
    ex.close()
    signal.notify()
    signal.close()
    assert_equal(signal.waiting(), 0)


def test_io(persistent: Bool) raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io(persistent=persistent)
    var signal = WakeSignal(ex)
    var peer = -1
    var source = pair(ex, peer)
    var now = ex.worker[].now
    var task = ex.spawn(Job(signal, source, True, True, now + 1_000_000_000))
    _ = ex.turn(now, 1)
    assert_equal(signal.waiting(), 1)
    assert_equal(ex.worker[].io.value().active_waits, 2)
    var token = ex.wait_token(task).value()
    var byte = Array[UInt8, 1](fill=42)
    assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
    assert_true(ex.run())
    var ready = ex.take_result(task)
    assert_equal(ready.take_value(), NOTIFIED)
    assert_true(not ex.wake(token))
    clean(ex, signal)
    assert_equal(
        recv(ex.worker[].io.value().fd(source), Int(byte.unsafe_ptr()), 1), 1
    )
    # Cancellation removes both directions, timer and intrusive signal link.
    var cancelled = ex.spawn(
        Job(signal, source, True, True, ex.worker[].now + 1_000_000_000)
    )
    _ = ex.turn(ex.worker[].now, 1)
    assert_true(ex.cancel(cancelled))
    clean(ex, signal)
    assert_true(ex.run())
    var result = ex.take_result(cancelled)
    assert_equal(result.kind, TaskOutcome[Int].CANCELLED)
    # Source close can report the same WaitToken twice; it still queues once.
    var closed = ex.spawn(Job(signal, source, True, True))
    _ = ex.turn(ex.worker[].now, 1)
    assert_equal(ex.worker[].close_io(source), 0)
    assert_true(ex.run())
    var closing = ex.take_result(closed)
    assert_equal(closing.take_value(), CLOSED)
    clean(ex, signal)
    assert_equal(close(peer), 0)
    # Source slot reuse cannot register an old generation.
    var replacement = pair(ex, peer)
    assert_equal(replacement.slot, source.slot)
    assert_true(replacement.generation != source.generation)
    var stale = ex.spawn(Job(signal, source, True, True))
    assert_true(ex.run())
    var failure = ex.take_result(stale)
    assert_equal(failure.error.code, SIGNAL_IO_ERROR)
    clean(ex, signal)
    assert_equal(close(peer), 0)
    ex.close()
    _ = byte^


def test_copied_events(persistent: Bool, timeout: Bool) raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io(persistent=persistent)
    var signal = WakeSignal(ex)
    var peer = -1
    var source = pair(ex, peer)
    var now = ex.worker[].now
    var task = ex.spawn(Job(signal, source, True, True, now + 100, rounds=2))
    _ = ex.turn(now, 1)
    var old = ex.wait_token(task).value()
    var byte = Array[UInt8, 1](fill=42)
    assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
    var count = ex.worker[].io.value().poll(100_000_000)
    assert_true(count > 0)
    ex.worker[].io.value().pending_count = count
    if timeout:
        _ = ex.turn(now + 100, 1)
        var result = ex.take_result(task)
        assert_equal(result.take_value(), TIMED_OUT)
    else:
        signal.notify()
        _ = ex.turn(now, 1)
        # The copied events were retired before the task registered again.
        assert_equal(signal.waiting(), 1)
        var current = ex.wait_token(task).value()
        assert_true(old.generation != current.generation)
        assert_true(not ex.wake(old))
        signal.notify()
        _ = ex.turn(now, 1)
        var result = ex.take_result(task)
        assert_equal(result.take_value(), NOTIFIED)
    assert_true(ex.worker[].io.value().stale_events >= count)
    clean(ex, signal)
    assert_equal(close(peer), 0)
    ex.close()
    _ = byte^


def test_second_arm_rollback(persistent: Bool) raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io(persistent=persistent)
    var signal = WakeSignal(ex)
    var peer = -1
    var source = pair(ex, peer)
    # Keep the deliberately occupied writer blocked through dispatch_io.
    var bytes = Array[UInt8, 4096](fill=42)
    var blocked = False
    for _ in range(10000):
        var n = send(
            ex.worker[].io.value().fd(source), Int(bytes.unsafe_ptr()), 4096
        )
        if n == -EAGAIN:
            blocked = True
            break
        assert_true(n > 0)
    assert_true(blocked)
    var existing = UInt64(0)
    assert_equal(
        ex.worker[]
        .io.value()
        .arm(source, WaitToken(TaskId(999, 1), 1), True, existing),
        0,
    )
    var task = ex.spawn(Job(signal, source, True, True, ex.worker[].now + 100))
    _ = ex.turn(ex.worker[].now, 1)
    var result = ex.take_result(task)
    assert_equal(result.error.code, SIGNAL_IO_ERROR)
    assert_equal(len(ex.worker[].ready), 0)
    assert_equal(ex.worker[].io.value().active_waits, 1)
    assert_equal(ex.worker[].io.value().sources[source.slot].reader, UInt64(0))
    assert_equal(ex.worker[].io.value().sources[source.slot].writer, existing)
    ex.worker[].io.value().disarm(source, existing)
    clean(ex, signal)
    assert_equal(close(peer), 0)
    ex.close()
    _ = bytes^


def test_ownership() raises:
    var ex = Executor[Int]()
    var signal = WakeSignal(ex)
    var foreign = Executor[Int]()
    var task = foreign.spawn(Job(signal))
    assert_true(foreign.run())
    var wrong = foreign.take_result(task)
    assert_equal(wrong.error.code, SIGNAL_INVALID)
    assert_equal(signal._state[].references, 1)
    for i in range(1000):
        var child = ex.spawn(Job(signal))
        _ = ex.turn(0, 1)
        assert_equal(signal.waiting(), 1)
        var token = ex.wait_token(child).value()
        if i % 2:
            signal.notify()
        else:
            assert_true(ex.cancel(child))
        assert_true(ex.run())
        var done = ex.take_result(child)
        assert_equal(done.kind, 0 if i % 2 else TaskOutcome[Int].CANCELLED)
        assert_true(not ex.wake(token))
        assert_equal(signal._state[].references, 1)
        assert_equal(len(ex.worker[].resources), 0)
    # Worker shutdown unlinks before dropping task-held signal references.
    _ = ex.spawn(Job(signal))
    _ = ex.turn(0, 1)
    ex.close()
    assert_equal(signal.waiting(), 0)
    assert_equal(signal._state[].references, 1)
    signal.notify()
    foreign.close()


def main() raises:
    test_signal()
    test_ownership()
    for mode in range(2):
        var persistent = Bool(mode)
        test_io(persistent)
        test_copied_events(persistent, False)
        test_copied_events(persistent, True)
        test_second_arm_rollback(persistent)
    print(
        "PASS signal and bidirectional I/O: races, rollback, generations, 1000"
        " lifetimes; both readiness modes"
    )
