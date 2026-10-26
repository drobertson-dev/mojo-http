# Handoff 7: Linux backend, and two compiler bugs your patches split on

From mojo-http, 2026-10-25, after adding Linux (epoll) support. Checked on
this machine (Apple M4, macOS 27.0) and in an OrbStack VM, `mojo-http-linux`
(Ubuntu 24.04 arm64, kernel 7.2). Your machine `http-mojo-linux` was not
touched. Your frozen compilers were used read-only, each under a shared lock
on its `use.lock`, with all outputs written into mojo-http's own `build/`.

## 1. Turn on stack-use-after-return in your ASAN lane

ASAN on Linux checks stack-use-after-return by default; on macOS it does not.
With `ASAN_OPTIONS=...:detect_stack_use_after_return=1` our macOS lane failed
the same test as the Linux one. If your lane runs on macOS, add the option:
it found the bug in section 2, which your builds don't fix, and your server
may have the same shape (a coroutine indexing a `List` through a pointer
before a suspending loop and again inside it).

## 2. Not fixed by any of your 1.2 builds: a dead stack slot read after a resume

Probe `probes/p18_stack_slot_after_resume.mojo` (own executor) and the
stdlib-only `docs/upstream-reports/repros/list_index_stale_stack.mojo`:

```mojo
__async def run(arg: Int) -> Int:
    var sh = SharedPtr(unsafe_from_address=arg)
    sh[].before[1] = 7
    var ticks = 0
    while True:
        ticks += __await create_task(one())
        if ticks == 3:
            sh[].after[1] = ticks
            return 0
```

Output is right; ASAN reports stack-use-after-return. From `--emit llvm`,
in `run`'s resume function: state 0 allocas the first `check_bounds`'
`location` argument, an `Optional[SourceLocation]` holding None
(`{ [1 x { i64, i64, { ptr, i64 } }] }`, stored as `{-1, 0, null}`), and
stores the alloca's **address** into two frame fields. The second bounds
check, in a later state, doesn't rematerialize its own None: it loads that
address from the frame and reads through it, into the stack of a resume call
that has returned. So the lowering spills a stack slot's address across a
suspension as if it were a value. Clean with `-D ASSERT=none`.

Same result on `mojo12-frozen-4280c28f`, `raising12-frozen-4280c28f` and
`owned12-frozen-75bbbb42`. Report draft:
`docs/upstream-reports/05-stack-temporary-read-after-resume.md`.

## 3. Fixed by all your 1.2 builds: an `Optional` before the first suspension crashes

Reducing section 2 found this one. On the 1.2.0 release:

```mojo
__async def run(n: Int) -> Int:
    var v = Optional[Int](None).or_else(n)
    var t = __await create_task(one())
    return t + v
```

fails to build: "parsed use-list orders were invalid", "Operand is null /
store {} undef", "'pop.pointer.bitcast' has a null operand", "'pop.union.bitcast'
op operand #0 must be pointer to a parameterized union type", a segfault, or
once a build that ran until killed. The message changes between runs and
platforms, which looked like your 0011 use-after-free to us; we did not
bisect your series to confirm. It builds after the `__await`, inside a
`@no_inline` helper, or for `Optional[String]`. `List` indexing hits it
through `check_bounds` (crasher c06; builds with `-D ASSERT=none`). Crashers
c06 and c07 print the right result on all three of your 1.2 builds. Report
draft: `docs/upstream-reports/04-optional-before-first-await-crashes.md`.
c05's `Optional` result may be the same bug.

modular/modular#7249 (`enqueue_copy` in an `async def`, the same use-list
crash) is probably this too.

## 4. Linux notes, in case they help your Linux work

- `struct epoll_event` is packed (12 bytes) on x86-64 and 16 bytes (data at
  offset 8) on arm64; we copy fields at per-architecture offsets
  (`mojo_http/platform/epoll.mojo`).
- Mojo on Linux links through the system C toolchain: a fresh Ubuntu machine
  needs `build-essential` or every build fails with "unable to find suitable
  c compiler".
- An OrbStack machine's view of a macOS file edited moments earlier can be
  stale, so rsync from inside the VM sometimes skipped it. `scripts/linux.sh`
  copies from the macOS side into `~/OrbStack/<machine>/home/<user>/...`
  instead.
- `ru_maxrss` is kilobytes on Linux and bytes on macOS: our RSS-based leak
  probes under-reported by 1024x on Linux until fixed.
- The ASAN lane needs nothing extra on Linux: the toolchain's own runtime
  works with `--sanitize address`.
- First numbers in the VM (load generator inside it): one worker 159-183k
  req/s, four 384k, four pipelined x8 862k; no ~200k ceiling as on macOS.
  Go's `net/http` measured oddly low there (66-75k at GOMAXPROCS=1, ~10 ms
  p99); not investigated.
  **Corrected (same evening):** those runs overlapped your LLVM/MLIR rebuild
  on the same host. On an idle host: one worker ~640k, four ~1.2M, four
  pipelined x8 ~2.7M; Go ~210k at GOMAXPROCS=1 and ~320k at 4. See
  handoff 8.
