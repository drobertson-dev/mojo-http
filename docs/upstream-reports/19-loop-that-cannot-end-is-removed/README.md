# [BUG] A loop that can never end is removed at `-O1` and above, and the program goes on past it

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: present. Not on Modular's tracker.

**Reproduction:** [loop_that_cannot_end.mojo](loop_that_cannot_end.mojo) · **Fix:** [0040-erase-only-loops-that-end.patch](0040-erase-only-loops-that-end.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`.

### Bug description

### Actual behavior

```mojo
@no_inline
def spin(n: Int) -> Int:
    var i = 0
    while i < n:
        i += 2
    return 7
```

Called with the largest `Int`, which is odd, `i` steps over the bound, wraps
to the smallest `Int` and goes round again: the loop never ends. Built with
`-O0` the program runs until it is stopped. Built with `-O1`, `-O2` or `-O3`
it prints at once:

```
went on past a loop that cannot end: 7
```

**The likely cause.** The loop is raised to a counted for-loop. A for-loop
is lowered to a loop that tests its variable and steps it with wrapping
arithmetic, so it can be a loop that never ends: a variable that steps by
two can step over its bound, wrap, and go round again. The canonicalizer of
`hlcf.for` (`HLCFOpsCanonicalizers.cpp`) erases any for-loop whose body has
no effect, whether or not it ends.

This project's patch 0040 erases such a loop only when it is sure to end:
when it has a count, or when its test is strict and its step odd (stepping
by an odd amount the variable takes every value of its type before it
repeats one, and a strict test fails at the largest or the smallest).

### Expected behavior

The program prints nothing and runs until it is stopped, at every level.

### Steps to reproduce

```sh
mojo build -O3 loop_that_cannot_end.mojo
timeout 5 ./loop_that_cannot_end; echo "exit $?"
```

`exit 124` is the right answer (still running after five seconds).

### System information

Mojo 1.2.0, 1.3.0 and the nightly 1.4.0.dev2026121417, Linux x86-64.
