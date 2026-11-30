# What a response that flow control has stopped owes (mojo_http/h2/stall.mojo),
# with the clock in the test's hands: a stream stopped by its own window, and
# the streams that wait for the connection's. Counts and deadlines, no waits.
# (Through the server: tests/h2/h2_check.py, `dribbled_window` and after.)

from std.testing import assert_equal, assert_true, assert_false, TestSuite

from mojo_http.h2.stall import STALL_PROGRESS, ConnStall, StreamStall

comptime T = 10_000
"""The write timeout, in the clock's units."""


def test_a_stream_that_sent_all_it_had_owes_nothing() raises:
    # A first message a little larger than the window: 65,535 go, the window
    # stops the rest, the peer opens it and takes the 4,465 left.
    var s = StreamStall.none()
    s.moved(65535, False)
    assert_equal(s.until, -1)
    s.shut(100, T)
    assert_equal(s.until, 100 + T)
    s.moved(4465, True)
    assert_equal(s.until, -1)
    assert_false(s.overdue(100 + T))
    # However little it was.
    s.shut(200, T)
    s.moved(1, True)
    assert_equal(s.until, -1)


def test_a_window_opened_a_byte_at_a_time_buys_nothing() raises:
    var s = StreamStall.none()
    s.shut(0, T)
    for k in range(1, 1000):
        s.moved(1, False)
        s.shut(k, T)  # stopped again: the deadline is the first one
        assert_equal(s.until, T)
    assert_false(s.overdue(T - 1))
    assert_true(s.overdue(T))


def test_a_frames_worth_lifts_the_deadline() raises:
    var s = StreamStall.none()
    s.shut(0, T)
    s.moved(STALL_PROGRESS - 1, False)
    assert_equal(s.until, T)
    s.moved(1, False)
    assert_equal(s.until, -1)
    # Stopped again, it has a write timeout from then.
    s.shut(7, T)
    assert_equal(s.until, 7 + T)
    assert_equal(s.sent, 0)


def test_its_own_deadline_is_not_lifted_by_the_connections_window() raises:
    # Its own window shut, then opened by a byte with the connection's shut:
    # it does not become a stream that waits its turn.
    var s = StreamStall.none()
    s.shut(0, T)
    assert_false(s.wait(5))
    assert_equal(s.waiting, -1)
    assert_equal(s.until, T)
    assert_true(s.overdue(T))


def test_a_waiting_stream_goes_on_waiting_until_it_is_through() raises:
    var s = StreamStall.none()
    assert_true(s.wait(3))
    assert_true(s.wait(9))
    assert_equal(s.waiting, 3)
    assert_equal(s.until, -1)
    s.moved(1, False)  # the connection's window took a byte and is shut again
    assert_equal(s.waiting, 3)
    s.moved(5 * STALL_PROGRESS, False)  # counted for the connection, not for itself
    assert_equal(s.waiting, 3)
    s.moved(5, True)  # all it had
    assert_equal(s.waiting, -1)
    # Its own window shut: it answers for itself from then.
    assert_true(s.wait(30))
    s.shut(31, T)
    assert_equal(s.waiting, -1)
    assert_equal(s.until, 31 + T)


def test_streams_that_share_a_slow_connection_are_kept_at_the_floor() raises:
    # Twenty responses wait for the connection's window, which moves a
    # frame's worth for each in every period, in whatever order and in
    # pieces of any size: none is reset, period after period.
    var c = ConnStall.none()
    c.wait(0, T)
    c.wait(50, T)  # the others come to wait: the period is the first one's
    assert_equal(c.until, T)
    for period in range(1, 50):
        assert_false(c.due(period * T - 1))
        var left = 20 * STALL_PROGRESS
        while left > 0:
            var piece = min(left, 5000)
            c.moved(piece)
            left -= piece
        assert_true(c.due(period * T))
        assert_equal(c.settle(period * T, T, 20, 20), 0)
        assert_equal(c.until, (period + 1) * T)
        assert_equal(c.sent, 0)


def test_a_slow_connection_keeps_the_responses_it_takes() raises:
    var c = ConnStall.none()
    c.wait(0, T)
    c.moved(20 * STALL_PROGRESS - 1)
    assert_equal(c.settle(T, T, 20, 20), 1)  # a byte short of the twentieth
    # 150,000 bytes in the period: nine frames' worth, nine of twenty stay.
    c.moved(150_000)
    assert_equal(c.settle(2 * T, T, 20, 20), 11)
    assert_equal(c.until, 3 * T)
    # And those nine go on at that rate.
    c.moved(150_000)
    assert_equal(c.settle(3 * T, T, 9, 9), 0)
    # More than was owed is not carried over.
    c.moved(40 * STALL_PROGRESS)
    assert_equal(c.settle(4 * T, T, 9, 9), 0)
    assert_equal(c.settle(5 * T, T, 9, 9), 9)
    assert_equal(c.until, -1)


def test_a_dribbled_connection_window_loses_them_all_after_one_timeout() raises:
    # A hundred responses, the connection's window opened a byte a second.
    var c = ConnStall.none()
    var streams = List[StreamStall]()
    for _ in range(100):
        var s = StreamStall.none()
        assert_true(s.wait(0))
        c.wait(0, T)
        streams.append(s)
    for second in range(1, 10):
        assert_false(c.due(second * 1000))
        streams[second].moved(1, False)
        c.moved(1)
    var judged = 0
    for k in range(100):
        if c.judged(streams[k].waiting):
            judged += 1
    assert_equal(judged, 100)
    assert_true(c.due(T))
    assert_equal(c.settle(T, T, judged, 100), 100)
    assert_equal(c.until, -1)


def test_a_stream_that_came_to_wait_during_the_period_is_judged_in_the_next() raises:
    var c = ConnStall.none()
    c.wait(0, T)
    assert_true(c.judged(0))
    assert_false(c.judged(1))
    assert_false(c.judged(-1))
    # The first one finished; the latecomer alone waits at the end, unjudged.
    assert_equal(c.settle(T, T, 0, 1), 0)
    assert_equal(c.until, 2 * T)
    assert_true(c.judged(1))
    assert_equal(c.settle(2 * T, T, 1, 1), 1)
    assert_equal(c.until, -1)
    # The window has room: nothing waits, whatever the time.
    c.wait(3 * T, T)
    c.rest()
    assert_false(c.due(100 * T))
    # Nothing waits: no period, and what is sent is not counted.
    c.moved(5)
    assert_equal(c.sent, 0)
    assert_false(c.due(100 * T))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
