# EXPECT: no build (the compiler stops in the coroutine lowering)
# FIXED: try: await, then a call that may raise (expect 2): result 2 resumes 1
# LEVELS: -O0 -O1 -O3
# A child that is awaited by name and not inlined, and that always suspends
# before it returns, starts in a "hot ramp": a copy of what it does before
# its first suspension. Here the `try` awaits first and only then calls
# something that may raise, so nothing reaches the `except` clause before
# the suspension, and the ramp's copy of the `try` was left with regions
# that held no block. The lowering then read their first block ("DenseMap::at
# failed due to a missing key" at every level). The toolchain's patch 0050
# gives each such region its block.

from std.memory.alloc import alloc, dealloc, Layout

from _common import Park, Slot
from _drive import drive


@no_inline
def may(x: Int) raises -> Int:
    if x == 12345:
        raise Error("boom")
    return x + 1


@no_inline
__async def child(s: Slot, n: Int) -> Int:
    var acc = n
    try:
        __await Park(s)
        acc = may(acc)
    except e:
        acc = 77
    return acc


__async def root(s: Slot) -> Int:
    return __await child(s, 1)


def main():
    var cell = alloc(Layout[Int].single())
    var s = cell.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    s[] = 0
    drive(root(s), s, "try: await, then a call that may raise (expect 2):")
    dealloc(cell^)
