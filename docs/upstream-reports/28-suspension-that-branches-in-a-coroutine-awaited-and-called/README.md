# [BUG] An awaitable whose suspension holds an `if`, in a coroutine that is awaited and also called, crashes the compiler

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: its program does not build there. Not on Modular's tracker.

**Reproduction:** [suspension_body_branches.mojo](suspension_body_branches.mojo) · **Fix:** [0062-sliced-ramp-keeps-the-whole-of-a-suspensions-body.patch](0062-sliced-ramp-keeps-the-whole-of-a-suspensions-body.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`, `async`.

### Bug description

### Actual behavior

The awaitable parks the coroutine's handle under an `if` (one that resumes
at once when its result is ready has the same shape):

```mojo
@always_inline
def __await__(self):
    ...
    @always_inline
    def body(hdl: AnyCoroutine) {var}:
        if mode > 0:
            seen[] += 1
            slot[] = _addr(hdl)
        else:
            seen[] += 100
            slot[] = _addr(hdl)

    _suspend_async(body)
```

A coroutine that awaits it is awaited by name in one place and called in
another:

```mojo
@no_inline
__async def leaf(s: Slot, seen: Slot, k: Int) -> Int:
    var acc = 1
    __await ParkEitherWay(s, seen, k)
    acc += 10
    __await Park(s)
    return acc + k
```

`mojo build` ends with a segmentation fault at `-O0`. At `-O3` it ends the
same way in some builds and never finishes in others (stopped after 150
seconds at the longest). The same on 1.2.0 and on the nightly. With `leaf` only awaited,
the nightly builds the program and it is right.

**The likely cause (in 1.2.0's source).** A coroutine that is awaited in
one place and called in another gets the copy of its first state by slicing
(report 25). The slice follows the paths up to each first suspension and
keeps what they reach, but it does not go into a suspension's body and
marks only the operations directly in it: what an `if` in the body holds is
dropped (`LowerAsyncFunctions.cpp`).

This project's patch 0062 keeps the whole body. It builds on patches 0049
and 0050; until those the program did not build at all, so on 1.2.0 this
fault sits behind theirs.

### Expected behavior

The program builds and prints `16 12011 102`.

### Steps to reproduce

```sh
mojo build suspension_body_branches.mojo
```

### System information

Mojo 1.2.0, 1.3.0 and the nightly 1.4.0.dev2026121417, Linux x86-64.
