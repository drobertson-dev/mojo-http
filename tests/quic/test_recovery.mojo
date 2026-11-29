# QUIC loss detection and congestion control (`mojo_http/quic/recovery.mojo`):
# RTT samples, loss by packet and by time threshold, probe timeouts and
# their backoff, NewReno's window, and refused or duplicate packets.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.quic.ranges import RangeSet
from mojo_http.quic.recovery import (
    APP_SPACE,
    INITIAL_RTT_NS,
    INITIAL_SPACE,
    INITIAL_WINDOW,
    MAX_DATAGRAM,
    TIMEOUT_LOSS,
    TIMEOUT_PROBE,
    Recovery,
    SentPacket,
)

comptime MS = 1_000_000


def send(mut r: Recovery, space: Int, now: Int, n: Int = 1):
    for _ in range(n):
        var pn = r.take_pn(space)
        r.on_packet_sent(space, pn, now, MAX_DATAGRAM, True, [pn])


def ack(mut r: Recovery, space: Int, ranges: RangeSet, now: Int, mut acked: List[SentPacket], mut lost: List[SentPacket]) -> Bool:
    return r.on_ack(space, ranges, 0, now, acked, lost)


def test_rtt_and_packet_threshold() raises:
    var r = Recovery()
    r.handshake_confirmed = True
    send(r, APP_SPACE, 0, 10)  # pn 0-9 at t=0
    assert_equal(r.bytes_in_flight, 10 * MAX_DATAGRAM)
    var ranges = RangeSet()
    ranges.add(0, 3)
    ranges.add(6, 10)
    var acked = List[SentPacket]()
    var lost = List[SentPacket]()
    assert_true(ack(r, APP_SPACE, ranges, 20 * MS, acked, lost))
    assert_equal(len(acked), 7)
    assert_equal(r.latest_rtt, 20 * MS)
    assert_equal(r.smoothed_rtt, 20 * MS)  # the first sample
    # 3, 4 and 5 are three or more below the largest acknowledged (9).
    assert_equal(len(lost), 3)
    assert_true(lost[0].pn == 3 and lost[2].pn == 5)
    assert_equal(r.bytes_in_flight, 0)
    # Seven acknowledged in slow start, then the loss halves the window.
    assert_equal(r.cwnd, (INITIAL_WINDOW + 7 * MAX_DATAGRAM) // 2)


def test_what_went_on_the_old_path_says_nothing_of_the_new() raises:
    var r = Recovery()
    r.handshake_confirmed = True
    send(r, APP_SPACE, 0, 2)  # pn 0 and 1, on the old path
    r.new_path(100 * MS)
    assert_equal(r.bytes_in_flight, 0)
    send(r, APP_SPACE, 100 * MS)  # pn 2, on the new one
    var acked = List[SentPacket]()
    var lost = List[SentPacket]()
    var old = RangeSet()
    old.add(0, 2)
    assert_true(ack(r, APP_SPACE, old, 110 * MS, acked, lost))
    assert_equal(len(acked), 2)
    assert_false(r.has_rtt_sample)  # 110 ms from the old path's send isn't this path's RTT
    var cwnd = r.cwnd
    r.on_ce(0, 110 * MS)
    assert_equal(r.cwnd, cwnd)  # nor is its congestion this path's
    var new = RangeSet()
    new.add(2, 3)
    assert_true(ack(r, APP_SPACE, new, 115 * MS, acked, lost))
    assert_true(r.has_rtt_sample)
    assert_equal(r.latest_rtt, 15 * MS)


def test_time_threshold() raises:
    var r = Recovery()
    r.handshake_confirmed = True
    send(r, APP_SPACE, 0)
    send(r, APP_SPACE, 1 * MS)
    var ranges = RangeSet()
    ranges.add(1, 2)
    var acked = List[SentPacket]()
    var lost = List[SentPacket]()
    assert_true(ack(r, APP_SPACE, ranges, 10 * MS, acked, lost))
    assert_equal(len(lost), 0)  # 0 is only one below 1: wait for time
    var deadline = r.timer_deadline()
    assert_equal(deadline, 9 * 9 * MS // 8)  # sent at 0 + 9/8 of the 9 ms RTT
    assert_equal(r.on_timeout(deadline, lost), TIMEOUT_LOSS)
    assert_equal(len(lost), 1)
    assert_equal(lost[0].pn, 0)


def test_probe_timeouts_back_off() raises:
    var r = Recovery()
    send(r, INITIAL_SPACE, 0)
    var first = r.timer_deadline()
    assert_equal(first, INITIAL_RTT_NS + 4 * (INITIAL_RTT_NS // 2))  # no sample: 333 ms + 4 x 166.5
    var lost = List[SentPacket]()
    assert_equal(r.on_timeout(first, lost), TIMEOUT_PROBE)
    assert_equal(r.probe_space, INITIAL_SPACE)
    assert_equal(r.probes, 2)
    assert_equal(r.timer_deadline(), 2 * first)  # doubled
    send(r, INITIAL_SPACE, first, 2)  # the probes
    assert_equal(r.probes, 0)
    r.discard_space(INITIAL_SPACE)
    assert_equal(r.bytes_in_flight, 0)


def test_window_grows_and_refuses() raises:
    var r = Recovery()
    r.handshake_confirmed = True
    assert_equal(r.window(), INITIAL_WINDOW)
    send(r, APP_SPACE, 0, 4)
    assert_equal(r.window(), INITIAL_WINDOW - 4 * MAX_DATAGRAM)
    var ranges = RangeSet()
    ranges.add(0, 4)
    var acked = List[SentPacket]()
    var lost = List[SentPacket]()
    assert_true(ack(r, APP_SPACE, ranges, 5 * MS, acked, lost))
    assert_equal(r.cwnd, INITIAL_WINDOW + 4 * MAX_DATAGRAM)  # slow start
    var never = RangeSet()
    never.add(9, 10)
    assert_false(ack(r, APP_SPACE, never, 6 * MS, acked, lost))  # pn 9 was never sent
    assert_true(r.on_packet_received(APP_SPACE, 7, True, 0))
    assert_false(r.on_packet_received(APP_SPACE, 7, True, 0))  # a duplicate
    assert_true(r.spaces[APP_SPACE].ack_pending)


def check_records(r: Recovery, packets: List[SentPacket]) raises:
    for i in range(len(packets)):
        var p = packets[i]
        assert_equal(p.item_n, 4 * (1 + p.pn % 3))
        for j in range(p.item_n):
            assert_equal(r.item(p.space, p.item_at + j), p.pn * 100 + j)


def test_records_read_back() raises:
    """What each packet carried, read back (`item`) for the packets ACKs
    return acknowledged or lost, out of order, over 300 rounds: the
    records live in one list per space whose start goes as packets leave
    (when the next is sent), so it holds no more than the packets in
    flight need."""
    var r = Recovery()
    r.handshake_confirmed = True
    var acked = List[SentPacket]()
    var lost = List[SentPacket]()
    var now = 0
    for _ in range(300):
        var first = r.spaces[APP_SPACE].next_pn
        for _ in range(8):
            var pn = r.take_pn(APP_SPACE)
            var items = List[Int]()
            for j in range(4 * (1 + pn % 3)):
                items.append(pn * 100 + j)
            r.on_packet_sent(APP_SPACE, pn, now, 100, True, items)
        now += MS
        # The odd ones first: most of the even ones are then lost (three
        # or more below the largest acknowledged).
        var odd = RangeSet()
        for k in range(1, 8, 2):
            odd.add(first + k, first + k + 1)
        acked.clear()
        lost.clear()
        assert_true(ack(r, APP_SPACE, odd, now, acked, lost))
        assert_equal(len(acked), 4)
        check_records(r, acked)
        check_records(r, lost)
        var rest = RangeSet()
        rest.add(first, first + 8)
        acked.clear()
        lost.clear()
        assert_true(ack(r, APP_SPACE, rest, now, acked, lost))
        check_records(r, acked)
        assert_equal(len(r.spaces[APP_SPACE].sent), 0)
    # The last round's records go when the next packet is sent: then
    # only its own are left.
    var pn = r.take_pn(APP_SPACE)
    r.on_packet_sent(APP_SPACE, pn, now, 100, True, [7, 7, 7, 7])
    assert_equal(len(r.spaces[APP_SPACE].items), 4)
    assert_equal(r.item(APP_SPACE, r.spaces[APP_SPACE].sent[0].item_at + 3), 7)


def test_an_ack_delay_is_never_taken_as_negative() raises:
    # The delay comes from the peer's frame. One that had wrapped negative
    # was "taken off" a sample by adding years to it.
    var r = Recovery()
    r.handshake_confirmed = True
    send(r, APP_SPACE, 0, 2)
    var first = RangeSet()
    first.add(0, 1)
    var acked = List[SentPacket]()
    var lost = List[SentPacket]()
    assert_true(r.on_ack(APP_SPACE, first, 0, 20 * MS, acked, lost))
    var second = RangeSet()
    second.add(1, 2)
    assert_true(r.on_ack(APP_SPACE, second, -(1 << 60), 40 * MS, acked, lost))
    assert_true(r.smoothed_rtt <= 40 * MS, String(r.smoothed_rtt))
    assert_true(r.rttvar <= 40 * MS, String(r.rttvar))


def test_acknowledged_packets_leave_and_the_rest_keep_their_order() raises:
    var r = Recovery()
    r.handshake_confirmed = True
    send(r, APP_SPACE, 0, 10)
    # 0 and 1: nothing below them to lose, 2 to 9 stay.
    var a = RangeSet()
    a.add(0, 2)
    var acked = List[SentPacket]()
    var lost = List[SentPacket]()
    assert_true(ack(r, APP_SPACE, a, 20 * MS, acked, lost))
    assert_equal(len(acked), 2)
    assert_equal(len(lost), 0)
    assert_equal(len(r.spaces[APP_SPACE].sent), 8)
    for k in range(8):
        assert_equal(r.spaces[APP_SPACE].sent[k].pn, 2 + k)
    # 4 and 5, from the middle: 2 is three below the largest and lost; 3, and 6 to 9, stay.
    var b = RangeSet()
    b.add(4, 6)
    acked.clear()
    assert_true(ack(r, APP_SPACE, b, 21 * MS, acked, lost))
    assert_true(len(acked) == 2 and acked[0].pn == 4 and acked[1].pn == 5)
    assert_true(len(lost) == 1 and lost[0].pn == 2)
    var left: List[Int] = [3, 6, 7, 8, 9]
    assert_equal(len(r.spaces[APP_SPACE].sent), len(left))
    for k in range(len(left)):
        assert_equal(r.spaces[APP_SPACE].sent[k].pn, left[k])
    # An ACK of what isn't there (already gone, or never sent) changes nothing.
    var c = RangeSet()
    c.add(0, 3)
    c.add(100, 200)
    acked.clear()
    lost.clear()
    _ = ack(r, APP_SPACE, c, 22 * MS, acked, lost)
    assert_equal(len(acked), 0)
    assert_equal(len(r.spaces[APP_SPACE].sent), len(left))
    # Several ranges at once, with packets between and after them.
    var r2 = Recovery()
    r2.handshake_confirmed = True
    send(r2, APP_SPACE, 0, 50)
    var d = RangeSet()
    d.add(3, 5)
    d.add(10, 20)
    d.add(30, 31)
    d.add(45, 48)
    var acked2 = List[SentPacket]()
    var lost2 = List[SentPacket]()
    assert_true(ack(r2, APP_SPACE, d, 20 * MS, acked2, lost2))
    assert_equal(len(acked2), 2 + 10 + 1 + 3)
    for k in range(1, len(acked2)):
        assert_true(acked2[k - 1].pn < acked2[k].pn)
    # Largest acknowledged 47: everything unacknowledged up to 44 is lost, 48 and 49 stay.
    assert_equal(len(acked2) + len(lost2) + len(r2.spaces[APP_SPACE].sent), 50)
    assert_true(len(r2.spaces[APP_SPACE].sent) == 2 and r2.spaces[APP_SPACE].sent[0].pn == 48 and r2.spaces[APP_SPACE].sent[1].pn == 49)


def test_a_packet_number_too_old_to_tell_is_a_duplicate() raises:
    # Only the last 32 ranges of numbers received are kept. One below them
    # can't be told from one seen before, and is dropped as one would be.
    var r = Recovery()
    for k in range(101):
        assert_true(r.on_packet_received(APP_SPACE, 2 * k, True, k * MS))
    assert_false(r.on_packet_received(APP_SPACE, 200, True, 200 * MS))  # seen
    assert_true(r.on_packet_received(APP_SPACE, 199, True, 200 * MS))  # new, and recent
    assert_false(r.on_packet_received(APP_SPACE, 1, True, 201 * MS))  # long forgotten


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
