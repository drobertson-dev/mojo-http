# [BUG] A coroutine with two suspensions that is awaited in one place and called in another does not build: "Terminator found in the middle of a basic block!"

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: its program does not build there. Not on Modular's tracker.

**Reproduction:** [awaited_and_called.mojo](awaited_and_called.mojo) · **Fix:** [0049-sliced-ramp-drops-the-return-of-an-erased-suspension.patch](0049-sliced-ramp-drops-the-return-of-an-erased-suspension.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`, `async`.

### Bug description

### Actual behavior

```mojo
@no_inline
__async def twice(s: Slot) -> Int:
    var acc = 1
    __await Park(s)
    __await Park(s)
    return acc


__async def root(s: Slot) -> Int:
    return __await twice(s)


def main():
    ...
    print(run(root(s), s), run(twice(s), s))  # awaited, and called
```

```
Terminator found in the middle of a basic block!
label %4
mojo: error: failed to produce an archive for the module: failed to
translate a module slice to LLVM IR
```

On the nightly at `-O0` and `-O3`, and on 1.2.0 at `-O3` (at `-O0` 1.2.0
stops earlier, on the `pop.store` error of issue #6527). With `twice` only
awaited, or only called, the nightly builds the program and it is right.

**The likely cause (in 1.2.0's source).** A coroutine that is awaited by
name in one place and called in another gets its hot ramp by slicing the
first state out of a copy. The slice makes a `return` for each suspension
it comes to and keeps them all, the one of a second suspension too, which
is not part of the ramp: two terminators in a row
(`LowerAsyncFunctions.cpp`).

This project's patch 0049 keeps a return only with its suspension.

### Expected behavior

The program builds and prints `1 1`.

### Steps to reproduce

```sh
mojo build awaited_and_called.mojo
```

### System information

Mojo 1.2.0, 1.3.0 and the nightly 1.4.0.dev2026121417, Linux x86-64.
