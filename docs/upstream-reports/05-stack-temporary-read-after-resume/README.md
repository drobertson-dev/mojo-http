# [BUG] A coroutine reads a stack temporary of an earlier resume (stack-use-after-return from List bounds checks)

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: fixed; its nightly 1.4.0.dev2026122109: its program does not build there. Not on Modular's tracker. Its program uses `_asyncrt._run`, which the nightly no longer has; the nightly of 14 December was right with the same coroutine driven by hand.

**Reproduction:** [list_index_stale_stack.mojo](list_index_stale_stack.mojo)
<!-- status:end -->

Suggested labels: `mojo`, `async`.

### Bug description

### Actual behavior

When an `__async def` indexes a `List` (bounds-checked) before a suspending
loop and again inside it, the resumed coroutine reads a stack slot that
belonged to an earlier, already returned call of its resume function. The
program prints the right result because the dead bytes usually still hold
the old value; AddressSanitizer reports it:

```
==11018==ERROR: AddressSanitizer: stack-use-after-return on address 0xffff94b28120 at pc 0xaaaad5322b0c bp 0xffff9c5bc410 sp 0xffff9c5bc400
READ of size 8 at 0xffff94b28120 thread T4
```

(Linux arm64; macOS reports the same.)

Uses only the stdlib AsyncRT. Found by running a server runtime's test suite
under ASAN with stack-use-after-return detection.

### Expected behavior

No access to a dead stack frame: ASAN reports nothing.

### Steps to reproduce

```mojo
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
    var p = unsafe_alloc[Shared](../1)
    p.unsafe_write(Shared())
    var r = _run(run(Int(p)))
    print("result", r, "before", p[].before[1], "after", p[].after[1], "(expect 0 7 3)")
    p.unsafe_deinit_pointee()
    p.unsafe_free()
```

```sh
mojo build -g1 --sanitize address list_index_stale_stack.mojo
./list_index_stale_stack   # Linux: checked by default
ASAN_OPTIONS=detect_stack_use_after_return=1 ./list_index_stale_stack   # macOS
```

With `-D ASSERT=none` ASAN reports nothing.

### Analysis

From `--emit llvm` of the repro: in state 0, the resume function of `run`
allocates the `location` argument of the first `check_bounds` call (an
`Optional[SourceLocation]` holding `None`, `{ i64 -1, i64 0, { ptr null, i64 0 } }`)
on its own stack and stores the slot's *address* into the frame:

```llvm
%16 = alloca { [1 x { i64, i64, { ptr, i64 } }] }, i64 1, align 8
...
store ptr %16, ptr %23, align 8          ; %23, %27: frame fields
store { [1 x ...] } { ... i64 -1, i64 0, zeroinitializer ... }, ptr %16
store ptr %16, ptr %27, align 8
```

On a later resume, the second bounds check (inside the loop) reuses that
temporary instead of materializing its own `None`: it loads the address back
from the frame and reads through it, into the stack of the earlier resume
call:

```llvm
%159 = load ptr, ptr %27, align 8
%160 = load i64, ptr %159, align 8       ; stack-use-after-return
...
%165 = load ptr, ptr %23, align 8
%166 = load { i64, i64, { ptr, i64 } }, ptr %165, align 8
```

So a stack slot's address is treated as a value that can be spilled across a
suspension; the slot itself would need to live in the frame, or be
re-created after the resume. The same happens with our own executor instead
of AsyncRT, and on Linux and macOS.

Related: [04](../04-optional-before-first-await-crashes/README.md) (an `Optional`
before the first `__await` crashes the compiler; with a straight-line body
instead of the loop above, this repro hits that crash).

A local patch fixes it: in `LegacyFrameEvaluation.cpp`, a stack allocation
whose address (through struct/array GEPs, offsets and bitcasts) is used in
another state, or is stored anywhere, is placed in the coroutine frame
instead of the resume function's stack
(`https://github.com/drobertson-dev/mojo-http/blob/main/toolchain/patches/mojo-1.2/0017-retain-projected-stack-across-suspension.patch`,
on `mojo/v1.2.0`, 527d069ee1). With it this repro, and the test it was
reduced from, run clean under ASAN on macOS and Linux, while the release
compiler still reports the read in the same harness.

Workaround: index such lists in a `@no_inline` synchronous helper.

### System information

- `pixi info`: Pixi 0.62.2, osx-arm64 (macOS 27.0, Apple M4); also Linux
  arm64 (Ubuntu 24.04, kernel 7.2)
- `pixi list mojo`: `mojo 1.2.0 release`, `mojo-compiler 1.2.0 release`
  (2016d0cd)
