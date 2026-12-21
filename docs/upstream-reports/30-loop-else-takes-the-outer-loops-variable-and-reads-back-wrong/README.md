# [BUG] A variable set in a loop's `else` clause from the loop around it reads back wrong after the loops

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: present. Not on Modular's tracker.

**Reproduction:** [loop_else_takes_the_outer_variable.mojo](loop_else_takes_the_outer_variable.mojo) · **Fix:** [0079-raise-for-loops-returns-what-the-break-carries.patch](0079-raise-for-loops-returns-what-the-break-carries.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`.

### Bug description

### Actual behavior

```mojo
@no_inline
def last_pass_seen(m: Int) -> Int:
    var i = 0
    var j = 0
    var seen = 1
    while 3 >= i:
        while j < m:
            j += 1
        else:
            seen = i
        i += 3
    return seen
```

Called with 0 the outer loop makes two passes, with `i` at 0 and at 3, and
in each the inner loop makes no pass, so its `else` clause stores `i` in
`seen`. The function returns 1, the value `seen` had before the loops, at
`-O0`, `-O1` and `-O3`:

```
seen 1 expect 3 -> BROKEN
```

**The likely cause.** `RaiseForLoops` turns a `hlcf.loop` whose exit test
compares a counter with a bound into a counted `hlcf.for`. What the loop
gave was what its `hlcf.break` carried; the pass takes each carried value
for one of the loop's own arguments, by its number, and makes the counted
loop return that argument. A carried value that is not one of this loop's
arguments (here `i`, an argument of the loop around it, which the inner
loop's exit carries out as the new `seen`) is given the number of some
argument of the inner loop, and the value after the loop is that argument's.

Three more cases of the same step, each with a test in
`Mojo/test/kgen/transforms/raise-for-loops.mlir` as this project patches
it (they are reached from IR; the program above reaches the first):

- a `break` that carries two of the loop's arguments in another order than
  the loop declares them: the results come back in the loop's order;
- an exit test whose `hlcf.if` yields values that the rest of the pass
  reads: the `if` is erased while they are in use, and the pass stops on
  `'hlcf.if' op operation destroyed but still has uses`;
- a counter whose next value is another argument plus a constant: the loop
  is taken for a counted one.

This project's patch 0079 (on 1.2.0, part of patch 0035) makes the counted loop return what the `break`
carried, in the `break`'s order (a value from outside the loop is used as
it is, and a value made in the pass that leaves keeps the loop as it was),
hands on what the exit test yielded, and raises a loop only when the
counter's next value is the counter's own.

### Expected behavior

```
seen 3 expect 3 -> OK
```

### Steps to reproduce

```sh
mojo build loop_else_takes_the_outer_variable.mojo
./loop_else_takes_the_outer_variable
```

### System information

Mojo 1.2.0 and 1.3.0, Linux x86-64.
