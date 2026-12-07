# EXPECT: no build ("operation destroyed but still has uses")
# FIXED: a try whose await always raises (expect 3381): result 3381 resumes 1
# LEVELS: -O0 -O1 -O2 -O3
# The `try` awaits an inlined child that always raises, so no path reaches
# what follows that await inside the `try`. Code nothing reaches was still in
# the coroutine when its frame was laid out; it belonged to no state, was
# counted into the first, and went on using values the resume function no
# longer held. The toolchain's patch 0051 takes unreached code out before the
# frame is evaluated.

from std.memory.alloc import alloc, dealloc, Layout

from _common import Park, Slot
from _drive import drive


def mix(a: Int, b: Int) -> Int:
    return (a * 31 + b) & 0xFFFFFF


@always_inline
__async def fails(s: Slot) raises -> Int:
    raise Error("boom")


__async def child(s: Slot) -> Int:
    var acc = 1
    __await Park(s)
    try:
        var r = __await fails(s)
        acc = mix(acc, r)
    except e:
        acc = mix(acc, 77)
    finally:
        acc = mix(acc, 33)
    return acc & 0xFFFF


__async def root(s: Slot) -> Int:
    return __await child(s)


def main():
    var cell = alloc(Layout[Int].single())
    var s = cell.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    s[] = 0
    drive(root(s), s, "a try whose await always raises (expect 3381):")
    dealloc(cell^)
