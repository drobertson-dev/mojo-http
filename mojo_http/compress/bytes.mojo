"""Byte access by address for the coders (ARM64 and x86-64 are
little-endian, as the multi-byte loads assume). The loads copy into a
local through a tracked pointer to it, as epoll.mojo's do: through an
address cast to Int, the compiler wouldn't count the copy as a use of the
local (runtime finding R3)."""

from std.memory import unsafe_memcpy


@always_inline
def _at(addr: Int) -> Pointer[UInt8, MutUntrackedOrigin]:
    """`addr` as a pointer, without the test for 0 that
    `Pointer(unsafe_from_address=)` makes (Mojo 1.3). These helpers run once
    for every byte or word a coder reads and writes, always at an address
    inside a buffer its caller holds, and the test was 9% of the
    instructions of a compressed response. The address is read back as a
    pointer, which is what the standard library does after its test."""
    var a = addr
    return Pointer(to=a).unsafe_bitcast[Pointer[UInt8, MutUntrackedOrigin]]()[]


@always_inline
def byte_at(addr: Int) -> Int:
    return Int(_at(addr)[])


@always_inline
def load64(addr: Int) -> UInt64:
    """The eight bytes at `addr` (any alignment), first byte lowest."""
    var w = UInt64(0)
    unsafe_memcpy(
        dest=Pointer(to=w).unsafe_origin_cast[MutUntrackedOrigin]().unsafe_bitcast[UInt8](),
        src=_at(addr),
        count=8,
    )
    return w


@always_inline
def load32(addr: Int) -> UInt32:
    """The four bytes at `addr` (any alignment), first byte lowest."""
    var w = UInt32(0)
    unsafe_memcpy(
        dest=Pointer(to=w).unsafe_origin_cast[MutUntrackedOrigin]().unsafe_bitcast[UInt8](),
        src=_at(addr),
        count=4,
    )
    return w


@always_inline
def store64(addr: Int, v: UInt64):
    """Write `v` at `addr` (any alignment), lowest byte first."""
    var w = v
    unsafe_memcpy(
        dest=_at(addr),
        src=Pointer(to=w).unsafe_bitcast[UInt8](),
        count=8,
    )


@always_inline
def store32(addr: Int, v: UInt32):
    """Write `v` at `addr` (any alignment), lowest byte first."""
    var w = v
    unsafe_memcpy(
        dest=_at(addr),
        src=Pointer(to=w).unsafe_bitcast[UInt8](),
        count=4,
    )
