# [BUG] An `if` that leaves under a condition the optimizer knows makes it drop live code: wrong results from an `if`/`elif` in a loop, from `except` blocks, and from loops that make no pass

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: present in part; its nightly 1.4.0.dev2026121809: present in part. Not on Modular's tracker. What is left is cases B and C of `loop_makes_no_pass.mojo`; the rest of the report is fixed in 1.3.0.

**Reproduction:** [loop_makes_no_pass.mojo](loop_makes_no_pass.mojo), [exit_under_known_condition.mojo](exit_under_known_condition.mojo), [set_before_known_return.mojo](set_before_known_return.mojo) · **Fix:** [0044-sccp-for-loop-that-makes-no-pass.patch](0044-sccp-for-loop-that-makes-no-pass.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`.

**Status on upstream's main (checked 2026-11-21 against the nightly
1.3.0.dev2026112105 and its source).** The pass was reworked after 1.2.0
(`SCCP.cpp` tracks how each region is left). The nightly gives the right
result for the first fault and builds the second every time. The third is
still there, and reaches further than on 1.2.0: `loop_makes_no_pass.mojo`
prints BROKEN for its `while` loop inlined and not inlined (1.2.0: only
inlined, and for the `for` over a range). Two smaller faults at the end of
this report are in files main has not changed (`Mem2Reg.cpp`,
`SimplifyCF.cpp`).

The rest of this file describes Mojo 1.2.0, the latest release and the one
this project is pinned to.

### Bug description

Three faults in one pass (SCCP, sparse conditional constant propagation),
all from what it concludes when it sees control leave. Plain synchronous
code, no unsafe code, the default optimization level; `-O0` is right.

### Actual behavior

**1. An exit in a place that does not always run.**

```mojo
def in_elif_arm(a: Bool, b: Bool) -> Int:
    var r = 0
    var k = 0
    while k < 3:
        if a:
            if k == 0:
                r = 1
                break
        elif b:
            r = 2
        else:
            r = 0
        k += 1
    return r
```

`in_elif_arm(False, False)` returns 1, and so does `in_elif_arm(False,
True)`: the function returns 1 whatever its arguments are. The same
happens with the inner `if` in an `except` block (the function leaves the
loop though nothing was raised), in the `else` clause of a `try`, in a
`try` block after a statement that may raise, and in the arm of a
`comptime if` (the instance without the arm returns 1 too). No diagnostic.

No known condition is needed where both sides of the inner `if` leave, one
by `break` and one by `continue`, in a loop the pass follows to its end:

```mojo
def break_or_continue(a: Bool, b: Bool, x: Int) -> Int:
    var total = 0
    for _ in range(3):
        if a:
            if x > 0:
                break
            else:
                continue
        elif b:
            total += 10
        total += 1
    return total
```

`break_or_continue(False, True, 0)` returns 0, not 33. With `range(n)` it
is right.

**2. A variable set before a `return` the pass knows is taken.**

```mojo
def f(n: Int) -> Int:
    var v = n
    var k = 0
    while k < 3:
        if k == 0:
            v += 1
            return 0
        k += 1
    return v
```

The build fails more often than not, and differently each time: a crash
in the compiler, or an error such as `'kgen.param.constant' op invalid use
of parameter with no declaration "dtype1"` with a name from somewhere else
in the program (`element_trait`, `T`, `_Self`, ...). With a fresh cache each
time, 12 of 18 builds failed (six each at `-O1`, `-O2`, `-O3`). When it
builds, it prints the right 0.

**3. A counted loop that makes no pass.**

```mojo
@always_inline
def seen(n: Int) -> Int:
    var found = 0
    for i in range(n):
        found = 1
        if i == 2:
            return found
    return found
```

`seen(0)` returns 1. The loop made no pass, so `found` is 0. The same
written with `while i < n:` is wrong at `-O1` as well. No diagnostic. A
function that is not inlined gives the right answer on 1.2.0.

### Expected behavior

0 and 2 from the first function for those arguments, and 33 from
`break_or_continue`; a build that succeeds for the second; 0 from
`seen(0)`.

### Cause

All three are in `Mojo/lib/Transforms/SCCP.cpp` (line numbers of 1.2.0).
The pass follows a function with the constants it knows, a loop a few
passes at a time. `shouldContinue[loopLevel]` says whether control can
reach the next operation of the region it is walking.

1. Where every branch of an `hlcf.if` the pass can follow ends in a break
   or a continue, it clears that flag (line 369), and the walk of the
   enclosing region stops there, marking the breaks after it as dead
   (lines 612 to 618). For a two-arm `hlcf.if` and an `hlcf.switch` the
   flag is saved and restored for each arm and cleared only if all of them
   leave. For every other operation with regions (`lit.try`, a multi-arm
   `hlcf.if`, `hlcf.match`, `hlcf.comptime.if`: lines 451 to 461, and
   operations that are not control-flow nodes, lines 638 to 651) the
   regions are walked with the caller's flag and nothing restores it. A
   region of such an operation may not run at all: the flag cleared inside
   it then stops the walk of the code after the operation, which is live.
   In the function above `k == 0` is known on the first pass followed, the
   inner `if` leaves, and the break that carries the loop's other results
   is never walked: the loop's result is taken from the one break seen.
   In `break_or_continue` both branches of the inner `if` leave whatever
   `x` is, so the flag is cleared on every pass, and `total += 1` is never
   walked on any of the three: the loop's result is its first value.
2. `processRegion` counts a region as left early when it ends in a
   continue, a break or `hlcf.unreachable` (line 629). A region that ends
   in `hlcf.return` or `lit.try.raise` is not counted. After an `hlcf.if`
   whose only branch followed returns, the walk goes on into the code
   after the `if`, where the `if`'s result was yielded by no branch
   followed. `getValuesLattice` (line 228) creates a lattice element for
   it and reads it: an assertion in builds that have them, and in the
   release a read of a `std::optional` that holds nothing, in memory from
   a bump allocator, so whatever the previous function's analysis left
   there. The stale attribute can become a constant in the function.
3. A for-loop tests its variable before its first pass
   (`ForOp::getEntryTargets` gives both the body and the end of the loop
   as targets), and when it makes no pass its results are its initializer
   operands. The loop path of `processControlFlowNode` (line 377) queues
   the body and takes the loop's results from `hlcf.for.yield` alone. When
   the passes it follows end by leaving, the work list empties and the
   results look settled (lines 432 to 437) without the initializers. In
   an inlined function a `return` is an `hlcf.break` of the caller's
   scope, which fault 2 does not hide; on main, where a return counts as
   leaving, a function that is not inlined has it too.

Three related places, found the same way, reached only from hand-written
IR so far:

- `ForYieldOp::getBranchTargets` and `ForOp::getEntryTargets`
  (`Mojo/lib/HLCFDialect/HLCFOps.cpp`), given constants, decide whether
  the loop goes on by the sign of its step, not by its test: a loop whose
  variable steps away from its bound is taken to end after one pass.
  `getEntryTargets` also reads the last operand as the variable's first
  value.
- `SimplifyCF.cpp` removes a `lit.try` nothing raises to, and counts a
  raise against the nearest `lit.try` around it, not the one its label
  names: a raise from the try region of an inner `lit.try` to an outer one
  leaves the outer one removable, and the verifier then rejects the
  function ("'lit.try.raise' op is not nested within a suitable parent
  operation").
- `Mem2Reg.cpp` gives a for-loop whose body does not end in
  `hlcf.for.yield` (what canonicalization leaves of `if <constant>:
  return` in the body) a result for each stack slot the body writes, and
  no initializer for it: the for-loop then takes another of its operands
  as that result.

This project's patched toolchain fixes each of these (its patches 0039 to
0045): every region of an operation the pass does not model is walked with
the flag as the operation found it, and the flag restored after; a
terminator leaves when it does not go to the end of the operation its
region belongs to; the way past a for-loop is one of its ways out, and a
loop whose first test is known to fail is not walked; the for-loop's test
decides its branch targets; a raise keeps the `lit.try` it names; and
`mem-2-reg` gives a node that control can pass straight over the values
from before it as initializers.

### Steps to reproduce

```sh
mojo run exit_under_known_condition.mojo
mojo build set_before_known_return.mojo
mojo run loop_makes_no_pass.mojo
```

### System information

- Mojo 1.2.0 (the release this project is pinned to), linux-64 (x86-64,
  Ubuntu under WSL2). The pass is not specific to a platform.

Found on 2026-11-21 by an independent review of this project's own
compiler patches: a differential fuzzer of the compiler's IR, and of
generated Mojo programs at `-O0` against `-O1` and `-O3`.
