# [BUG] A `continue` of a `comptime for`, written in the `else` clause of a run-time loop of its body, does nothing at `-O0` and is refused above

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026121809: present. Not on Modular's tracker.

**Reproduction:** [comptime_for_continue_in_else.mojo](comptime_for_continue_in_else.mojo) · **Fix:** [0061-comptime-for-continue-leaves-its-own-pass.patch](0061-comptime-for-continue-leaves-its-own-pass.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`.

### Bug description

### Actual behavior

```mojo
@no_inline
def continue_from_else(m: Int) -> Int:
    var r = 0
    comptime for i in range(3):
        var u = 0
        while u < 2:
            u += 1
        else:
            if m == i:
                continue
        r += 11
    return r
```

The `continue` belongs to the `comptime for`: the pass `m` names should add
nothing, so the function gives 22 for `m` of 0, 1 or 2 and 33 otherwise.

Built with `-O0` the program prints `33 33 33 33`: the `continue` does
nothing and the rest of the pass runs. Built with `-O1`, `-O2` or `-O3` it
is refused:

```
error: 'hlcf.break' op specifies 1 branch inputs but target expected 0
along control-flow edge from here
                continue
                ^
note: to end of parent operation here
        while u < 2:
        ^
```

A `break` in the same place is right (second function of the
reproduction: `0 11 22 33`).

**The likely cause.** Each pass of a `comptime for` becomes a loop of its
own, and a `continue` of the comptime loop a break of that loop. The loop
has no label, so the break leaves the innermost loop, and for a `continue`
written in the `else` clause of a run-time loop of the body that is the
run-time loop (`Elaborator.cpp`, `ParametricElaborator.cpp`).

This project's patch 0061 gives each pass's loop a label, and the break
names it. Report 15 is the neighbouring fault, with a `comptime for` as the
inner loop.

### Expected behavior

The program builds at every level and prints `22 22 22 33`, then
`0 11 22 33`.

### Steps to reproduce

```sh
mojo build -O0 comptime_for_continue_in_else.mojo
mojo build -O3 comptime_for_continue_in_else.mojo
```

### System information

Mojo 1.2.0, 1.3.0 and the nightly 1.4.0.dev2026121417, Linux x86-64.
