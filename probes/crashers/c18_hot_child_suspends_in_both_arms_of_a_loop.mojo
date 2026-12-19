# EXPECT: no build (the compiler stops in the coroutine lowering)
# FIXED: a loop whose `if` awaits in both arms (expect 1026): result 1026 resumes 3
# LEVELS: -O0 -O1 -O3
# STOCK: wrong
# (Modular's 1.3.0 builds it, and the child then never finishes: result -1
# after the 1000 resumptions the program allows. That is the fault of
# report 31, which the toolchain's patch 0002 repairs.)
# The first suspension of an awaited child is in both arms of an `if` inside
# a loop. Nothing after the `if` belongs to the child's hot ramp, and the
# ramp's copy of the loop's body was left without an end ("mightHaveTerminator()"
# when the control-flow tree is built). The toolchain's patch 0050 ends every
# block the first state does not finish, as the function's own block already
# was.

from std.memory.alloc import alloc, dealloc, Layout

from _common import Park, Slot
from _drive import drive


def mix(a: Int, b: Int) -> Int:
    return (a * 31 + b) & 0xFFFFFF


__async def child(s: Slot) -> Int:
    var acc = 1
    var i = 0
    while i < 2:
        i += 1
        if ((acc >> 5) & 1) == 0:
            __await Park(s)
            acc = mix(acc, 2)
        else:
            __await Park(s)
            acc = mix(acc, 3)
    __await Park(s)
    return acc & 0xFFFF


__async def root(s: Slot) -> Int:
    return __await child(s)


def main():
    var cell = alloc(Layout[Int].single())
    var s = cell.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    s[] = 0
    drive(root(s), s, "a loop whose `if` awaits in both arms (expect 1026):")
    dealloc(cell^)
