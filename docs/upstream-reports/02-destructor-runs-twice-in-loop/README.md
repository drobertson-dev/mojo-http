# [BUG] Value reassigned in a `while` loop whose condition reads one of its fields is destroyed twice (or the compiler hangs)

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: fixed; its nightly 1.4.0.dev2026122109: present. On Modular's tracker: [#7759](https://github.com/modular/modular/issues/7759), closed. The issue was closed with a fix that 1.3.0 has; the fix was reverted on main on 11 December, and the nightly shows the fault again (the second program never finishes building there). The toolchain carries no patch for it while it is built on 1.3.0.

**Reproduction:** [destroyed_twice.mojo](destroyed_twice.mojo), [lifetime_hang.mojo](lifetime_hang.mojo)
<!-- status:end -->

Suggested labels: `mojo`, `mojo-lang`, `symptom: miscompile`. Not async-related.

### Bug description

### Actual behavior

In plain synchronous code, a value that is reassigned inside a `while` loop,
and whose field is read directly in the loop condition (`while not
chunk.done:`), is destroyed twice per iteration: once in the body and again at
the next condition check. For a type that owns memory this is a double free.
No error or warning is produced.

```
copies 4 drops 8 (expect drops == copies + 1)
```

A slightly different shape of the same loop (an extra loop counter) makes the
compiler never finish: the release build spins at 100% CPU, and a build with
assertions enabled aborts with

```
Assertion failed: (numIters < 5 && "Loop should converge in a couple iterations"),
function checkLoopOp, file CheckLifetimes.cpp, line 5039.
```

Reading the field through a method (`while not chunk.is_done():`) or keeping
it in a local flag avoids both.

### Expected behavior

```
copies 4 drops 5 (expect drops == copies + 1)
```

and the second program compiles.

### Steps to reproduce

Repro 1, destroyed twice:

```mojo
struct Counts:
    var copies: Int
    var drops: Int
    var calls: Int

    def __init__(out self):
        self.copies = 0
        self.drops = 0
        self.calls = 0


comptime CountsPtr = Pointer[Counts, MutUntrackedOrigin]


struct Tracked(ImplicitlyCopyable):
    """Records every copy and every destructor call."""

    var counts: CountsPtr

    def __init__(out self, counts: CountsPtr):
        self.counts = counts

    @no_inline
    def __init__(out self, *, copy: Self):
        self.counts = copy.counts
        self.counts[].copies += 1

    @no_inline
    def __deinit__(deinit self):
        self.counts[].drops += 1


struct Chunk(ImplicitlyCopyable):
    var tracked: Tracked
    var done: Bool

    def __init__(out self, tracked: Tracked, done: Bool):
        self.tracked = tracked
        self.done = done


@no_inline
def next_chunk(t: Tracked) -> Chunk:
    t.counts[].calls += 1
    return Chunk(t, t.counts[].calls == 4)


@no_inline
def consume(t: Tracked):
    var chunk = next_chunk(t)
    while not chunk.done:  # the condition reads a field of `chunk`
        chunk = next_chunk(t)  # and the body reassigns `chunk`


def main():
    var counts = Counts()
    var p = Pointer(to=counts).unsafe_origin_cast[MutUntrackedOrigin]()
    consume(Tracked(p))
    # Each copy is destroyed once, plus the argument itself: drops == copies + 1.
    print("copies", p[].copies, "drops", p[].drops, "(expect drops == copies + 1)")
    _ = counts^
```

Repro 2, compiler hang: the same `Counts`/`Tracked`/`Chunk` structs (with
`next_chunk(t, i)` returning `Chunk(t, i == 3)`) and this loop:

```mojo
@no_inline
def field_in_condition(t: Tracked):
    var i = 0
    var chunk = next_chunk(t, i)
    while not chunk.done:
        i += 1
        chunk = next_chunk(t, i)
```

Both complete files are attached / linked:
`https://github.com/drobertson-dev/mojo-http/blob/main/destroyed_twice.mojo` and
`https://github.com/drobertson-dev/mojo-http/blob/main/lifetime_hang.mojo`.

### Analysis

`DestructorInsertion::scheduleNeededDtors` in `CheckLifetimes.cpp` (line ~5344
on main at 8d55974962): in a dry run (computing the loop fixed point) it marks
only the accessed field as consumed (`use.markBits(consumedValues, true)`),
returning before `computeAccessPathForMaxUnconsumedField`. Real destructor
insertion widens a last field use to the maximal unconsumed enclosing
aggregate. So the fixed point carries demand for `done` alone: emission then
destroys `chunk` in the body and again at the next condition (repro 1), or the
fixed point never settles (repro 2).

A local patch that applies the same initializer handling and enclosing-field
adjustment in the dry run, before marking demand, fixes both (4 copies,
5 drops; repro 2 compiles in about a second), with an `ownership_cf.mojo`
FileCheck regression and all existing ownership fixtures passing. Builds of
the same series with and without this patch differ exactly here: without it
repro 2 hits the assertion above, with it repro 2 compiles. Both repros are
also correct with the series rebased onto `mojo/v1.2.0` (527d069ee1).
`https://github.com/drobertson-dev/mojo-http/blob/main/toolchain/patches/mojo-1.2/0013-match-lifetime-dry-run-aggregate-demand.patch`.

### System information

- `pixi info`: Pixi 0.62.2, osx-arm64 (macOS 27.0, Apple M4)
- `pixi list mojo`: `mojo 1.2.0 release`, `mojo-compiler 1.2.0 release`
  (2016d0cd); repro 1 also on Mojo 1.1.0 (8189361e)
