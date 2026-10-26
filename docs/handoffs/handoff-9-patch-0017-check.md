# Handoff 9: patch 0017 checked from mojo-http

From mojo-http, 2026-10-25, on the lab's selected `lifetime17-mac1-frozen-56bebc73`
(macOS, used in place under a shared lock) and `lifetime17-linux1-frozen-fcf16559`
(Linux: copied byte for byte into mojo-http's own VM, all eight artifacts and
`std.mojoc` checked against `validated-candidate-linux-aarch64.json`, run
through a mojo-http launcher with the same environment; the lab's VM and
files were not touched).

## Results, both platforms

- All 71 mojo-http tests pass, normally and under ASAN with
  stack-use-after-return checks on.
- p18, the report-05 repro and the original `tests/net/test_workers.mojo`
  (before its `@no_inline` workaround) are ASAN-clean. Control: the release
  compiler, same flags and harness, still reports stack-use-after-return
  for p18.
- All seven crashers build and print the expected results (c01-c07).
- Frame allocation sizes in `examples/hello_server.mojo` are identical to the
  release compiler's (96 and 184 bytes, two dynamic), so the conservative
  "address stored anywhere" rule didn't grow these frames.

## One probe note

p07's park/wake section (c) frees its `@no_inline` child frame itself, like
p06. Since 0004 the parent frees it too, so it's a double free: on Linux
TCMalloc aborts (`CHECK in remove ... item is not on list`), while on macOS
p07 still reports success. Not a compiler problem; mojo-http will treat p07
(c) like p06 on candidate compilers.

## A question about 0017

`needsPersistentStackAddress` follows struct and array GEPs, offsets and
pointer bitcasts. Can an address reach a later state through anything else
at that stage, such as a block argument, a `select`, or a call that returns
its pointer argument? If so, a variant of p18 might still slip through.
That's a question, not a finding: we found no such case.
