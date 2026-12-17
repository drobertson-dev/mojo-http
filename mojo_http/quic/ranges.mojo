"""Sets of integer ranges, and stream reassembly, for QUIC.

`RangeSet` keeps disjoint, sorted half-open ranges [start, end): the
packet numbers received in a space (what ACK frames report), the bytes of
a stream the peer has acknowledged, the bytes declared lost. Inserting
merges with neighbours, so the set stays as small as the gaps in it.

`Reassembly` turns a stream's frames, which arrive in any order and may
overlap or repeat, into its bytes in order: what's contiguous from the
read offset can be read, the rest waits (up to the receive window the
stream gave the peer, which bounds it).
"""

from std.memory import unsafe_memset

from mojo_http.http.buffer import ByteBuf, copy_bytes


struct RangeSet(Copyable, Movable, Sized):
    var starts: List[Int]
    var ends: List[Int]

    def __init__(out self):
        self.starts = List[Int]()
        self.ends = List[Int]()

    def __len__(self) -> Int:
        return len(self.starts)

    def is_empty(self) -> Bool:
        return len(self.starts) == 0

    def clear(mut self):
        self.starts.clear()
        self.ends.clear()

    def start(self, i: Int) -> Int:
        return self.starts[i]

    def end(self, i: Int) -> Int:
        return self.ends[i]

    def lowest(self) -> Int:
        """The first value in the set (the set mustn't be empty)."""
        return self.starts[0]

    def highest(self) -> Int:
        """The last value in the set, or -1 if it's empty."""
        return self.ends[len(self.ends) - 1] - 1 if len(self.ends) > 0 else -1

    def _first_ending_at_or_after(self, v: Int) -> Int:
        """The index of the first range whose end is >= v (len if none)."""
        var lo = 0
        var hi = len(self.ends)
        while lo < hi:
            var mid = (lo + hi) // 2
            if self.ends[mid] < v:
                lo = mid + 1
            else:
                hi = mid
        return lo

    def contains(self, v: Int) -> Bool:
        var i = self._first_ending_at_or_after(v + 1)
        return i < len(self.starts) and self.starts[i] <= v

    def covers(self, start: Int, end: Int) -> Bool:
        """Whether [start, end) is wholly in the set."""
        if start >= end:
            return True
        var i = self._first_ending_at_or_after(start + 1)
        return i < len(self.starts) and self.starts[i] <= start and self.ends[i] >= end

    def add(mut self, start: Int, end: Int):
        """Add [start, end), merging with the ranges it touches."""
        if start >= end:
            return
        var n = len(self.ends)
        # At the end, as packet numbers and in-order stream data come: past
        # the last range, or touching only it.
        if n == 0 or start > self.ends[n - 1]:
            self.starts.append(start)
            self.ends.append(end)
            return
        if start >= self.starts[n - 1]:
            if end > self.ends[n - 1]:
                self.ends[n - 1] = end
            return
        var i = self._first_ending_at_or_after(start)  # first that may touch
        var s = start
        var e = end
        var j = i
        while j < len(self.starts) and self.starts[j] <= e:
            s = min(s, self.starts[j])
            e = max(e, self.ends[j])
            j += 1
        if j == i:
            self.starts.insert(i, s)
            self.ends.insert(i, e)
            return
        self.starts[i] = s
        self.ends[i] = e
        var k = i + 1
        var gone = j - k
        if gone > 0:
            for m in range(k, n - gone):
                self.starts[m] = self.starts[m + gone]
                self.ends[m] = self.ends[m + gone]
            self.starts.resize(n - gone, 0)
            self.ends.resize(n - gone, 0)

    def remove(mut self, start: Int, end: Int):
        """Take [start, end) out of the set, in place (no list is made: this
        runs for every ACK and every read of a stream)."""
        if start >= end:
            return
        var i = self._first_ending_at_or_after(start + 1)  # first ending after start
        var j = i
        while j < len(self.starts) and self.starts[j] < end:
            j += 1
        if j == i:
            return  # nothing overlaps
        var first = self.starts[i]
        var last = self.ends[j - 1]
        var left = first < start
        var right = last > end
        if left and right and j - i == 1:
            # One range split in two around the hole.
            self.ends[i] = start
            self.starts.insert(i + 1, end)
            self.ends.insert(i + 1, last)
            return
        # Ranges i..j-1 become the pieces left of and right of the hole.
        var w = i
        if left:
            self.starts[w] = first
            self.ends[w] = start
            w += 1
        if right:
            self.starts[w] = end
            self.ends[w] = last
            w += 1
        var gone = j - w
        if gone > 0:
            var n = len(self.starts)
            for m in range(j, n):
                self.starts[m - gone] = self.starts[m]
                self.ends[m - gone] = self.ends[m]
            self.starts.resize(n - gone, 0)
            self.ends.resize(n - gone, 0)

    def drop_below(mut self, v: Int):
        """Forget everything below `v` (packet numbers no longer reported,
        stream bytes read)."""
        if len(self.starts) == 0 or self.starts[0] >= v:
            return
        if self.ends[0] > v:
            self.starts[0] = v  # the first range only, cut short
            return
        self.remove(-(1 << 62), v)

    def keep_last(mut self, n: Int):
        """Keep only the `n` highest ranges (an ACK frame's size is bounded)."""
        var extra = len(self.starts) - n
        if extra <= 0:
            return
        var count = len(self.starts)
        for m in range(n):
            self.starts[m] = self.starts[m + extra]
            self.ends[m] = self.ends[m + extra]
        self.starts.resize(count - extra, 0)
        self.ends.resize(count - extra, 0)


