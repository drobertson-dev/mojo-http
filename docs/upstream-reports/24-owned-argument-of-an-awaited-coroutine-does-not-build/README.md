# [BUG] An owned `String` or `List` argument of an awaited coroutine does not build: "use of uninitialized value"

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: its program does not build there. Not on Modular's tracker.

**Reproduction:** [owned_argument_await.mojo](owned_argument_await.mojo) · **Fix:** [0014-transfer-owned-async-arguments.patch](0014-transfer-owned-async-arguments.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`, `async`.

### Bug description

### Actual behavior

```mojo
@no_inline
__async def text_length(var text: String, s: Slot) -> Int:
    __await Park(s)
    return text.byte_length()


__async def with_a_string(s: Slot) -> Int:
    return __await text_length(String("an owned argument"), s)
```

The build is refused, at `-O0` and at `-O3`:

```
error: use of uninitialized value '(expression temporary)'
    return __await text_length(String("an owned argument"), s)
           ^
```

The same with a `var xs: List[Int]` parameter given a list literal (second
pair of functions in the reproduction). With the parameters borrowed the
same code builds and prints the right answer (on the nightly at both
levels, on 1.2.0 at `-O3`).

**The likely cause.** An async call returns before its body has consumed
its inputs. An owned argument that lives in memory (`String`, `List`) is
handed over as the address of the caller's storage, and the lifetime check
counts the coroutine as borrowing storage the call has just consumed.

This project's patch 0014 passes such an argument into the coroutine by
value and no longer counts it as a borrow of the caller's storage. One
thing to know for whoever repairs it: once such calls build, the fold of an
await into a direct call can move the callee's start, and so its reads of
the argument, past the end of the caller's storage (patch 0025 makes the
fold wait until the owned inputs have been captured).

### Expected behavior

The program builds and prints `17 133`.

### Steps to reproduce

```sh
mojo build owned_argument_await.mojo
```

The coroutines are driven by hand through `std.builtin._coroutine`, so the
program needs no runtime.

### System information

Mojo 1.2.0, 1.3.0 and the nightly 1.4.0.dev2026121417, Linux x86-64.
