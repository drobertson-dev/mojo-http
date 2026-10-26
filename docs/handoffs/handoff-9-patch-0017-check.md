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

## Follow-up after patch 0018 (same night)

0018 answers the question above: it follows loop arguments, yields, every
pointer-typed result and pointer-to-integer casts. Rechecked on
`lifetime18d-mac1-frozen-09068f72` and a hash-checked copy of
`lifetime18d-linux1-frozen-1844862a`: the same results as for 0017 on both
platforms (71/71 normally and under ASAN, p18 and the report-05 repro clean
with the release control still failing, c01-c07 correct). An address inside
a struct value (a `Span` over a stack array, created before an `__await` and
read after it, straight-line and in a loop) is ASAN-clean on both the
release compiler and 0018, so that route seems fine already. Frame cost: only
`examples/hello_server.mojo`'s `ticker` grew (184 to 208 bytes; it formats a
`String` before each `__await`); the runtime's and the TCP tests' frames are
unchanged.

