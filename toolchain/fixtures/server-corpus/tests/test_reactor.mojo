"""Readiness identities, cancellation, deadlines and descriptor reuse."""
from std.collections import List, Optional
from std.testing import assert_equal, assert_true
from platform.socket import socket_pair, send, recv, close, EBUSY, EBADF
from runtime.reactor import Reactor, SourceId
from platform.poller import KEvent
from runtime.scheduling import TaskId, WaitToken
from runtime.executor import TaskHandle
from runtime.executor import (
    Executor,
    TaskContext,
    TaskJob,
    TIMED_OUT,
    CANCELLED,
    CLOSED,
)
from runtime.coroutine_bridge import suspend
from runtime.outcome import TaskOutcome


struct ReadWait:
    var context: TaskContext[Int]
    var source: SourceId
    var deadline: Optional[Int]

    def __init__(
        out self,
        context: TaskContext[Int],
        source: SourceId,
        deadline: Optional[Int],
    ):
        self.context = context
        self.source = source
        self.deadline = deadline

    @always_inline
    def __await__(self) -> Int:
        var worker = self.context.worker
        var task = self.context.task
        var rec = worker[].record(task)
        if rec[].cancelled:
            return CANCELLED
        var error = worker[].wait_io(task, self.source, False, self.deadline)
        if error != 0:
            return error
        suspend(
            Pointer(to=rec[].control).unsafe_origin_cast[MutUntrackedOrigin]()
        )
        return rec[].wake_reason


struct ReadJob(TaskJob):
    comptime Result = Int
    var source: SourceId
    var deadline: Optional[Int]

    def __init__(out self, source: SourceId, deadline: Optional[Int] = None):
        self.source = source
        self.deadline = deadline

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return TaskOutcome[Int].success(
            __await ReadWait(context, self.source, self.deadline)
        )


def ready_event(mut reactor: Reactor) raises -> KEvent:
    assert_true(reactor.poller.wait(100_000_000) > 0)
    return reactor.poller.event(0)


def test_registration_identity() raises:
    var reactor = Reactor()
    var fd = -1
    var peer = -1
    assert_equal(socket_pair(fd, peer), 0)
    var source = reactor.adopt(fd)
    var token = WaitToken(TaskId(7, 2), 10)
    var ticket = UInt64(0)
    assert_equal(reactor.arm(source, token, False, ticket), 0)
    var byte = Array[UInt8, 1](fill=42)
    assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
    var event = ready_event(reactor)
    assert_equal(event.udata, ticket)
    assert_true(reactor.event_registration(event).value().token == token)
    reactor.disarm(source, ticket)
    assert_equal(reactor.active_waits, 0)
    assert_true(not reactor.event_registration(event))
    assert_equal(recv(fd, Int(byte.unsafe_ptr()), 1), 1)
    var replacement = UInt64(0)
    var newer = WaitToken(token.task, 11)
    assert_equal(reactor.arm(source, newer, False, replacement), 0)
    assert_true(replacement != ticket)
    assert_true(not reactor.event_registration(event))
    var busy = UInt64(0)
    assert_equal(reactor.arm(source, token, False, busy), EBUSY)
    assert_equal(busy, UInt64(0))
    var closed = reactor.close_source(source)
    assert_equal(len(closed), 1)
    assert_true(closed[0] == newer)
    assert_equal(reactor.active_waits, 0)
    assert_equal(reactor.fd(source), -1)
    assert_equal(close(peer), 0)
    assert_equal(socket_pair(fd, peer), 0)
    var recycled = reactor.adopt(fd)
    assert_equal(recycled.slot, source.slot)
    assert_true(recycled.generation != source.generation)
    assert_true(not reactor.event_registration(event))
    assert_equal(reactor.arm(source, token, False, ticket), -2)
    _ = reactor.close_source(recycled)
    assert_equal(close(peer), 0)
    _ = byte^


