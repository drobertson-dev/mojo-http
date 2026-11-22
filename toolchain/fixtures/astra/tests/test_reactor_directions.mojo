"""Independent read/write waits on one descriptor, including epoll fan-out."""

from std.sys import CompilationTarget
from std.testing import assert_equal, assert_true, assert_false
from platform.events import EVFILT_READ, EVFILT_WRITE, KEvent
from platform.epoll import Poller as EPoll
from platform.socket import (
    socket_pair,
    send,
    recv,
    close,
    duplicate_cloexec,
    EAGAIN,
)
from runtime.reactor import Reactor
from runtime.scheduling import TaskId, WaitToken


def test_independent_directions(persistent: Bool) raises:
    var reactor = Reactor(4)
    if persistent:
        reactor.use_persistent_filters()
    var fd = -1
    var peer = -1
    assert_equal(socket_pair(fd, peer), 0)
    var source = reactor.adopt(fd)
    var reader = UInt64(0)
    var writer = UInt64(0)
    var read_wait = WaitToken(TaskId(1, 1), 1)
    var write_wait = WaitToken(TaskId(2, 1), 1)
    var byte = Array[UInt8, 1](fill=42)
    assert_equal(recv(fd, Int(byte.unsafe_ptr()), 1), -EAGAIN)
    assert_equal(reactor.arm(source, read_wait, False, reader), 0)
    # Deliberately register a ready write direction to exercise both events in
    # one copied batch. Normal TCP attempts its syscall before parking.
    assert_equal(reactor.arm(source, write_wait, True, writer), 0)
    assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
    assert_equal(reactor.poll(100_000_000), 2)
    var old_read = KEvent(0, 0, 0, 0, 0, 0)
    var old_write = KEvent(0, 0, 0, 0, 0, 0)
    for i in range(2):
        var event = reactor.poller.event(i)
        if event.filter == EVFILT_READ:
            old_read = event
        elif event.filter == EVFILT_WRITE:
            old_write = event
    assert_equal(old_read.udata, reader)
    assert_equal(old_write.udata, writer)
    assert_true(reactor.event_registration(old_read).value().token == read_wait)
    assert_true(
        reactor.event_registration(old_write).value().token == write_wait
    )
    reactor.disarm(source, reader)
    assert_false(reactor.event_registration(old_read))
    assert_true(
        reactor.event_registration(old_write).value().token == write_wait
    )
    assert_equal(recv(fd, Int(byte.unsafe_ptr()), 1), 1)
    assert_equal(recv(fd, Int(byte.unsafe_ptr()), 1), -EAGAIN)
    var next_wait = WaitToken(TaskId(1, 1), 2)
    assert_equal(reactor.arm(source, next_wait, False, reader), 0)
    assert_false(reactor.event_registration(old_read))
    assert_true(reactor.event_registration(old_write))
    assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
    var count = reactor.poll(100_000_000)
    assert_true(count >= 1 and count <= 2)
    var found_read = False
    for i in range(count):
        var event = reactor.poller.event(i)
        if event.filter == EVFILT_READ:
            found_read = True
            assert_equal(event.udata, reader)
            assert_true(
                reactor.event_registration(event).value().token == next_wait
            )
        else:
            assert_equal(event.udata, writer)
    assert_true(found_read)
    # Closing invalidates both current waits, even though their events were
    # copied at different times and the first read direction was replaced.
    var waiters = reactor.close_source(source)
    assert_equal(len(waiters), 2)
    assert_false(reactor.event_registration(old_read))
    assert_false(reactor.event_registration(old_write))
    assert_equal(reactor.active_waits, 0)
    assert_equal(reactor.poll(0), 0)
    assert_equal(close(peer), 0)
    _ = byte^


