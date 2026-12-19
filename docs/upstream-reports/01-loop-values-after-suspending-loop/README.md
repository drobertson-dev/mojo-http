# [BUG] Values modified in a `while` loop that awaits come back wrong after the loop

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: fixed; its nightly 1.4.0.dev2026121809: its program does not build there. Not on Modular's tracker. Its program starts the coroutine with `_asyncrt._run`, which the nightly no longer has, so it does not build there.

**Reproduction:** [loop_values.mojo](loop_values.mojo)
<!-- status:end -->

Suggested labels: `mojo`, `async`, `symptom: miscompile`.

### Bug description

### Actual behavior

When two or more variables are modified inside a `while` loop that contains an
`__await`, and both are used after the loop, one of them reads back a wrong
value. No error or warning is produced. With one live-out value the result is
correct. Uses only the stdlib AsyncRT (`_run`, `create_task`).

```
two values after loop: 5000 (expect 5005)
one value after loop : 50 (expect 50)
```

The same defect appears to be behind `for` loops over anything other than
`range(n)` with an `__await` in the body (an iterator and a loop variable are
two loop-carried values): `for i in range(1, 4)` in the repro below never
terminates.

### Expected behavior

```
two values after loop: 5005 (expect 5005)
one value after loop : 50 (expect 50)
for i in range(1, 4)  : 36 (expect 36)
```

### Steps to reproduce

```mojo
from std.runtime._asyncrt import _run, create_task


__async def ten() -> Int:
    return 10


__async def two_values_after_loop() -> Int:
    var got = 0
    var reads = 0
    while reads < 5:
        got += __await create_task(ten())
        reads += 1
    return got * 100 + reads  # expect 50 * 100 + 5 = 5005


__async def one_value_after_loop() -> Int:
    var got = 0
    var reads = 0
    while reads < 5:
        got += __await create_task(ten())
        reads += 1
    return got  # expect 50


__async def for_range_offset() -> Int:
    var total = 0
    for i in range(1, 4):
        total += __await create_task(ten()) + i
    return total  # expect 30 + 6 = 36


def main():
    print("two values after loop:", _run(two_values_after_loop()), "(expect 5005)")
    print("one value after loop :", _run(one_value_after_loop()), "(expect 50)")
    print("for i in range(1, 4)  :", _run(for_range_offset()), "(expect 36)")
```

`mojo run repro.mojo` prints the first two lines, then hangs in the third
function. Also reproduced with a hand-written driver (no AsyncRT), on Mojo
1.1.0 as well as 1.2.0, at the default optimization level.

### Analysis

In `LowerAsyncFunctions.cpp`, `storeOpInFrameIfNeeded` (line ~1110 on main at
8d55974962) stores only `op->getResult(0)` into the frame, guarded by
`assert(op->getNumResults() == 1 && "TODO: support multiple results")`. Frame
slots are allocated per value and loads use the per-value mapping
(`valueToIndexInFrame`), so for an operation with several results that survive
a suspension (here the loop's carried values) only the first is stored; with
assertions off, the others are read back from slots that were never written.

A local patch that stores every result through the same per-value mapping,
with a FileCheck regression in `lower-async-functions.mlir`, is part of a
patch series under which the repro prints 5005 / 50 / 36 (tested with the
whole series, not this patch alone, on base revision 4685fc8 and rebased onto
`mojo/v1.2.0`, 527d069ee1):
`https://github.com/drobertson-dev/mojo-http/blob/main/toolchain/patches/mojo-1.2/0005-store-all-spilled-results.patch`.

Workaround: leave such loops with a `return` from inside the loop, or keep at
most one loop-modified value live after the loop.

### System information

- `pixi info`: Pixi 0.62.2, osx-arm64 (macOS 27.0, Apple M4)
- `pixi list mojo`: `mojo 1.2.0 release`, `mojo-compiler 1.2.0 release`
  (2016d0cd); also Mojo 1.1.0 (8189361e)
