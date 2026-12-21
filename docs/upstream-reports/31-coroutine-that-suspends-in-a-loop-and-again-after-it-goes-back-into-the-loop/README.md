# [BUG] A child coroutine that suspends in a loop and once more after it goes back into the loop

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: its program does not build there. Not on Modular's tracker.

**Reproduction:** [suspension_in_a_loop_then_another.mojo](suspension_in_a_loop_then_another.mojo) · **Fix:** [0002-save-hot-resume-state.patch](0002-save-hot-resume-state.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`, `async`.

### Bug description

### Actual behavior

```mojo
@no_inline
__async def child(s: Slot, turns: Int) -> Int:
    var i = 0
    while i < turns:
        __await Park(s)
        i += 1
    __await Park(s)
    return 42


__async def root(s: Slot, turns: Int) -> Int:
    return __await child(s, turns)
```

`Park` suspends the coroutine and leaves its handle for the caller, which
resumes it. With `turns` at 3 the child should suspend four times and
return 42. It never returns: resumed after the suspension that follows the
loop, it is back in the loop, and suspends there again. The reproduction
stops after 20 resumptions, at `-O0` and `-O3`:

```
result -1 after 20 resumptions
BROKEN
```

**The likely cause.** A child that is awaited by name gets a hot ramp,
which runs it up to its first suspension and stores that suspension's
state, and a resume function for the rest. `populateHotResumeFrom`
(`LowerAsyncFunctions.cpp`) leaves out the store of the state before any
suspension the hot ramp can reach first (`frame.firstSuspends()`), since
the ramp has stored it. But the resume function can reach such a
suspension too, with another state's number in the frame: here both
suspensions are ones the ramp can reach first (the loop may make no pass),
the ramp stores state 1 at the one in the loop, and the resume function,
leaving the loop, suspends at the second with state 1 still in the frame.
The next resumption goes to state 1: into the loop.

The test `@branchy` in `lower-async-functions.mlir` expects the stores to
be left out.

This project's patch 0002 stores the state before every suspension of the
resume function.

### Expected behavior

```
result 42 after 4 resumptions
OK
```

### Steps to reproduce

```sh
mojo build suspension_in_a_loop_then_another.mojo
./suspension_in_a_loop_then_another
```

### System information

Mojo 1.2.0 and 1.3.0, Linux x86-64.
