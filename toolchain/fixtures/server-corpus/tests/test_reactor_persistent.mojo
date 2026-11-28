"""Persistent socket filters keep copied events bound to their original waits."""
from std.testing import assert_equal, assert_true, assert_false
from platform.socket import socket_pair, send, recv, close, EAGAIN
from platform.poller import EV_EOF
from runtime.reactor import Reactor
from runtime.scheduling import TaskId, WaitToken


def test_wait_snapshots() raises:
    var reactor = Reactor()
    reactor.use_persistent_filters()
    reactor.metrics_enabled = True
    var fd = -1
    var peer = -1
    assert_equal(socket_pair(fd, peer), 0)
    var source = reactor.adopt(fd)
    var bytes = Array[UInt8, 2](fill=7)
    var ticket = UInt64(0)
    assert_equal(recv(fd, Int(bytes.unsafe_ptr()), 2), -EAGAIN)
    assert_equal(
        reactor.arm(source, WaitToken(TaskId(1, 1), 1), False, ticket), 0
    )
    assert_equal(send(peer, Int(bytes.unsafe_ptr()), 2), 2)
    assert_equal(reactor.poll(100_000_000), 1)
    var old = reactor.poller.event(0)
    assert_equal(old.udata, ticket)
    reactor.disarm(source, ticket)
    assert_false(reactor.event_registration(old))
    # Leave one byte unread. An edge-triggered filter must not repeat the event.
    assert_equal(recv(fd, Int(bytes.unsafe_ptr()), 1), 1)
    assert_equal(reactor.poll(0), 0)
    assert_equal(recv(fd, Int(bytes.unsafe_ptr()), 1), 1)
    assert_equal(recv(fd, Int(bytes.unsafe_ptr()), 1), -EAGAIN)
    assert_equal(
        reactor.arm(source, WaitToken(TaskId(1, 1), 2), False, ticket), 0
    )
    assert_false(reactor.event_registration(old))
    assert_equal(send(peer, Int(bytes.unsafe_ptr()), 1), 1)
    assert_equal(reactor.poll(100_000_000), 1)
    var next = reactor.poller.event(0)
    assert_equal(next.udata, ticket)
    assert_true(reactor.event_registration(next))
    reactor.disarm(source, ticket)
    assert_false(reactor.event_registration(next))
    assert_equal(recv(fd, Int(bytes.unsafe_ptr()), 1), 1)
    # An event collected while no task waits must not acquire a later ticket.
    assert_equal(send(peer, Int(bytes.unsafe_ptr()), 1), 1)
    assert_equal(reactor.poll(100_000_000), 1)
    var unclaimed = reactor.poller.event(0)
    assert_equal(unclaimed.udata, UInt64(0))
    assert_equal(recv(fd, Int(bytes.unsafe_ptr()), 1), 1)
    assert_equal(recv(fd, Int(bytes.unsafe_ptr()), 1), -EAGAIN)
    assert_equal(
        reactor.arm(source, WaitToken(TaskId(1, 1), 3), False, ticket), 0
    )
    assert_false(reactor.event_registration(unclaimed))
    assert_equal(close(peer), 0)
    assert_equal(reactor.poll(100_000_000), 1)
    var eof = reactor.poller.event(0)
    assert_true((eof.flags & EV_EOF) != 0)
    assert_equal(eof.udata, ticket)
    reactor.disarm(source, ticket)
    assert_equal(recv(fd, Int(bytes.unsafe_ptr()), 1), 0)
    for _ in range(8):
        assert_equal(reactor.poll(0), 0)
    assert_equal(reactor.registration_calls, 1)
    assert_equal(reactor.registration_deletes, 0)
    assert_equal(reactor.active_waits, 0)
    assert_equal(reactor.filter_count, 1)
    _ = reactor.close_source(source)
    assert_equal(reactor.filter_count, 0)
    _ = bytes^


def test_source_reuse_and_write() raises:
    var reactor = Reactor()
    reactor.use_persistent_filters()
    var fd = -1
    var peer = -1
    assert_equal(socket_pair(fd, peer), 0)
    var number = fd
    var source = reactor.adopt(fd)
    var ticket = UInt64(0)
    var byte = Array[UInt8, 1](fill=7)
    assert_equal(
        reactor.arm(source, WaitToken(TaskId(1, 1), 1), False, ticket), 0
    )
    assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
    assert_equal(reactor.poll(100_000_000), 1)
    var old = reactor.poller.event(0)
    _ = reactor.close_source(source)
    assert_equal(close(peer), 0)
    assert_equal(socket_pair(fd, peer), 0)
    assert_equal(fd, number)
    var current = reactor.adopt(fd)
    assert_equal(current.slot, source.slot)
    assert_true(current.generation != source.generation)
    assert_equal(
        reactor.arm(current, WaitToken(TaskId(1, 2), 1), False, ticket), 0
    )
    assert_false(reactor.event_registration(old))
    assert_equal(send(peer, Int(byte.unsafe_ptr()), 1), 1)
    assert_equal(reactor.poll(100_000_000), 1)
    assert_equal(reactor.poller.event(0).udata, ticket)
    reactor.disarm(current, ticket)
    assert_equal(recv(fd, Int(byte.unsafe_ptr()), 1), 1)
    # A ready write filter delivers once, then remains quiet without a wait.
    assert_equal(
        reactor.arm(current, WaitToken(TaskId(2, 1), 1), True, ticket), 0
    )
    assert_equal(reactor.poll(100_000_000), 1)
    assert_equal(reactor.poller.event(0).udata, ticket)
    reactor.disarm(current, ticket)
    for _ in range(8):
        assert_equal(reactor.poll(0), 0)
    _ = reactor.close_source(current)
    assert_equal(reactor.filter_count, 0)
    assert_equal(reactor.last_error, 0)
    assert_equal(close(peer), 0)
    _ = byte^


def main() raises:
    test_wait_snapshots()
    test_source_reuse_and_write()
    print(
        "PASS persistent wait snapshots, no-wait events, source reuse, EOF and"
        " idle write filters"
    )
