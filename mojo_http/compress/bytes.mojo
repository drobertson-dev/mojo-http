"""Byte access by address for the coders (ARM64 and x86-64 are
little-endian, as the multi-byte loads assume). The loads copy into a
local through a tracked pointer to it, as epoll.mojo's do: through an
address cast to Int, the compiler wouldn't count the copy as a use of the
local (runtime finding R3)."""

from std.memory import unsafe_memcpy


@always_inline
def byte_at(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


@always_inline
def set_byte(addr: Int, v: Int):
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=addr)[] = UInt8(v & 0xFF)


@always_inline
def load64(addr: Int) -> UInt64:
    """The eight bytes at `addr` (any alignment), first byte lowest."""
    var w = UInt64(0)
    unsafe_memcpy(
        dest=Pointer(to=w).unsafe_origin_cast[MutUntrackedOrigin]().unsafe_bitcast[UInt8](),
        src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
        count=8,
    )
    return w


@always_inline
def load32(addr: Int) -> UInt32:
    """The four bytes at `addr` (any alignment), first byte lowest."""
    var w = UInt32(0)
    unsafe_memcpy(
        dest=Pointer(to=w).unsafe_origin_cast[MutUntrackedOrigin]().unsafe_bitcast[UInt8](),
        src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
        count=4,
    )
    return w


@always_inline
def store64(addr: Int, v: UInt64):
    """Write `v` at `addr` (any alignment), lowest byte first."""
    var w = v
    unsafe_memcpy(
        dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=addr),
        src=Pointer(to=w).unsafe_bitcast[UInt8](),
        count=8,
    )


@always_inline
def store32(addr: Int, v: UInt32):
    """Write `v` at `addr` (any alignment), lowest byte first."""
    var w = v
    unsafe_memcpy(
        dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=addr),
        src=Pointer(to=w).unsafe_bitcast[UInt8](),
        count=4,
    )
