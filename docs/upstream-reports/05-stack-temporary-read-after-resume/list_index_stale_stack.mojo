# Bounds-checked List indexing before a suspending loop and again inside it
# (at its `return`): the coroutine keeps the address of a stack temporary
# from its first run and reads it on a later resume, after that stack frame
# is gone. Prints the right result; AddressSanitizer reports
# stack-use-after-return:
#
#   mojo build -g1 --sanitize address list_index_stale_stack.mojo
#
# (checked by default on Linux; on macOS also set
# ASAN_OPTIONS=detect_stack_use_after_return=1). Clean with -D ASSERT=none.
# Uses only the stdlib AsyncRT.
from std.memory.alloc import unsafe_alloc
from std.runtime._asyncrt import _run, create_task


struct Shared(Movable):
    var before: List[Int]
    var after: List[Int]

    def __init__(out self):
        self.before = List[Int](length=2, fill=0)
        self.after = List[Int](length=2, fill=0)


comptime SharedPtr = Pointer[Shared, MutUntrackedOrigin]


__async def one() -> Int:
    return 1


__async def run(arg: Int) -> Int:
    var sh = SharedPtr(unsafe_from_address=arg)
    sh[].before[1] = 7
    var ticks = 0
    while True:
        ticks += __await create_task(one())
        if ticks == 3:
            sh[].after[1] = ticks
            return 0


def main():
    var p = unsafe_alloc[Shared](1)
    p.unsafe_write(Shared())
    var r = _run(run(Int(p)))
    print("result", r, "before", p[].before[1], "after", p[].after[1], "(expect 0 7 3)")
    p.unsafe_deinit_pointee()
    p.unsafe_free()
