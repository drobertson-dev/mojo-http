# An `Optional[Int]` used in a coroutine before its first `__await` crashes
# the compiler (Mojo 1.2.0: "parsed use-list orders were invalid" on macOS,
# "failed to lower module to LLVM IR" on Linux). The same lines after the
# `__await`, or inside a `@no_inline` helper, build and print 3. Uses only
# the stdlib AsyncRT.
from std.runtime._asyncrt import _run, create_task


__async def one() -> Int:
    return 1


__async def run(n: Int) -> Int:
    var v = Optional[Int](None).or_else(n)
    var t = __await create_task(one())
    return t + v


def main():
    print("result", _run(run(2)), "(expect 3)")
