# [BUG] A loop that stores a field after a nested `for`, with the field stored again after the loop, never finishes compiling

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026121809: fixed. Not on Modular's tracker. Fixed on main on 12 December, after 1.3.0 was cut.

**Reproduction:** [loop_field_store_hang.mojo](loop_field_store_hang.mojo), [loop_move_then_nested_for.mojo](loop_move_then_nested_for.mojo) · **Fix:** [0063-lifetime-check-loop-steps-down-to-its-fixed-point.patch](0063-lifetime-check-loop-steps-down-to-its-fixed-point.patch), [0067-a-loop-scanned-before-its-outer-loop-continues-is-not-known-yet.patch](0067-a-loop-scanned-before-its-outer-loop-continues-is-not-known-yet.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`.

### Bug description

### Actual behavior

`mojo build` (and `mojo run`) never returns on this function, at any
optimisation level:

```mojo
@no_inline
def f(n: Int, m: Int) -> Int:
    var s = S(7, n)
    var u = 0
    while u < m:
        for x in range(3):
            use(x)
        s.a = u  # one field stored, after a nested `for`
        u += 1
    s.a = 5  # the same field stored again after the loop
    return s.b
```

A compiler built with assertions stops instead:

```
Mojo/lib/LowerLIT/CheckLifetimes.cpp: void DestructorInsertion::checkLoopOp(Operation &):
Assertion `numIters < 5 && "Loop should converge in a couple iterations"' failed.
```

What it takes: a loop (`while` or `for`) whose body holds a `for` and,
after it, an unconditional store to a field of a struct value, and another
unconditional store to that field after the loop. The field need not be
read. The value may be a local, a `mut` argument or `self`, and the second
store may stand in the loop's `else` clause. It builds when the nested loop
is a `while`, when either store is missing or under an `if`, or when the
whole value is assigned after the loop.

**The likely cause.** `checkLoopOp` scans the loop's body until what the
body demands on entry equals the set assumed at its `continue`, and each
round only joins the body's demand into that set (`unifyConsumedSets`).
That join is not a union: where one side demands part of a value and the
other none of it, it demands the whole value. In the first scan the
continue point is still unreachable, and the nested `for` then hands up
"reachable, nothing demanded" for its own entry; joined with the break
set, which demands the value without the field, that gives the whole
value. From the second scan on the body's store takes the field out again,
so the body's demand is a strict part of the continue set, the join
changes nothing, and the two are never equal.

This project's patch 0063 lets the search step down to the body's demand
when the continue set already covers it; that step is taken only where the
loop could not end before.

**A second face: a valid program refused.** Where the set the first scan
leads to is one the body gives back unchanged, the search ends on it, and
a field moved out in the body is reported as used later:

```mojo
    while True:
        u += 1
        s.a = String("x")
        var t = s.a^  # error: value 's.a' cannot be consumed, because 's' is used later
        n += t.byte_length()
        for i in range(2):
            for x in range(3):
                use(x + i)
        if u >= m + 1:
            break
    s.a = String("zzz")
```

The field is set again on every way from the move to any use, and the
function builds without the nested loops
([loop_move_then_nested_for.mojo](loop_move_then_nested_for.mojo)).
Written as `while u < m:` instead of `while True:` with a `break`, the same
body never finishes compiling.
This project's patch 0067 repairs the cause of both faces: a loop that
is scanned before the loop around it has a continue point, and that has a
way out to somewhere not known yet, says nothing of its own entry (it used
to be called reached, with nothing demanded). With it a value the old sets
kept through a loop for no use may end earlier, after its last use.

Report 02's compile that never finishes
([lifetime_hang.mojo](../02-destructor-runs-twice-in-loop/lifetime_hang.mojo)) ends in the same loop,
from another shape.

### Expected behavior

The program builds and prints `u 0`, `u 1`, `u 2` twice, then `f 1`.

### Steps to reproduce

```sh
mojo build loop_field_store_hang.mojo
mojo build loop_move_then_nested_for.mojo
```

### System information

Mojo 1.2.0 and the nightlies 1.3.0.dev2026113005 and 1.3.0.dev2026120405, Linux
x86-64.
