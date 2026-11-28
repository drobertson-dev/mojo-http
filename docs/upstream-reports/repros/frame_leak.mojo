# Awaiting a non-inlined child coroutine that suspends leaks the child's
# frame: peak RSS grows linearly with the number of awaits. The same child
# marked @always_inline does not grow. Uses only the stdlib AsyncRT.
from std.ffi import external_call
from std.sys.info import CompilationTarget
from std.runtime._asyncrt import _run, create_task


def max_rss_kb() -> Int:
    # struct rusage: two timevals (32 bytes), then ru_maxrss (bytes on macOS,
    # kilobytes on Linux).
    var ru = Array[Int64, 18](fill=0)
    _ = external_call["getrusage", Int32](Int32(0), ru.unsafe_ptr())
    comptime if CompilationTarget.is_linux():
        return Int(ru[4])
    return Int(ru[4]) // 1024


__async def ten() -> Int:
    return 10


@no_inline
__async def child_noinline() -> Int:
    return __await create_task(ten())  # suspends


@always_inline
__async def child_inline() -> Int:
    return __await create_task(ten())


__async def await_noinline(n: Int) -> Int:
    var total = 0
    var i = 0
    while i < n:
        total += __await child_noinline()
        i += 1
    return total


__async def await_inline(n: Int) -> Int:
    var total = 0
    var i = 0
    while i < n:
        total += __await child_inline()
        i += 1
    return total


def main():
    var n = 1_000_000
    _ = _run(await_inline(1000))  # warm up the runtime
    _ = _run(await_noinline(1000))
    var r0 = max_rss_kb()
    var a = _run(await_inline(n))
    var r1 = max_rss_kb()
    var b = _run(await_noinline(n))
    var r2 = max_rss_kb()
    print("@always_inline child, 1M awaits: peak RSS +", r1 - r0, "KB (sum", a, ")")
    print("@no_inline child,     1M awaits: peak RSS +", r2 - r1, "KB (sum", b, ")")
    print("bytes per await (no_inline):", (r2 - r1) * 1024 // n)
