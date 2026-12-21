# A pointer to a caller's stack slot is passed in a call marked `tail` (Modular's issue #7241)

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: present in part. On Modular's tracker: [#7241](https://github.com/modular/modular/issues/7241), open.

**Reproduction:** [var_arg_tail_call.mojo](var_arg_tail_call.mojo), [stack_allocation_tail_call.mojo](stack_allocation_tail_call.mojo) · **Fix:** [0020-stop-unsafe-frontend-tail-markers.patch](0020-stop-unsafe-frontend-tail-markers.patch)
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

## The issue's own shape

From the security audit of this project ([where these came from](../README.md#where-these-came-from)).

The shape of the issue itself, with today's spellings ([stack_allocation_tail_call.mojo](stack_allocation_tail_call.mojo)):

```mojo
from std.memory import stack_allocation
from std.memory.alloc import unsafe_alloc


@no_inline
def c_untracked(v: Pointer[Int, MutUntrackedOrigin]) -> Int:
    return v[unsafe_offset=0] + v[unsafe_offset=1]


@no_inline
def c_generic[o: MutOrigin](v: Pointer[Int, o]) -> Int:
    return v[unsafe_offset=0] + v[unsafe_offset=1]


@no_inline
def c_fill(v: Pointer[Int, MutUntrackedOrigin]):
    v[unsafe_offset=0] = 40
    v[unsafe_offset=1] = 2


def main():
    var a = stack_allocation[2, Int]()
    a[unsafe_offset=0] = 40
    a[unsafe_offset=1] = 2
    print("A stack_allocation -> untracked callee:", c_untracked(a))
    var b = stack_allocation[2, Int]()
    b[unsafe_offset=0] = 40
    b[unsafe_offset=1] = 2
    print("B stack_allocation -> generic callee:  ", c_generic(b))
    var d = stack_allocation[2, Int]()
    c_fill(d)
    print(
        "D callee writes into stack buffer:     ",
        d[unsafe_offset=0] + d[unsafe_offset=1],
    )
    var h = unsafe_alloc[Int](2)
    h[unsafe_offset=0] = 40
    h[unsafe_offset=1] = 2
    print("E heap -> untracked callee:            ", c_untracked(h))
    h.unsafe_free()
```

At the default level (`-O3`; `-O0` is right):

```
A stack_allocation -> untracked callee: 222969863919312
B stack_allocation -> generic callee:   127699853061840
D callee writes into stack buffer:      0
E heap -> untracked callee:             42
```

Every line should print 42 (A and B print whatever was in memory). The same
calls are reached without `stack_allocation`: an address that has been
through an integer (`fill_address(Int(p))` into a local `Array` reads back 0),
and in 1.2.0 and 1.3.0rc1 a `mut self` call on a `var` argument.

**The likely cause** (the audit's reading): `mayAccessCallerStack` decides from the origins the
exclusivity check collected. An owned argument is spilled to a slot after
that decision, and an address that has been through an untracked pointer or
an integer has no origin at all.
