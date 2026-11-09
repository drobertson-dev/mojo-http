"""A growable byte buffer with a read cursor.

Connections keep one of these for input: bytes are appended at the end
(`write_ptr`/`commit`), consumed from the front (`consume`), and the unread
tail is compacted to the start only when space runs out, so pipelined
requests and partial reads need no per-request allocation.

A connection holds its buffers only while it has bytes in them. Between
requests it gives them back to its worker's `BufPool`, so a thousand idle
connections cost no buffers at all, and a busy worker reuses the same few,
still in cache, whichever connection is being served.
"""

from std.bit import bit_width
from std.memory import alloc, dealloc, Layout, ThinAllocation, unsafe_memcpy, unsafe_memmove
from std.os import abort


comptime _PAIRS = "00010203040506070809101112131415161718192021222324252627282930313233343536373839404142434445464748495051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899"
"""Every two-digit number's digits, for `append_int`."""


@always_inline
def _put_pair(at: Int, r: Int):
    """The two digits of `r` (0-99) at `at`."""
    var src = Int(_PAIRS.ptr()) + 2 * r
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=at)[] = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=src)[]
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=at + 1)[] = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=src + 1)[]


@always_inline
def _digits(x: UInt64) -> Int:
    """How many decimal digits `x` has (at least 1)."""
    var n = 1
    var y = x
    while y >= 10000:
        y //= 10000
        n += 4
    if y >= 1000:
        return n + 3
    if y >= 100:
        return n + 2
    if y >= 10:
        return n + 1
    return n


comptime _NO_STORAGE = 1
"""The address a buffer with no storage holds (a `Pointer` can't be null):
with no bytes and no room, nothing ever reads, writes or frees it."""


struct ByteBuf(Movable):
    """`ByteBuf(0)` has no storage: nothing to read, no room to write, and
    `reserve` (or `BufPool.take`) gives it some."""

    var _data: ThinAllocation[UInt8]
    var cap: Int
    var start: Int
    """First unread byte."""
    var end: Int
    """One past the last written byte."""

    def __init__(out self, capacity: Int = 4096):
        if capacity > 0:
            self._data = alloc(Layout[UInt8](count=capacity)).into_thin()
        else:
            self._data = ThinAllocation(unsafe_owned_ptr=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=_NO_STORAGE))
        self.cap = max(capacity, 0)
        self.start = 0
        self.end = 0

    def __deinit__(deinit self):
        if self.cap > 0:
            dealloc(self._data^.unsafe_with_layout(Layout[UInt8](count=self.cap)))
        else:
            _ = self._data^.unsafe_leak()

    @always_inline
    def ptr(self) -> Int:
        """Address of the buffer (byte 0, not the read cursor)."""
        return Int(self._data.unsafe_ptr())

    @always_inline
    def readable(self) -> Int:
        return self.end - self.start

    @always_inline
    def read_ptr(self) -> Int:
        return self.ptr() + self.start

    @always_inline
    def write_ptr(self) -> Int:
        return self.ptr() + self.end

    @always_inline
    def writable(self) -> Int:
        return self.cap - self.end

    @always_inline
    def commit(mut self, n: Int):
        """`n` bytes were written at `write_ptr()`."""
        self.end += n

    @always_inline
    def consume(mut self, n: Int):
        self.start += n
        if self.start == self.end:
            self.start = 0
            self.end = 0

    def clear(mut self):
        self.start = 0
        self.end = 0

    def compact(mut self):
        """Move unread bytes to the front."""
        if self.start == 0:
            return
        var n = self.end - self.start
        if n > 0:
            # Overlapping move within one allocation: address-derived
            # pointers opt out of the origin-based aliasing check.
            var base = self.ptr()
            unsafe_memmove(
                dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=base),
                src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=base + self.start),
                count=n,
            )
        self.start = 0
        self.end = n

    @always_inline
    def reserve(mut self, n: Int):
        """Ensure at least `n` writable bytes (compacting, then growing)."""
        if self.writable() >= n:
            return
        self._make_room(n)

    @no_inline
    def _make_room(mut self, n: Int):
        self.compact()
        if self.writable() >= n:
            return
        var need = self.end + n
        var new_cap = max(self.cap * 2, 64)
        while new_cap < need:
            new_cap *= 2
        var nd = alloc(Layout[UInt8](count=new_cap)).into_thin()
        if self.end > 0:
            unsafe_memcpy(dest=nd.unsafe_ptr(), src=self._data.unsafe_ptr(), count=self.end)
        var old = self._data^
        if self.cap > 0:
            dealloc(old^.unsafe_with_layout(Layout[UInt8](count=self.cap)))
        else:
            _ = old^.unsafe_leak()
        self._data = nd^
        self.cap = new_cap

    @always_inline
    def append(mut self, src: Int, n: Int):
        # Inlined, so the copy of a literal (most of a response head) has a
        # constant length and compiles to plain moves.
        if n <= 0:
            return
        self.reserve(n)
        unsafe_memcpy(
            dest=self._data.unsafe_ptr().unsafe_offset(self.end),
            src=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=src),
            count=n,
        )
        self.end += n

    def append_str(mut self, s: StringSpan):
        self.append(Int(s.unsafe_ptr()), s.byte_length())

    def append_byte(mut self, b: UInt8):
        self.reserve(1)
        self._data.unsafe_ptr()[unsafe_offset=self.end] = b
        self.end += 1

    def append_int(mut self, v: Int):
        """Decimal ASCII: the digits counted first, then written in place
        from the end two at a time (unsigned: division by a constant is a
        multiply)."""
        # Byte values are literal: `ord` on a literal isn't folded on the
        # release compiler (see `parser.byte`), and this runs per response.
        var x: UInt64
        if v < 0:
            self.append_byte(0x2D)  # "-"
            x = UInt64(0) - UInt64(v)  # the magnitude, Int.MIN included
        else:
            x = UInt64(v)
        var n = _digits(x)
        self.reserve(n)
        var q = Int(self._data.unsafe_ptr()) + self.end + n
        while x >= 100:
            var r = x % 100
            x //= 100
            q -= 2
            _put_pair(q, Int(r))
        if x >= 10:
            q -= 2
            _put_pair(q, Int(x))
        else:
            q -= 1
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=q)[] = UInt8(0x30 + Int(x))
        self.end += n

    def append_hex(mut self, v: Int):
        """Lowercase hexadecimal ASCII (chunk sizes)."""
        if v == 0:
            self.append_byte(0x30)  # "0"
            return
        var digits = Array[UInt8, 16](fill=0)
        var n = 0
        var x = v
        while x > 0:
            var d = x & 0xF
            digits[n] = UInt8(0x30 + d) if d < 10 else UInt8(0x61 + d - 10)  # 0-9, a-f
            x >>= 4
            n += 1
        self.reserve(n)
        while n > 0:
            n -= 1
            self._data.unsafe_ptr()[unsafe_offset=self.end] = digits[n]
            self.end += 1

    def to_string(self) -> String:
        """Copy of the unread bytes (for tests and diagnostics)."""
        return String(
            unsafe_from_utf8=Span(
                unsafe_ptr=self._data.unsafe_ptr().unsafe_offset(self.start),
                length=self.end - self.start,
            )
        )


