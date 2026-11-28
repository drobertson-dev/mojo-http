"""Bounded readiness removals retain copied events, errors and source identities."""
from std.collections import List
from std.sys import CompilationTarget
from std.testing import assert_equal, assert_true
from platform.socket import socket_pair, send, close, EBADF
from platform.poller import KEvent, EV_DELETE, EV_RECEIPT
from runtime.reactor import Reactor, SourceId
from runtime.scheduling import TaskId, WaitToken
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.coroutine_bridge import suspend
from runtime.outcome import TaskOutcome


def test_bounded_batches() raises:
    var reactor = Reactor()
    reactor.metrics_enabled = True
    var sources = List[SourceId]()
    var peers = List[Int]()
    var tickets = List[UInt64]()
    var byte = Array[UInt8, 1](fill=7)
    for i in range(130):
        var fd = -1
        var peer = -1
        assert_equal(socket_pair(fd, peer), 0)
        var source = reactor.adopt(fd)
        sources.append(source)
        peers.append(peer)
        var ticket = UInt64(0)
        assert_equal(
            reactor.arm(source, WaitToken(TaskId(i, 1), 1), False, ticket), 0
        )
        tickets.append(ticket)
        assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
    assert_equal(reactor.poller.wait(100_000_000), 130)
    var copied = reactor.poller.event(0)
    reactor.begin_removals()
    for i in range(len(tickets)):
        reactor.disarm(sources[i], tickets[i])
    reactor.end_removals()
    assert_equal(reactor.last_error, 0)
    # macOS submits three change lists; Linux performs 130 epoll_ctl removals.
    assert_equal(
        reactor.registration_calls, 260 if CompilationTarget.is_linux() else 133
    )
    assert_equal(reactor.removal_batches[3], 2)
    assert_equal(reactor.removal_batches[1], 1)
    assert_equal(reactor.poller.event(0).udata, copied.udata)
    assert_true(not reactor.event_registration(copied))
    assert_equal(reactor.poller.wait(0), 0)
    assert_equal(reactor.active_waits, 0)
    for source in sources:
        _ = reactor.close_source(source)
    for peer in peers:
        assert_equal(close(peer), 0)
    _ = byte^


def test_rearm_and_close() raises:
    var reactor = Reactor()
    var fd = -1
    var peer = -1
    assert_equal(socket_pair(fd, peer), 0)
    var old_fd = fd
    var old = reactor.adopt(fd)
    var ticket = UInt64(0)
    assert_equal(reactor.arm(old, WaitToken(TaskId(1, 1), 1), False, ticket), 0)
    var byte = Array[UInt8, 1](fill=7)
    assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
    assert_equal(reactor.poller.wait(100_000_000), 1)
    var old_event = reactor.poller.event(0)
    reactor.begin_removals()
    reactor.disarm(old, ticket)
    var next = UInt64(0)
    assert_equal(reactor.arm(old, WaitToken(TaskId(1, 1), 2), False, next), 0)
    reactor.end_removals()
    assert_true(not reactor.event_registration(old_event))
    assert_equal(reactor.poller.wait(100_000_000), 1)
    assert_equal(reactor.poller.event(0).udata, next)
    reactor.begin_removals()
    _ = reactor.close_source(old)
    assert_equal(close(peer), 0)
    assert_equal(socket_pair(fd, peer), 0)
    assert_equal(fd, old_fd)  # Actual descriptor-number reuse.
    var newer = reactor.adopt(fd)
    assert_equal(newer.slot, old.slot)
    assert_true(newer.generation != old.generation)
    assert_equal(reactor.arm(newer, WaitToken(TaskId(2, 1), 1), False, next), 0)
    reactor.end_removals()
    assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
    assert_equal(reactor.poller.wait(100_000_000), 1)
    assert_equal(reactor.poller.event(0).udata, next)
    assert_true(not reactor.event_registration(old_event))
    assert_equal(reactor.last_error, 0)
    _ = reactor.close_source(newer)
    assert_equal(close(peer), 0)
    _ = byte^


def test_receipts_preserve_other_events() raises:
    var reactor = Reactor()
    var fd = -1
    var peer = -1
    assert_equal(socket_pair(fd, peer), 0)
    var source = reactor.adopt(fd)
    var read = UInt64(0)
    var write = UInt64(0)
    var token = WaitToken(TaskId(1, 1), 1)
    assert_equal(reactor.arm(source, token, False, read), 0)
    assert_equal(reactor.arm(source, token, True, write), 0)
    var byte = Array[UInt8, 1](fill=7)
    assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
    reactor.begin_removals()
    reactor.disarm(source, write)
    reactor.end_removals()
    assert_equal(reactor.poller.wait(100_000_000), 1)
    assert_equal(reactor.poller.event(0).udata, read)
    # Per-change failures are receipts, not a negative syscall return.
    assert_equal(reactor.arm(source, token, True, write), 0)
    var mixed = Array[KEvent, 3](
        fill=KEvent(UInt64(fd), 0, EV_DELETE | EV_RECEIPT, 0, 0, 0)
    )
    mixed[0].filter = -1
    mixed[2].filter = -2
    assert_true(reactor.poller.remove_batch(Int(mixed.unsafe_ptr()), 3) != 0)
    assert_equal(reactor.poller.wait(0), 0)  # Both valid removals were applied.
    # Restore read interest so the next assertion also checks copied storage.
    assert_equal(reactor.poller.add(fd, read), 0)
    assert_equal(reactor.poller.wait(100_000_000), 1)
    _ = mixed^
    var changes = Array[KEvent, 1](
        fill=KEvent(UInt64(fd), 0, EV_DELETE | EV_RECEIPT, 0, 0, 0)
    )
    assert_true(reactor.poller.remove_batch(Int(changes.unsafe_ptr()), 1) != 0)
    assert_equal(reactor.poller.event(0).udata, read)
    reactor.begin_removals()
    reactor.disarm(source, read)
    assert_equal(close(reactor.poller.release_descriptor()), 0)
    reactor.end_removals()
    assert_equal(reactor.last_error, EBADF)
    _ = reactor.close_source(source)
    assert_equal(close(peer), 0)
    _ = byte^
    _ = changes^


struct BoundaryJob(TaskJob):
    comptime Result = Int
    var source: SourceId

    def __init__(out self, source: SourceId):
        self.source = source

    @no_inline
    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var error = context.worker[].wait_io(context.task, self.source, False)
        if error:
            return TaskOutcome[Int].failed(error, "registration failed")
        suspend(
            Pointer(
                to=context.worker[].record(context.task)[].control
            ).unsafe_origin_cast[MutUntrackedOrigin]()
        )
        var closed = (
            not context.worker[].io.value()._batch_removals
            and context.worker[].io.value()._removal_count == 0
        )
        return TaskOutcome[Int].success(42 if closed else -42)


def test_resume_boundary() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var fd = -1
    var peer = -1
    assert_equal(socket_pair(fd, peer), 0)
    var source = ex.worker[].io.value().adopt(fd)
    var task = ex.spawn(BoundaryJob(source))
    assert_equal(ex.turn(ex.worker[].now, 1), 1)
    var byte = Array[UInt8, 1](fill=7)
    assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
    assert_true(ex.run())
    var result = ex.take_result(task)
    assert_equal(result.take_value(), 42)
    ex.close()
    assert_equal(close(peer), 0)
    _ = byte^


def main() raises:
    test_bounded_batches()
    test_rearm_and_close()
    test_receipts_preserve_other_events()
    test_resume_boundary()
    print("PASS 4 bounded removal-batch, rearm/reuse, receipt/error groups")
