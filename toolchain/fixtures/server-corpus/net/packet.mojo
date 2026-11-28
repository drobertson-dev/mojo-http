"""Bounded owned bytes for protocol records, with sticky builder failure.

Raw addresses borrow the current allocation. Retain this owner through their
last use and never retain an address across reserve/append, which can compact
or grow storage. The protocol driver owns the buffer exclusively.
"""

from std.memory import unsafe_memcpy, unsafe_memmove
from net.buffer import ByteBuffer


struct Packet(Movable):
    var storage: ByteBuffer
    var pos: Int
    var end: Int
    var limit: Int
    var failed: Bool

    def __init__(out self, initial: Int = 1024, limit: Int = 65536):
        self.storage = ByteBuffer(max(0, min(initial, limit)))
        self.pos = 0
        self.end = 0
        self.limit = max(0, limit)
        self.failed = initial < 0 or limit < 0

    def readable(self) -> Int:
        return self.end - self.pos

    def writable(self) -> Int:
        return self.storage.size() - self.end

    def ptr(self) -> Int:
        return self.storage._address(0)

    def read_ptr(self) -> Int:
        return self.storage._address(self.pos)

    def write_ptr(self) -> Int:
        return self.storage._address(self.end)

    def clear(mut self):
        self.pos = 0
        self.end = 0

    def reserve(mut self, extra: Int) -> Bool:
        if self.failed or extra < 0 or extra > self.limit - self.readable():
            self.failed = True
            return False
        if extra <= self.writable():
            return True
        var used = self.readable()
        var needed = used + extra
        if needed <= self.storage.size():
            # Compaction overlaps within the retained allocation.
            if used:
                unsafe_memmove(
                    dest=Pointer[UInt8, MutUntrackedOrigin](
                        unsafe_from_address=self.ptr()
                    ),
                    src=Pointer[UInt8, ImmUntrackedOrigin](
                        unsafe_from_address=self.read_ptr()
                    ),
                    count=used,
                )
        else:
            var next = ByteBuffer(
                min(self.limit, max(needed, max(16, self.storage.size() * 2)))
            )
            # Raw pointers do not retain the old allocation during replacement.
            var previous = self.storage
            if used:
                unsafe_memcpy(
                    dest=next._storage[].bytes,
                    src=previous._storage[].bytes.unsafe_offset(self.pos),
                    count=used,
                )
            self.storage = next^
            _ = previous^
        self.pos = 0
        self.end = used
        return True

    def append(mut self, address: Int, count: Int):
        if count == 0:
            return
        # Protocol builders append from other retained owners. Reject aliasing
        # this allocation before reserve can compact or replace it.
        if (
            count < 0
            or address == 0
            or (self.ptr() <= address < self.ptr() + self.storage.size())
        ):
            self.failed = True
            return
        if self.reserve(count):
            var src = Pointer[UInt8, ImmUntrackedOrigin](
                unsafe_from_address=address
            )
            unsafe_memcpy(
                dest=self.storage._storage[].bytes.unsafe_offset(self.end),
                src=src,
                count=count,
            )
            self.end += count

    def append_byte(mut self, value: UInt8):
        if self.reserve(1):
            self.storage._storage[].bytes[unsafe_offset=self.end] = value
            self.end += 1

    def append_str(mut self, text: StringSpan):
        self.append(Int(text.unsafe_ptr()), text.byte_length())

    def commit(mut self, count: Int):
        if count < 0 or count > self.writable():
            self.failed = True
            return
        self.end += count

    def consume(mut self, count: Int):
        if count < 0 or count > self.readable():
            self.failed = True
            return
        self.pos += count
        if self.pos == self.end:
            self.clear()
