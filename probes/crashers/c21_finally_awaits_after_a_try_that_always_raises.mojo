# EXPECT: no build ("Cannot destroy a value that still has uses!")
# FIXED: finally awaits, the try always raises (expect 7): result 7 resumes 1
# LEVELS: -O0 -O1 -O2 -O3
# The same unreached code as c20 in a coroutine that starts cold (it can
# return before its first await): the `try` body always raises once its
# helper is inlined, its `finally` awaits, and the code after the `try` is
# reached by no path. Repaired by the toolchain's patch 0051.

from std.memory.alloc import alloc, dealloc, Layout

from _common import Park, Slot
from _drive import drive


@always_inline
def parse(n: Int) raises -> Int:
    if n < 100:
        raise Error("small")
    return n


@no_inline
__async def work(s: Slot, k: Int) raises -> Int:
    if k == 0:
        return 0
    var acc = 1
    try:
        acc += parse(1)
    finally:
        __await Park(s)
        acc += 33
    __await Park(s)
    return acc


__async def root(s: Slot) -> Int:
    var r = 0
    try:
        r = __await work(s, 1)
    except e:
        r = 7
    return r


def main():
    var cell = alloc(Layout[Int].single())
    var s = cell.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    s[] = 0
    drive(root(s), s, "finally awaits, the try always raises (expect 7):")
    dealloc(cell^)
