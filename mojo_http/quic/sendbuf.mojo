"""A QUIC send stream's bytes (CRYPTO at one level, or a STREAM): kept
from the first unacknowledged byte on, so what is lost can be sent again.

    var s = SendBuffer()
    s.write(data, n)                    # the application's bytes
    var off = 0; var len = 0
    if s.next_chunk(1000, off, len):    # what to send next: lost bytes first
        ...frame [off, off + len) from s.at(off)...
        s.sent(off, len)
    s.on_acked(off, len)                # the frame's packet was acknowledged
    s.on_lost(off, len)                 # ...or lost: sent again

FIN is a flag: once `finish` is called the stream ends after its last
byte, and the frame carrying that byte (or an empty one) says so.
"""

from mojo_http.http.buffer import ByteBuf

from .ranges import RangeSet


struct SendBuffer(Movable):
    var buf: ByteBuf
    """Bytes from `base` (the first unacknowledged) to `end`."""
    var base: Int
    var end: Int
    var next_new: Int
    """The first byte never sent."""
    var lost: RangeSet
    """Bytes sent and lost, to send before new ones."""
    var acked: RangeSet
    """Bytes acknowledged beyond `base` (out of order)."""
    var fin: Bool
    var fin_sent: Bool
    var fin_acked: Bool

    def __init__(out self):
        self.buf = ByteBuf(0)
        self.base = 0
        self.end = 0
        self.next_new = 0
        self.lost = RangeSet()
        self.acked = RangeSet()
        self.fin = False
        self.fin_sent = False
        self.fin_acked = False

    def reset(mut self):
        """Empty, for another stream, its buffers' capacity kept."""
        self.buf.clear()
        self.base = 0
        self.end = 0
        self.next_new = 0
        self.lost.clear()
        self.acked.clear()
        self.fin = False
        self.fin_sent = False
        self.fin_acked = False

    def write(mut self, data: Int, n: Int):
        self.buf.append(data, n)
        self.end += n

    def finish(mut self):
        self.fin = True

    def unsent(self) -> Int:
        """Bytes waiting for a first send."""
        return self.end - self.next_new

    def has_data(self) -> Bool:
        """Something to send: lost bytes, new bytes, or an unsent FIN."""
        return not self.lost.is_empty() or self.next_new < self.end or (self.fin and not self.fin_sent)

    def at(self, offset: Int) -> Int:
        """The address of the byte at stream offset `offset` (kept)."""
        return self.buf.read_ptr() + (offset - self.base)

    def next_chunk(mut self, room: Int, mut offset: Int, mut length: Int) -> Bool:
        """What to send next, at most `room` bytes: lost bytes first, then
        new ones. False if there's nothing (a FIN alone gives a 0-length
        chunk at the end)."""
        if not self.lost.is_empty():
            offset = self.lost.start(0)
            length = min(self.lost.end(0) - offset, room)
            return length > 0
        if self.next_new < self.end:
            offset = self.next_new
            length = min(self.end - self.next_new, room)
            return length > 0
        if self.fin and not self.fin_sent:
            offset = self.end
            length = 0
            return True
        return False

    def fin_with(self, offset: Int, length: Int) -> Bool:
        """Whether the chunk [offset, offset + length) should carry FIN."""
        return self.fin and offset + length == self.end

    def sent(mut self, offset: Int, length: Int):
        """The chunk went out (in a packet that recovery now tracks)."""
        self.lost.remove(offset, offset + length)
        self.next_new = max(self.next_new, offset + length)
        if self.fin_with(offset, length):
            self.fin_sent = True

    def on_acked(mut self, offset: Int, length: Int, fin: Bool):
        """A chunk's packet was acknowledged: its bytes needn't be kept."""
        if fin:
            self.fin_acked = True
        if length == 0:
            return
        self.acked.add(offset, offset + length)
        self.lost.remove(offset, offset + length)
        if not self.acked.is_empty() and self.acked.lowest() <= self.base:
            var upto = self.acked.end(0)
            if upto > self.base:
                self.buf.consume(upto - self.base)
                self.base = upto
            self.acked.drop_below(self.base)

    def on_lost(mut self, offset: Int, length: Int, fin: Bool):
        """A chunk's packet was lost: send its bytes again (those not since
        acknowledged)."""
        if fin and not self.fin_acked:
            self.fin_sent = False
        var at = max(offset, self.base)
        var stop = offset + length
        # The parts of [at, stop) between the acknowledged ranges.
        var i = 0
        while i < len(self.acked) and at < stop:
            var a = self.acked.start(i)
            var b = self.acked.end(i)
            i += 1
            if b <= at:
                continue
            if a >= stop:
                break
            if a > at:
                self.lost.add(at, a)
            at = max(at, b)
        if at < stop:
            self.lost.add(at, stop)

    def all_acked(self) -> Bool:
        """Every byte (and the FIN, if any) acknowledged."""
        return self.base == self.end and (not self.fin or self.fin_acked)
