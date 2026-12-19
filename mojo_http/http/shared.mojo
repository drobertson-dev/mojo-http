"""Shared byte blocks: an immutable buffer that several responses send from
at once (`Static`'s cache), freed when the last of them is done with it.

A block is one allocation: a reference count, the length, then the bytes.
It's counted without atomics, since a block never leaves the worker that
made it: its cache, its handlers and its HTTP/2 streams are all that
worker's. `Response.send_shared` sends from one."""

from std.memory import alloc, dealloc, Layout, ThinAllocation

comptime _HEADER = 16
"""The count and the length, an Int each."""


@always_inline
def _word(addr: Int) -> Pointer[Int, MutUntrackedOrigin]:
    return Pointer[Int, MutUntrackedOrigin](unsafe_from_address=addr)


def shared_new(n: Int) -> Int:
    """A block of `n` bytes (not yet written), with one reference: the
    caller's."""
    var b = Int(alloc(Layout[UInt8](length=_HEADER + n)).unsafe_leak())
    _word(b)[] = 1
    _word(b + 8)[] = n
    return b


@always_inline
def shared_bytes(b: Int) -> Int:
    return b + _HEADER


@always_inline
def shared_len(b: Int) -> Int:
    return _word(b + 8)[]


@always_inline
def shared_retain(b: Int):
    _word(b)[] += 1


@no_inline
def shared_release(b: Int):
    """Drop a reference; the last one frees the block.

    Not inlined, for its callers' sake. A method that changes its own struct
    and then writes through an address the compiler can't tell from that
    struct's (this count's) gets every field of the struct loaded before the
    write and stored back after it: `Static.on_response` was 147 instructions
    for 22 (bench/README.md)."""
    var refs = _word(b)[] - 1
    _word(b)[] = refs
    if refs == 0:
        var n = _word(b + 8)[]
        var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=b)
        dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[UInt8](length=_HEADER + n)))
