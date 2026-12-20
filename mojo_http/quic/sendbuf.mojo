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

Bytes can also come from a shared block (`write_shared`, a cached file's:
mojo_http/http/shared.mojo): the buffer keeps a reference to the block, not
a copy, until those bytes are acknowledged. Then the stream's bytes are
`pieces`, each in `buf` or in a block, and a chunk never spans two
(`contiguous`), so `at` always gives one run of bytes. A frame may span
several pieces when copied with `copy_range`.
"""

from mojo_http.http.buffer import ByteBuf, copy_bytes
from mojo_http.http.shared import shared_bytes, shared_release, shared_retain

from .ranges import RangeSet

comptime _P = 5
"""Ints a piece takes: its stream offset, its length, its kind, then for
a piece in `buf` its place among the bytes `buf` has held (`owned`), for a
block's the block and the offset in it."""
comptime _OWNED = 0
comptime _BLOCK = 1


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
    var pieces: List[Int]
    """From `base` to `end`, once a block has been written (_P Ints a
    piece); empty while every byte is in `buf`."""
    var owned: Int
    """Bytes `buf` has held, in all."""
    var owned_base: Int
    """Of those, the place of `buf`'s first (the ones before it went)."""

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
        self.pieces = List[Int]()
        self.owned = 0
        self.owned_base = 0

    def __deinit__(deinit self):
        _release_blocks(self.pieces)

    def reset(mut self):
        """Empty, for another stream, its buffers' capacity kept."""
        _release_blocks(self.pieces)
        self.pieces.clear()
        self.owned = 0
        self.owned_base = 0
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
        self._owned_more(n)

    def room(mut self, n: Int) -> Int:
        """Where `n` more bytes can be put (then `wrote`), as `write` would
        have taken them: a file read straight in."""
        self.buf.reserve(n)
        return self.buf.write_ptr()

    def wrote(mut self, n: Int):
        """`n` bytes were put at `room`."""
        self.buf.commit(n)
        self._owned_more(n)

    def _owned_more(mut self, n: Int):
        if n <= 0:
            return
        var k = len(self.pieces)
        if k > 0:
            if self.pieces[k - _P + 2] == _OWNED and self.pieces[k - _P] + self.pieces[k - _P + 1] == self.end:
                self.pieces[k - _P + 1] += n
            else:
                _push(self.pieces, self.end, n, _OWNED, self.owned, 0)
        self.owned += n
        self.end += n

    def write_shared(mut self, block: Int, offset: Int, n: Int):
        """`n` bytes of a shared block, from `offset` in it, by reference:
        the block is kept (shared_retain) until they're acknowledged."""
        if n <= 0:
            return
        if len(self.pieces) == 0 and self.end > self.base:
            # The bytes so far, all in `buf`, become its first piece.
            _push(self.pieces, self.base, self.end - self.base, _OWNED, self.owned_base, 0)
        shared_retain(block)
        _push(self.pieces, self.end, n, _BLOCK, block, offset)
        self.end += n

    def finish(mut self):
        self.fin = True

    def unsent(self) -> Int:
        """Bytes waiting for a first send."""
        return self.end - self.next_new

    def has_data(self) -> Bool:
        """Something to send: lost bytes, new bytes, or an unsent FIN."""
        return not self.lost.is_empty() or self.next_new < self.end or (self.fin and not self.fin_sent)

    def _piece(self, offset: Int) -> Int:
        """The index (in Ints) of the piece holding `offset`."""
        var k = 0
        while k + _P < len(self.pieces) and self.pieces[k] + self.pieces[k + 1] <= offset:
            k += _P
        return k

    def at(self, offset: Int) -> Int:
        """The address of the byte at stream offset `offset` (kept). The
        run from it is `contiguous(offset)` bytes long."""
        if len(self.pieces) == 0:
            return self.buf.read_ptr() + (offset - self.base)
        return self._piece_address(self._piece(offset), offset)

    @always_inline
    def _piece_address(self, k: Int, offset: Int) -> Int:
        var into = offset - self.pieces[k]
        if self.pieces[k + 2] == _BLOCK:
            return shared_bytes(self.pieces[k + 3]) + self.pieces[k + 4] + into
        return self.buf.read_ptr() + (self.pieces[k + 3] + into - self.owned_base)

    def contiguous(self, offset: Int) -> Int:
        """Bytes from `offset` in one run (to its piece's end)."""
        if len(self.pieces) == 0:
            return self.end - offset
        var k = self._piece(offset)
        return self.pieces[k] + self.pieces[k + 1] - offset

    @always_inline
    def _frame_range(self, limit: Int, credit: Int, mut offset: Int, mut lost: Bool) -> Int:
        """Bytes available for one frame before the packet size limit.
        -1 if blocked or empty, 0 for FIN alone. Only new bytes count
        against the stream limit and the remaining connection credit."""
        lost = not self.lost.is_empty()
        if lost:
            offset = self.lost.start(0)
            return self.lost.end(0) - offset
        if self.next_new < self.end:
            offset = self.next_new
            var n = min(min(self.end, limit) - offset, credit)
            return n if n > 0 else -1
        if self.fin and not self.fin_sent:
            offset = self.end
            return 0
        return -1

    @always_inline
    def next_range(self, room: Int, mut offset: Int, mut length: Int) -> Bool:
        """A range of stream offsets for one frame, independent of the
        storage holding those bytes. Lost data goes before new data."""
        var lost = False
        var n = self._frame_range(self.end, self.end, offset, lost)
        if n < 0:
            return False
        length = min(n, room) if n > 0 else 0
        return length > 0 or n == 0

    def next_chunk(self, room: Int, mut offset: Int, mut length: Int) -> Bool:
        """As `next_range`, limited to one contiguous run at `at(offset)`."""
        if not self.next_range(room, offset, length):
            return False
        if length > 0 and len(self.pieces) > 0:
            length = min(length, self.contiguous(offset))
        return True

    def copy_range(self, dest: Int, offset: Int, length: Int):
        """Copy a range into one frame, even across piece boundaries."""
        if length == 0:
            return
        if len(self.pieces) == 0:
            copy_bytes(dest, self.buf.read_ptr() + (offset - self.base), length)
            return
        var k = self._piece(offset)
        var written = 0
        while written < length:
            var at = offset + written
            var n = min(self.pieces[k] + self.pieces[k + 1] - at, length - written)
            copy_bytes(dest + written, self._piece_address(k, at), n)
            written += n
            k += _P

    def fin_with(self, offset: Int, length: Int) -> Bool:
        """Whether the chunk [offset, offset + length) should carry FIN."""
        return self.fin and offset + length == self.end

    @always_inline
    def _sent_frame(mut self, offset: Int, length: Int, fin: Bool, lost: Bool):
        """Mark the selected range sent. A retransmission can only
        cover bytes already counted against flow control."""
        if lost:
            self.lost.remove(offset, offset + length)
        self.next_new = max(self.next_new, offset + length)
        if fin:
            self.fin_sent = True

    def sent(mut self, offset: Int, length: Int):
        """The chunk went out (in a packet that recovery now tracks)."""
        self._sent_frame(offset, length, self.fin_with(offset, length), not self.lost.is_empty())

    def on_acked(mut self, offset: Int, length: Int, fin: Bool):
        """A chunk's packet was acknowledged: its bytes needn't be kept."""
        if fin:
            self.fin_acked = True
        if length == 0:
            return
        if not self.lost.is_empty():
            self.lost.remove(offset, offset + length)
        if offset <= self.base and self.acked.is_empty():
            # In order, as nearly every acknowledgement comes: what it covers
            # goes at once, with nothing held back for later.
            if offset + length > self.base:
                self._advance(offset + length)
            return
        self.acked.add(offset, offset + length)
        if not self.acked.is_empty() and self.acked.lowest() <= self.base:
            var upto = self.acked.end(0)
            if upto > self.base:
                self._advance(upto)
            self.acked.drop_below(self.base)

    def _advance(mut self, upto: Int):
        """Every byte before `upto` is acknowledged: let it go (and the
        blocks no piece needs any more)."""
        if len(self.pieces) == 0:
            self.buf.consume(upto - self.base)
            self.owned_base += upto - self.base
            self.base = upto
            return
        # Of `buf`'s bytes, those before `upto`.
        var keep_from = self.owned_base
        var k = 0
        while k < len(self.pieces) and self.pieces[k] < upto:
            if self.pieces[k + 2] == _OWNED:
                keep_from = self.pieces[k + 3] + min(self.pieces[k + 1], upto - self.pieces[k])
            k += _P
        self.buf.consume(keep_from - self.owned_base)
        self.owned_base = keep_from
        # The pieces wholly before it go.
        var gone = 0
        while gone < len(self.pieces) and self.pieces[gone] + self.pieces[gone + 1] <= upto:
            if self.pieces[gone + 2] == _BLOCK:
                shared_release(self.pieces[gone + 3])
            gone += _P
        if gone > 0:
            var n = len(self.pieces)
            for m in range(n - gone):
                self.pieces[m] = self.pieces[m + gone]
            self.pieces.resize(n - gone, 0)
        self.base = upto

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


@always_inline
def _push(mut pieces: List[Int], start: Int, n: Int, kind: Int, a: Int, b: Int):
    pieces.append(start)
    pieces.append(n)
    pieces.append(kind)
    pieces.append(a)
    pieces.append(b)


def _release_blocks(pieces: List[Int]):
    var k = 0
    while k < len(pieces):
        if pieces[k + 2] == _BLOCK:
            shared_release(pieces[k + 3])
        k += _P
