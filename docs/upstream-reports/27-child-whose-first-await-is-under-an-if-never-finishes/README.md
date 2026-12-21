# [BUG] A child coroutine whose first suspension is under an `if` never finishes

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: its program does not build there. Not on Modular's tracker.

**Reproduction:** [first_await_under_an_if.mojo](first_await_under_an_if.mojo) · **Fix:** [0050-hot-ramp-ends-the-blocks-no-first-state-path-ends.patch](0050-hot-ramp-ends-the-blocks-no-first-state-path-ends.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`, `async`.

### Bug description

### Actual behavior

```mojo
__async def both_arms(s: Slot) -> Int:
    var acc = 1
    var i = 0
    while i < 2:
        i += 1
        if ((acc >> 5) & 1) == 0:
            __await Park(s)
            acc = mix(acc, 2)
        else:
            __await Park(s)
            acc = mix(acc, 3)
    __await Park(s)
    return acc & 0xFFFF


@no_inline
__async def one_arm(s: Slot, k: Int) -> Int:
    var x = k * 31 + 3
    if k == 1:
        __await Park(s)
    var y = x * 31 + 1
    __await Park(s)
    return x + y
```

Each is awaited by name from a root coroutine, and the root is resumed
until nothing is parked.

On the nightly the program builds at `-O0` and at `-O3` and prints `-1 -1`:
neither root ever returns. Each parks again on every resume, and the driver
gives up after 1,000 of them.

On 1.2.0 the program crashes the compiler at both levels. `both_arms` alone
crashes it at `-O0` and at `-O3` builds and never finishes, in the same way.

**The likely cause (in 1.2.0's source), for the first.** The hot ramp of an
awaited child holds its first state only. Nothing after the `if` belongs to
it, and the ramp's copy of the loop's body is left without a terminator
(`LowerAsyncFunctions.cpp`).

This project's patch 0050 ends every block the first state does not finish
in `hlcf.unreachable`, before the frame's loads and stores are placed. With
this project's toolchain both children give the right answers; which of its
patches the second one needs was not separated.

### Expected behavior

The program prints `1026 971089`.

### Steps to reproduce

```sh
mojo build first_await_under_an_if.mojo
./first_await_under_an_if
```

### System information

Mojo 1.2.0, 1.3.0 and the nightly 1.4.0.dev2026121417, Linux x86-64.
