# [BUG] `while len(list) > 0:` around `list.pop(i)` does not build with `--sanitize address`

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: fixed; its nightly 1.4.0.dev2026121809: fixed. Not on Modular's tracker.

**Reproduction:** [asan_while_len_pop.mojo](asan_while_len_pop.mojo)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`.

**Status on upstream's main (checked 2026-11-21 against the nightly
1.3.0.dev2026112105):** fixed there. The program builds with `--sanitize
address` and prints 4950; the pass now looks inside the nested regions of
the break branch ([report 11](../11-loop-loses-what-runs-before-its-exit-test/README.md)
has the cause). The rest of this file describes Mojo 1.2.0.

### Bug description

### Actual behavior

This program builds and prints 4950:

```mojo
def main() raises:
    var want = List[Int]()
    for i in range(100):
        want.append(i)
    var n = 0
    while len(want) > 0:
        n += want.pop(0)
    print(n)
```

With `--sanitize address`, on linux-64, the build fails:

```
Mojo/stdlib/std/simd.mojo:2083:72: error: operand #0 does not dominate this use
Mojo/stdlib/std/simd.mojo:2083:72: note: see current operation:
  %143 = "pop.cast_to_builtin"(%arg0) : (!kgen.scalar<index>) -> index
mojo: error: failed to produce an archive for the module: failed to lower
module to LLVM IR for archive compilation, run LowerToLLVMPipeline failed
```

In a larger function the note points at the `while` line ("operand defined
as a block argument (block #0 neither in a parent nor in a child region)").

Two neighbours of the program build with the sanitizer:

- `want.pop()` (the last element) in place of `want.pop(0)`;
- a counter kept beside the list (`var left = len(want)`, `while left > 0:`,
  `left -= 1`) in place of `len(want)` in the condition.

### Expected behavior

The sanitizer build succeeds, as the plain build does.

### Cause

The `raise-for-loops` pass ([report 11](../11-loop-loses-what-runs-before-its-exit-test/README.md)
has the whole of it). The loop counts `len(want)` down, so the pass turns
it into a counted loop and moves the loop's exit path after it. On that path
is the list's destructor, inlined; with the sanitizer on it annotates the
buffer with the list's length, under `if capacity > 0`. The pass checks the
exit path's ops for uses of the loop's values, but not the ops nested under
them, so that use is left behind, pointing at an argument of a loop that is
no longer there. The verifier before LLVM lowering reports it. Without the
sanitizer the destructor of a `List[Int]` reads no length, and the two
neighbours that build don't count the list's own length down.

The IR is already invalid when the elaboration pipeline ends (its passes
run unverified in a release build): a second build against the same cache
directory fails reading it back, "parsed use-list orders were invalid and
could not be applied".

### Steps to reproduce

```sh
mojo build --sanitize address asan_while_len_pop.mojo
```

### System information

- Mojo 1.2.0 (the release this project is pinned to), linux-64 (x86-64,
  Ubuntu under WSL2).
- Not seen on Apple silicon macOS, where the same test file built under
  AddressSanitizer for months; linux-aarch64 was not tried.

Found when mojo-http's AddressSanitizer lane first ran on an x86-64 machine:
`tests/runtime/test_timer.mojo` had this loop. The test now counts its
passes instead.
