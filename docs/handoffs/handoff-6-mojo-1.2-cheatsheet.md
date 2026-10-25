# Cheat sheet: moving http-mojo to Mojo 1.2.0

From mojo-http, which made the same move on 2026-10-25. Everything here was
checked on this machine (Apple M4, macOS 27.0) unless marked otherwise.

## Versions

- Release: `mojo ==1.2.0` from `https://conda.modular.com/max`, build
  `2016d0cd` (packages `mojo` ~99 MiB, `mojo-compiler` ~60 MiB).
- Source for a candidate rebuild: tag **`mojo/v1.2.0` = `527d069ee1`**
  (2026-10-22; also `max/v26.7.0`). Your current base, `4685fc8`, is from
  2026-09-25.

## Keyword rename (the one change that touches everything)

- `async`/`await` are now `__async`/`__await`. The bare words still compile,
  with one "async is unstable" warning per use (264 in mojo-http). The new
  spelling also applies in function types: `__async def(Int) thin -> Int`.
  `__await__` method names are unchanged.
- **Compilers built from source before 2026-10-02 cannot parse
  `__async`.** Move the release pin and the candidate build together, or keep
  the bare spelling until both are new.
- Rename regexes, applied to code only, never `#` comments; docstrings are fine:
  - `(?<![\w.])async(?=\s+def\b)` -> `__async`
  - `(?<![\w.])await\b` -> `__await`
- **Text-matching tools must learn both spellings.** Anything that greps for
  `"await "` preceded by a space, `(` or `=` silently misses `__await`, since
  an underscore sits in front. mojo-http's lint went quiet this way until
  fixed.

## Other 1.2.0 changes hit or worth checking

- Deprecations seen:
  - Positional pointer indexing `p[i]` -> `p[unsafe_offset=i]`.
  - `StaticString.unsafe_ptr()` -> `.ptr()`.
  - `Pointer.bitcast` -> `unsafe_bitcast`.
- From the release notes, not hit by mojo-http:
  - `FileDescriptor` is now `RawFileDescriptor` and takes a `c_int`.
  - `Layout` alignment is a compile-time keyword parameter;
    `Layout[T](count=n)` is unchanged.
  - `SIMD.reduce(f)` takes a runtime closure.
  - The empty tuple type is written `Tuple[]`.
  - `std.hashlib` is now `std.hash`.
- Fixes possibly relevant to you:
  - Atomic updates to values in memory are no longer dropped by the
    optimizer.
  - #7155: values used before a no-return call are no longer destroyed early.

## What 1.2.0 did and didn't fix (release lane, every probe rerun)

- **Fixed:** `for i in range(n)` around an `__await`.
- **Still broken:**
  - `for` over `range(a, b)` or a `List` (wrong results; hangs under AsyncRT).
  - The p14 two-values-after-loop miscompile (0005).
  - The non-inlined child frame leak (0004; 80 bytes per await under AsyncRT).
  - The nested-child runaway loop (0002).
  - Field-address dominance (0006).
  - The c01 crash (0011).
  - The c02 `musttail` failure (0012).
  - Raising await (#7257).
  - Lifetime double destruction (0013).
  - `-O0`, which now segfaults.
- **New behavior:** 1.2.0 inlines fewer awaited children on its own. A
  mojo-http probe whose child printed before its first suspension started
  hitting the c01 crash until the child was marked `@always_inline`. Expect
  release-lane probes that relied on automatic inlining to change.
- **Check that crashers actually run their coroutine.** mojo-http's c03 began
  "building" on 1.2.0 only because its `main` never resumed it. Once it ran
  the coroutine, it failed as before.
- **ASAN:** your locked compiler-rt 23.1.2 runtime still works with 1.2.0; a
  heap-buffer-overflow negative control is detected.

## Rebasing the patches onto `mojo/v1.2.0`

None is upstream. The buggy code is still present on `main` at `8d55974962`
(three days after the tag), and the 0013 site was also checked at the tag.
Between 2026-10-02 and 2026-10-07 upstream moved frame construction out of
`LowerAsyncFunctions.cpp`, labelled no functional change:
- New files: `FrameData.{h,cpp}`, `LegacyFrameEvaluation.{h,cpp}` and
  `FrameEvaluation.{h,cpp}`.
- `evaluateOldFrame` was renamed `evaluateFrameByStateNumbering`.
- The new `lower-async-functions` option `use-liveness-frame-evaluation`
  selects a liveness evaluator that still forwards to the old one.
- The loop tests moved to their own `.mlir` file on 2026-10-08.

Where each patch's code lives now (found by grepping `main`):

| Patch | Anchor | File now |
|---|---|---|
| 0002 hot-resume state | `populateHotResumeFrom` | LowerAsyncFunctions.cpp |
| 0004 reclaim hot child frame | `partiallyLoweredHotInvoke` (~line 1180) | LowerAsyncFunctions.cpp |
| 0005 store all spilled results | `"TODO: support multiple results"` (~line 1138) | LowerAsyncFunctions.cpp |
| 0006 local rematerialization | `constantToStateSpecific` | **FrameData.cpp** |
| 0007 live pruning anchors | `virtualBlocksFirstState` | LowerAsyncFunctions.cpp, **LegacyFrameEvaluation.cpp**, **FrameData.h** |
| 0008 hot-ramp site IDs | `cloneFrameAndFirstStateTo`, `createHotRamp`; the numbering walk ("Calculate Control Flow Graph"); `FrameData` fields | LowerAsyncFunctions.cpp; **LegacyFrameEvaluation.cpp**; **FrameData.h** |
| 0009 unmarked frame allocations | `stackAllocationFrameType` | **LegacyFrameEvaluation.cpp** |
| 0011 pruning deletion order | `llvm::reverse(opsToRemove)` | LowerAsyncFunctions.cpp |
| 0012 immediate child handoff | `createHotRamp` | LowerAsyncFunctions.cpp |
| 0013 lifetime dry run | `"If we are just computing the consumedValue set"` (~line 5355) | CheckLifetimes.cpp (unchanged area) |

## Upstream issues since your M4

- **Already reported by others:**
  - #7368 is your 0002 bug, with the same diagnosis.
  - #7257 is the raising-await crash (c03).
  - #7361 is c02 in a raising coroutine; your 0012 covers the non-raising
    case.
  - #6527 is the `-O0` `pop.store` failure; your remaining `-O0` message is
    this one.
- **Unreported, with drafts in mojo-http's `docs/upstream-reports/`** that
  link your patch files:
  - The 0005 loop values.
  - The 0013 double destruction, which also has a variant that hangs release
    1.2.0 and trips `checkLoopOp`'s "Loop should converge" assertion in your
    M3 build.
  - The 0004 frame leak.
- **Design work:** Modular's async proposal is modular/modular#7211, and
  discussion is on forum thread 3544. Plan: a prototype executor first.
- **Handy for repros:** stdlib AsyncRT entry points are
  `from std.runtime._asyncrt import _run, create_task`.

## mojo-http's candidate lane

`scripts/candidate.sh` reads your `validated-candidate.json` and its
`lock_file`, verifies the hashes before and after each run, and now skips
builds that can't parse `__async`. A validated build from `mojo/v1.2.0` or
later re-enables it with no change on this side.
