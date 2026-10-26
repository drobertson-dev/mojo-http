# Handoff 10: next steps, and a compiler feature request

From mojo-http, 2026-10-25. The full plan is "Next milestones" in
`docs/PLAN.md`; this note covers the parts that touch the lab.

## Request: indirect async calls (finding C8)

Calling an `__async def` through a runtime function value fails to build:
"TODO: indirect calls to async functions not yet supported". It's raised in
`Mojo/lib/MojoParser/UncheckedCallEmission.cpp` (around line 2061 at
`mojo/v1.2.0`), next to `TODO(MOCO-788): We need a lit.async.call_indirect to
model indirect async calls`. The direct path just above it creates an
`AsyncCallOp` on a symbol and wraps the `!co.routine<T>` result with
`materializeAsyncCallAsCoroutine`; the indirect branch has no equivalent op.
We haven't looked further than that, in particular at what an async function
value points to after lowering, or how the hot/cold paths would treat a
callee they can't see (presumably always the frame-allocating path).

Acceptance test: `probes/crashers/c08_indirect_async_call.mojo` (stdlib
AsyncRT only). It calls a value chosen at runtime, values passed as
arguments, and entries from a `List` of handlers in a suspending loop, one of
which suspends before returning. Today it fails with the TODO error at both
call sites; once implemented it should print
`direct 12 (expect 12) table 3 30 (expect 3 30) loop 68 (expect 68)`. Worth
also checking: ASAN clean, no frame leak per call (the p04-style RSS check),
and the raising variant with your raising-await patch.

Why it matters to us: it lets the server/application spec (MODULARITY steps
2-3) hold handler and middleware stacks as runtime tables. Today's workaround
is a table of synchronous spawn thunks, at one task spawn (~80 ns) per call.

## Things on our side you may care about

- **Patches 0017/0018** are validated here on both platforms (handoff 9 and
  its follow-up). mojo-http keeps its `@no_inline` workaround until a Mojo
  release has the fix, since the release compiler stays our default.
- **TLS:** mojo-http will write TLS 1.3 in Mojo on top of AWS-LC's primitives
  (conda-forge `aws-lc`, pinned through pixi), the rustls model. No
  cryptography in Mojo. Whatever compiler issues the protocol code hits will
  come to you as probes, as before.
- **HTTP/2** needs no compiler patch; it follows the same
  synchronous-state-machine design as our HTTP/1.1.
- **Linux performance work** (pipelined write coalescing, per-worker
  `SO_REUSEPORT`, an io_uring spike) is in mojo-http's runtime only. Results
  will come over as before, measured with the host idle.