comptime _CLASS_MIN = 8
"""The smallest class holds 2^8 = 256 bytes: a response's head, a small send.
Buffers on 4 KiB boundaries all begin in the same cache sets, so a thousand small
sends in flight in those would evict each other; these stay close together."""
comptime _CLASSES = 11
"""So the largest holds 256 KiB, the send queue's limit. Past it a buffer goes
back to the allocator."""
comptime _POOL_COUNT = 4096
"""Buffers a worker keeps of a size, at most. It's this many only if that many
were in use at once; below it, a worker with thousands of requests waiting on
handlers isn't allocating and freeing per request."""
comptime _POOL_BYTES = 8 * 1024 * 1024
"""And their capacity at most. A large buffer in the pool has usually been
reused only from its start, so most of it stays untouched."""


@always_inline
def _class_for(n: Int) -> Int:
    """The class whose buffers hold at least `n` bytes, or -1 if none does."""
    var c = max(bit_width(n - 1), _CLASS_MIN) - _CLASS_MIN
    return c if c < _CLASSES else -1


struct BufPool(Movable):
    """The buffers a worker's connections borrow while they have bytes to
    hold, kept by size (powers of two). Each size is last in, first out, so the
    next request reuses what the last one warmed. One worker's, so no locks.
    Keeping sizes apart means a small need never takes a large buffer while a
    large need grows another."""

    var free: List[List[ByteBuf]]

    def __init__(out self):
        self.free = List[List[ByteBuf]](capacity=_CLASSES)
        for _ in range(_CLASSES):
            self.free.append(List[ByteBuf]())

    @always_inline
    def take(mut self, mut buf: ByteBuf, n: Int):
        """Give `buf` storage if it has none: at least `n` bytes, empty."""
        if buf.cap > 0:
            return
        var c = _class_for(n)
        if c >= 0 and len(self.free[c]) > 0:
            var b = self.free[c].pop()
            swap(buf, b)
        else:
            buf = ByteBuf(1 << (c + _CLASS_MIN) if c >= 0 else n)

    @always_inline
    def give(mut self, mut buf: ByteBuf):
        """Take `buf`'s storage back, dropping what's in it: `buf` has none
        afterwards."""
        if buf.cap == 0:
            return
        var b = ByteBuf(0)
        swap(buf, b)
        # The class it fills: one that grew by doubling is exactly a power of
        # two; anything else counts as the size below.
        var c = max(bit_width(b.cap) - 1, _CLASS_MIN) - _CLASS_MIN
        if b.cap >= (1 << _CLASS_MIN) and c < _CLASSES:
            var held = len(self.free[c])
            if held < _POOL_COUNT and (held + 1) << (c + _CLASS_MIN) <= _POOL_BYTES:
                b.clear()
                self.free[c].append(b^)
