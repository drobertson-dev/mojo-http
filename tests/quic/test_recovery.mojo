# QUIC loss detection and congestion control (`mojo_http/quic/recovery.mojo`):
# RTT samples, loss by packet and by time threshold, probe timeouts and
# their backoff, NewReno's window, and refused or duplicate packets; an ACK
# frame's packets found whatever its ranges, without a walk of the list
# (counted: `Recovery.steps`), whether it acknowledges a packet or none.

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


def test_an_ack_delay_never_adds_to_a_sample() raises:
    var r = Recovery()
    send(r, INITIAL_SPACE, 0, 3)  # pn 0-2 at t=0
    var acked = List[SentPacket]()
    var lost = List[SentPacket]()
    var one = RangeSet()
    one.add(0, 1)
    assert_true(r.on_ack(INITIAL_SPACE, one, 0, 10 * MS, acked, lost))
    assert_equal(r.smoothed_rtt, 10 * MS)
    # A delay within the sample is taken off it (down to the least seen).
    var two = RangeSet()
    two.add(1, 2)
    assert_true(r.on_ack(INITIAL_SPACE, two, 8 * MS, 20 * MS, acked, lost))
    assert_equal(r.smoothed_rtt, (7 * 10 * MS + 12 * MS) // 8)
    # A negative one isn't a delay: the sample stands as measured.
    var three = RangeSet()
    three.add(2, 3)
    var before = r.smoothed_rtt
    assert_true(r.on_ack(INITIAL_SPACE, three, -3_600_000 * MS, 30 * MS, acked, lost))
    assert_equal(r.latest_rtt, 30 * MS)
    assert_equal(r.smoothed_rtt, (7 * before + 30 * MS) // 8)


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


def test_a_number_older_than_those_kept_is_a_duplicate() raises:
    var r = Recovery()
    assert_false(r.is_duplicate(APP_SPACE, 0))
    assert_true(r.on_packet_received(APP_SPACE, 0, True, 0))
    assert_true(r.is_duplicate(APP_SPACE, 0))
    # Forty more with gaps between them: 32 ranges are kept, and 0 isn't in them.
    for k in range(1, 41):
        assert_true(r.on_packet_received(APP_SPACE, 2 * k, True, k))
    assert_equal(len(r.spaces[APP_SPACE].received), 32)
    var floor = r.spaces[APP_SPACE].received.lowest()
    assert_equal(floor, 18)
    # Below them nothing can be told apart: seen (0, 16) or not (1, 17), all are dropped.
    for pn in [0, 1, 16, 17]:
        assert_true(r.is_duplicate(APP_SPACE, pn))
        assert_false(r.on_packet_received(APP_SPACE, pn, True, 50))
    # From there up: a number seen is a duplicate, one in a gap or above is new.
    assert_true(r.is_duplicate(APP_SPACE, floor))
    assert_false(r.is_duplicate(APP_SPACE, floor + 1))
    assert_true(r.on_packet_received(APP_SPACE, floor + 1, True, 50))
    assert_true(r.on_packet_received(APP_SPACE, 81, True, 50))
    assert_false(r.on_packet_received(APP_SPACE, 81, True, 50))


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
        assert_equal(r.spaces[APP_SPACE].unacked(), 0)
    # The last round's records go when the next packet is sent: then
    # only its own are left.
    var pn = r.take_pn(APP_SPACE)
    r.on_packet_sent(APP_SPACE, pn, now, 100, True, [7, 7, 7, 7])
    assert_equal(len(r.spaces[APP_SPACE].items), 4)
    assert_equal(r.item(APP_SPACE, r.spaces[APP_SPACE].sent[r.spaces[APP_SPACE].sent_from].item_at + 3), 7)


def _in(ranges: RangeSet, pn: Int) -> Bool:
    for k in range(len(ranges)):
        if pn >= ranges.start(k) and pn < ranges.end(k):
            return True
    return False


def test_an_ack_takes_just_the_packets_in_its_ranges() raises:
    """Whatever the ranges (one packet, the first or the last in flight, packets long
    gone, several ranges with packets between them, all of them): the packets in flight
    that they name come back acknowledged, in order, and the rest stay, in order, but
    for those the ACK shows lost. 400 rounds against a list kept here."""
    var r = Recovery()
    r.handshake_confirmed = True
    var flying = List[Int]()  # the packet numbers that should be in `sent`
    var acked = List[SentPacket]()
    var lost = List[SentPacket]()
    var seed = 12345
    var taken = 0
    for round in range(400):
        seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF
        for _ in range(1 + (seed >> 8) % 7):
            flying.append(r.spaces[APP_SPACE].next_pn)
            send(r, APP_SPACE, 0)
        var next = r.spaces[APP_SPACE].next_pn
        var ranges = RangeSet()
        var low = flying[0] if len(flying) > 0 else 0
        if round % 50 == 49:
            ranges.add(0, next)  # everything ever sent
        else:
            for _ in range(1 + (seed >> 4) % 4):
                seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF
                # From a little before the oldest in flight to the newest sent.
                var a = max(low - 2, 0) + (seed >> 8) % (next - max(low - 2, 0))
                var b = min(a + 1 + (seed >> 16) % 3, next)
                ranges.add(a, b)
        acked.clear()
        lost.clear()
        assert_true(ack(r, APP_SPACE, ranges, 0, acked, lost))
        # Acknowledged: those in flight that the ranges name, in order.
        var want = List[Int]()
        var rest = List[Int]()
        for pn in flying:
            if _in(ranges, pn):
                want.append(pn)
            else:
                rest.append(pn)
        assert_equal(len(acked), len(want))
        for i in range(len(want)):
            assert_equal(acked[i].pn, want[i])
        taken += len(want)
        # Lost: none the ranges named, and each was in flight.
        var at = 0
        flying.clear()
        for pn in rest:
            if at < len(lost) and lost[at].pn == pn:
                at += 1
            else:
                flying.append(pn)
        assert_equal(at, len(lost))
        # What stays is the rest, in order.
        assert_equal(r.spaces[APP_SPACE].unacked(), len(flying))
        for i in range(len(flying)):
            assert_equal(r.spaces[APP_SPACE].sent[r.spaces[APP_SPACE].sent_from + i].pn, flying[i])
    assert_true(taken > 400)


comptime FEW_STEPS = 40
"""What one ACK frame may cost with 16,384 packets in flight, in packets looked at or
moved (`Recovery.steps`): two bisections of the list, 14 or 15 steps each, and the
packets that leave."""


def test_an_ack_frame_costs_no_walk_of_the_packets_in_flight() raises:
    # A client that stops acknowledging keeps the list long, and a packet holds a couple
    # of hundred ACK frames. A frame that acknowledges nothing new costs two
    # bisections, however many packets are in flight; so does one that acknowledges a
    # single packet, the oldest, over and over (the packets above it stay where they
    # are, and loss detection stops at the largest acknowledged). Counted, not timed.
    for in_flight in [64, 16384]:
        var r = Recovery()
        r.handshake_confirmed = True
        send(r, APP_SPACE, 0, in_flight + 1)
        var acked = List[SentPacket]()
        var lost = List[SentPacket]()
        var first = RangeSet()
        first.add(0, 1)
        assert_true(ack(r, APP_SPACE, first, 0, acked, lost))  # packet 0 goes; the rest stay
        assert_equal(len(acked), 1)
        var before = r.steps
        assert_true(ack(r, APP_SPACE, first, 0, acked, lost))
        var took = r.steps - before
        assert_equal(len(acked), 1)
        assert_true(took <= FEW_STEPS, String(in_flight, " in flight: ", took, " steps for an ACK frame that acknowledges nothing new"))
        # Then 200 frames, each for the oldest packet in flight.
        var most = 0
        for pn in range(1, 201):
            if pn >= in_flight:
                break
            var one = RangeSet()
            one.add(pn, pn + 1)
            before = r.steps
            assert_true(ack(r, APP_SPACE, one, 0, acked, lost))
            most = max(most, r.steps - before)
            assert_equal(acked[len(acked) - 1].pn, pn)
        assert_true(most <= FEW_STEPS, String(in_flight, " in flight: ", most, " steps for an ACK frame that acknowledges one packet"))
        assert_equal(len(lost), 0)
        assert_equal(r.spaces[APP_SPACE].unacked(), in_flight + 1 - len(acked))
        assert_equal(r.bytes_in_flight, r.spaces[APP_SPACE].unacked() * MAX_DATAGRAM)


def test_the_room_packets_leave_goes_as_more_are_sent() raises:
    # Packets leave `sent` from its start, which moves (`sent_from`); the room is given
    # up when a packet is sent, so the list holds the packets in flight and at most as
    # many again. Each one's records are read back afterwards.
    var r = Recovery()
    r.handshake_confirmed = True
    var acked = List[SentPacket]()
    var lost = List[SentPacket]()
    var flying = 0
    for round in range(40):
        for _ in range(500):
            var pn = r.take_pn(APP_SPACE)
            r.on_packet_sent(APP_SPACE, pn, 0, 100, True, [pn, pn + 1, pn + 2, pn + 3])
        flying += 500
        var some = RangeSet()
        var low = r.spaces[APP_SPACE].next_pn - flying
        var take = 300 + 100 * (round % 3)  # fewer than were sent, as many, more
        some.add(low, low + min(take, flying))
        acked.clear()
        assert_true(ack(r, APP_SPACE, some, 0, acked, lost))
        assert_equal(len(acked), min(take, flying))
        flying -= len(acked)
        assert_equal(len(lost), 0)
        assert_equal(r.spaces[APP_SPACE].unacked(), flying)
        assert_true(len(r.spaces[APP_SPACE].sent) <= 2 * flying + 1024 + 500)
        for i in range(flying):
            var p = r.spaces[APP_SPACE].sent[r.spaces[APP_SPACE].sent_from + i]
            assert_equal(p.pn, low + len(acked) + i)
            assert_equal(r.item(APP_SPACE, p.item_at + 3), p.pn + 3)
    assert_equal(r.bytes_in_flight, flying * 100)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