def test_close_with_another_open_duplicate(persistent: Bool) raises:
    var reactor = Reactor()
    reactor.metrics_enabled = True
    if persistent:
        reactor.use_persistent_filters()
    var original = -1
    var peer = -1
    assert_equal(socket_pair(original, peer), 0)
    var duplicate = duplicate_cloexec(original)
    assert_true(duplicate >= 0)
    var source = reactor.adopt(duplicate)
    var ticket = UInt64(0)
    assert_equal(
        reactor.arm(source, WaitToken(TaskId(1, 1), 1), False, ticket), 0
    )
    var byte = Array[UInt8, 1](fill=9)
    assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
    assert_equal(reactor.poll(100_000_000), 1)
    var old = reactor.poller.event(0)
    _ = reactor.close_source(source)
    assert_false(reactor.event_registration(old))
    # The original fd still owns the same open file description, like a shared
    # listener in the parent. Closing only the registered duplicate does not
    # remove Linux epoll interest; Reactor must explicitly delete it first.
    assert_equal(recv(original, Int(byte.unsafe_ptr()), 1), 1)
    assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
    assert_equal(reactor.poll(0), 0)
    assert_equal(reactor.last_error, 0)
    assert_equal(
        reactor.registration_calls,
        1 if persistent and CompilationTarget.is_macos() else 2,
    )
    assert_equal(close(original), 0)
    assert_equal(close(peer), 0)
    _ = byte^


def test_epoll_capacity_and_retirement() raises:
    comptime if CompilationTarget.is_linux():
        var poller = EPoll(1)
        var byte = Array[UInt8, 1](fill=7)
        for _ in range(512):
            var fd = -1
            var peer = -1
            assert_equal(socket_pair(fd, peer), 0)
            # Zero and all-one tickets are valid opaque user values. Cookie
            # zero belongs to eventfd internally, independent of these tickets.
            assert_equal(poller.add(fd, UInt64(0)), 0)
            assert_equal(poller.add(fd, ~UInt64(0), write=True), 0)
            assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
            assert_equal(poller.wait(100_000_000), 2)
            assert_equal(poller.event(0).filter, EVFILT_READ)
            assert_equal(poller.event(0).udata, UInt64(0))
            assert_equal(poller.event(1).filter, EVFILT_WRITE)
            assert_equal(poller.event(1).udata, ~UInt64(0))
            assert_equal(poller.forget(fd), 0)
            assert_equal(close(fd), 0)
            assert_equal(close(peer), 0)
            assert_equal(len(poller._entries), 0)
            assert_equal(len(poller._cookies), 0)
        _ = byte^


def test_epoll_external_reuse() raises:
    comptime if CompilationTarget.is_linux():
        var poller = EPoll(2)
        var fd = -1
        var peer = -1
        assert_equal(socket_pair(fd, peer), 0)
        var old_number = fd
        assert_equal(poller.add(fd, UInt64(10)), 0)
        assert_equal(poller.add(fd, UInt64(11), write=True), 0)
        assert_equal(close(fd), 0)
        assert_equal(close(peer), 0)
        assert_equal(socket_pair(fd, peer), 0)
        assert_equal(fd, old_number)
        # Exercise the defensive MOD/ENOENT path. Production Reactor calls
        # forget before close; an external close must not transfer old interest.
        assert_equal(poller.add(fd, UInt64(12)), 0)
        var byte = Array[UInt8, 1](fill=7)
        assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
        assert_equal(poller.wait(100_000_000), 1)
        assert_equal(poller.event(0).filter, EVFILT_READ)
        assert_equal(poller.event(0).udata, UInt64(12))
        assert_equal(len(poller._entries), 1)
        assert_equal(len(poller._cookies), 1)
        assert_equal(poller.forget(fd), 0)
        assert_equal(close(fd), 0)
        assert_equal(close(peer), 0)
        _ = byte^


def main() raises:
    test_independent_directions(False)
    test_independent_directions(True)
    test_close_with_another_open_duplicate(False)
    test_close_with_another_open_duplicate(True)
    test_epoll_capacity_and_retirement()
    test_epoll_external_reuse()
    print(
        "PASS independent readiness directions, copied wait identities and"
        " backend retirement"
    )
