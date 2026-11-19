# [BUG] `while len(list) > 0:` around `list.pop(i)` does not build with `--sanitize address`

Suggested labels: `mojo`, `compiler`.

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

### Steps to reproduce

```sh
mojo build --sanitize address docs/upstream-reports/repros/asan_while_len_pop.mojo
```

### System information

- Mojo 1.2.0 (the release this project is pinned to), linux-64 (x86-64,
  Ubuntu under WSL2).
- Not seen on Apple silicon macOS, where the same test file built under
  AddressSanitizer for months; linux-aarch64 was not tried.

Found when mojo-http's AddressSanitizer lane first ran on an x86-64 machine:
`tests/runtime/test_timer.mojo` had this loop. The test now counts its
passes instead.
