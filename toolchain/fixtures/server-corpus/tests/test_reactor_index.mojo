"""Descriptor indexing must never replace source and individual-wait identity."""

from std.collections import List
from std.ffi import c_int, external_call
from std.testing import assert_equal, assert_true, assert_false
from platform.events import KEvent, EVFILT_READ, EVFILT_WRITE
from platform.socket import socket_pair, send, close, F_DUPFD_CLOEXEC, EBADF, EBUSY
from runtime.reactor import Reactor, SourceId
from runtime.scheduling import TaskId, WaitToken


def test_sparse_descriptor_and_stale_cancel(persistent: Bool) raises:
    var reactor = Reactor()
    if persistent:
        reactor.use_persistent_filters()
    var original = -1
    var peer = -1
    assert_equal(socket_pair(original, peer), 0)
    # The descriptor and source-slot numbers deliberately differ substantially.
    var fd = Int(
        external_call["fcntl", c_int, num_fixed_args=2](
            c_int(original), c_int(F_DUPFD_CLOEXEC), c_int(1024)
        )
    )
    assert_true(fd >= 1024)
    assert_equal(close(original), 0)
    var source = reactor.adopt(fd)
    assert_equal(source.slot, 0)
    var token = WaitToken(TaskId(17, 9), 31)
    # Crossing both 32 bits and the signed high bit must preserve every bit.
    reactor.next_ticket = (UInt64(1) << 63) + 7
    var read = UInt64(0)
    var write = UInt64(0)
    assert_equal(reactor.arm(source, token, False, read, 123), 0)
    assert_equal(reactor.arm(source, token, True, write, 456), 0)
    assert_true(read > UInt64(1) << 63)
    var byte = Array[UInt8, 1](fill=7)
    assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
    assert_equal(reactor.poll(100_000_000), 2)
    for i in range(2):
        var copied = reactor.poller.event(i)
        assert_equal(copied.udata, read if copied.filter == EVFILT_READ else write)
        assert_true(reactor.event_registration(copied).value().token == token)
    _ = byte^
    var event = KEvent(UInt64(fd), EVFILT_READ, 0, 0, 0, read)
    var found = reactor.event_registration(event).value()
    assert_true(found.source == source)
    assert_true(found.token == token)
    assert_equal(found.deadline.value(), 123)
    var wrong_generation = SourceId(source.slot, source.generation + 1)
    reactor.disarm(wrong_generation, read)
    assert_false(reactor.registration(wrong_generation, read))
    assert_equal(reactor.active_waits, 2)
    # Directory holes, huge unsigned indices, wrong directions and zero tickets
    # are all unclaimed, even if some other field matches a live wait.
    assert_false(
        reactor.event_registration(KEvent(0, EVFILT_READ, 0, 0, 0, read))
    )
    assert_false(
        reactor.event_registration(
            KEvent(~UInt64(0), EVFILT_READ, 0, 0, 0, read)
        )
    )
    assert_false(
        reactor.event_registration(
            KEvent(UInt64(fd), EVFILT_WRITE, 0, 0, 0, read)
        )
    )
    assert_false(
        reactor.event_registration(KEvent(UInt64(fd), EVFILT_READ, 0, 0, 0, 0))
    )
    var rejected = UInt64(99)
    assert_equal(reactor.arm(source, token, False, rejected), EBUSY)
    assert_equal(rejected, UInt64(0))
    assert_equal(reactor.active_waits, 2)
    reactor.disarm(source, read)
    reactor.disarm(source, read)
    assert_equal(reactor.active_waits, 1)
    assert_equal(
        reactor.registration(source, write).value().deadline.value(), 456
    )
    var replacement = UInt64(0)
    assert_equal(reactor.arm(source, token, False, replacement), 0)
    reactor.disarm(source, read)
    assert_equal(reactor.active_waits, 2)
    assert_false(reactor.event_registration(event))
    assert_false(reactor.registration(source, replacement).value().deadline)
    assert_equal(len(reactor.close_source(source)), 2)
    assert_equal(reactor.active_waits, 0)
    assert_equal(reactor.filter_count, 0)
    assert_false(reactor.event_registration(event))
    assert_equal(close(peer), 0)
    # Reuse the slot at a lower fd; an old descriptor-directory entry must not
    # authorize the new source, even with its new ticket.
    assert_equal(socket_pair(original, peer), 0)
    var newer = reactor.adopt(original)
    assert_equal(newer.slot, source.slot)
    assert_true(newer.generation != source.generation)
    assert_equal(reactor.arm(newer, token, False, replacement), 0)
    reactor.disarm(source, replacement)
    assert_equal(reactor.active_waits, 1)
    event.udata = replacement
    assert_false(reactor.event_registration(event))
    assert_true(reactor.registration(newer, replacement))
    assert_equal(len(reactor.close_source(newer)), 1)
    assert_equal(close(peer), 0)


def test_growth_and_failed_arm(persistent: Bool) raises:
    var reactor = Reactor()
    if persistent:
        reactor.use_persistent_filters()
    var sources = List[SourceId]()
    var peers = List[Int]()
    var events = List[KEvent]()
    # Force both source and descriptor lists to move while waits remain live.
    for i in range(130):
        var fd = -1
        var peer = -1
        assert_equal(socket_pair(fd, peer), 0)
        var source = reactor.adopt(fd)
        var ticket = UInt64(0)
        assert_equal(
            reactor.arm(source, WaitToken(TaskId(i, 1), 1), False, ticket), 0
        )
        sources.append(source)
        peers.append(peer)
        events.append(KEvent(UInt64(fd), EVFILT_READ, 0, 0, 0, ticket))
    assert_equal(reactor.active_waits, 130)
    for i in range(130):
        assert_equal(
            reactor.event_registration(events[i]).value().token.task.slot, i
        )
        reactor.disarm(sources[(i + 1) % 130], events[i].udata)
    assert_equal(reactor.active_waits, 130)
    for i in range(130):
        assert_equal(len(reactor.close_source(sources[i])), 1)
        assert_equal(close(peers[i]), 0)
        assert_false(reactor.event_registration(events[i]))
    assert_equal(reactor.active_waits, 0)
    assert_equal(reactor.filter_count, 0)
    # A failed backend registration must not publish a token or increment counts.
    var fd = -1
    var peer = -1
    assert_equal(socket_pair(fd, peer), 0)
    var source = reactor.adopt(fd)
    var poller_fd = reactor.poller.release_descriptor()
    assert_equal(close(poller_fd), 0)
    var ticket = UInt64(99)
    assert_equal(
        reactor.arm(source, WaitToken(TaskId(1, 1), 1), False, ticket), EBADF
    )
    assert_equal(ticket, UInt64(0))
    assert_equal(reactor.active_waits, 0)
    assert_equal(reactor.filter_count, 0)
    assert_equal(len(reactor.close_source(source)), 0)
    assert_equal(close(peer), 0)


def main() raises:
    test_sparse_descriptor_and_stale_cancel(False)
    test_sparse_descriptor_and_stale_cancel(True)
    test_growth_and_failed_arm(False)
    test_growth_and_failed_arm(True)
    print(
        "PASS indexed descriptors, full-width tickets, stale cancellation,"
        " growth and failed arms"
    )