comptime REASSEMBLY_OK = 0
comptime REASSEMBLY_OVER = -1
"""Data past the limit the stream allows (FLOW_CONTROL_ERROR)."""
comptime REASSEMBLY_FINAL_SIZE = -2
"""Data past the final size, or a final size that moved (FINAL_SIZE_ERROR)."""


struct Reassembly(Movable):
    """A stream's received bytes, delivered in order. `buf` holds the bytes
    from `read_offset` on (gaps zeroed), `have` which of them arrived."""

    var buf: ByteBuf
    var read_offset: Int
    """Bytes before this were read (or skipped)."""
    var have: RangeSet
    var final_size: Int
    """-1 until a frame with FIN (or RESET_STREAM) gives it."""
    var highest: Int
    """One past the highest byte received."""

    def __init__(out self):
        self.buf = ByteBuf(0)
        self.read_offset = 0
        self.have = RangeSet()
        self.final_size = -1
        self.highest = 0

    def reset(mut self):
        """Empty, for another stream, its buffers' capacity kept."""
        self.buf.clear()
        self.read_offset = 0
        self.have.clear()
        self.final_size = -1
        self.highest = 0

    def insert(mut self, offset: Int, data: Int, n: Int, fin: Bool, limit: Int) -> Int:
        """Take a frame's bytes [offset, offset + n) (FIN: the stream ends
        there); `limit` is how far the receiver allows. REASSEMBLY_OK, or
        an error."""
        var end = offset + n
        if end > limit:
            return REASSEMBLY_OVER
        if self.final_size >= 0 and (end > self.final_size or (fin and end != self.final_size)):
            return REASSEMBLY_FINAL_SIZE
        if fin:
            if end < self.highest:
                return REASSEMBLY_FINAL_SIZE
            self.final_size = end
        self.highest = max(self.highest, end)
        if end <= self.read_offset or n == 0:
            return REASSEMBLY_OK  # already read, or nothing to keep
        var from_ = max(offset, self.read_offset)
        var skip = from_ - offset
        var tail = self.read_offset + self.buf.readable()
        if from_ == tail:
            # In order, as nearly every frame comes: onto the end.
            self.buf.append(data + skip, end - from_)
        else:
            if tail < end:
                var grow = end - tail
                self.buf.reserve(grow)
                unsafe_memset(Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=self.buf.write_ptr()), 0, grow)
                self.buf.commit(grow)
            copy_bytes(self.buf.read_ptr() + (from_ - self.read_offset), data + skip, end - from_)
        self.have.add(from_, end)
        return REASSEMBLY_OK

    def readable(self) -> Int:
        """Bytes in order from `read_offset` that can be read now."""
        if self.have.is_empty() or self.have.lowest() > self.read_offset:
            return 0
        return self.have.end(0) - self.read_offset

    def read_ptr(self) -> Int:
        return self.buf.read_ptr()

    def consume(mut self, n: Int):
        """Done with the first `n` readable bytes."""
        self.buf.consume(n)
        self.have.drop_below(self.read_offset + n)
        self.read_offset += n

    def finished(self) -> Bool:
        """Every byte up to the final size has been read."""
        return self.final_size >= 0 and self.read_offset == self.final_size
