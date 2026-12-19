# [BUG] An `Optional` used before a coroutine's first `__await` crashes the compiler

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: fixed; its nightly 1.4.0.dev2026121809: its program does not build there. Not on Modular's tracker. Its program uses `_asyncrt._run`, which the nightly no longer has; the nightly of 14 December built the same coroutine driven by hand.

**Reproduction:** [optional_before_await.mojo](optional_before_await.mojo)
<!-- status:end -->

Suggested labels: `mojo`, `async`.

### Bug description

### Actual behavior

A register-passable `Optional` (`Optional[Int]`, `Optional[StaticString]`,
`Optional[SourceLocation]`) created in an `__async def` before its first
`__await` makes the build fail. The diagnostic varies:

```
Operand is null
  store {} undef, <null operand!>, align 1
mojo: error: failed to produce an archive for the module: failed to lower module to LLVM IR for archive compilation, translate module to LLVMIR failed
```

Other runs and variants give `parsed use-list orders were invalid and could
not be applied`, `LLVM ERROR: 'pop.pointer.bitcast' has a null operand,
result or block argument type`, `'pop.union.bitcast' op operand #0 must be
pointer to a parameterized union type`, `'pop.store' op failed to verify that
pointer element type`, or a segfault. One variant (`var o =
Optional[Int](../n); var v = o.value()`) ran until the system killed it.

This is easy to hit without writing `Optional` at all: bounds-checked `List`
indexing (`check_bounds`) builds an `Optional[SourceLocation]` for its
`location` argument, so `values[0] = 10` before the first `__await` fails the
same way, as does a direct `check_bounds(0, n)`.

| Variant | Mojo 1.2.0 |
|---|---|
| `Optional[Int](../None).or_else(n)` before the first `__await` | build fails |
| the same after the `__await` | prints 3 |
| the same in an `@always_inline` sync helper called before the `__await` | build fails |
| the same in a `@no_inline` sync helper | prints 3 |
| `Optional[String]` instead | prints 3 |
| `p[][0] = 10` (`p` a pointer to a `List[Int]`) before the `__await` | build fails; builds with `-D ASSERT=none` |
| a `debug_assert` with a literal or formatted message, or `location=call_location()` | builds |
| an `@always_inline` helper passing `location=location.or_else(call_location())` from a `location: Optional[SourceLocation] = None` argument to `debug_assert` (what `check_bounds` does) | build fails |

### Expected behavior

The program builds and prints `result 3 (expect 3)`.

### Steps to reproduce

```mojo
from std.runtime._asyncrt import _run, create_task


__async def one() -> Int:
    return 1


__async def run(n: Int) -> Int:
    var v = Optional[Int](../None).or_else(n)
    var t = __await create_task(one())
    return t + v


def main():
    print("result", _run(run(2)), "(expect 3)")
```

`mojo build optional_before_await.mojo` fails on macOS and on Linux. Moving
the first line of `run` below the `__await` makes it build and print 3.

### Notes

- Possibly the same bug as #7249 (same `parsed use-list orders` crash
  inside an `async def` body, from `DeviceContext.enqueue_copy` /
  `enqueue_function` before an `await`). If those functions bounds-check or
  build an `Optional` argument, `-D ASSERT=none` or moving the calls into a
  `@no_inline` helper (that issue's own workaround) would be consistent with
  this report.
- The varying messages and the dependence on code before the first
  suspension resemble a compiler crash this project traced to hot-state
  pruning erasing an operation before its nested operations (fixed by a local
  patch, `https://github.com/drobertson-dev/mojo-http/blob/main/toolchain/patches/mojo-1.2/0011-order-hot-pruning-by-ir.patch`).
  Every variant above builds and runs correctly with the patch series rebased
  onto `mojo/v1.2.0` (527d069ee1); which patch fixes it has not been
  isolated.
- The `store {} undef, <null operand!>` form resembles #6527 (`-O0`), where
  an empty struct is stored through a mistyped pointer.
- Workaround: do such work in a `@no_inline` synchronous helper, or after the
  first suspension.

### System information

- `pixi info`: Pixi 0.62.2, osx-arm64 (macOS 27.0, Apple M4); also Linux
  arm64 (Ubuntu 24.04, kernel 7.2)
- `pixi list mojo`: `mojo 1.2.0 release`, `mojo-compiler 1.2.0 release`
  (2016d0cd)
