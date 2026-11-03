"""QUIC loss detection and congestion control (RFC 9002), as its appendices
A and B give them, for a server.

`Recovery` keeps the RTT estimate, one `Space` per packet number space
(Initial, Handshake, application data) with the packets sent and not yet
acknowledged or declared lost, the loss detection timer, and NewReno's
congestion window. The connection tells it what it sends
(`on_packet_sent`) and what the peer acknowledges (`on_ack`); it answers
with the packets newly acknowledged and those lost, whose frames the
connection then retires or sends again (each `SentPacket` carries the
records of what it held), and says when the timer fires next
(`timer_deadline`) and what to do then (`on_timeout`).

Times are in nanoseconds of the worker's monotonic clock.
"""

from .ranges import RangeSet

comptime INITIAL_SPACE = 0
comptime HANDSHAKE_SPACE = 1
comptime APP_SPACE = 2

comptime PACKET_THRESHOLD = 3
comptime GRANULARITY_NS = 1_000_000
comptime INITIAL_RTT_NS = 333_000_000
comptime PERSISTENT_CONGESTION_THRESHOLD = 3
comptime MAX_DATAGRAM = 1350
"""The datagram size this server sends at most: what common paths carry
without path MTU discovery (which isn't done yet), as Cloudflare's quiche
chooses. A client's max_udp_payload_size can lower it; Initial packets
are padded to QUIC's 1200 minimum regardless."""
comptime MIN_WINDOW = 2 * MAX_DATAGRAM
comptime INITIAL_WINDOW = 10 * MAX_DATAGRAM

comptime TIMEOUT_NONE = 0
comptime TIMEOUT_LOSS = 1
"""Packets were declared lost: send their frames again."""
comptime TIMEOUT_PROBE = 2
"""A probe timeout: send one or two ack-eliciting packets in `probe_space`."""


struct SentPacket(Copyable, Movable):
    var pn: Int
    var time_sent: Int
    var size: Int
    var ack_eliciting: Bool
    var in_flight: Bool
    var items: List[Int]
    """What it carried that may need sending again: the connection's
    records, four Ints each."""

    def __init__(out self, pn: Int, time_sent: Int, size: Int, ack_eliciting: Bool, in_flight: Bool, var items: List[Int]):
        self.pn = pn
        self.time_sent = time_sent
        self.size = size
        self.ack_eliciting = ack_eliciting
        self.in_flight = in_flight
        self.items = items^


struct Space(Movable):
    """One packet number space, both ways."""

    var next_pn: Int
    var largest_acked: Int
    var sent: List[SentPacket]
    """In packet number order."""
    var loss_time: Int
    var last_ack_eliciting_time: Int
    var eliciting_in_flight: Int
    var received: RangeSet
    """Packet numbers received (for ACK frames, and to drop duplicates)."""
    var largest_received_time: Int
    var ack_pending: Bool
    """Something ack-eliciting arrived since our last ACK in this space."""
    var eliciting_unacked: Int
    var discarded: Bool

    def __init__(out self):
        self.next_pn = 0
        self.largest_acked = -1
        self.sent = List[SentPacket]()
        self.loss_time = 0
        self.last_ack_eliciting_time = 0
        self.eliciting_in_flight = 0
        self.received = RangeSet()
        self.largest_received_time = 0
        self.ack_pending = False
        self.eliciting_unacked = 0
        self.discarded = False


