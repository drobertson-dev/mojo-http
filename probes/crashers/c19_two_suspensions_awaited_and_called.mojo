# EXPECT: no build ("Terminator found in the middle of a basic block!")
# FIXED: called too (expect 1): result 1 resumes 2
# LEVELS: -O0 -O1 -O3
# A coroutine with two suspensions that is awaited in one place and called
# in another gets its hot ramp by slicing the first state out of a copy. The
# slice made a `return` for every suspension it came to and kept all of
# them, also the one of the second suspension, which is not part of the
# ramp: two returns in a row. The toolchain's patch 0049 keeps a return only
# with its suspension.

from std.memory.alloc import alloc, dealloc, Layout

from _common import Park, Slot
from _drive import drive


@no_inline
__async def twice(s: Slot) -> Int:
    var acc = 1
    __await Park(s)
    __await Park(s)
    return acc


__async def root(s: Slot) -> Int:
    return __await twice(s)


def main():
    var cell = alloc(Layout[Int].single())
    var s = cell.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    s[] = 0
    drive(root(s), s, "awaited (expect 1):")
    drive(twice(s), s, "called too (expect 1):")
    dealloc(cell^)
