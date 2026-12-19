# A pointer to a caller's stack slot is passed in a call marked `tail` (Modular's issue #7241)

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026121809: fixed. On Modular's tracker: [#7241](https://github.com/modular/modular/issues/7241), open. The program here, a `var` argument's second call, is right on the nightly; the issue's own program, a pointer from `stack_allocation`, still shows the fault there.

**Reproduction:** [var_arg_tail_call.mojo](var_arg_tail_call.mojo) · **Fix:** [0020-stop-unsafe-frontend-tail-markers.patch](0020-stop-unsafe-frontend-tail-markers.patch)
<!-- status:end -->

[Issue #7241](https://github.com/modular/modular/issues/7241) is somebody
else's report: a pointer from `stack_allocation`, passed to a function that
is not inlined, goes in a call the compiler marks `tail`, so the callee runs
after the caller's frame is gone. [Our comment](../comments-on-existing-issues.md#modularmodular7241-pointer-from-stack_allocation-passed-to-an-out-of-line-call-is-emitted-as-tail-call)
adds a second way to reach it from plain Mojo, with no `stack_allocation`:
a `var` argument's second call.

```sh
mojo build -O3 var_arg_tail_call.mojo
./var_arg_tail_call
```

Right: `binders end 46 (expect 46) -> OK`. Mojo 1.3.0 prints `binders end 0`.

This project's patch 0020 stops the front end from marking a call `tail`
when it cannot know that no argument points into the caller's frame; LLVM
still makes a tail call of one it can prove safe.
