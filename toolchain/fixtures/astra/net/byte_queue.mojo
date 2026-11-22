# Adapted from mojo-http e3148e190811c89bab5d431c5fc279b2eb666a7d.
# Apache-2.0 WITH LLVM-exception; see licenses/mojo-http.txt.
"""A growable byte buffer with a read cursor.

Connections keep one of these for input: bytes are appended at the end
(`write_ptr`/`commit`), consumed from the front (`consume`), and the unread
tail is compacted to the start only when space runs out, so pipelined
requests and partial reads need no per-request allocation.
"""

from std.memory import (
    alloc,
    dealloc,
    Layout,
    ThinAllocation,
    unsafe_memcpy,
    unsafe_memmove,
)
from std.os import abort


struct ByteBuf(Movable):
    var _data: ThinAllocation[UInt8]
    var cap: Int
    var start: Int
    """First unread byte."""
    var end: Int
    """One past the last written byte."""

    def __init__(out self, capacity: Int = 4096):
        var cap = capacity if capacity > 0 else 64
        self._data = alloc(Layout[UInt8](count=cap)).into_thin()
        self.cap = cap
        self.start = 0
        self.end = 0

    def __deinit__(deinit self):
        dealloc(self._data^.unsafe_with_layout(Layout[UInt8](count=self.cap)))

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
        if n < 0 or n > self.writable():
            abort("QUIC buffer commit out of bounds")
        self.end += n

    @always_inline
    def consume(mut self, n: Int):
        if n < 0 or n > self.readable():
            abort("QUIC buffer consume out of bounds")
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
                dest=Pointer[UInt8, MutUntrackedOrigin](
                    unsafe_from_address=base
                ),
                src=Pointer[UInt8, ImmUntrackedOrigin](
                    unsafe_from_address=base + self.start
                ),
                count=n,
            )
        self.start = 0
        self.end = n

    @always_inline
    def reserve(mut self, n: Int):
        """Ensure at least `n` writable bytes (compacting, then growing)."""
        if n < 0 or n > (1 << 30) - self.readable():
            abort("QUIC buffer capacity overflow")
        if self.writable() >= n:
            return
        self._make_room(n)

    @no_inline
    def _make_room(mut self, n: Int):
        self.compact()
        if self.writable() >= n:
            return
        var need = self.end + n
        var new_cap = self.cap * 2
        while new_cap < need:
            new_cap *= 2
        var nd = alloc(Layout[UInt8](count=new_cap)).into_thin()
        if self.end > 0:
            unsafe_memcpy(
                dest=nd.unsafe_ptr(),
                src=self._data.unsafe_ptr(),
                count=self.end,
            )
        var old = self._data^
        dealloc(old^.unsafe_with_layout(Layout[UInt8](count=self.cap)))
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
        """Decimal ASCII."""
        # Byte values are literal: `ord` on a literal isn't folded on the
        # release compiler (see `parser.byte`), and this runs per response.
        if v == 0:
            self.append_byte(0x30)  # "0"
            return
        var x = v
        if x < 0:
            self.append_byte(0x2D)  # "-"
            x = -x
        var digits = Array[UInt8, 20](fill=0)
        var n = 0
        while x > 0:
            digits[n] = UInt8(0x30 + x % 10)
            x //= 10
            n += 1
        self.reserve(n)
        while n > 0:
            n -= 1
            self._data.unsafe_ptr()[unsafe_offset=self.end] = digits[n]
            self.end += 1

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
            digits[n] = UInt8(0x30 + d) if d < 10 else UInt8(
                0x61 + d - 10
            )  # 0-9, a-f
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
