# [BUG] A `try` after a loop that every pass leaves by returning crashes the compiler at `-O1` and above

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026121809: present. Not on Modular's tracker.

**Reproduction:** [try_after_loop_that_returns.mojo](try_after_loop_that_returns.mojo) · **Fix:** [0053-simplify-cf-forgets-a-try-it-erased.patch](0053-simplify-cf-forgets-a-try-it-erased.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`.

### Bug description

### Actual behavior

`mojo build` ends with a segmentation fault at `-O1`, `-O2` and `-O3` (it
builds at `-O0`):

```mojo
@no_inline
def f(n: Int) -> Int:
    var i = 0
    while i < 3:
        i += 1
        try:
            use(n)
        except e:
            pass
        else:
            return 2
    try:
        use(n)
    except e:
        pass
    return n
```

`use` does not raise, so every pass of the loop returns. On the nightly the
stack passes through `mlir::Block::~Block()`.

**The likely cause.** `simplify-cf` removes a loop that every pass leaves
by returning, and the rest of its block with it. A `lit.try` in that rest
stays on the list of those to elide afterwards, and the pass then works on
the operation it has erased (`SimplifyCF.cpp`).

This project's patch 0053 takes an erased `lit.try` off that list.

### Expected behavior

The program builds and prints `u 1`, `u 5`, then `2 2`, as it does at `-O0`.

### Steps to reproduce

```sh
mojo build -O3 try_after_loop_that_returns.mojo
```

### System information

Mojo 1.2.0, 1.3.0 and the nightly 1.4.0.dev2026121417, Linux x86-64.
