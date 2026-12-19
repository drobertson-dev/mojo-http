# [BUG] A conditional expression of two string literals, for a `StringSpan`, crashes the compiler

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026121809: present. Not on Modular's tracker.

**Reproduction:** [conditional_string_literals.mojo](conditional_string_literals.mojo) · **Fix:** [0032-infer-contextual-conditional-types.patch](0032-infer-contextual-conditional-types.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`.

### Bug description

### Actual behavior

`mojo build` aborts at every optimization level:

```mojo
@no_inline
def pick(flag: Bool) -> Int:
    var span: StringSpan = "text/plain" if flag else ""
    return span.byte_length()
```

```
1.  Crash resolving decl body at loc("conditional_string_literals.mojo":7:5)
    >> def pick(flag: Bool) -> Int:
2.  Crash parsing statement at loc("conditional_string_literals.mojo":8:5)
    >>     var span: StringSpan = "text/plain" if flag else ""
```

The same with a conditional nested in an arm
(`"a" if first else ("long" if second else "")`).

**The likely cause.** `StringSpan` in the declaration is partially bound:
its origin is still to be inferred. The conditional hands that type to each
arm as the arm's destination, and the emitter casts this type-only
destination to an lvalue destination (`IREmitter.cpp`). Each arm can also
infer a different concrete type, here two static origins, and the two
results were joined as if their layouts agreed (`ExprConversions.cpp`).

This project's patch 0032 infers the concrete constructor result in each
arm, merges the two results as any two values are merged (origin unions
included), and carries the hint into a nested conditional without
converting an arm that is already concrete. Two arms of types that cannot
be merged are still an error.

### Expected behavior

The program builds and prints `10 0`, then `1 4 0`.

### Steps to reproduce

```sh
mojo build conditional_string_literals.mojo
```

### System information

Mojo 1.2.0, 1.3.0 and the nightly 1.4.0.dev2026121417, Linux x86-64.