def test_cancel_and_close_unlink() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var fd = -1
    var peer = -1
    assert_equal(socket_pair(fd, peer), 0)
    var source = ex.worker[].io.value().adopt(fd)
    var task = ex.spawn(ReadJob(source, ex.worker[].now + 1_000_000_000))
    _ = ex.turn(ex.worker[].now, 1)
    var token = ex.wait_token(task).value()
    assert_equal(ex.worker[].io.value().active_waits, 1)
    assert_equal(len(ex.worker[].timers), 1)
    assert_true(ex.cancel(task))
    assert_equal(ex.worker[].io.value().active_waits, 0)
    assert_equal(len(ex.worker[].timers), 0)
    assert_true(not ex.wake(token))
    assert_true(ex.run())
    var cancelled = ex.take_result(task)
    assert_equal(cancelled.take_value(), CANCELLED)
    var second = ex.spawn(ReadJob(source))
    _ = ex.turn(ex.worker[].now, 1)
    assert_equal(ex.worker[].close_io(source), 0)
    assert_true(ex.run())
    var closed = ex.take_result(second)
    assert_equal(closed.take_value(), CLOSED)
    assert_equal(ex.worker[].io.value().open_count, 0)
    assert_equal(close(peer), 0)
    ex.close()


def test_deadline_beats_copied_event() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var fd = -1
    var peer = -1
    assert_equal(socket_pair(fd, peer), 0)
    var source = ex.worker[].io.value().adopt(fd)
    var now = ex.worker[].now
    var task = ex.spawn(ReadJob(source, now + 100))
    _ = ex.turn(now, 1)
    var byte = Array[UInt8, 1](fill=23)
    assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
    var count = ex.worker[].io.value().poller.wait(100_000_000)
    assert_true(count > 0)
    ex.worker[].io.value().pending_count = count
    _ = ex.turn(now + 100, 1)
    var result = ex.take_result(task)
    assert_equal(result.take_value(), TIMED_OUT)
    assert_equal(ex.worker[].io.value().active_waits, 0)
    assert_equal(len(ex.worker[].timers), 0)
    assert_equal(ex.worker[].io.value().stale_events, 1)
    assert_equal(recv(fd, Int(byte.unsafe_ptr()), 1), 1)
    assert_equal(byte[0], UInt8(23))
    assert_equal(close(peer), 0)
    ex.close()
    _ = byte^


def test_idle_wait_uses_deadline() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var fd = -1
    var peer = -1
    assert_equal(socket_pair(fd, peer), 0)
    var source = ex.worker[].io.value().adopt(fd)
    var task = ex.spawn(ReadJob(source, ex.worker[].now + 20_000_000))
    assert_true(ex.run())
    var result = ex.take_result(task)
    assert_equal(result.take_value(), TIMED_OUT)
    # A waiting descriptor sleeps in the native poller, without continuous scans.
    assert_true(ex.worker[].io.value().polls < 20)
    assert_equal(ex.worker[].io.value().active_waits, 0)
    assert_equal(close(peer), 0)
    ex.close()


def test_reuse_is_bounded() raises:
    var reactor = Reactor()
    for _ in range(512):
        var fd = -1
        var peer = -1
        assert_equal(socket_pair(fd, peer), 0)
        var source = reactor.adopt(fd)
        _ = reactor.close_source(source)
        assert_equal(close(peer), 0)
    assert_equal(len(reactor.sources), 1)
    assert_equal(reactor.open_count, 0)
    assert_equal(reactor.active_waits, 0)


struct Child(TaskJob):
    comptime Result = Int

    def __init__(out self):
        pass

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        if not __await context.yield_now():
            return TaskOutcome[Int].cancelled()
        return TaskOutcome[Int].success(42)


struct Parent(TaskJob):
    comptime Result = Int

    def __init__(out self):
        pass

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var child = context.spawn(Child())
        return __await context.join(child)


