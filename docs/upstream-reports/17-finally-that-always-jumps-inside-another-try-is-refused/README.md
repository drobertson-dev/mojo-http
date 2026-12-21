# [BUG] A `try` whose `finally` always jumps, inside another `try`, is refused: "use of uninitialized value"

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: present. Not on Modular's tracker. Issue #7818 is about a `finally` too, and is another fault.

**Reproduction:** [finally_always_jumps.mojo](finally_always_jumps.mojo) · **Fix:** [0074-a-finally-that-always-jumps-ends-what-leaves-its-try.patch](0074-a-finally-that-always-jumps-ends-what-leaves-its-try.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`.

### Bug description

### Actual behavior

```mojo
def except_outside(m: Int, mut tr: List[Int]) raises -> Int:
    for i in range(3):
        try:
            try:
                if m == i:
                    raise Error("x")
                tr.append(1)
            finally:
                continue
        except e:
            tr.append(50)  # error: use of uninitialized value 'tr'
    return total(tr)
```

The program does not build, at any level:

```
error: use of uninitialized value 'tr'
```

`tr` is an argument. With a `finally` clause on the outer `try` in place
of the `except` clause, the same error is given there, and two more at the
outer `try` line, for `(expression temporary)` and `__error__`. The same
with `break` or `return` in the inner `finally` clause. Each part alone
builds and runs as Python does: the inner `try` without the outer one, and
the outer one without the inner.

**The likely cause.** A `finally` block is copied to every terminator that
leaves its `try` (`lowerTryFinally` in `LowerSemanticCF.cpp`), and where
the block ends in a jump of its own the copy replaces that terminator: the
raise never leaves the `try`. But the `lit.try` case of `lowerBlock` has
merged the effects of the try body, the except block and the else block
into the enclosing region's (`effects.mergeControlEffects(...)`) before it
looks at the `finally` block. The outer `try` is told that its body
raises, keeps its except block (or the error path of its own `finally`),
and that block has no predecessor. `CheckLifetimes` then finds nothing
initialized there.

This project's patch 0074 keeps those three effects apart and merges them
only where the `finally` block falls through. The outer `try` then sees a
body that does not raise, and replaces its except block with
`unreachable` as it does for any such body (with the warning "'except'
logic is unreachable, try doesn't raise an exception").

### Expected behavior

```
except outside: 2 2 2 3
finally outside: 23 23 23 24
```

(what Python prints for the same code: the `continue` in the inner
`finally` clause takes the place of the raise.)

### Steps to reproduce

```sh
mojo run finally_always_jumps.mojo
```

### System information

Mojo 1.2.0 and the nightlies 1.3.0.dev2026113005 and 1.3.0.dev2026120405, Linux
x86-64.
