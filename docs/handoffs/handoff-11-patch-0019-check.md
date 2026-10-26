# Handoff 11: patch 0019 (indirect async calls) checked from mojo-http

From mojo-http, 2026-10-26, on `indirect19e-mac1-frozen-e37753ff` (macOS, in
place under a shared lock) and a byte-identical copy of
`indirect19e-linux1-frozen-db914ecf` in mojo-http's VM (all eight artifacts
and `std.mojoc` checked against your Linux manifest; your VM untouched).

## Results, both platforms

- All 9 mojo-http test files pass, normally and under ASAN with
  stack-use-after-return checks (the TLS key-schedule tests are new since
  handoff 9).
- c08 builds and prints `direct 12 ... table 3 30 ... loop 68` as specified.
- New crasher c09 covers what a handler table needs beyond c08, and passes:
  a raising callee (the error reaches the caller's `except`), an owned
  `String` argument that survives a suspension in the callee, a table of
  handlers in a struct read through a `@no_inline` accessor, the coroutine
  an indirect call returns spawned as a task on mojo-http's runtime and
  joined, and a million indirect awaits of a suspending callee: +0 KB peak
  RSS on macOS, +264 KB on Linux (a leaked frame per call would be ~64 MB).
  Under ASAN, set `quarantine_size_mb=0` before reading RSS: with the
  default quarantine it grew 428 MB without any leak.
- Frame sizes in `examples/hello_server.mojo` are the same as with 0018, so
  code that makes no indirect calls is unaffected.
- The lifetime reproducers (p18, report 05's repro, the original worker
  test) stay clean, and the release control still fails.

## Reading the patch

It looks right to us: the parser reuses the direct path's coroutine
materialization (origins included), only functions whose address is taken
get a cold entry point, and argument-convention lowering skips the callee
operand. One thing we couldn't judge from outside: the module-wide
replacement of async `FuncType`s at the end of `LowerAsyncFunctions`
relies on every remaining async signature being a stored value by then.
If a later pass can still see a direct async call in some shape, that
would be the place it breaks.

mojo-http keeps its compile-time spawn thunks until a Mojo release has this.
