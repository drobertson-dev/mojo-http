# [BUG] A `break` in a loop's `else` clause destroys a value before its last use

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026121809: present. Not on Modular's tracker.

**Reproduction:** [break_in_loop_else.mojo](break_in_loop_else.mojo) · **Fix:** [0056-lifetime-check-break-finds-its-loop.patch](0056-lifetime-check-break-finds-its-loop.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`.

From the security audit of this project ([where these came from](../README.md#where-these-came-from)).

### Bug description

### Actual behavior

Plain synchronous code with no `unsafe_` operation, at every optimization
level, with no diagnostic:

```mojo
@no_inline
def f(n: Int) -> Int:
    var t = List[Int]()
    t.append(n)
    var u = 0
    for i in range(0, 5):
        u = 0
        while u < 2:
            u += 1
        else:
            break
    return t[0] + u

def main():
    print("f", f(40))
```

```
f 2
```

Expected `f 42`. The `List` is destroyed at the `break`, so `t[0]` reads freed
memory: built with `--sanitize address -g1`, 1.2.0, 1.3.0rc1 and the nightly of 14 December all report a heap-use-after-free
(a read of size 8) there. **The likely cause** (the audit's reading): `lowerLITLoop` in `LowerSemanticCF.cpp` lowers the
`else` block with the outer loop as the current loop, and the two scans in
`CheckLifetimes.cpp` don't read the jump's label, so the jump gets the inner
loop's sets.

This project's patch 0056 has the lifetime check read the label of a jump written in an `else` clause, so the jump gets the sets of the loop it leaves.

### Expected behavior

`f 42`, and nothing from the sanitizer.

### Steps to reproduce

```sh
mojo build break_in_loop_else.mojo
./break_in_loop_else
```

### System information

First seen on Mojo 1.2.0; the status lines above say where it shows now. Linux x86-64.
