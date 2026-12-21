# [BUG] A `while True:` loop that counts loses what it runs before its exit test on the last pass

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: fixed; its nightly 1.4.0.dev2026122109: fixed. Not on Modular's tracker.

**Reproduction:** [loop_exit_effect.mojo](loop_exit_effect.mojo), [loop_nested_exit_test.mojo](loop_nested_exit_test.mojo), [loop_step_zero.mojo](loop_step_zero.mojo), [iterator_stops_on_equal.mojo](iterator_stops_on_equal.mojo), [for_else_over_range.mojo](for_else_over_range.mojo)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`.

**Status on upstream's main (checked 2026-11-21 against the nightly
1.3.0.dev2026112105 and its source).** Most of this is fixed there: the pass
was reworked after 1.2.0. The nightly gives the right result for the first
four symptoms and the sixth, and builds report 10's program under the
sanitizer; its `RaiseForLoops.cpp` refuses a loop with an effect before its
test or with its test under another operation (after a new `rotate-loops`
pass), looks inside nested regions of the break branch, and no longer has
the range-for rewrite. Still present there, and so still worth reporting:

- the fifth symptom: a counting loop with a constant zero step crashes the
  compiler (`ForOp::getTripCount` is unchanged, so it also still counts one
  pass for a loop whose first test fails while its step goes away from the
  bound);
- `LoopUnrolling::unrollForLoopN` is unchanged: unrolling by a factor a loop
  that runs up to and including its bound makes one unrolled pass too many
  (found with hand-written IR, not reached from Mojo source);
- a for-loop whose body ends with a `return` (what canonicalization makes
  of `if <constant>: return` in the body) is erased, `return` and all, by
  the `RemoveNoopLoop` canonicalizer when the rest of the body has no
  effect, and unrolling reads a yield that is not there; `LowerLoops` keeps
  such a body on main now. Not reached from Mojo source on 1.2.0, where the
  constant is known before the loop is raised; found with hand-written IR
  and through this project's own patch;
- `ForOp::getTripCount` overflows for `i <= ` the largest value (and `>=`
  the smallest): the count comes out as nothing and unrolling erases a loop
  that never ends by its test.

The rest of this file describes Mojo 1.2.0, the latest release and the one
this project is pinned to.

### Bug description

### Actual behavior

This program prints `sends: 4 tries: 4`:

```mojo
def main():
    var sent = List[Int]()
    var tries = 0
    while True:
        sent.append(tries)
        if tries > 3:
            break
        tries += 1
    print("sends:", len(sent), "tries:", tries)
```

The loop appends on every pass, the pass that leaves included: `tries` is
0, 1, 2, 3 and then 4, so five appends. Four are made. There is no
diagnostic, and the optimization level makes no difference. `tries` itself
is right after the loop.

The same happens with the test written the other way round (`if i < n: pass`
/ `else: break`), with a count that goes down (`if left < 1: break`,
`left -= 1`), with the counter a field of a small struct or a tuple, and with
a `return` elsewhere in the loop. It does not happen with `>=`, `<=`, `==`
or `not (a < b)` in the test, with a second `break`, or with a `continue`.

A second symptom of the same cause: when the one exit test sits inside
another `if`, the build fails.

```mojo
@no_inline
def run(limit: Int, gate: Int) -> Int:
    var i = 0
    var work = 0
    while True:
        if work >= gate:
            if i < limit:
                pass
            else:
                break
        work += 1
        i += 1
    return work
```

```
error: 'sccp' can only be run on operations with all single block regions
            if i < limit:
            ^
note: see current operation:
"hlcf.if"(%3) ({
  "hlcf.yield"() : () -> ()
}, {
}) : (!kgen.scalar<bool>) -> ()
```

A third is [report 10](../10-asan-while-len-pop/README.md) (`while len(list) > 0:`
around `list.pop(i)` under `--sanitize address`).

A fourth: an iterator written as the standard range is, without range's
clamp. `__next__` raises `StopIteration` when the counter equals the end;
the loop over it stops as soon as the counter is not below the end.

```mojo
struct UpTo(ImplicitlyCopyable, Iterable, Iterator, TrivialRegisterPassable):
    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = Self
    comptime Element = Int
    var curr: Int
    var end: Int

    @inline(.always)
    def __init__(out self, end: Int):
        self.curr = 0
        self.end = end

    @inline(.always)
    def __iter__(ref self) -> Self.IteratorType[origin_of(self)]:
        return self

    @inline(.always)
    def __next__(mut self) raises StopIteration -> Int:
        var curr = self.curr
        if curr == self.end:
            raise StopIteration()
        self.curr = curr + 1
        return curr


