# [BUG] `break`/`continue` of an outer `comptime for`, in the `else` clause of an inner `comptime for`, does nothing

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026121809: present. Not on Modular's tracker.

**Reproduction:** [comptime_for_nested_else.mojo](comptime_for_nested_else.mojo) · **Fix:** [0068-comptime-for-jumps-say-which-loop-they-pass-over.patch](0068-comptime-for-jumps-say-which-loop-they-pass-over.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`.

### Bug description

### Actual behavior

```mojo
@no_inline
def continue_outer(m: Int) -> Int:
    var r = 0
    comptime for i in range(3):
        comptime for j in range(2):
            r += 1
        else:
            if m == i:
                continue  # the next `i`: skips the `r += 100` below
        r += 100
    return r
```

`continue_outer(m)` is 306 for every `m`: the `continue` is not taken. The
same function with `break` gives 306 too. No diagnostic, at any level.

A `for`'s `else` clause is outside the loop, so a jump there belongs to
the loop around it; Mojo does that for run-time loops, and for a run-time
loop's `else` inside a `comptime for`.

**The likely cause.** `LowerSemanticCF::lowerParamFor` lowers the `else`
block while the outer loop is still the current one, which gives
`hlcf.comptime.for.continue` / `.break`: operations that carry no name of
their loop and belong to the nearest `hlcf.comptime.for` around them. It
then moves the `else` block into the inner loop's body (at the
`goto.else`), where the nearest loop is the inner one. The elaborator
turns the jump into a break of the inner loop's last pass, which is where
control already is.

This project's patch 0068 gives the two operations a count of the
`hlcf.comptime.for` loops they pass over: the move of the `else` block adds
one to each jump that leaves the block, `isParentNode` honours it, and the
elaborator takes the jumps that are a loop's own and names nested loops
apart.

**Two neighbours.** The same two operations are in a `finally` clause
that holds a `break` or `continue`, and the clause is copied to each jump
that leaves its `try`: copied to a `return` inside a `comptime for` that the
`try` holds, the jump goes to that inner loop (`finally at a return` in
[comptime_for_nested_else.mojo](comptime_for_nested_else.mojo)
prints `102 1212` for `102 101`). And code after a `comptime for` with no
`break` whose `else` clause always leaves is refused:

```mojo
    comptime for i in range(2):
        h += m
    else:
        return h
    h += 5  # error: use of uninitialized value 'h'
```

`LowerSemanticCF` cuts the code after an `if`, a `match` or a run-time
loop that does not fall through, and not after a `comptime for`. This
project's patch repairs both.

### Expected behavior

```
continue outer: 206 206 206 306
break outer:    2 104 206 306
```

### Steps to reproduce

```sh
mojo run comptime_for_nested_else.mojo
```

### System information

Mojo 1.2.0 and the nightlies 1.3.0.dev2026113005 and 1.3.0.dev2026120405, Linux
x86-64.
