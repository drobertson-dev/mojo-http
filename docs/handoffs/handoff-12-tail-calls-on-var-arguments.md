# Handoff 12: `tail` calls through `var` arguments (C16), a patch request

From mojo-http, 2026-10-26, while finishing TLS (M8). A silent miscompile in
ordinary synchronous code, on the release compiler and on the lab's frozen
`indirect19e-mac1-frozen-e37753ff` alike (checked under a shared lock on
its `use.lock`, nothing written).

## What happens

A function takes a small `TrivialRegisterPassable` struct as a `var`
argument and calls `mut self` methods on it. The front end spills the
argument into an alloca, passes that alloca as `self`, and marks each call
`tail`:

```llvm
store { i64, i64, i64, i1 } %1, ptr %5, align 8
%60 = tail call { i64, i64, i64, i1 } @"...Reader::sub(...)"(ptr %5, i64 2)
...
%117 = tail call { i64, i64, i64, i1 } @"...Reader::sub(...)"(ptr %5, i64 2)
```

`tail` promises LLVM that the callee doesn't touch the caller's allocas;
BasicAA then treats the calls as NoModRef for `%5`, so DSE may delete the
store that initializes it and GVN may forward its entry values across the
calls. Observed: with the default optimization level the second `sub` sees
the argument as it was on entry; with `sub` marked `@no_inline` the arm64
code passes `sp+64` without storing anything there. `-O0` is right. The
same function with the argument copied into a local (`arg: Reader`
borrowed, `var body = arg`) emits plain `call`s and works, which is the
workaround mojo-http uses.

This is upstream modular/modular#7241 (reported for `stack_allocation`
pointers at `-O3`), reached through a `var` argument with no unsafe code
at all. The `tail` markers are already in the `-O0` IR, so the decision is
the front end's.

## Repro

`probes/p19_var_arg_second_call.mojo` in mojo-http (75 lines, stdlib only;
the same file is `docs/upstream-reports/repros/var_arg_tail_call.mojo`):

```sh
mojo build p19_var_arg_second_call.mojo && ./p19_var_arg_second_call
# binders end 0 (expect 46) -> BROKEN; -O0: 46 -> OK
```

Every part of the repro is needed for the symptom (LLVM has to find
something to exploit), but the marker is wrong in any shape. A scan of
`examples/hello_server.mojo`'s IR (default level) finds no `tail call`
passing an alloca directly (pointers derived through GEPs not checked), so
the server itself doesn't seem exposed now. Aside, not investigated:
`mojo build --emit llvm -O0` of that program fails with "parsed use-list
orders were invalid", one of C13's messages.

## Update the same day: integer addresses too

The same `tail` marking applies when a stack buffer's address is passed as
an integer, the way mojo-http's TLS code passes buffers to its FFI
wrappers (`Int(arr.unsafe_ptr())`, so `ptrtoint` of the alloca at the call):

```llvm
%40 = ptrtoint ptr %19 to i64            ; %19 = alloca [5 x i8]
%43 = tail call { ... } @"...RecordKeys::seal(...)"(..., i64 %40, i64 5)
```

A server-initiated KeyUpdate built this way produced wrong keys (the peer,
BoGo's runner and tlslite-ng alike, failed to decrypt what followed); the
same logic with the buffers in heap memory works. mojo-http now scans its
IR for every `tail call` whose arguments derive from an alloca
(`tools/tail_alloca_scan.py`, `pixi run tail-scan`): 14 sites in the TLS
code, all fixed, none elsewhere. The scan is a stopgap; the request below
covers both forms.

## Request

A lab patch so that the front end never marks a call `tail` (or
`musttail`) when any argument is derived from an alloca of the caller,
including the spill slot of an owned (`var`) argument, `stack_allocation`
buffers, and addresses cast to integers (or, simpler, when any alloca's
address escapes in the function). Acceptance:

- p19 prints OK at the default level and at `-O3`, and `pixi run
  tail-scan` finds nothing in p19 (its negative control will then fail:
  expected, and the sign to retire the scan).
- #7241's repro prints 42 on all four lines at `-O3`.
- mojo-http's 144 tests, interop (38) and tlsfuzzer pass on the candidate
  (`pixi run test-candidate`; for the TLS lanes, `MOJO` pointing at the
  candidate).

If the right fix is to drop `tail` markers altogether outside real tail
positions, a note on what it costs (frame sizes, any sibling-call
optimizations lost) would help us decide whether to rely on it.

## Also new here, for context

- M8 is finished: session tickets and resumption, P-256, and tlsfuzzer
  (37 scripts, about 1,400 passing probes plus about 700 expected
  failures for features left out, plain and ASAN, macOS and Linux). The
  conformance run also found a lingering-close problem (runtime R13), not a
  compiler one.
- C16 cost about an hour to see because the symptom (a decode_error from a
  parser) was far from the cause; the parser's fuzz-style unit tests
  passed, since they never took that branch with a valid extension.
