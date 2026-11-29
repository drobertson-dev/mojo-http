"""QUIC loss detection and congestion control (RFC 9002), as its appendices
A and B give them, for a server.

`Recovery` keeps the RTT estimate, one `Space` per packet number space
(Initial, Handshake, application data) with the packets sent and not yet
acknowledged or declared lost, the loss detection timer, and NewReno's
congestion window. The connection tells it what it sends
(`on_packet_sent`) and what the peer acknowledges (`on_ack`); it answers
with the packets newly acknowledged and those lost, whose frames the
connection then retires or sends again (each `SentPacket` points at the
records of what it held, kept in its space's `items`: `item`), and says
when the timer fires next (`timer_deadline`) and what to do then
(`on_timeout`).

Nothing here allocates for a packet: the records go into one list per
space, which keeps its capacity (the start no packet still needs is
dropped as packets are sent: `_trim_items`), and acknowledged and lost
packets leave `sent` in place, into lists the connection reuses: they are
the oldest, or nearly, so the list's start moves up to the packets that
stay (`Space.sent_from`) and the packets above them aren't touched. Before,
each packet carried its own list, copied on every ACK: some 60 allocations
a 30 KB HTTP/3 response (bench/alloc_census.py).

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
"""The datagram size this server starts with: what common paths carry, as
Cloudflare's quiche chooses. Path MTU discovery (the connection's) may
raise it (`Recovery.max_datagram`); a client's max_udp_payload_size can
lower it; Initial packets are padded to QUIC's 1200 minimum regardless."""
comptime MIN_WINDOW = 2 * MAX_DATAGRAM
comptime INITIAL_WINDOW = 10 * MAX_DATAGRAM

comptime TIMEOUT_NONE = 0
comptime TIMEOUT_LOSS = 1
"""Packets were declared lost: send their frames again."""
comptime TIMEOUT_PROBE = 2
"""A probe timeout: send one or two ack-eliciting packets in `probe_space`."""


@fieldwise_init
struct SentPacket(ImplicitlyCopyable, TrivialRegisterPassable):
    var pn: Int
    var space: Int
    var time_sent: Int
    var size: Int
    var ack_eliciting: Bool
    var in_flight: Bool
    var item_at: Int
    """What it carried that may need sending again (the connection's
    records, four Ints each): `item_n` Ints from `item_at` in its space's
    records (`Recovery.item`), valid until the next packet is sent there."""
    var item_n: Int
    var marked: Bool
    """It went out ECT(0)."""


