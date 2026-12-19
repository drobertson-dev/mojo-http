# [BUG] `_Global` named by joining a parameter allocates on every lookup

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026121809: present. Not on Modular's tracker. About 115 MiB in the program, on Linux.

**Reproduction:** [global_joined_name.mojo](global_joined_name.mojo) · **Fix:** [0029-static-global-keys.patch](0029-static-global-keys.patch)
<!-- status:end -->

Suggested labels: `mojo`, `stdlib`.

Like reports 06, 07 and 08, this one involves the standard library; where the
allocation comes from (the stdlib or the compiler's materialization of the
name parameter) isn't settled.

### Bug description

### Actual behavior

A `std.ffi._Global` whose name joins a literal and a parameter allocates
memory at every `get_or_create_ptr()` and never frees it:

```mojo
def joined[name: StaticString]() raises -> Int:
    comptime G = _Global["global_joined_name:" + name, _seven]
    return G.get_or_create_ptr()[]
```

2,000,000 lookups grow peak RSS by about 128 MB: 64 bytes a lookup, the
size of an allocation holding the 48-byte joined name.

These don't grow:
- a literal name, or a `StaticString` parameter passed through unchanged;
- `reflect[T].name()`, or two literals joined;
- `get_static_string["global_joined_name:", name]()`;
- the same joined name (a `comptime` `StaticString`) passed to a Mojo
  function or a C function, by pointer or as a `StaticString`;
- `KGEN_CompilerRT_GetOrCreateGlobal` called directly with a name in a
  fresh allocation each time.

So it is specific to the joined name reaching `_get_global`'s external call
through `_Global`'s parameters.

Found under LeakSanitizer (the toolchain's patch 0029 normalizes the name
with `get_static_string` inside `_get_global`). Reproduced here on the
stock release.

### Expected behavior

The name materialized once (or in static memory), with no allocation per
lookup.

### Steps to reproduce

```sh
mojo run global_joined_name.mojo
```

It prints peak RSS growth for 2,000,000 lookups with each key: about 32 KB
for the `get_static_string` key and 134 MB for the joined one (macOS; the
units are KiB on Linux).

### System information

Mojo 1.2.0, macOS 27 arm64.

### Workaround

Name the global with `get_static_string[prefix, name]()`, which keeps the
joined name in static memory. mojo-http does this for its regex cache and
body plans.
