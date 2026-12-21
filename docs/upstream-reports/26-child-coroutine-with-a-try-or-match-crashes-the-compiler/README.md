# [BUG] A child coroutine with a `try` or a `match` around its awaits crashes the compiler

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: its program does not build there. Not on Modular's tracker.

**Reproduction:** [child_try_or_match.mojo](child_try_or_match.mojo) · **Fix:** [0050-hot-ramp-ends-the-blocks-no-first-state-path-ends.patch](0050-hot-ramp-ends-the-blocks-no-first-state-path-ends.patch), [0060-hot-resume-keeps-the-jumps-into-what-it-holds.patch](0060-hot-resume-keeps-the-jumps-into-what-it-holds.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`, `async`.

### Bug description

### Actual behavior

Each of these, awaited by name from another coroutine, ends `mojo build`
with a segmentation fault, at `-O0` and at `-O3`:

```mojo
@no_inline
__async def await_then_raise(s: Slot, k: Int) -> Int:
    var acc = k
    try:
        __await Park(s)
        acc = may(acc)       # may raise
    except e:
        acc = 77
    return acc


@no_inline
__async def handler_awaits(s: Slot, k: Int) -> Int:
    var acc = 1
    try:
        acc += may(k) - k
        __await Park(s)
        acc += 10
    except e:
        __await Park(s)
        acc += 100
    return acc
```

and the same for a `try` whose handler does not await while the await after
the `try` is reached only through it, and for a `match` with a case that
does not await before one that does (third and fourth child of the
reproduction). Each of the four was also built alone: each crashes the
compiler. Written as the root coroutine, not as a child that is awaited,
`handler_awaits` builds and is right on the nightly.

**The likely cause (in 1.2.0's source).** A child that is awaited by name,
is not inlined and always suspends before it returns starts in a hot ramp:
a copy of what it does before its first suspension. The ramp holds the
first state only, so a region no path enters before the first suspension
(the `except` clause of a `try` that awaits before anything in it can
raise) is left with no block, and the lowering then reads that region's
first block (`LowerAsyncFunctions.cpp`).

This project's patch 0050 gives every such region its block (patch 0047,
whose fault the nightly no longer shows, is needed with it on 1.2.0). With
those the programs build, and a second fault shows in the last three: the
function a child is resumed in is made from its body with the first state
taken out, control flow of the first state that holds no suspension is
taken out whole, and a jump inside it goes with it. Where that jump is the
only way into code the child is resumed in (an `except` clause that awaits),
the code is erased as unreached, and a resume there begins the function
again. Patch 0060 keeps the nodes between such a jump and the node it goes
to. Whether main's reworked lowering has the second fault cannot be seen
until the first is repaired.

### Expected behavior

The program builds and prints `2`, then `12101 12101 12125`.

### Steps to reproduce

```sh
mojo build child_try_or_match.mojo
```

### System information

Mojo 1.2.0, 1.3.0 and the nightly 1.4.0.dev2026121417, Linux x86-64.