struct Space(Movable):
    """One packet number space, both ways."""

    var next_pn: Int
    var largest_acked: Int
    var sent: List[SentPacket]
    """In packet number order; those not yet acknowledged or lost are
    `sent[sent_from:]`."""
    var sent_from: Int
    """Where `sent` begins: the packets before it have left. They leave from
    the low end (an acknowledgment's, and those it shows lost below it), so
    the start moves and the rest stay where they are; the room goes when a
    packet is sent (`Recovery._trim_sent`)."""
    var items: List[Int]
    """The records the packets in `sent` carry, in sending order."""
    var items_base: Int
    """The index (`SentPacket.item_at`) of `items[0]`."""
    var loss_time: Int
    var last_ack_eliciting_time: Int
    var eliciting_in_flight: Int
    var received: RangeSet
    """Packet numbers received (for ACK frames, and to drop duplicates)."""
    var received_floor: Int
    """Packet numbers below this were let go of (`received` keeps 32 ranges): one that
    comes now can't be told from a duplicate, and is dropped as one (RFC 9000 12.3)."""
    var largest_received_time: Int
    var ack_pending: Bool
    """Something ack-eliciting arrived since our last ACK in this space."""
    var eliciting_unacked: Int
    var discarded: Bool
    var ect0: Int
    var ect1: Int
    var ce: Int
    """Packets received in this space by how they were marked: what ACK_ECN reports."""

    def __init__(out self):
        self.next_pn = 0
        self.largest_acked = -1
        self.sent = List[SentPacket]()
        self.sent_from = 0
        self.items = List[Int]()
        self.items_base = 0
        self.loss_time = 0
        self.last_ack_eliciting_time = 0
        self.eliciting_in_flight = 0
        self.received = RangeSet()
        self.received_floor = 0
        self.largest_received_time = 0
        self.ack_pending = False
        self.eliciting_unacked = 0
        self.discarded = False
        self.ect0 = 0
        self.ect1 = 0
        self.ce = 0

    @always_inline
    def unacked(self) -> Int:
        """How many packets are in `sent`."""
        return len(self.sent) - self.sent_from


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
    var steps: Int
    """Packets in `sent` looked at or moved, by ACK frames and loss detection, since
    the start: what an ACK frame costs, for the tests (a frame's count doesn't grow
    with the packets in flight, only with those that leave)."""
    var spaces: List[Space]
    var handshake_confirmed: Bool
    var cwnd: Int
    var bytes_in_flight: Int
    var path_start: Int
    """When the current path began: what was sent before went elsewhere."""
    var ssthresh: Int
    var recovery_start: Int
    var probe_space: Int
    var probes: Int
    """Ack-eliciting packets the connection owes after a probe timeout."""
    var max_datagram: Int
    """The connection's datagram size now (RFC 9002 7.2's
    max_datagram_size). A packet larger than it is a path MTU probe: its
    loss says nothing about congestion (RFC 9000 14.4)."""
    var persistent: Bool
    """Persistent congestion was declared (7.6): the connection reads and
    clears it (a path that stopped carrying its larger datagrams)."""

    def __init__(out self):
        self.latest_rtt = 0
        self.smoothed_rtt = INITIAL_RTT_NS
        self.rttvar = INITIAL_RTT_NS // 2
        self.min_rtt = 0
        self.has_rtt_sample = False
        self.max_ack_delay = 25_000_000
        self.pto_count = 0
        self.steps = 0
        self.spaces = List[Space]()
        for _ in range(3):
            self.spaces.append(Space())
        self.handshake_confirmed = False
        self.cwnd = INITIAL_WINDOW
        self.bytes_in_flight = 0
        self.path_start = 0
        self.ssthresh = 1 << 62
        self.recovery_start = -1  # no recovery period yet
        self.probe_space = INITIAL_SPACE
        self.probes = 0
        self.max_datagram = MAX_DATAGRAM
        self.persistent = False

    def new_path(mut self, now: Int):
        """The peer's address changed, more than its port: what we know of the
        old path says nothing of this one, and what went there no longer counts
        against it, nor gives it an RTT or a congestion event when it's acknowledged
        (RFC 9000 9.4)."""
        self.path_start = now
        self.latest_rtt = 0
        self.smoothed_rtt = INITIAL_RTT_NS
        self.rttvar = INITIAL_RTT_NS // 2
        self.min_rtt = 0
        self.has_rtt_sample = False
        self.pto_count = 0
        self.cwnd = INITIAL_WINDOW
        self.ssthresh = 1 << 62
        self.recovery_start = -1
        self.max_datagram = MAX_DATAGRAM
        for s in range(len(self.spaces)):
            for i in range(self.spaces[s].sent_from, len(self.spaces[s].sent)):
                self.spaces[s].sent[i].in_flight = False
            self.spaces[s].eliciting_in_flight = 0
        self.bytes_in_flight = 0

    # ------------------------------------------------------------ sending

    def take_pn(mut self, space: Int) -> Int:
        var pn = self.spaces[space].next_pn
        self.spaces[space].next_pn += 1
        return pn

    def on_packet_sent(mut self, space: Int, pn: Int, now: Int, size: Int, ack_eliciting: Bool, items: List[Int], marked: Bool = False):
        """Ack-eliciting packets count in flight; ACK-only ones don't.
        `items` (what it carried) is copied: the caller may reuse it."""
        var in_flight = ack_eliciting
        if in_flight:
            self.spaces[space].last_ack_eliciting_time = now
            self.spaces[space].eliciting_in_flight += 1
            self.bytes_in_flight += size
        self._trim_items(space)
        self._trim_sent(space)
        var at = self.spaces[space].items_base + len(self.spaces[space].items)
        for k in range(len(items)):
            self.spaces[space].items.append(items[k])
        self.spaces[space].sent.append(SentPacket(pn, space, now, size, ack_eliciting, in_flight, at, len(items), marked))
        if self.probes > 0 and ack_eliciting:
            self.probes -= 1

    @always_inline
    def item(self, space: Int, at: Int) -> Int:
        """The record Int at `at` (from a `SentPacket`'s `item_at`)."""
        return self.spaces[space].items[at - self.spaces[space].items_base]

    def _trim_items(mut self, space: Int):
        """Forget the records before the oldest packet still in `sent`
        (packets leave in any order, but their records went in by packet
        number, as `sent` is kept): all of them once none is left, else
        when that's at least half the list (and 1024 Ints), moving the rest
        to the front. Only here, when a packet is sent, so the records of
        packets just acknowledged or lost stay readable until then."""
        var n = len(self.spaces[space].items)
        if n == 0:
            return
        if self.spaces[space].unacked() == 0:
            self.spaces[space].items_base += n
            self.spaces[space].items.clear()
            return
        var drop = self.spaces[space].sent[self.spaces[space].sent_from].item_at - self.spaces[space].items_base
        if drop < 1024 or 2 * drop < n:
            return
        for k in range(n - drop):
            self.spaces[space].items[k] = self.spaces[space].items[k + drop]
        self.spaces[space].items.resize(n - drop, 0)
        self.spaces[space].items_base += drop

    def _trim_sent(mut self, space: Int):
        """Give up the start of `sent` that its packets have left (before
        `sent_from`): all of it once none is left, else when that's at least
        half the list (and 1024 packets), moving the rest to the front. Only
        here, when a packet is sent: an ACK frame never pays for it, and a
        packet is moved once for at least one that left."""
        var gone = self.spaces[space].sent_from
        if gone == 0:
            return
        var n = len(self.spaces[space].sent)
        if gone == n:
            self.spaces[space].sent.clear()
            self.spaces[space].sent_from = 0
            return
        if gone < 1024 or 2 * gone < n:
            return
        for k in range(n - gone):
            self.spaces[space].sent[k] = self.spaces[space].sent[k + gone]
        self._keep_first(space, n - gone)
        self.spaces[space].sent_from = 0

    def _keep_first(mut self, space: Int, n: Int):
        """`sent` cut to its first `n` (those kept, moved to the front)."""
        while len(self.spaces[space].sent) > n:
            _ = self.spaces[space].sent.pop()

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
        var delay = max(ack_delay, 0)  # never negative: it is only ever taken off a sample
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
        append the packets it acknowledges to `acked` and any it shows lost
        to `lost`. False if it acknowledges a packet never sent
        (PROTOCOL_VIOLATION)."""
        if acked_ranges.is_empty():
            return True
        var largest = acked_ranges.highest()
        if largest >= self.spaces[space].next_pn:
            return False
        var newly_largest = largest > self.spaces[space].largest_acked
        if newly_largest:
            self.spaces[space].largest_acked = largest
        var any_eliciting = False
        var largest_newly_time = -1
        var first = len(acked)
        # `sent` is in packet number order: each range's packets are found by bisection,
        # and nothing moves unless a packet leaves. (Every ACK frame used to walk the
        # whole list, and a packet holds a couple of hundred ACK frames: with ten
        # thousand packets in flight, one datagram of frames that acknowledged nothing
        # cost 14 ms.)
        var from_ = self.spaces[space].sent_from  # packets before this are dealt with
        var last = from_  # past the last packet acknowledged
        for k in range(len(acked_ranges)):
            var lo = self._sent_at_or_after(space, acked_ranges.start(k), from_)
            var hi = self._sent_at_or_after(space, acked_ranges.end(k), lo)
            for m in range(lo, hi):
                var p = self.spaces[space].sent[m]
                if p.pn == largest:
                    largest_newly_time = p.time_sent
                if p.ack_eliciting:
                    any_eliciting = True
                acked.append(p)
            if hi > lo:
                last = hi
            from_ = hi
        if len(acked) == first:
            return True
        # The packets that stay below the last one acknowledged move up to it, and the
        # list's start with them: those above, which may be all the rest of ten
        # thousand, stay where they are. (Moved down over the gap instead, every frame
        # that acknowledged one packet cost a walk of the list.) What stays below is
        # little: loss detection, next, takes all of it but the last few.
        var w = last
        var j = len(acked) - 1
        var at = last - 1
        while at >= self.spaces[space].sent_from:
            self.steps += 1
            if j >= first and acked[j].pn == self.spaces[space].sent[at].pn:
                j -= 1  # it left
            else:
                w -= 1
                self.spaces[space].sent[w] = self.spaces[space].sent[at]
            at -= 1
        self.spaces[space].sent_from = w
        if largest_newly_time >= self.path_start and any_eliciting:
            self._update_rtt(now - largest_newly_time, ack_delay, space)
        for i in range(first, len(acked)):
            if acked[i].in_flight:
                self.bytes_in_flight -= acked[i].size
                self.spaces[space].eliciting_in_flight -= 1
                self._on_acked_cc(acked[i])
        self.detect_lost(space, now, lost)
        self.pto_count = 0  # the peer is answering (we're a server: validated)
        return True

    def _sent_at_or_after(mut self, space: Int, pn: Int, start: Int) -> Int:
        """The index, from `start` on, of the first packet in `sent` numbered `pn` or
        higher (its length if none)."""
        var lo = start
        var hi = len(self.spaces[space].sent)
        while lo < hi:
            var mid = (lo + hi) // 2
            self.steps += 1
            if self.spaces[space].sent[mid].pn < pn:
                lo = mid + 1
            else:
                hi = mid
        return lo

    def _on_acked_cc(mut self, p: SentPacket):
        if p.time_sent <= self.recovery_start:
            return  # sent before the recovery period started
        if self.cwnd < self.ssthresh:
            self.cwnd += p.size
        else:
            self.cwnd += self.max_datagram * p.size // self.cwnd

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
        var first_lost = len(lost)
        # `sent` is in packet number order, and only packets up to the largest
        # acknowledged can be lost: the walk ends at the first one above it. (It went
        # on over all the packets in flight, for every ACK frame that acknowledged
        # one.) Those up to it that stay, the last few, move up to the packets above,
        # and the list's start with them, as in `on_ack`.
        var from_ = self.spaces[space].sent_from
        var kept = from_
        var i = from_
        while i < len(self.spaces[space].sent):
            var p = self.spaces[space].sent[i]
            if p.pn > largest:
                break
            self.steps += 1
            i += 1
            if p.time_sent <= lost_before or largest >= p.pn + PACKET_THRESHOLD:
                if p.in_flight:
                    self.bytes_in_flight -= p.size
                    self.spaces[space].eliciting_in_flight -= 1
                lost.append(p)
                continue
            var when = p.time_sent + delay
            if self.spaces[space].loss_time == 0 or when < self.spaces[space].loss_time:
                self.spaces[space].loss_time = when
            self.spaces[space].sent[kept] = p
            kept += 1
        if kept < i:
            var w = i
            while kept > from_:
                self.steps += 1
                kept -= 1
                w -= 1
                self.spaces[space].sent[w] = self.spaces[space].sent[kept]
            self.spaces[space].sent_from = w
        if len(lost) > first_lost:
            self._on_lost_cc(lost, first_lost, now)

    def on_ce(mut self, time_sent: Int, now: Int):
        """The peer reported more packets marked CE, the newest acknowledged sent at
        `time_sent`: a congestion event as a loss is, unless the window has answered it
        already (RFC 9002 7.1, B.7)."""
        if time_sent > self.recovery_start and time_sent >= self.path_start:
            self.recovery_start = now
            self.ssthresh = max(self.cwnd // 2, 2 * self.max_datagram)
            self.cwnd = self.ssthresh

    def _on_lost_cc(mut self, lost: List[SentPacket], first: Int, now: Int):
        var newest = -1
        var oldest = 1 << 62
        for i in range(first, len(lost)):
            if lost[i].in_flight and lost[i].size <= self.max_datagram:
                newest = max(newest, lost[i].time_sent)
                oldest = min(oldest, lost[i].time_sent)
        if newest < 0:
            return  # none of them counted in flight (or all were probes)
        var floor = 2 * self.max_datagram
        if newest > self.recovery_start:
            # A new congestion event: halve the window (NewReno, 7.3.2).
            self.recovery_start = now
            self.ssthresh = max(self.cwnd // 2, floor)
            self.cwnd = self.ssthresh
        if self.has_rtt_sample:
            var duration = (self.smoothed_rtt + max(4 * self.rttvar, GRANULARITY_NS) + self.max_ack_delay) * PERSISTENT_CONGESTION_THRESHOLD
            if newest - oldest > duration:
                self.cwnd = floor  # persistent congestion (7.6)
                self.persistent = True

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
        for i in range(self.spaces[space].sent_from, len(self.spaces[space].sent)):
            if self.spaces[space].sent[i].in_flight:
                self.bytes_in_flight -= self.spaces[space].sent[i].size
        self.spaces[space].sent.clear()
        self.spaces[space].sent_from = 0
        self.spaces[space].eliciting_in_flight = 0
        self.spaces[space].loss_time = 0
        self.spaces[space].discarded = True
        self.pto_count = 0

    # ------------------------------------------------------------ receiving

    def is_duplicate(self, space: Int, pn: Int) -> Bool:
        """Whether packet `pn` was received before (or is too old to tell): asked once
        a packet has authenticated and before any of its frames is acted on."""
        return pn < self.spaces[space].received_floor or self.spaces[space].received.contains(pn)

    def on_packet_received(mut self, space: Int, pn: Int, ack_eliciting: Bool, now: Int) -> Bool:
        """A packet authenticated: False if it is a duplicate (drop it)."""
        if self.is_duplicate(space, pn):
            return False
        if pn > self.spaces[space].received.highest():
            self.spaces[space].largest_received_time = now
        self.spaces[space].received.add(pn, pn + 1)
        if len(self.spaces[space].received) > 32:
            self.spaces[space].received.keep_last(32)
            self.spaces[space].received_floor = self.spaces[space].received.lowest()
        if ack_eliciting:
            self.spaces[space].ack_pending = True
            self.spaces[space].eliciting_unacked += 1
        return True
