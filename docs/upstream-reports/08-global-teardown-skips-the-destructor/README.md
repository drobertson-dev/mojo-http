# [BUG] `_Global`'s teardown frees its value without destroying it

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: present. On Modular's tracker: [#7109](https://github.com/modular/modular/issues/7109), open.

**Reproduction:** [global_teardown.mojo](global_teardown.mojo) · **Fix:** [0028-destroy-global-payloads.patch](0028-destroy-global-payloads.patch)
<!-- status:end -->

Suggested labels: `mojo`, `stdlib`.

Like reports 06 and 07, this one is in the standard library.

### Bug description

### Actual behavior

A value created through `std.ffi._Global` is never destroyed: its
destructor doesn't run when the global is torn down, so whatever it owns
(a `List`, a `String`, a nested allocation) leaks.

`_Global._deinit_wrapper` (std/ffi/__init__.mojo) is commented "Deinitialize
and deallocate the storage", but it only deallocates: it calls `dealloc` on
the storage without destroying the `StorageType` in it first.

Found when a LeakSanitizer run flagged a global's list. Reproduced here on
the stock release.

### Expected behavior

The stored value destroyed, then its storage freed.

### Steps to reproduce

```sh
mojo run global_teardown.mojo
```

It prints "value 1" and the last line, but never "destroyed".

### System information

Mojo 1.2.0, macOS 27 arm64.

### Workaround

None needed here: mojo-http's globals live for the whole process (compiled
regex programs, per-route body plans, test logs), so the leak happens only
at exit. LeakSanitizer would report it; mojo-http's ASAN lanes run with
`detect_leaks=0`. The toolchain's patch 0028 destroys the value first.
