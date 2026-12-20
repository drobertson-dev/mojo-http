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
from std.builtin.globals import global_constant
from std.ffi import c_int, external_call
from std.memory import alloc, dealloc, Layout, ThinAllocation, unsafe_memcpy, unsafe_memmove
from std.os import abort


@always_inline
def copy_bytes(dest: Int, src: Int, n: Int):
    """`n` bytes from `src` to `dest`; the two don't overlap.

    Use this, not `unsafe_memcpy`, for any length that isn't a small
    constant. The standard one copies 32 bytes a step and then finishes a
    byte at a time, so 26 bytes are 26 trips round a loop and every longer
    copy ends with up to 31 (bench/README.md, "Copies"). Here 16 bytes or
    fewer are two moves in place and anything longer is the C library's,
    which the compiler also knows: a length fixed at compile time becomes
    plain moves with no call."""
    if n <= 16:
        unsafe_memcpy(
            dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dest),
            src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=src),
            count=n,
        )
    else:
        _ = external_call["memcpy", Pointer[UInt8, MutUntrackedOrigin]](
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dest),
            Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=src),
            n,
        )


@always_inline
def _ends_equal[width: Int](x: Pointer[UInt8, ...], y: Pointer[UInt8, ...], n: Int) -> Bool:
    """The first and last `width` bytes cover n, possibly overlapping."""
    var a = x.unsafe_load[width=width]().join(x.unsafe_load[width=width](n - width))
    var b = y.unsafe_load[width=width]().join(y.unsafe_load[width=width](n - width))
    return a == b


@always_inline
def bytes_equal(a: Int, b: Int, n: Int) -> Bool:
    """Whether the `n` bytes at `a` and `b` are the same: up to 16 compared
    in place, longer ones by the C library's `memcmp`. Not in constant time:
    never for a secret (`same_bytes` in middleware/digest.mojo is)."""
    if n > 16:
        return external_call["memcmp", c_int](a, b, n) == 0
    if n <= 0:
        return True
    var x = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=a)
    var y = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b)
    if n >= 8:
        return _ends_equal[8](x, y, n)
    if n >= 4:
        return _ends_equal[4](x, y, n)
    if n >= 2:
        return _ends_equal[2](x, y, n)
    return x[] == y[]


comptime _PAIRS = "00010203040506070809101112131415161718192021222324252627282930313233343536373839404142434445464748495051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899"
"""Every two-digit number's digits, for `append_int`."""


@always_inline
def _put_pair(at: MutPointer[UInt8, ...], r: Int):
    """The two digits of `r` (0-99) at `at`, even at an odd byte offset."""
    at.unsafe_store(_PAIRS.ptr().unsafe_load[width=2](2 * r))


comptime _INT_ROOM = 20
"""The most bytes an Int's decimal takes: Int.min's sign and 19 digits."""