def test_scoped_child_spawn() raises:
    var ex = Executor[Int]()
    var parent = ex.spawn(Parent())
    assert_true(ex.run())
    var result = ex.take_result(parent)
    assert_equal(result.take_value(), 42)
    assert_equal(ex.worker[].active, 0)
    assert_equal(ex.worker[].roots_reclaimed, 2)
    assert_true(ex.worker[].free_slot >= 0)
    ex.close()


def test_many_idle_sources_no_scan() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var peers = List[Int]()
    var tasks = List[TaskHandle[Int]]()
    for _ in range(64):
        var fd = -1
        var peer = -1
        assert_equal(socket_pair(fd, peer), 0)
        peers.append(peer)
        tasks.append(ex.spawn(ReadJob(ex.worker[].io.value().adopt(fd))))
    _ = ex.turn(ex.worker[].now, 64)
    assert_equal(ex.worker[].io.value().active_waits, 64)
    var before = ex.worker[].task_lookups
    var byte = Array[UInt8, 1](fill=99)
    assert_equal(send(peers[63], Int(byte.unsafe_ptr()), 1), 1)
    assert_equal(ex.turn(ex.worker[].now, 1), 1)
    assert_true(ex.worker[].task_lookups - before < 12)
    assert_equal(ex.worker[].io.value().active_waits, 63)
    var result = ex.take_result(tasks[63])
    assert_equal(result.take_value(), 0)
    ex.close()
    for peer in peers:
        assert_equal(close(peer), 0)
    _ = byte^


def test_poll_error_is_visible() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var fd = -1
    var peer = -1
    assert_equal(socket_pair(fd, peer), 0)
    var source = ex.worker[].io.value().adopt(fd)
    _ = ex.spawn(ReadJob(source))
    _ = ex.turn(ex.worker[].now, 1)
    # Deliberately invalidate only this test's owned poller. Retire its stored
    # descriptor immediately so destruction cannot close a subsequently reused fd.
    assert_equal(close(ex.worker[].io.value().poller.release_descriptor()), 0)
    assert_true(not ex.run())
    assert_equal(ex.io_error(), EBADF)
    ex.close()  # Cancellation cleanup works even when the poller has failed.
    assert_equal(close(peer), 0)


def test_bounded_timer_batch_priority() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var fd1 = -1
    var peer1 = -1
    var fd2 = -1
    var peer2 = -1
    assert_equal(socket_pair(fd1, peer1), 0)
    assert_equal(socket_pair(fd2, peer2), 0)
    var source1 = ex.worker[].io.value().adopt(fd1)
    var source2 = ex.worker[].io.value().adopt(fd2)
    var now = ex.worker[].now
    var first = ex.spawn(ReadJob(source1, now + 100))
    var second = ex.spawn(ReadJob(source2, now + 100))
    _ = ex.turn(now, 2)
    var byte = Array[UInt8, 1](fill=42)
    assert_equal(send(peer2, Int(byte.unsafe_ptr()), 1), 1)
    var count = ex.worker[].io.value().poller.wait(100_000_000)
    ex.worker[].io.value().pending_count = count
    _ = ex.turn(now + 100, 1)
    _ = ex.turn(now + 100, 1)
    var a = ex.take_result(first)
    var b = ex.take_result(second)
    assert_equal(a.take_value(), TIMED_OUT)
    assert_equal(b.take_value(), TIMED_OUT)
    assert_equal(len(ex.worker[].timers), 0)
    assert_equal(ex.worker[].io.value().active_waits, 0)
    ex.close()
    _ = close(peer1)
    _ = close(peer2)
    _ = byte^


def main() raises:
    test_registration_identity()
    test_cancel_and_close_unlink()
    test_deadline_beats_copied_event()
    test_idle_wait_uses_deadline()
    test_reuse_is_bounded()
    test_scoped_child_spawn()
    test_many_idle_sources_no_scan()
    test_poll_error_is_visible()
    test_bounded_timer_batch_priority()
    print("PASS 9 reactor identity, deadline, cancellation and reuse groups")
