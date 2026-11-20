# EXPECT: compiler crash, e.g. "parsed use-list orders were invalid" (Mojo 1.2.0)
# FIXED: result 13 (expect 13)
# List indexing through a pointer before a `while` loop that awaits
# stdlib AsyncRT tasks, and again after it: the release compiler crashes at
# the default optimization level (the message varies between runs). The
# bounds check builds an `Optional[SourceLocation]`, which is what crashes
# (c07); builds with -D ASSERT=none. Stdlib only. Builds and prints 13 on the
# http-mojo lab's patched compilers.
from std.runtime._asyncrt import _run, create_task


comptime ListPtr = Pointer[List[Int], MutUntrackedOrigin]


__async def one() -> Int:
    return 1


__async def run(p: ListPtr) -> Int:
    p[][0] = 10  # List indexing before the first suspension
    var ticks = 0
    while ticks < 3:
        ticks += __await create_task(one())
    p[][1] = ticks  # and after it
    return p[][0] + p[][1]


def main():
    var values = List[Int](length=2, fill=0)
    var p = Pointer(to=values).unsafe_origin_cast[MutUntrackedOrigin]()
    print("result", _run(run(p)), "(expect 13)")
    _ = values^