@always_inline
def _leading(q: MutPointer[UInt8, ...], v: UInt32) -> Int:
    """One to four digits, without leading zeroes."""
    if v < 100:
        if v < 10:
            q[] = UInt8(0x30 + v)
            return 1
        _put_pair(q, Int(v))
        return 2
    var hi = Int(v // 100)
    var lo = Int(v % 100)
    if hi < 10:
        q[] = UInt8(0x30 + hi)
        _put_pair(q.unsafe_offset(1), lo)
        return 3
    _put_pair(q, hi)
    _put_pair(q.unsafe_offset(2), lo)
    return 4


@always_inline
def _groups[left: Int](at: MutPointer[UInt8, ...], x: UInt64) -> Int:
    """At most `left` groups of four digits. Only the leading group is
    variable in length. For the rest, two digit pairs regardless of value."""
    comptime if left > 1:
        if x >= 10000:
            var low = UInt32(x % 10000)
            var n = _groups[left - 1](at, x // 10000)
            _put_pair(at.unsafe_offset(n), Int(low // 100))
            _put_pair(at.unsafe_offset(n + 2), Int(low % 100))
            return n + 4
    return _leading(at, UInt32(x))


@no_inline
def _write_int(at: MutPointer[UInt8, ...], v: Int) -> Int:
    """A signed decimal, including Int.min. At most _INT_ROOM bytes."""
    var x = UInt64(v)
    var sign = 0
    if v < 0:
        at[] = 0x2D
        sign = 1
        x = UInt64(0) - x
    return sign + _groups[5](at.unsafe_offset(sign), x)


def _make_triples() -> Array[SIMD[DType.uint8, 4], 1000]:
    """A word per leading group of up to three digits. The last byte
    gives the length and lies outside the digits we commit."""
    var table = Array[SIMD[DType.uint8, 4], 1000](fill=0)
    for i in range(1000):
        var h = UInt8(48 + i // 100)
        var t = UInt8(48 + (i // 10) % 10)
        var u = UInt8(48 + i % 10)
        if i < 10:
            table[i] = SIMD[DType.uint8, 4](u, 0, 0, 1)
        elif i < 100:
            table[i] = SIMD[DType.uint8, 4](t, u, 0, 2)
        else:
            table[i] = SIMD[DType.uint8, 4](h, t, u, 3)
    return table^


comptime _TRIPLES = _make_triples()


@always_inline
def _first_three(at: MutPointer[UInt8, ...], v: UInt32) -> Int:
    """Write 0..999 into four writable bytes, using one packed load."""
    ref table = global_constant[_TRIPLES]()
    var packed = table.unsafe_ptr()[unsafe_offset=Int(v)]
    at.unsafe_store(packed)
    return Int(packed[3])


@always_inline
def _decimal(at: MutPointer[UInt8, ...], v: Int) -> Int:
    """Requires four writable bytes for 0..9999, otherwise _INT_ROOM."""
    if UInt64(v) < 1000:
        return _first_three(at, UInt32(v))
    if UInt64(v) < 100000:
        # The pair overwrites the uncommitted bytes of the leading
        # group. For 1000..9999 it ends exactly at the fourth byte.
        var low = UInt32(v) % 100
        var n = _first_three(at, UInt32(v) // 100)
        _put_pair(at.unsafe_offset(n), Int(low))
        return n + 2
    return _write_int(at, v)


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
            self._data = alloc(Layout[UInt8](length=capacity)).into_thin()
        else:
            self._data = ThinAllocation(unsafe_owned_ptr=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=_NO_STORAGE))
        self.cap = max(capacity, 0)
        self.start = 0
        self.end = 0

    def __deinit__(deinit self):
        if self.cap > 0:
            dealloc(self._data^.unsafe_with_layout(Layout[UInt8](length=self.cap)))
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
    def unsafe_tail(mut self) -> type_of(self._data.unsafe_ptr()):
        """Start of the writable bytes. Reserve before borrowing, commit
        afterwards. Only valid until the buffer is changed."""
        return self._data.unsafe_ptr().unsafe_offset(self.end)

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
        var nd = alloc(Layout[UInt8](length=new_cap)).into_thin()
        if self.end > 0:
            copy_bytes(Int(nd.unsafe_ptr()), Int(self._data.unsafe_ptr()), self.end)
        var old = self._data^
        if self.cap > 0:
            dealloc(old^.unsafe_with_layout(Layout[UInt8](length=self.cap)))
        else:
            _ = old^.unsafe_leak()
        self._data = nd^
        self.cap = new_cap

    @always_inline
    def _moved(self, src: Int, n: Int, was_first: Int, was_live: Int) -> Int:
        """Where the `n` bytes that were at `src` are, after `_make_room`.
        Making room moves this buffer's unread bytes (to its front, or to
        new storage, the old being freed): a source that was some of those
        bytes (they began at `was_first`, `was_live` of them) moved with
        them. Any other source is where it was."""
        if src >= was_first and src + n <= was_first + was_live:
            return self.read_ptr() + (src - was_first)
        return src

    @always_inline
    def append(mut self, src: Int, n: Int):
        """`n` bytes at `src`, which may be bytes of this buffer."""
        # Inlined, so the copy of a literal (most of a response head) has a
        # constant length and compiles to plain moves.
        if n <= 0:
            return
        if self.writable() < n:
            self._append_making_room(src, n)
            return
        copy_bytes(Int(self._data.unsafe_ptr()) + self.end, src, n)
        self.end += n

    @no_inline
    def _append_making_room(mut self, src: Int, n: Int):
        var first = self.read_ptr()
        var live = self.readable()
        self._make_room(n)
        copy_bytes(self.write_ptr(), self._moved(src, n, first, live), n)
        self.end += n

    @always_inline
    def append_str(mut self, s: StringSpan):
        # Inlined for the same reason as `append`: most callers pass a literal.
        self.append(Int(s.unsafe_ptr()), s.byte_length())

    @always_inline
    def append_field(mut self, name: Int, name_len: Int, value: Int, value_len: Int):
        """A field's line, `name: value` and its CRLF, with room found once.
        The name and the value may be bytes of this buffer."""
        if self.writable() < name_len + value_len + 4:
            self._append_field_making_room(name, name_len, value, value_len)
            return
        self._put_field(name, name_len, value, value_len)

    @no_inline
    def _append_field_making_room(mut self, name: Int, name_len: Int, value: Int, value_len: Int):
        var first = self.read_ptr()
        var live = self.readable()
        self._make_room(name_len + value_len + 4)
        self._put_field(
            self._moved(name, name_len, first, live), name_len, self._moved(value, value_len, first, live), value_len
        )

    @always_inline
    def _put_field(mut self, name: Int, name_len: Int, value: Int, value_len: Int):
        """The field's line at the end, where there is room for it."""
        var at = Int(self._data.unsafe_ptr()) + self.end
        copy_bytes(at, name, name_len)
        at += name_len
        var sep = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=at)
        sep[unsafe_offset=0] = UInt8(58)
        sep[unsafe_offset=1] = UInt8(32)
        copy_bytes(at + 2, value, value_len)
        var crlf = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=at + 2 + value_len)
        crlf[unsafe_offset=0] = UInt8(13)
        crlf[unsafe_offset=1] = UInt8(10)
        self.end += name_len + value_len + 4

    @always_inline
    def append_byte(mut self, b: UInt8):
        self.reserve(1)
        self._data.unsafe_ptr()[unsafe_offset=self.end] = b
        self.end += 1

    @always_inline
    def append_int(mut self, v: Int):
        """Append a decimal integer. Up to five digits use a packed
        group of one to three digits and at most one trailing pair.
        Negative and longer values go through `_write_int`."""
        self.reserve(_INT_ROOM if v < 0 or v > 9999 else 4)
        var n = _decimal(self.unsafe_tail(), v)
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
comptime _CLASS_REACH = 3
"""How many sizes up `take` looks before allocating. A buffer that grew while
it was used comes back at its new size, and the next request asks for the small
one again: without this, each would allocate and grow all over, for every
response larger than what it starts with. Three, so a 4 KiB need may take up to
32 KiB, of which it touches only the start; not further, so small needs don't
use up the large buffers a large batch wants."""
comptime _LARGE_CLASS = 8
"""Sizes from here (64 KiB) count against the large budget."""
comptime _SET = 3
"""The buffers in a set (`BufPool.give_set`)."""
comptime _SET_MAX = 64
"""Sets a worker keeps: one is in use at a time unless responses wait unfinished."""
comptime _SET_BYTES = 16 * 1024
"""The most a set's buffers hold between them (larger ones go back singly, by size)."""
comptime _POOL_COUNT = 4096
"""Buffers a worker keeps of a size, at most. It's this many only if that many
were in use at once; below it, a worker with thousands of requests waiting on
handlers isn't allocating and freeing per request."""
comptime FIELDS_CAPACITY = 4 * 16
"""What a list of a request head's fields starts with: four numbers a field
(`RequestHead.headers`), sixteen fields."""
comptime _FIELD_LISTS = 1024
"""Such lists a worker keeps for the next heads, at most (half a megabyte)."""
comptime _POOL_BYTES = 8 * 1024 * 1024
"""The capacity a worker keeps of the smaller sizes in all, and of the larger
ones in all. Separate, so a burst of large buffers can't leave small ones with
nowhere to go."""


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
    var small_bytes: Int
    var large_bytes: Int
    var sets: List[ByteBuf]
    """The buffers of connections gone quiet, _SET to a set (`give_set`), `nsets`
    of them: the next request takes a set whole."""
    var nsets: Int
    var fields: List[List[Int]]
    """Lists for a request head's fields (`RequestHead.headers`), left by
    connections gone quiet: the next head parsed takes one (`take_fields`)."""

    def __init__(out self):
        self.fields = List[List[Int]]()
        self.free = List[List[ByteBuf]](capacity=_CLASSES)
        for _ in range(_CLASSES):
            self.free.append(List[ByteBuf]())
        self.small_bytes = 0
        self.large_bytes = 0
        self.sets = List[ByteBuf](capacity=_SET * _SET_MAX)
        for _ in range(_SET * _SET_MAX):
            self.sets.append(ByteBuf(0))
        self.nsets = 0

    @always_inline
    @always_inline
    def take_fields(mut self, mut fields: List[Int]):
        """Give `fields` a list a connection left, if it has no storage and one is
        here. Without one it stays as it is, and whoever fills it allocates."""
        if fields.capacity() == 0 and len(self.fields) > 0:
            fields = self.fields.pop()

    @always_inline
    def give_fields(mut self, mut fields: List[Int]):
        """Take `fields`' storage back: it has none afterwards. One that grew past
        the usual size goes to the allocator, as does one more than `_FIELD_LISTS`."""
        if fields.capacity() == 0:
            return
        var spare = List[Int]()
        swap(fields, spare)
        if spare.capacity() == FIELDS_CAPACITY and len(self.fields) < _FIELD_LISTS:
            spare.clear()
            self.fields.append(spare^)

    def take(mut self, mut buf: ByteBuf, n: Int, reach: Int = _CLASS_REACH):
        """Give `buf` storage if it has none: at least `n` bytes, empty, from at most
        `reach` sizes up. A need that's known exactly (input sized to what arrived) asks
        for no reach: else, while larger buffers sit in the pool, its own size is never
        kept and it always takes one of those."""
        if buf.cap > 0:
            return
        var c = _class_for(n)
        if c < 0:
            buf = ByteBuf(n)
            return
        var k = c
        var last = min(c + reach, _CLASSES - 1)
        while k <= last:
            if len(self.free[k]) > 0:
                var b = self.free[k].pop()
                self._count(k, -b.cap)
                swap(buf, b)
                return
            k += 1
        buf = ByteBuf(1 << (c + _CLASS_MIN))

    def reserve(mut self, mut buf: ByteBuf, n: Int):
        """Room for `n` more bytes, preserving unread bytes as ByteBuf.reserve does.
        A larger buffer can come from the pool, and the next read can use
        the smaller one we give back. Outside the pool, keep the buffer's
        ordinary growth policy."""
        if buf.writable() >= n:
            return
        if buf.cap == 0:
            self.take(buf, n, reach=0)
            return
        var live = buf.readable()
        var need = live + n
        if need <= buf.cap or _class_for(need) < 0:
            buf.reserve(n)
            return
        var larger = ByteBuf(0)
        self.take(larger, need, reach=0)
        if live:
            larger.append(buf.read_ptr(), live)
        self.give(buf)
        swap(buf, larger)

    @always_inline
    def give_set(mut self, mut a: ByteBuf, mut b: ByteBuf, mut c: ByteBuf) -> Bool:
        """Take three buffers back together, dropping what's in them (they have
        none afterwards), for `take_set` to hand out together. A response uses
        three (its fields, its body, the output), and borrowed and returned one
        by one through the size lists they were most of the 500 instructions in
        5,400 that a small request spent on buffers; as a set they are one push
        and one pop. Last in, first out: the set the last response warmed is the
        next one's. False, and nothing taken, with _SET_MAX sets held or more
        than _SET_BYTES in these three (give those singly)."""
        if self.nsets == _SET_MAX or a.cap + b.cap + c.cap > _SET_BYTES:
            return False
        var at = self.sets.unsafe_ptr().unsafe_offset(_SET * self.nsets)
        a.clear()
        b.clear()
        c.clear()
        swap(at[unsafe_offset=0], a)
        swap(at[unsafe_offset=1], b)
        swap(at[unsafe_offset=2], c)
        self.nsets += 1
        return True

    @always_inline
    def take_set(mut self, mut a: ByteBuf, mut b: ByteBuf, mut c: ByteBuf) -> Bool:
        """The last set given, into three buffers that hold nothing; False with
        none (take them singly, as each is needed)."""
        if self.nsets == 0:
            return False
        self.nsets -= 1
        var at = self.sets.unsafe_ptr().unsafe_offset(_SET * self.nsets)
        swap(at[unsafe_offset=0], a)
        swap(at[unsafe_offset=1], b)
        swap(at[unsafe_offset=2], c)
        return True

    @always_inline
    def _count(mut self, k: Int, bytes: Int):
        if k >= _LARGE_CLASS:
            self.large_bytes += bytes
        else:
            self.small_bytes += bytes

    @always_inline
    def give(mut self, mut buf: ByteBuf):
        """Take `buf`'s storage back, dropping what's in it: `buf` has none
        afterwards."""
        if buf.cap == 0:
            return
        var b = ByteBuf(0)
        swap(buf, b)
        # The size it fills: one that grew by doubling is exactly a power of
        # two; anything else counts as the size below.
        var k = max(bit_width(b.cap) - 1, _CLASS_MIN) - _CLASS_MIN
        if b.cap < (1 << _CLASS_MIN) or k >= _CLASSES or len(self.free[k]) >= _POOL_COUNT:
            return
        var held = self.large_bytes if k >= _LARGE_CLASS else self.small_bytes
        if held + b.cap > _POOL_BYTES:
            return
        self._count(k, b.cap)
        b.clear()
        self.free[k].append(b^)
