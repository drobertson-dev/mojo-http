# [BUG] Awaiting a non-inlined coroutine that suspends leaks its frame

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026121809: its program does not build there. Not on Modular's tracker. Its program starts the coroutine with `_asyncrt._run`, which the nightly no longer has; a program that drives the coroutine itself measured 64 bytes an await on the nightly of 14 December.

**Reproduction:** [frame_leak.mojo](frame_leak.mojo) · **Fix:** [0004-reclaim-hot-child-frame.patch](0004-reclaim-hot-child-frame.patch)
<!-- status:end -->

Suggested labels: `mojo`, `async`.

### Bug description

### Actual behavior

Each `__await` of a child coroutine that is not inlined into its caller, and
that suspends, leaks the child's frame (80 bytes per await in the repro below,
about 78 MB per million awaits). The same child marked `@always_inline` does
not grow. Uses only the stdlib AsyncRT.

```
@always_inline child, 1M awaits: peak RSS + 0 KB (sum 10000000 )
@no_inline child,     1M awaits: peak RSS + 78672 KB (sum 10000000 )
bytes per await (no_inline): 80
```

`@no_inline` makes it deterministic here; the same applies to any awaited
child the compiler declines to inline (in our probes 1.2.0 stopped inlining
at least one child that 1.1.0 inlined).

### Expected behavior

No growth for either variant.

### Steps to reproduce

```mojo
from std.ffi import external_call
from std.sys.info import CompilationTarget
from std.runtime._asyncrt import _run, create_task


def max_rss_kb() -> Int:
    # struct rusage: two timevals (32 bytes), then ru_maxrss (bytes on macOS,
    # kilobytes on Linux).
    var ru = Array[Int64, 18](../fill=0)
    _ = external_call["getrusage", Int32](../Int32(0), ru.unsafe_ptr())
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
```

### Analysis

In `LowerAsyncFunctions.cpp` (around line 1180 on main at 8d55974962), the
hot-call lowering rewrites a hot invoke into a `HotInvokeOp`, a suspension,
and a `GetResultsOp` that reads the completed child's results, then erases the
original invoke. Unlike `lowerAwait`, nothing destroys the child's coroutine
afterwards, so its `pop.aligned_free` is never emitted.

A local one-line patch adds `DestroyOp::create(builder,
partiallyLoweredHotInvoke->getResult(0))` after the results are retrieved,
with a FileCheck line requiring the `pop.aligned_free`. Built with the patch
series that contains it (base revision 4685fc8, and rebased onto
`mojo/v1.2.0`, 527d069ee1), the repro shows no growth for either variant:
`https://github.com/drobertson-dev/mojo-http/blob/main/toolchain/patches/mojo-1.2/0004-reclaim-hot-child-frame.patch`.
Note that code which works around the leak by freeing the child frame itself
then double-frees.

### System information

- `pixi info`: Pixi 0.62.2, osx-arm64 (macOS 27.0, Apple M4)
- `pixi list mojo`: `mojo 1.2.0 release`, `mojo-compiler 1.2.0 release`
  (2016d0cd); also Mojo 1.1.0 (8189361e), ~64 bytes per await
