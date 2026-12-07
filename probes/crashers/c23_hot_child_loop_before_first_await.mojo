# EXPECT: no build ("'pop.store' op failed to verify that pointer element type")
# FIXED: a loop before the first await (expect 1004001026): result 1004001026 resumes 1
# LEVELS: -O0 -O1 -O3
# An awaited child with a loop before its first await. The loop's variables
# never leave the first state and have no place in the frame, but the hot
# ramp stored each of them into the frame's first slot. Here that slot holds
# a pointer and the variables are integers, so the build is refused; where
# the types agree the program is built and wrong (probes/p32). Repaired by
# the toolchain's patch 0047.

from std.memory.alloc import alloc, dealloc, Layout

from _common import Park, Slot
from _drive import drive


def mix(a: Int, b: Int) -> Int:
    return (a * 31 + b) & 0xFFFFFF


@no_inline
def opq(x: Int) -> Int:
    return x + 1


@no_inline
__async def child(s: Slot, n: Int) -> Int:
    var x = opq(n) + 1000
    var i = 0
    var t = 0
    while i < n:
        t = mix(t, opq(i))
        i += 1
    __await Park(s)
    return x * 1000000 + t


__async def root(s: Slot) -> Int:
    return __await child(s, 3)


def main():
    var cell = alloc(Layout[Int].single())
    var s = cell.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    s[] = 0
    drive(root(s), s, "a loop before the first await (expect 1004001026):")
    dealloc(cell^)