struct Recovery(Movable):
    var latest_rtt: Int
    var smoothed_rtt: Int
    var rttvar: Int
    var min_rtt: Int
    var has_rtt_sample: Bool
    var max_ack_delay: Int
    """The peer's max_ack_delay, in ns (it applies in the application data
    space only)."""
    var pto_count: Int
    var spaces: List[Space]
    var handshake_confirmed: Bool
    var cwnd: Int
    var bytes_in_flight: Int
    var ssthresh: Int
    var recovery_start: Int
    var probe_space: Int
    var probes: Int
    """Ack-eliciting packets the connection owes after a probe timeout."""

    def __init__(out self):
        self.latest_rtt = 0
        self.smoothed_rtt = INITIAL_RTT_NS
        self.rttvar = INITIAL_RTT_NS // 2
        self.min_rtt = 0
        self.has_rtt_sample = False
        self.max_ack_delay = 25_000_000
        self.pto_count = 0
        self.spaces = List[Space]()
        for _ in range(3):
            self.spaces.append(Space())
        self.handshake_confirmed = False
        self.cwnd = INITIAL_WINDOW
        self.bytes_in_flight = 0
        self.ssthresh = 1 << 62
        self.recovery_start = -1  # no recovery period yet
        self.probe_space = INITIAL_SPACE
        self.probes = 0

    # ------------------------------------------------------------ sending

    def take_pn(mut self, space: Int) -> Int:
        var pn = self.spaces[space].next_pn
        self.spaces[space].next_pn += 1
        return pn

    def on_packet_sent(mut self, space: Int, pn: Int, now: Int, size: Int, ack_eliciting: Bool, var items: List[Int]):
        """Ack-eliciting packets count in flight; ACK-only ones don't."""
        var in_flight = ack_eliciting
        if in_flight:
            self.spaces[space].last_ack_eliciting_time = now
            self.spaces[space].eliciting_in_flight += 1
            self.bytes_in_flight += size
        self.spaces[space].sent.append(SentPacket(pn, now, size, ack_eliciting, in_flight, items^))
        if self.probes > 0 and ack_eliciting:
            self.probes -= 1

    def window(self) -> Int:
        """Bytes the congestion window lets go out now."""
        return max(self.cwnd - self.bytes_in_flight, 0)

    # ------------------------------------------------------------ acks

    def _update_rtt(mut self, latest: Int, ack_delay: Int, space: Int):
        self.latest_rtt = latest
        if not self.has_rtt_sample:
            self.min_rtt = latest
            self.smoothed_rtt = latest
            self.rttvar = latest // 2
            self.has_rtt_sample = True
            return
        self.min_rtt = min(self.min_rtt, latest)
        var delay = ack_delay
        if space == APP_SPACE and self.handshake_confirmed:
            delay = min(delay, self.max_ack_delay)
        var adjusted = latest
        if latest >= self.min_rtt + delay:
            adjusted = latest - delay
        var diff = self.smoothed_rtt - adjusted
        self.rttvar = (3 * self.rttvar + (diff if diff >= 0 else -diff)) // 4
        self.smoothed_rtt = (7 * self.smoothed_rtt + adjusted) // 8

    def on_ack(
        mut self, space: Int, acked_ranges: RangeSet, ack_delay: Int, now: Int, mut acked: List[SentPacket], mut lost: List[SentPacket]
    ) -> Bool:
        """An ACK frame in `space` (its ranges as a set, its delay in ns):
        move the packets it acknowledges into `acked` and any it shows
        lost into `lost`. False if it acknowledges a packet never sent
        (PROTOCOL_VIOLATION)."""
        if acked_ranges.is_empty():
            return True
        var largest = acked_ranges.highest()
        if largest >= self.spaces[space].next_pn:
            return False
        var newly_largest = largest > self.spaces[space].largest_acked
        if newly_largest:
            self.spaces[space].largest_acked = largest
        var keep = List[SentPacket]()
        var any_eliciting = False
        var largest_newly_time = -1
        var sent = List[SentPacket]()
        swap(sent, self.spaces[space].sent)
        for i in range(len(sent)):
            if acked_ranges.contains(sent[i].pn):
                if sent[i].pn == largest:
                    largest_newly_time = sent[i].time_sent
                if sent[i].ack_eliciting:
                    any_eliciting = True
                acked.append(sent[i].copy())
            else:
                keep.append(sent[i].copy())
        self.spaces[space].sent = keep^
        if len(acked) == 0:
            return True
        if largest_newly_time >= 0 and any_eliciting:
            self._update_rtt(now - largest_newly_time, ack_delay, space)
        for i in range(len(acked)):
            if acked[i].in_flight:
                self.bytes_in_flight -= acked[i].size
                self.spaces[space].eliciting_in_flight -= 1
                self._on_acked_cc(acked[i])
        self.detect_lost(space, now, lost)
        self.pto_count = 0  # the peer is answering (we're a server: validated)
        return True

    def _on_acked_cc(mut self, p: SentPacket):
        if p.time_sent <= self.recovery_start:
            return  # sent before the recovery period started
        if self.cwnd < self.ssthresh:
            self.cwnd += p.size
        else:
            self.cwnd += MAX_DATAGRAM * p.size // self.cwnd

    # ------------------------------------------------------------ loss

    def _loss_delay(self) -> Int:
        return max(9 * max(self.latest_rtt, self.smoothed_rtt) // 8, GRANULARITY_NS)

    def detect_lost(mut self, space: Int, now: Int, mut lost: List[SentPacket]):
        """Declare lost the packets the threshold rules say are (RFC 9002
        6.1), moving them into `lost`, and react to it (7.3)."""
        var largest = self.spaces[space].largest_acked
        self.spaces[space].loss_time = 0
        if largest < 0:
            return
        var delay = self._loss_delay()
        var lost_before = now - delay
        var keep = List[SentPacket]()
        var first_lost = len(lost)
        var sent = List[SentPacket]()
        swap(sent, self.spaces[space].sent)
        for i in range(len(sent)):
            var p = sent[i].copy()
            if p.pn > largest:
                keep.append(p^)
                continue
            if p.time_sent <= lost_before or largest >= p.pn + PACKET_THRESHOLD:
                if p.in_flight:
                    self.bytes_in_flight -= p.size
                    self.spaces[space].eliciting_in_flight -= 1
                lost.append(p^)
            else:
                var when = p.time_sent + delay
                if self.spaces[space].loss_time == 0 or when < self.spaces[space].loss_time:
                    self.spaces[space].loss_time = when
                keep.append(p^)
        self.spaces[space].sent = keep^
        if len(lost) > first_lost:
            self._on_lost_cc(lost, first_lost, now)

    def _on_lost_cc(mut self, lost: List[SentPacket], first: Int, now: Int):
        var newest = -1
        var oldest = 1 << 62
        for i in range(first, len(lost)):
            if lost[i].in_flight:
                newest = max(newest, lost[i].time_sent)
                oldest = min(oldest, lost[i].time_sent)
        if newest < 0:
            return  # none of them counted in flight
        if newest > self.recovery_start:
            # A new congestion event: halve the window (NewReno, 7.3.2).
            self.recovery_start = now
            self.ssthresh = max(self.cwnd // 2, MIN_WINDOW)
            self.cwnd = self.ssthresh
        if self.has_rtt_sample:
            var duration = (self.smoothed_rtt + max(4 * self.rttvar, GRANULARITY_NS) + self.max_ack_delay) * PERSISTENT_CONGESTION_THRESHOLD
            if newest - oldest > duration:
                self.cwnd = MIN_WINDOW  # persistent congestion (7.6)

    # ------------------------------------------------------------ timer

    def _pto_base(self) -> Int:
        return self.smoothed_rtt + max(4 * self.rttvar, GRANULARITY_NS)

    def timer_deadline(self) -> Int:
        """When the loss detection timer fires next (0: not armed)."""
        var earliest = 0
        for s in range(3):
            var t = self.spaces[s].loss_time
            if t != 0 and (earliest == 0 or t < earliest):
                earliest = t
        if earliest != 0:
            return earliest
        if self.bytes_in_flight == 0 and self.handshake_confirmed:
            return 0
        var best = 0
        var duration = self._pto_base() * (1 << min(self.pto_count, 16))
        for s in range(3):
            if self.spaces[s].eliciting_in_flight == 0 or self.spaces[s].discarded:
                continue
            if s == APP_SPACE:
                if not self.handshake_confirmed:
                    continue
                duration += self.max_ack_delay * (1 << min(self.pto_count, 16))
            var t = self.spaces[s].last_ack_eliciting_time + duration
            if best == 0 or t < best:
                best = t
        return best

    def on_timeout(mut self, now: Int, mut lost: List[SentPacket]) -> Int:
        """The timer fired: TIMEOUT_LOSS with packets in `lost`, or
        TIMEOUT_PROBE with `probe_space` and `probes` set, or TIMEOUT_NONE."""
        var earliest = 0
        var space = -1
        for s in range(3):
            var t = self.spaces[s].loss_time
            if t != 0 and (earliest == 0 or t < earliest):
                earliest = t
                space = s
        if space >= 0:
            self.detect_lost(space, now, lost)
            return TIMEOUT_LOSS
        var best = 0
        var best_space = -1
        var duration = self._pto_base() * (1 << min(self.pto_count, 16))
        for s in range(3):
            if self.spaces[s].eliciting_in_flight == 0 or self.spaces[s].discarded:
                continue
            var d = duration
            if s == APP_SPACE:
                if not self.handshake_confirmed:
                    continue
                d += self.max_ack_delay * (1 << min(self.pto_count, 16))
            var t = self.spaces[s].last_ack_eliciting_time + d
            if best == 0 or t < best:
                best = t
                best_space = s
        if best_space < 0:
            return TIMEOUT_NONE
        self.pto_count += 1
        self.probe_space = best_space
        self.probes = 2
        return TIMEOUT_PROBE

    def discard_space(mut self, space: Int):
        """Keys for `space` are gone (RFC 9002 6.4): its packets no longer
        count."""
        for i in range(len(self.spaces[space].sent)):
            if self.spaces[space].sent[i].in_flight:
                self.bytes_in_flight -= self.spaces[space].sent[i].size
        self.spaces[space].sent.clear()
        self.spaces[space].eliciting_in_flight = 0
        self.spaces[space].loss_time = 0
        self.spaces[space].discarded = True
        self.pto_count = 0

    # ------------------------------------------------------------ receiving

    def on_packet_received(mut self, space: Int, pn: Int, ack_eliciting: Bool, now: Int) -> Bool:
        """A packet authenticated: False if it is a duplicate (drop it)."""
        if self.spaces[space].received.contains(pn):
            return False
        if pn > self.spaces[space].received.highest():
            self.spaces[space].largest_received_time = now
        self.spaces[space].received.add(pn, pn + 1)
        self.spaces[space].received.keep_last(32)
        if ack_eliciting:
            self.spaces[space].ack_pending = True
            self.spaces[space].eliciting_unacked += 1
        return True
