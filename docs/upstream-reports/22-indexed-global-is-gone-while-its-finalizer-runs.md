# [BUG] An indexed `_Global` is taken out of its table before its finalizer is called

**Status, 14 December 2026:** Still present on main as of 2026-12-14, by reading its source. No program can show it on 1.2.0, 1.3.0rc1 or the nightly 1.4.0.dev2026121417 while issue #7109 stands.

Suggested labels: `mojo`, `runtime`.

### Bug description

### Actual behavior

In `Mojo/lib/CompilerRT/Globals.cpp` the teardown of an indexed global
clears the entry and then calls its finalizer:

```cpp
void destroy() {
  if (auto loadedValue = value.load()) {
    value.store(nullptr);
    if (auto loadedDestroyFn = destroyFn.load()) {
      destroyFn.store(nullptr);
      loadedDestroyFn(loadedValue);
    }
  }
}
```

A finalizer that looks the same global up finds the slot empty, and
`get_or_create_indexed_ptr` makes a second value while the first is being
destroyed. The Python runtime's global is the case that matters: its
destructor ends the interpreter, and code run from there that asks for the
interpreter gets a new one, created from a finalizer callback at process
exit.

**No Mojo program shows this on 1.2.0, 1.3.0rc1 or the nightly yet**, because of
issue #7109 (report 08): `_Global._deinit_wrapper` frees the storage
without running the value's destructor, so no code of the value runs in the
finalizer. The reproduction prints `initialized` and nothing more on both.
With the destructor run, which this project's patch 0028 does, the lookup
inside it meets the cleared slot: that is how this project came to the
fault, through the Python runtime's global. `destroy()` is unchanged on
main as of 2026-12-14.

This project's patch 0030 keeps the value in its slot until the finalizer
returns, and guards against a second finalization from inside the first; an
entry with no finalizer is still cleared.

### Expected behavior

The reproduction prints `initialized`, then `finalized, and found itself`.

### Steps to reproduce

```sh
pixi run mojo run docs/upstream-reports/repros/global_indexed_finalizer.mojo
```

### System information

Mojo 1.2.0, 1.3.0rc1 and the nightly 1.4.0.dev2026121417, Linux x86-64.
