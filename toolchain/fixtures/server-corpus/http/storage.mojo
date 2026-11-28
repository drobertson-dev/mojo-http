"""Bounded reusable HTTP buffers; growth never overlaps an I/O lease."""

from std.memory import unsafe_memcpy
from std.os import abort
from net.buffer import ByteBuffer


comptime _DECIMAL_PAIRS = "00010203040506070809101112131415161718192021222324252627282930313233343536373839404142434445464748495051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899"


struct BoundedBuffer(ImplicitlyCopyable):
    var bytes: ByteBuffer
    var length: Int
    var limit: Int
    var growths: Int

    def __init__(out self, capacity: Int, initial: Int = -1):
        if capacity < 0 or initial < -1 or initial > capacity:
            abort("invalid bounded buffer capacity")
        self.bytes = ByteBuffer(capacity if initial == -1 else initial)
        self.length = 0
        self.limit = capacity
        self.growths = 0

    def clear(mut self):
        self.length = 0

    def append_raw(mut self, address: Int, count: Int) -> Bool:
        if self.bytes.busy() or count < 0 or count > self.limit - self.length:
            return False
        if count > self.bytes.size() - self.length:
            self._append_growing(address, count)
            return True
        if count:
            unsafe_memcpy(
                dest=Pointer[UInt8, MutUntrackedOrigin](
                    unsafe_from_address=self.bytes._address(self.length)
                ),
                src=Pointer[UInt8, ImmUntrackedOrigin](
                    unsafe_from_address=address
                ),
                count=count,
            )
        self.length += count
        return True

    @no_inline
    def _append_growing(mut self, address: Int, count: Int):
        # Both copies finish before replacing the old handle. This also keeps
        # self-appends valid when address points into the current allocation.
        var retained = self.bytes
        var capacity = min(
            self.limit, max(self.length + count, max(1, self.bytes.size() * 2))
        )
        var grown = ByteBuffer(capacity)
        unsafe_memcpy(
            dest=Pointer[UInt8, MutUntrackedOrigin](
                unsafe_from_address=grown._address(0)
            ),
            src=Pointer[UInt8, ImmUntrackedOrigin](
                unsafe_from_address=self.bytes._address(0)
            ),
            count=self.length,
        )
        unsafe_memcpy(
            dest=Pointer[UInt8, MutUntrackedOrigin](
                unsafe_from_address=grown._address(self.length)
            ),
            src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=address),
            count=count,
        )
        self.bytes = grown^
        self.length += count
        self.growths += 1
        # Int addresses do not carry ownership. Explicitly retain the old
        # allocation past both copies, even after replacing self.bytes.
        _ = retained^

    @no_inline
    def _byte_growing(mut self, value: Int):
        var retained = self.bytes
        var grown = ByteBuffer(min(self.limit, max(1, self.bytes.size() * 2)))
        unsafe_memcpy(
            dest=Pointer[UInt8, MutUntrackedOrigin](
                unsafe_from_address=grown._address(0)
            ),
            src=Pointer[UInt8, ImmUntrackedOrigin](
                unsafe_from_address=retained._address(0)
            ),
            count=self.length,
        )
        _ = grown.set(self.length, value)
        self.bytes = grown^
        self.length += 1
        self.growths += 1
        _ = retained^

    def append(mut self, text: StringSpan) -> Bool:
        return self.append_raw(Int(text.unsafe_ptr()), text.byte_length())

    def byte(mut self, value: Int) -> Bool:
        if (
            self.bytes.busy()
            or self.length >= self.limit
            or value < 0
            or value > 255
        ):
            return False
        if self.length == self.bytes.size():
            self._byte_growing(value)
            return True
        _ = self.bytes.set(self.length, value)
        self.length += 1
        return True

    @always_inline
    def append_int(mut self, value: Int) -> Bool:
        # Work with unsigned magnitude, including Int.MIN. A 64-bit magnitude
        # needs at most 20 digits; the 21-byte local array also has room for '-'.
        # Only the initialized suffix is copied, before the stack owner expires.
        if 0 <= value < 100:
            if value < 10:
                return self.byte(48 + value)
            return self.append_raw(Int(_DECIMAL_PAIRS.ptr()) + 2 * value, 2)
        var magnitude = UInt(value)
        if value < 0:
            magnitude = UInt(0) - magnitude
        var digits = Array[UInt8, 21](uninitialized=True)
        var dest = digits.unsafe_ptr()
        # This table has static lifetime. Each remainder is in 0...99, so both
        # table reads stay inside its 200 initialized bytes.
        var pairs = Pointer[UInt8, ImmUntrackedOrigin](
            unsafe_from_address=Int(_DECIMAL_PAIRS.ptr())
        )
        var at = 21
        while magnitude >= 100:
            var pair = Int(magnitude % 100) * 2
            magnitude //= 100
            at -= 2
            dest[unsafe_offset=at] = pairs[unsafe_offset=pair]
            dest[unsafe_offset=at + 1] = pairs[unsafe_offset=pair + 1]
        if magnitude >= 10:
            var pair = Int(magnitude) * 2
            at -= 2
            dest[unsafe_offset=at] = pairs[unsafe_offset=pair]
            dest[unsafe_offset=at + 1] = pairs[unsafe_offset=pair + 1]
        else:
            at -= 1
            dest[unsafe_offset=at] = UInt8(48 + magnitude)
        if value < 0:
            at -= 1
            dest[unsafe_offset=at] = 45
        var ok = self.append_raw(Int(dest) + at, 21 - at)
        _ = digits^
        return ok

    def number(mut self, value: Int, base: Int = 10) -> Bool:
        if value < 0 or (base != 10 and base != 16):
            return False
        var digits = Array[UInt8, 32](fill=0)
        var count = 0
        var remaining = value
        while True:
            var digit = remaining % base
            digits[count] = UInt8(48 + digit if digit < 10 else 87 + digit)
            count += 1
            remaining //= base
            if remaining == 0:
                break
        while count > 0:
            count -= 1
            if not self.byte(Int(digits[count])):
                return False
        return True
