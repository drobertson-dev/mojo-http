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
  (conda-forge `aws-lc`, pinned through pixi; copied into the repo once
  stable), the rustls model. No cryptography in Mojo. **TLS 1.3 only, no
  1.2**, by choice. Whatever compiler issues the protocol code hits will
  come to you as probes, as before.
- **Principles** (also in `docs/PLAN.md`): no legacy compatibility without a
  concrete need; the fastest option is the default, with automatic fallback
  when the platform refuses it (io_uring to epoll, kTLS to user-space
  records); as few user-facing switches as possible.
- **HTTP/2** needs no compiler patch; it follows the same
  synchronous-state-machine design as our HTTP/1.1.
- **Linux performance work** (pipelined write coalescing, per-worker
  `SO_REUSEPORT`, an io_uring spike) is in mojo-http's runtime only. Results
  will come over as before, measured with the host idle.

## FYI: the 24 bytes 0018 adds to one frame

`examples/hello_server.mojo`'s `ticker` frame grows from 184 to 208 bytes
under `lifetime18d`. The new field is `{ ptr, i64, i64 }`: the `String`
`line` (stored inline, being short) built before `__await s.send(line)`.
`Stream.send` turns the span's pointer into an `Int`
(`Int(text.unsafe_ptr())`), and 0018 counts pointer-to-integer casts as
escapes.

In this case it's overhead, not a fix: the first `_stream_send_step` copies
the bytes into the connection, and the resumed calls never read `data`. But
the integer does cross the suspension (the awaitable passes `self.data` to
the resumed step too), and the compiler can't see that a `@no_inline`
callee never dereferences it. So a sound narrowing seems to need
interprocedural knowledge, something like LLVM's `nocapture`. Narrowing the
rule to "the integer is used in a later state" wouldn't help here, since it
is. Our view: 24 bytes per streaming task isn't worth much effort, but over
to you. We can also stop passing `data` to the resumed step on our side.

## FYI: M6.1 result (pipelined responses in one write)

mojo-http now appends each keep-alive response while more pipelined bytes
are buffered, and sends the batch before any wait for input, at EOF, before
a 100-continue or a streamed body, or at 64 KiB. One `send` per batch (0.125
per response at depth 8, was 1.0); on Linux 2.3-3.2x the throughput at
depths 8 and 16, unpipelined unchanged. The changes are all in
`mojo_http/http/server.mojo` (`_recv` returns `_NEED_FLUSH`, the `S_FLUSH`
state, `_on_eof`), if your server wants the same.

## FYI: M6.2 result (per-worker `SO_REUSEPORT`), which tempers handoff 8 §5

In mojo-http's VM at four workers, one `SO_REUSEPORT` listener per worker
served ~5% more connections per second under connection-per-request load,
with a lower p99, but used ~15% more server CPU per connection; keep-alive
throughput was no better, and `EPOLLEXCLUSIVE` on a shared listener changed
nothing measurable. The herd that handoff 8 §5 worried about is small at
four workers, so treat that suggestion as low priority until someone
measures it on bare metal with more cores. Also, macOS can't do it at all:
its `SO_REUSEPORT` sends every connection to the socket bound last.
`httpload -close` (new connection per request) is in mojo-http's
`bench/tools/httpload` if you want the same workload.