@no_inline
def passes(end: Int) -> Int:
    var count = 0
    for _ in UpTo(end):
        count += 1
        if count >= 10:
            break
    return count
```

`passes(-3)` returns 0; the counter never equals -3 in ten passes, so it
should return 10. The same iterator counting by two returns 3 for an end of
5 (0, 2, 4, then 6 is "not below").

A fifth: a counting loop whose step is a constant zero crashes the compiler
(a segmentation fault, no message of its own).

```mojo
def passes() -> Int:
    var seen = List[Int]()
    var i = 5
    var step = 0
    while i < 3:
        seen.append(i)
        i += step
    return len(seen)
```

A sixth: the `else` clause of a `for` over `range(n)` or `range(0, n)`
never runs what it does. This prints `missed: 0`:

```mojo
@no_inline
def search(xs: List[Int], target: Int, mut missed: List[Int]) -> Int:
    var at = -1
    for i in range(len(xs)):
        if xs[i] == target:
            at = i
            break
    else:
        missed.append(target)
    return at


def main():
    var xs: List[Int] = [3, 1, 4]
    var missed = List[Int]()
    _ = search(xs, 9, missed)
    print("missed:", len(missed))
```

The same without the `break` (a plain `for ... else`). A clause that only
assigns a value keeps it; the clause over `range(a, b)` with a start that
is not 0, over a list, or of a `while` runs.

### Expected behavior

Five appends; the second program builds and `run(3, 10)` returns 10;
`passes(-3)` returns 10; the zero-step program builds and its `passes()`
returns 0; `missed: 1`.

### Cause

`RaiseForLoops` (`Mojo/lib/Transforms/RaiseForLoops.cpp`) turns an
`hlcf.loop` with one `hlcf.break` and one `hlcf.continue` into an `hlcf.for`
when the break is under an `hlcf.if` on a `<` or `>` compare of a loop
argument that the continue steps by an invariant. `LowerLoops` later puts the
for-loop's bound test at the top of its body. Four things the pass does not
check:

1. **What the loop has before its exit test.** Every op of the body other
   than the exit `if` is moved into the for-loop's body, so an op that stood
   before the test now runs only on the passes that stay. An op with an
   effect (the append above) loses its last run.
2. **Where the exit test is.** The break's parent `if` is taken for the
   loop's exit test wherever it is. Under another op it is not reached on
   every pass; the pass then moves the outer op into the for-loop and inlines
   the break's block after it, leaving the inner `if` with an empty region.
3. **Uses nested in the break branch.** `hasComplexExitLogic` rejects a
   break branch whose ops use a value of the loop, but looks at each op's own
   operands only. An op with regions (an `hlcf.if` from an inlined
   destructor) can use the loop's arguments inside them; the branch is moved
   after the loop and those uses are left pointing into it. That is report
   10: with the sanitizer on, `List.__deinit__` annotates its buffer with the
   length the loop counts down, under `if capacity > 0`.
4. **What the break carries, and what the step is taken from.** Any
   `BlockArgument` among the break's operands is taken for an argument of
   this loop (an argument of the function or of an enclosing loop has a
   number too); and the step is read from `add(x, c)` for any block argument
   `x`, not only the tested one. Both were confirmed with hand-written IR
   through `kgen-opt -raise-for-loops`; neither was reached from Mojo source.

The range-for rewrite in the same file (`normalizeRangeForIdiom`) replaces
the iterator's `counter == n` guard with `counter < n`. That is the same
only for a counter that starts at 0 (checked), goes up by one (not checked:
any `pop.add` on the counter is taken) and an `n` that is not negative (not
checked: `range` clamps its end with `max(end, 0)`, another iterator need
not). That is the fourth symptom. The rewrite runs before the pass looks at
how many exits the loop has, so the loop need not be one it would raise. It
also erases the `lit.try` it matches, with whatever else is in it. The
except region is where the front end puts the `else` clause of a `for`,
before the break: that is the sixth symptom. An op with an effect in the
guard's other branch or after the guard goes too, and a leading op's nested
use of a loop value is missed as in (3); those two were confirmed with
hand-written IR, and the shapes the front end makes for `range` today have
nothing there.

`ForOp::getTripCount` (`Mojo/lib/HLCFDialect/HLCFOps.cpp`), which
`LoopUnrolling` asks for every for-loop, divides the distance between the
bounds by the step without looking at which way the loop's test points: a
step of zero divides by zero (the fifth symptom), and a loop whose test
fails at once but whose step goes away from the bound is counted as one
pass and unrolled into one.

`LoopUnrolling::unrollForLoopN` (`Mojo/lib/Transforms/LoopUnrolling.cpp`),
unrolling by a factor, gives the unrolled loop the original's test against
the value its tail starts at. For a loop that runs up to and including its
bound (`sle`, `sge`: what the raise pass makes of a break in the `then`
branch) that is one unrolled pass too many: four passes unrolled by two
call the body six times. `@unroll_factor_inclusive_cmp` in
`Mojo/test/kgen/transforms/loop-unrolling.mlir` has that output as its
expectation.

More of the same kind, each confirmed with hand-written IR through
`kgen-opt` and not reached from Mojo source:

- an exit `if` that yields a value the body uses is erased with the loop
  while still in use;
- an exit `if` whose other branch returns, or jumps to an enclosing loop, is
  raised as if that branch only yielded, and the other way out is dropped;
- a break that carries the loop's arguments out of their order gets its
  results back in argument order, and one that carries the same argument
  twice gets a for-loop one result short;
- a body that ends with an enclosing loop's continue has that continue
  turned into the for-loop's yield;
- in the range-for rewrite: a guard whose other branch returns, a raise
  that is for a `lit.try` around the loop, a counter whose next value is
  not the increment (another continue, another select), a break carrying a
  value the body defines, an increment standing after the `lit.try`, and a
  guard compare inside the `lit.try` (erased twice: a use after free).

A fix is in this project's patched toolchain. The pass raises a loop only
when it is a counted loop in the form the for-loop has (the exit test an
operation of the body with nothing that has an effect before it, its other
branch only yielding, the step the tested variable's own, the body ending
with the loop's own continue); a loop that is not stays `hlcf.loop`, which
is what `LowerLoops` would have turned the for-loop back into. Where the
loop is such a loop and the pass lost track of something, it now keeps
track: results in the break's order, a value from outside the loop as the
result it is, the exit test's yielded values forwarded. The range-for
rewrite applies to what is provably a range. The trip count reads the
test's direction, and a loop unrolled by a factor stops before its tail's
first value. There is a case for each of the above in
`Mojo/test/kgen/transforms/raise-for-loops.mlir` and `loop-unrolling.mlir`.

A second patch lifts the limit the pass had on a loop's exit path (what the
loop does between its exit test and its break), which the first kept as it
found it: such a loop was raised only when nothing there read a value of
the loop. The for-loop now returns the last value of each loop argument the
exit path reads; an operation without an effect that the loop has before
its exit test is done again after the for-loop, for the exit path alone;
the loop's results are the break's operands read that way. The exit path
may hold a `lit.try`, and the other branch of the exit test may hold
operations, which join the for-loop's body. The range-for rewrite carries
the whole exit path, the except region's operations included, so a `for`
with an `else` clause is raised with its clause after the for-loop; what
the except region is given is what the raise carried. The rewrite also
finds its raise exactly (the one raise to its `lit.try`, at the end of the
guard's `then` branch) and leaves a `lit.try` with a finally region alone.

A third reads the bounds from a `<=` or `>=` exit test as well as from `<`
and `>`. The for-loop had the four tests all along; the raise pass took two,
so `while i <= n:` and `while i >= 0:` were never counted loops.

A fourth keeps a counted loop's early exit in the passes after this one.
A for-loop's body ends with a `return`, not a yield, once canonicalization
folds an `if <constant>: return` in it; the canonicalizer that removes
loops without effect then erased the loop with its return, and unrolling
and `LowerLoops` read a yield that was not there. The first patch made
that reachable from source (a loop that leaves with a value from outside it
now has that value as its result, which can be a constant) and was wrong
there until this one; an independent review with a differential fuzzer of
the IR found it. The same patch counts a loop's passes without overflow,
and only when the loop's variable does not wrap before the loop ends.

### Steps to reproduce

```sh
mojo run loop_exit_effect.mojo
mojo run loop_nested_exit_test.mojo
mojo run iterator_stops_on_equal.mojo
mojo run loop_step_zero.mojo
mojo run for_else_over_range.mojo
```

### System information

- Mojo 1.2.0 (the release this project is pinned to), linux-64 (x86-64,
  Ubuntu under WSL2). The pass is not specific to a platform.

Found on 2026-11-21 while tracing report 10 to its pass: the loop above is
the first shape tried after reading how the for-loop is lowered.
