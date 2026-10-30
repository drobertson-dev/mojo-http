# Development log

This is the working plan as it was kept while mojo-http was built, from
Milestone 0 to Milestone 12: each milestone's notes, measurements and
decisions, in order, left as written. It is history, not reference. For the
current state, see [the architecture](../ARCHITECTURE.md),
[building and testing](../BUILDING.md), [protocols](../PROTOCOLS.md),
[the async envelope](../ASYNC-ENVELOPE.md) and [status and next work](../PLAN.md).

"The lab" and "http-mojo" are the companion project now called
mojo-native-http. "Handoff N" refers to the notes sent to it, which are in the
repository's history (`docs/handoffs/`, up to commit `a70474f`).

---

A native Mojo server runtime, built as close to from-scratch as is reasonable:
compiler-generated Mojo coroutines, driven by our own cooperative scheduler,
one executor per worker thread, native nonblocking I/O, and an HTTP/1.1 server
on top. No Python, no Promise machinery, no external async runtime.

This file is the living plan. Milestone status and decisions are updated as
work lands. Measurements live in `probes/README.md` (compiler/runtime facts)
and `bench/README.md` (performance history).

## Dependency rule

> Only Mojo source and Mojo standard-library imports, plus calls to
> platform-provided operating-system libraries (libc/libSystem) through FFI,
> plus AWS-LC for cryptographic primitives only (since 2026-10-26, M8).

Allowed: `socket`, `recv`, `kevent`, `epoll_*`, `pthread_*`, `clock_gettime`
via `external_call`. The Mojo compiler runtime (coroutine frame allocation,
the bundled allocator) is part of the toolchain, not a dependency we added.

Not allowed: CPython, libuv, Tokio, liburing, third-party parsers or
networking packages, any TLS library's protocol layer. The pixi dependencies
are the pinned `mojo` toolchain and `aws-lc` (conda-forge, installed as
`libcrypto-awslc` so it doesn't collide with the OpenSSL the toolchain's
Python brings along).

## Toolchain

- Pinned: **Mojo 1.2.0 (2016d0cd)** via `pixi.toml` (`mojo ==1.2.0`); built
  and tested on 1.1.0 (8189361e) until 2026-10-25. 1.2 renamed the async
  keywords to `__async`/`__await` (the bare words still compile, with an
  "unstable" warning per use); the sources use the new spelling, so 1.1.0 and
  compilers built from Mojo source before 2026-10-02 can no longer build them.
- Candidate lane: `pixi run test-candidate` runs the tests and probes with a
  patched, source-built compiler: whichever build the http-mojo compiler lab
  currently records as validated (a sibling `../http-mojo` checkout, or
  `COMPILER_LAB`), with every artifact hash checked before and after the run
  under the lab's lock. The release stays the default; the lane shows which
  envelope rules a candidate relaxes. With the lab's M4 build (patches
  through 0013) all tests pass, also at `-O0`/`-O2`, and every probe except
  the raising-await crasher (c03) is correct (see `probes/README.md`). That
  build predates the keyword rename, so the lane now skips it until the lab
  rebuilds from newer source.
- ASAN lane: `pixi run sanitize` builds and runs every test with
  `--sanitize address` on the release compiler, linking an upstream
  compiler-rt ASAN runtime (the http-mojo lab's approach; Apple's runtime has
  a different ABI marker; on Linux the toolchain's runtime works as is). It
  checks stack-use-after-return too (`detect_stack_use_after_return=1`,
  Linux's default). Run it after touching raw-pointer code.
- Linux lane: `scripts/linux.sh CMD...` runs any command in an OrbStack
  Linux machine (`mojo-http-linux`, Ubuntu 24.04 arm64), after copying the
  working tree into the machine's own disk.
- All private coroutine imports live in exactly one module:
  `mojo_http/runtime/_coro.mojo`. A toolchain change should only touch it.
- `probes/` pins the compiler behaviour we depend on. Re-run them on every
  toolchain bump (`pixi run probes`).

## Layering

```text
mojo_http/platform/   OS bindings: sockets, poller (kqueue, epoll), threads,
                      TLS, clock
mojo_http/runtime/    coroutine bridge, tasks, executor, timers, channels,
                      I/O driver, worker groups
mojo_http/net/        nonblocking TCP on top of runtime + platform; byte
                      transports under connections (TCP; TLS in M8)
mojo_http/http/       HTTP/1.1 parsing, connections, handler interface

examples/             runnable servers
tests/                behaviour and lifetime tests (plain `mojo build` programs)
probes/               compiler experiments, crashers, runtime-level repros
bench/                microbenchmarks, results history, load tools (Go, C)
tools/                the async-hazard lint
scripts/              test lanes (ASAN, candidate compiler), tool builds
docs/                 this plan, handoff notes, evidence
```

HTTP must not leak into the scheduler. Python must not enter any layer.

## The async envelope (Mojo 1.1.0; rechecked on 1.2.0)

Milestone 0 established what the 1.1.0 compiler lowers correctly. The runtime
is designed to stay inside this envelope, and `probes/` pins it.
Details and reproductions: `probes/README.md`.

**Works (verified):**
- Root coroutines created by calling an `async def` and driven by us: result
  slot, completion callback, resume, destroy. Including `raises` roots: an
  error raised after a suspension is delivered to our error slot.
- Inline awaitables: a struct with `@always_inline def __await__` calling
  `_suspend_async`. ~1.9 ns suspend+resume. May return a value, may raise
  after resuming, may suspend conditionally or in a `while` loop.
- `String`/`List`/struct locals, `mut` struct params, `if`/`else`, nested
  `while` loops across suspension points in root coroutines.
- `@always_inline async def` helpers (non-raising), including helpers with
  destructible locals and conditional suspension: they inline into the root
  frame, so there are no child frames and no per-await allocation.
- Running and resuming coroutines on native pthreads, including resuming on a
  different thread than the one that created the coroutine.

**Broken (avoid):**
1. `await` inside a `for` loop body: loop state is silently corrupted after
   resumption. Use `while`. Enforced by `pixi run lint` (`tools/lint.mojo`).
2. Awaiting an `async def ... raises` (even inlined): fails to lower. Raising
   is fine in roots and in awaitables' `__await__`, not in awaited helpers.
3. Awaiting a non-inlined child coroutine (`@no_inline async def`, or a helper
   the compiler declines to inline): compiler crashes if the child creates
   destructible values or awaits before its first suspension, verifier error
   if any path completes without suspending, infinite loop when it awaits
   another non-inlined child after a suspension, and its frame leaks after it
   completes. Compose with `@always_inline async def`, or `spawn` + `join`.
4. `-O0` builds crash the compiler (1.1.0: stdlib bytecode use-list error;
   1.2.0: a segfault).
5. Keeping a generic/union value (e.g. an `Optional` returned by an
   awaitable) in the coroutine frame across a later suspension: compiler
   crash or `'pop.union.bitcast' op operand #0 must be pointer to a
   parameterized union type`, or a frame-store verifier error
   (crashers/c05). Awaitables return `Status`/plain values;
   generic data moves through synchronous calls (`push`/`pop`).
6. Control-flow shapes around inlined suspension points that fail to lower
   ("operand does not dominate this use"): a wait loop followed by a
   conditional early `return`; the same call in both arms of an `if`/`else`
   after an `await`; fields of a `String` local or of `self` read after an
   `await` in a loop ("Instruction does not dominate all uses!", probe p16;
   capture addresses and lengths before the first await). Awaitables use one canonical shape:
   optional budget yield, then a `while True` wait loop whose exits are all
   inside the loop, then straight-line code with a single return.
7. Silent miscompile (probe p14): in a `while` loop that suspends, if two
   or more variables modified in the loop are used after the loop exits,
   one of them is read from a frame slot that was never written (0 or
   garbage). One live-out value is fine. Leave such loops with a `return`
   from inside the loop (or store results to memory inside it). This is
   probably the same bug as rule 1, and it is why every runtime awaitable
   exits from inside its loop. A related shape: a branch after the
   suspension that passes two loop-carried values to a call and then
   reassigns both corrupts them on the other paths.
8. Pointers turned into `Int` for FFI do not keep the pointee alive: Mojo
   ends a local's lifetime at its last *typed* use, so the stores that filled
   it can be dropped before the call reads them. Keep such locals alive
   explicitly (`_ = local^` after the call). Seen with `kevent` change lists.
9. Silent double destruction (probe p17, synchronous code): a value with a
   non-trivial destructor, reassigned inside a `while` loop, whose field is
   read directly earlier in the same iteration (typically the loop condition,
   `while not chunk.done:`) is destroyed twice per iteration. Read the field
   through a method (`chunk.is_done()`) or keep it in a local (`done`).
   Found by the http-mojo compiler lab; this code base has no such loop (the
   loop conditions that read fields go through pointers).
10. No `Optional` and no bounds-checked indexing before a coroutine's first
   suspension (found 2026-10-25). An `Optional[Int]` there crashes the 1.2.0
   compiler (crasher c07; fixed by the lab's builds), and `List` indexing
   builds one inside `check_bounds`. Where the indexing builds, on both sides
   of a suspending loop, the coroutine saves the address of that stack
   temporary in its frame and reads it on a later resume (probe p18, found by
   the ASAN lane's stack-use-after-return check; silent without ASAN; fixed
   by the lab's patch 0017, not yet in a release). Do such work in
   `@no_inline` synchronous helpers, as `tests/net/test_workers.mojo` does.

**Status on Mojo 1.2.0** (every probe and crasher rerun on 2026-10-25): rule
1 is partly fixed (`for i in range(n)` around an `__await` now works;
`range(a, b)` and iterating a `List` are still miscompiled, so the rule
stands); rules 2-7 and 9 are unchanged, with p14 now reading garbage instead
of 0 in one case. 1.2.0 also inlines fewer awaited children by itself:
probes/p00 now hits crashers/c01 unless its child is `@always_inline`.
Upstream has started replacing the coroutine frame construction (behind an
off-by-default pass option as of October); none of the lab's patches has
landed.

**Status on the compiler-lab candidate** (not a release yet, so the rules
above still apply to this code base): rules 1, 6 (field addresses after a
suspension, p16) and 7 are fixed, and the c05 reduction of rule 5 builds; for
rule 3 the frame leak, the nested-child loop and the crash on destructibles
before the first suspension (0011) and a child that can finish without
suspending (0012, crashers/c02) are fixed. Rule 9 is fixed (0013). Rule 4:
this whole suite builds and passes at `-O0` and `-O2`, but the lab's own
lifetime suite still fails at those levels, so it is not fixed in general.
Rule 2 (raising helpers) is fixed by the lab's later build of 2026-10-25
(`owned12-frozen-75bbbb42`, which also accepts owned `__async` arguments).
Rule 10 is fixed by its patch 0017 (builds `lifetime17-*`, 2026-10-25).

**Runtime rules that follow:**
- Tasks are always root coroutines owned by an executor.
- Every runtime operation that can wait is an inline awaitable built from a
  `@no_inline` synchronous *step* function (pattern adopted from the parallel
  http-mojo runtime). The step makes one attempt and, if it would block,
  registers the wait and returns `IO_PENDING`; the awaitable body is only
  `code = step(); while code == IO_PENDING: suspend; code = step()`. One Int
  is the only value live across the suspension; operation progress lives in
  runtime-owned records (`IoSource`, a heap op record for connect).
- Awaitable results are plain values/status structs; cancellation is observed
  as a status (and as a raise only where the caller is a raising root).
- Coroutine bodies stay thin: parsing and buffer work live in ordinary `def`s
  over runtime-owned state; frames mostly hold pointers and integers.
- Never hold a `mut` borrow of runtime state across a call that resumes
  coroutines. `mut` arguments (including `mut self`) lower to `noalias`, and
  resumed tasks reach the same state through raw pointers; LLVM then drops
  or caches stores (observed: `current` was never set). The run loop is a free
  function over `ExecPtr` for this reason.
- Values that hold raw runtime addresses (join handles) do not keep the
  `Runtime` alive under ASAP destruction; collect results via `block_on`.
- `spawn` only accepts `Coroutine[T, NoOrigins]`: coroutines that borrow
  nothing. An `imm` `String` argument is a reference into the spawner's frame
  and would dangle once the task outlives it; the origin set makes that a
  compile error. Owned (`var`) arguments to `async def` do not compile in
  1.1.0 at all, so tasks take `Int`s, pointers and trivially copyable handles;
  resources are handed over as handles with explicit close/free.

## Runtime design (Milestones 1-3)

- **Task vs coroutine.** A coroutine is the compiler's resumable frame. A task
  is our record: owner executor, state, cancel flag, wait sequence number,
  continuation handle, result cell, joiner. Records are pooled per executor and
  never returned to the allocator while the executor lives, so a record pointer
  plus generation (`TaskId`) is always safe to check for staleness.
- **Finding the task at a suspension.** The executor sets `current` before
  every resume, so a suspending awaitable only needs its executor. Objects
  that can wait (streams, channels, join handles, timers) carry a pointer to
  their owning executor; free functions (`sleep`, `yield_now`, `spawn`) use a
  pthread TLS lookup (~7 ns). We do not walk completion contexts or compare
  callback pointers: thin fn pointers are not canonical (probe p13).
- **Waits.** Each suspension bumps the task's `wait_seq`. Wakers hold
  `(record, generation, wait_seq)` and are ignored when stale. Registering the
  same `wait_seq` with several sources gives "message or deadline" selects
  without cancellation bookkeeping.
- **Executor tick:** check the cross-thread stop flag, fire expired timers
  (compacting stale ones), resume a bounded batch of ready tasks, poll I/O
  (block only when nothing is ready). A cross-thread message inbox is future
  work.
- **Immediate completion.** Awaitables test their condition first and only
  suspend when needed; already-ready I/O never goes through the scheduler.
- **Cancellation is cooperative.** Request, wake with reason `CANCELLED`, the
  task observes it at its next suspension point, unwinds normally, and only
  then are its frame and record reclaimed. Never destroy a suspended frame with
  live owned values in it.
- **Worker-local ownership.** One executor per thread; a connection's task is
  created on and never leaves its worker. Cross-worker communication is by
  explicit messages.

## Milestones

### Milestone 0: compiler/runtime boundary (done)
Probe suite `probes/p00..p12`. Established the envelope above and the costs:
root coroutine create/run/destroy ~40 ns (almost all allocator: 64 B
alloc+free ~37 ns), inline suspend+resume ~1.9 ns, TLS lookup ~7 ns.

### Milestone 1: single-worker executor (done)
Task pool with generation-checked records, FIFO ready queue with a
per-resume cooperative budget, `spawn`/`spawn_raising` + join handles,
`yield_now`, timer heap + `sleep_*`, cooperative cancellation, bounded
channel (`reserve`/`push`, `ready`/`pop`, `ready_until` deadlines), manual
clock for deterministic timer tests. Tests in `tests/runtime/`,
microbenchmarks in `bench/README.md` (task switch ~8 ns, spawn+join ~82 ns,
channel message ~10 ns).
Exit met: 10k concurrently waiting tasks on one thread with no scanning
(timer heap + waiter queues); round-robin fairness and budget-forced yields
are tested.

### Milestone 2: asynchronous TCP (done)
Readiness driver (kqueue on macOS, epoll on Linux, behind `Poller`) with
edge-triggered registration and per-fd readiness flags; nonblocking
accept/read/write_all/connect (with built-in retry) as step-based awaitables;
deadlines and cancellation on every wait. 11 TCP tests: 200 concurrent echo
clients, 8 MB transfer with partial writes verified byte by
byte, split reads, EOF, write-after-peer-close without SIGPIPE, refused
connects, read timeouts, close/cancel waking a blocked reader, slow-reader
isolation. `examples/echo_server.mojo`; single-thread echo roughly matches
Go `GOMAXPROCS=1` (`bench/README.md`).
Bug found by the stress tests: a readiness shortcut ("short read => drained")
lost the EOF when the peer's FIN had already arrived in an earlier event;
fixed by never marking a hung-up source drained.
The epoll backend landed 2026-10-25: same edge-triggered, register-once
semantics (`EPOLLIN|EPOLLRDHUP|EPOLLET`, plus `EPOLLOUT`), an eventfd for
cross-thread wakeups, `epoll_pwait2` for nanosecond timeouts with an
`epoll_wait` fallback. All tests pass on Linux arm64 unchanged.

### Milestone 3: multicore (done, cross-worker messages pending)
`WorkerGroup.start[main](n, arg)`: one native thread and one executor per
worker; the group owns the runtimes, so `stop()` (from any thread: atomic flag
+ poller wake, then cooperative `cancel_all`) can never reach a
destroyed executor. `SharedListener`: one listening fd attached to every
worker's poller as a *borrowed* source (detaching never closes it); whichever
worker's accept wins owns the connection for its lifetime. Tests: distinct
executors per worker, clean stop, 64 clients over a shared listener spread
across workers (`tests/net/test_workers.mojo`). Scaling: 3.65x at 4 workers
on CPU-bound work; syscall-bound echo is limited by the co-located load
generator (`bench/README.md`).
Remaining: a cross-worker message inbox (for work handoff and cross-worker
channels) and Linux `SO_REUSEPORT` kernel balancing as an alternative to the
shared listener.

### Milestone 4: HTTP/1.1 (done)
Strict RFC 9112 head parser over the connection buffer (offsets, no copies)
that rejects smuggling vectors (CL+TE, repeated TE, TE on 1.0, conflicting or
non-decimal CL, whitespace before colons, folding, bare CR/LF, missing or
duplicate Host); incremental in-place chunked decoder with size limits;
keep-alive and pipelining; 100-continue; 413/431/408/501/505; idle, request
and write timeouts; response-splitting protection; cached Date header.
Each connection runs a synchronous state machine driven by a three-line
step/suspend coroutine. Handlers are synchronous (`def(Request, Response)`);
streaming bodies via `res.stream[producer]()`, where `producer` is an
`async def(Stream) -> Int` task on the same worker (chunked for 1.1,
close-delimited for 1.0). 32 HTTP tests (`tests/http/`), including a slow
stream not delaying 50 other requests on the same worker and client
disconnects mid-stream. Hello world: 230k req/s on one worker vs 173k for Go
`net/http` at GOMAXPROCS=1; pipelined 541k vs 223k (`bench/README.md`).
Exit met: the same executor serves immediate responses, uploads and slow
streaming responses with no second execution model.
Next: request-body streaming for uploads beyond `max_body`, async handlers
that await before responding (both done in M10), cross-worker messages.
*Lingering close added 2026-10-26* (R13 follow-up): a response that
closes the connection while input may be left unread (after an error,
with pipelined bytes buffered, or with the socket still readable) is
followed by a half close and a bounded read, so the reset doesn't destroy
its end; a 2 MB `Connection: close` response had arrived truncated on
Linux. Only in those cases, as Go and nginx do: always lingering cost
12-20% more CPU per connection for one request each.

Next after the core: the modularity steps in [`MODULARITY.md`](../MODULARITY.md)
(backend interface, an ASGI-like server/application spec, codec/driver split).

### Milestone 5: measured optimization (ongoing)
Done so far: timer-heap compaction (flat memory under load), `kevent64` with
immediate polls, poll-failure reporting, an AddressSanitizer lane, and
same-client comparisons against Go and the http-mojo server
(`bench/README.md`). Queued, measure first: SIMD head scanning (line splitting
is ~55% of parsing a 645-byte head), request-body streaming, a timing wheel, and a one-process-per-core mode
on macOS (thread contention on socket calls; see `bench/README.md`).

## Next milestones (agreed 2026-10-25)

Order: 6.1-6.2, then 7, 8, 9. 6.3 is a research spike that can run any
time. The compiler lab works its own track in parallel. Linux is the
production target; macOS stays the development platform (plain HTTP on
localhost).

Principles for all of it:
- **No legacy compatibility** unless there's a reason beyond completeness
  (TLS 1.3 only, for example). Every old mode is more surface area.
- **The fastest option is the default.** When the platform refuses it, the
  runtime falls back on its own, with no setting for anyone to choose
  (io_uring to epoll, kTLS to user-space records).
- **As few switches as possible.** At most a diagnostic override where a
  fallback exists; no "this or that" options for the user or builder.

### Milestone 6: Linux performance
Baseline (OrbStack VM, client inside it, idle host): one worker ~640k req/s
at 1.3 us of server CPU per response, exactly one `recv` and one `send` per
response.
1. **Coalesce pipelined responses into one write.** *Done 2026-10-26.*
   While more pipelined bytes are buffered, each keep-alive response is
   appended to the output buffer instead of sent; everything pending goes
   out before any wait for input, at EOF, before a 100-continue or a
   streamed body, or at 64 KiB. One `send` per batch (0.125 per response at
   depth 8, was 1.0); Linux throughput x2.3-3.2 at depths 8 and 16,
   unpipelined unchanged (`bench/README.md`). Five new HTTP tests, two of
   them checked to fail on a broken flush (no flush before a read wait; EOF
   closing with responses pending).
2. **One `SO_REUSEPORT` listener per worker on Linux.** *Measured
   2026-10-26, not adopted yet.* macOS can't use it: its `SO_REUSEPORT` sent
   all 40 test connections to the socket bound last, where Linux spread 400
   over four sockets as 92/99/102/107. In the OrbStack VM with 4 workers and
   the client on the same CPUs, per-worker listeners served ~5% more
   connections per second under connection-per-request load (`httpload
   -close`), with a lower p99, but used ~15% more server CPU per connection
   (11.5 against 10.0 us), and keep-alive throughput was no better.
   `EPOLLEXCLUSIVE` on the shared listener changed nothing measurable. The
   herd it addresses is small at four workers. The implementation is on
   branch `m6-reuseport`, to re-test on bare metal with more cores and a
   separate client; it becomes the default only if it wins there.
3. **io_uring spike** (Linux kernel interface, raw syscalls and `mmap`, no
   liburing). It's completion-based: the kernel owns a buffer while an
   operation is in flight, so it is a second I/O driver behind the same
   awaitables, not another `PollerBackend`. Prototype multishot accept,
   `recv` with provided buffers, and `send`. If syscalls and CPU per
   response drop measurably, it becomes the Linux default, and the runtime
   falls back to epoll by itself when `io_uring_setup` fails or a needed
   feature is missing (old kernel, or a host that disables io_uring). No
   user-facing switch; at most a diagnostic override.
4. **Benchmark hygiene:** record the macOS host's load with every VM run
   (neither VM can see the other), and publish numbers only from a separate
   client machine on bare metal. *First half done 2026-10-26:* `pixi run
   bench-linux` runs the standard matrix and warns when the host was busy.

### Milestone 7: transport, connection driver and codec split
MODULARITY step 4. Three layers: a *transport* (plain TCP now, TLS in M8)
that moves bytes; a *connection driver* that owns buffers, deadlines and
backpressure; a *codec* (HTTP/1.1 now, HTTP/2 in M9) that parses and
serializes. TLS and HTTP/2 both need these seams; the HTTP/1.1 tests must
pass unchanged across the split.

*Transport seam done 2026-10-26* (`mojo_http/net/transport.mojo`): a
`Transport` trait (`open`, `recv`, `send`, `close`; never waits, answers
`WANT_READ`/`WANT_WRITE` instead, since TLS can need either direction from
either call), implemented by `TcpTransport`. Each connection holds a table
of its functions (`TransportOps`), so the code above stays non-generic and
listeners can differ; no measurable cost. The pipelined-flush rule moved
out of the socket code into the connection. All tests pass unchanged.

*Driver/codec split moved to M9.* The boundary's shape depends on HTTP/2
(reading and writing at once, many streams per connection, flow-control
waits, `Request`/`Response` pointing at a stream instead of the
connection); designed now for HTTP/1.1 alone it would likely be redone.
The codec will be chosen per connection at runtime, because h2c and
HTTP/1.1 share a port and TLS picks the protocol during the handshake
(ALPN).

### Milestone 8: TLS 1.3, the rustls model
- **Protocol in Mojo**, server side: handshake state machine, key schedule,
  record layer in our own buffers (no copy through a library's buffers),
  ALPN (`h2`, `http/1.1`) and SNI. AES-128/256-GCM and ChaCha20-Poly1305,
  X25519 and P-256 key exchange, ECDSA P-256 and RSA-PSS certificates. Not
  at first: 0-RTT, client certificates. A server doesn't validate
  certificate chains, so that part of TLS is out of scope.
- **TLS 1.3 only, deliberately.** Clients that can't speak 1.3 (IE 11,
  Android 9 and older, Java 8 before 8u261, OpenSSL 1.0-era tools, some old
  devices and inspection proxies) get a handshake failure. Most of TLS's
  historical attacks live in 1.2's options (cipher-suite choice,
  renegotiation, RSA key exchange), and 1.3-only means there is nothing to
  downgrade to. Revisit only for a concrete need, not for completeness.
- **Primitives from AWS-LC**, pinned through pixi (conda-forge `aws-lc`,
  built for osx-arm64, linux-aarch64 and linux-64; Apache-2.0/ISC): AEAD
  seal/open, X25519, ECDH, signatures, HKDF, SHA-2, and constant-time
  compares for every secret comparison. No cryptography written in Mojo:
  this compiler has silent miscompiles, and nothing guarantees it keeps code
  constant-time. Not vendored for now, so security fixes arrive by bumping
  the pin. Once our implementation is stable, copy in just the primitives we
  use (what Rust's `ring` did with BoringSSL's code), license permitting.
- **The dependency rule changes when this starts**: Mojo source and stdlib,
  OS libraries through FFI, plus AWS-LC for cryptographic primitives only.
- **kTLS on Linux:** after our handshake, hand the record keys to the
  kernel so it encrypts and decrypts, and the existing `recv`/`send` steps
  carry plain bytes. If it measures faster it's the default, falling back to
  user-space records by itself when the kernel lacks TLS support.
- **Testing:** RFC 8448's example handshakes as byte-exact test vectors;
  interop with curl, OpenSSL's `s_client` and browsers; BoringSSL's test
  runner and tlsfuzzer for conformance; fuzzing of every parser.
- **Non-blocking fit:** each handshake flight is a step function returning
  `IO_PENDING`, like today's TCP operations.
- *Step 0 done 2026-10-26:* `aws-lc ==5.12.0` pinned; bindings in
  `mojo_http/tls/crypto.mojo` (AEAD seal/open, X25519, HKDF, CSPRNG,
  constant-time compare), passing known-answer tests from the GCM spec,
  RFC 8439, RFC 7748 and RFC 5869 on macOS and Linux, also under ASAN. Test
  binaries link it through `tests/run.sh`.
- *Step 1 done 2026-10-26:* the key schedule (`mojo_http/tls/keys.mojo`):
  HKDF-Expand-Label, Derive-Secret, Early/Handshake/Master Secret, traffic
  keys and IVs, Finished keys and MACs, KeyUpdate, and a running transcript
  hash with snapshots. Matches every secret, key, IV and Finished value of
  RFC 8448's 1-RTT trace, plus a SHA-384 schedule and KeyUpdate checked
  against an independent Python implementation.
- **Rule for the TLS code:** secrets and buffers live in structs (fixed
  `Array`s or owned allocations) and are passed as addresses only at the FFI
  boundary. A test that passed a `List`'s address and didn't use the `List`
  again read freed memory (runtime R3; the ASAN lane reported it as a
  heap-use-after-free).
- *Step 2a done 2026-10-26* (`mojo_http/tls/messages.mojo`): a strict
  ClientHello parser (bounds-checked reader; RFC 8446 rules on versions,
  compression, duplicate and last extensions, key shares, SNI, ALPN;
  GREASE and unknown extensions ignored), negotiation (AES-128-GCM, then
  ChaCha20-Poly1305, then AES-256-GCM; X25519; the certificate's signature
  scheme; ALPN by server preference; HelloRetryRequest needed when no X25519
  share came) and the ServerHello. Tested on real ClientHellos captured from
  OpenSSL 3.6 and AWS-LC's bssl (both send an X25519 share next to their
  preferred X25519MLKEM768), hand-built cases for each rule, and every
  truncation and single-byte corruption of a real hello, all ASAN-clean.
- *Step 2b done 2026-10-26:* EncryptedExtensions (ALPN), Certificate,
  CertificateVerify and Finished builders; private keys and certificate
  chains loaded from PEM through AWS-LC; ECDSA P-256 and RSA-PSS signing.
  Signatures over the CertificateVerify input verify with AWS-LC and,
  independently, with OpenSSL's command-line tool. Test certificates in
  `tests/tls/data` (self-signed, test use only).
- *Step 3 done 2026-10-26:* the record layer (`mojo_http/tls/record.mojo`)
  and the server handshake as a transport (`mojo_http/tls/session.mojo`,
  `TlsTransport` over `TcpTransport`), behind `HttpServer.start_tls` /
  `serve_tls`. Middlebox-compatibility ChangeCipherSpec, KeyUpdate, alerts
  and close_notify are handled; `send` reports bytes only once their record
  is in the kernel. `pixi run tls-interop` checks 18 cases against OpenSSL
  3.6's `s_client`, AWS-LC's `bssl` and curl (LibreSSL on macOS, OpenSSL 3.0
  on Ubuntu): both groups, all three suites, ECDSA and RSA-PSS certificates
  with chain and host-name verification, and refusal of TLS 1.2-only and
  unsupported-group clients. All pass on macOS and Linux, also with the
  server under ASAN. Programs that never call `start_tls` don't link AWS-LC.
  Not yet (then): session tickets and resumption, 0-RTT, client
  certificates, kTLS.
- *HelloRetryRequest done 2026-10-26:* a client whose shares are all for
  groups we don't use is asked for X25519MLKEM768 or X25519 (transcript
  continued from message_hash of the first ClientHello; one compatibility
  ChangeCipherSpec). Interop: `openssl s_client -groups P-256:X25519` and
  `P-256:X25519MLKEM768` (22 checks now). `TlsConfig` also refuses a
  private key that doesn't match the certificate.
- **Post-quantum key exchange by default** (decided 2026-10-26;
  `mojo_http/tls/kex.mojo`): X25519MLKEM768 whenever the client offers it
  (browsers and OpenSSL 3.5+ do, first), else X25519. ML-KEM-768 comes from
  AWS-LC's KEM interface, which also applies FIPS 203's check to the
  client's encapsulation key. Tested by a simulated client reaching the
  same secret for both groups, by refusal of malformed and out-of-range
  keys, and by encapsulating to the key a real OpenSSL client sent.
- *Session tickets and resumption done 2026-10-26* (`mojo_http/tls/ticket.mojo`):
  one NewSessionTicket per connection, sent with the first response (the
  resumption secret is known once the server's flight is built, since no
  client certificate is asked for). Tickets are sealed with
  XChaCha20-Poly1305 under a random key made with the `TlsConfig` and
  shared by its workers (random 24-byte nonces, so no limit on how many
  are issued); they last 2 hours and die with the process. Resumption
  needs psk_dhe_ke (a fresh key exchange every time, so a ticket only
  authenticates), checks the binder, takes the ticket's suite (also
  through a HelloRetryRequest) and skips Certificate and CertificateVerify;
  an unusable ticket means a full handshake. No 0-RTT, so nothing to
  replay. Tested by unit tests (round trip, every single-bit corruption,
  expiry, another key's ticket) and against OpenSSL's binder from a real
  resumption hello, recomputed in Python; interop adds `s_client
  -sess_out/-sess_in` (AES-128 and AES-256 suites, after a
  HelloRetryRequest, and an unusable ticket) and `bssl -session-out/-in`:
  32 checks, all passing on macOS and Linux, also under ASAN. Records the
  session makes itself (ticket, KeyUpdate) now wait in `tx` for the next
  response or are written before `recv` waits, so the ticket costs no
  extra write. Found compiler bug C16 on the way.
- *P-256 key exchange done 2026-10-26* (RFC 8446 9.1 requires it; found
  missing while preparing the conformance run). A usable share is taken
  as it is, in the order X25519MLKEM768, X25519, P-256; only a hello with
  none gets a HelloRetryRequest, for the best group it lists. The client's
  point must be uncompressed and on the curve (AWS-LC checks). RSA
  certificates now also sign with RSA-PSS SHA-384 or SHA-512 when a client
  offers only those.
- *Conformance done 2026-10-26* (`pixi run tlsfuzzer`, scripts/tlsfuzzer.sh):
  37 of tlsfuzzer's TLS 1.3 scripts (about 2,100 probes, 1,400 of them
  passing and the rest expected failures) against both certificate types, at a pinned commit, passing on macOS and Linux, also
  with the server under ASAN. Every probe that fails is listed in
  `tests/tls/tlsfuzzer-expected.txt` with its reason: a feature left out
  on purpose (TLS 1.2, psk_ke, P-384/P-521/X448/FFDHE, AES-CCM, other
  certificate curves). Scripts for features we don't have at all (client
  certificates, certificate compression, EdDSA, external PSKs) or that need
  another kind of server (echo, timing harness) aren't run. The first run
  found and the code now handles: legacy_version of SSL 3.0 or below
  (protocol_version); an empty alert (unexpected_message); more than 64
  extensions, now any number up to a 128 KB ClientHello, with one-pass
  duplicate detection; key shares for groups not in supported_groups, or
  two for one group (illegal_parameter); an empty key share
  (illegal_parameter); records interleaved inside a fragmented handshake
  message, and a KeyUpdate not ending its record (unexpected_message); a
  second ChangeCipherSpec; plaintext over 2^14 + 1 with padding, and
  unprotected records over 2^14 (record_overflow); a record with no
  content type (unexpected_message, not bad_record_mac); SSL 2.0 hellos
  (refused at the header instead of waiting for a length that never
  comes); a plaintext alert from a client that can't use our keys (close
  quietly); rejected 0-RTT data, skipped as RFC 8446 4.2.10 requires (up
  to 32 KB, then refused); and a second ClientHello that changes more
  than RFC 8446 4.1.2 allows (illegal_parameter, by comparing a digest of
  the first). After a fatal alert the server now half-closes and drains
  what the peer still sends before closing (up to 1 MB), so the close
  doesn't reset the connection before the peer reads the alert; Linux
  under ASAN showed that one.
- *BoGo done 2026-10-26* (`pixi run bogo`, scripts/bogo.sh; on Linux
  `scripts/bogo-linux.sh`, which cross-builds the Go runner): BoringSSL's
  own test runner at a pinned commit, through a shim
  (`tests/tls/bogo/shim.mojo`) that connects out to the runner and serves
  TLS with our transport. 236 tests pass, none fail, on macOS and Linux,
  also with the shim under ASAN (whose errors force a failure, so they
  can't pass as an expected one). The other ~7,600 are client, DTLS or
  QUIC tests, or need features we don't have (client certificates, ECH,
  OCSP, external PSKs, BoringSSL's credential API): the shim exits 89 and
  they're skipped. `tests/tls/bogo/config.json` disables, each with its
  reason, 224 TLS 1.0-1.2 tests, parsing checks of extensions we ignore,
  and four disagreements (a garbage record version, which RFC 8446 says to
  ignore; decode_error for a Finished with trailing bytes, which tlsfuzzer
  requires; resuming over suite preference; P-384). BoGo found: binder and
  binder-count alerts, a PSK without psk_key_exchange_modes
  (missing_extension) and a second ClientHello dropping it, tickets for a
  client that can't use them, a too-long session id (decode_error), the
  0-RTT skip limit (now 16 KB, BoringSSL's), and that the server should
  always send the compatibility ChangeCipherSpec, GREASE its tickets and
  acknowledge SNI (not on resumption). For the shim, `TlsConfig` gained
  settings any user may want (group order, signature schemes, tickets on
  or off, largest record), and sessions gained accessors (SNI, group,
  HelloRetryRequest), the RFC 8446 exporter, a half close and a KeyUpdate.
  The KeyUpdate exposed a second form of compiler bug C16; all 14 such call
  sites in the TLS code are fixed and `pixi run tail-scan` now guards it.
- *From the lab's M8 (2026-10-26):* the server rekeys by itself (KeyUpdate)
  before a key has sent `TlsConfig.rekey_after` records, 2^24 by default
  (RFC 8446 5.5's AES-GCM limit is about 2^24.5), checked with tlslite-ng
  (`tests/tls/rekey_check.py`, in the tlsfuzzer lane); RSA keys are capped
  at 8192 bits; encrypted PEM keys are refused without a prompt (tested).
- *kTLS deferred (2026-10-26).* Measured headroom is small: user-space
  records cost about 0.25 us per keep-alive response here, the most kTLS
  could save for small responses, and its software AES-GCM in the kernel
  is no faster. Its real win is `sendfile` of large bodies without a copy
  through user space, which this server doesn't do yet. Also, the kernel
  loads the `tls` module on demand only for callers with CAP_NET_ADMIN, so
  most deployments would take the fallback path anyway unless the module
  is loaded. Revisit with static-file serving, where it belongs (with
  automatic fallback, per the principles).

### Milestone 9: HTTP/2
*Reference (2026-10-26):* the compiler lab finished its own HTTP/2 (http-mojo
`6a2b5eb`, reviewed in handoff 13). To take: the sans-IO codec under a
driver, the HPACK tables generated from RFC 7541's text with a `--check`
mode, the RFC 7541 vectors, its bounds table as the starting set of limits,
its header-validation rules, and its independent client tests on pinned
python `h2` (with attribution, as the lab did for our TLS). To do
differently: no per-byte copies or per-field allocations (decode HPACK into
one buffer with offsets), frames batched into each write, a Rapid Reset
limit by rate rather than per connection lifetime, and arbitrary response
fields. Add h2spec, which neither project runs yet.

First the driver/codec split deferred from M7, shaped by what HTTP/2 needs;
then a second codec on that driver: h2 over TLS via ALPN, h2c by prior
knowledge. HPACK, stream states, connection and stream flow control,
SETTINGS/PING/GOAWAY/RST_STREAM. Limits from the first version: concurrent
streams, header list size, HPACK table size, reset rate, CONTINUATION
length. Conformance with h2spec. No compiler patch needed: framing, HPACK and
flow control are synchronous code; streamed responses are spawned producers
that wait on flow-control windows with wait tokens.

*Done 2026-10-26* (`mojo_http/h2/`; `ServerConfig.h2`, on by default
since the benchmarks below):
- HPACK: tables generated from RFC 7541's text (`--check` in `pixi run
  check`), the RFC's 16 examples as tests. The decoder writes field bytes
  into one buffer with `RequestHead`'s 4-int layout, allocation-free per
  field, Huffman a nibble at a time; the encoder (responses) uses static
  indexes and literals without indexing, Huffman when shorter.
- Detection: ALPN (`TransportOps.protocol`, h2 offered first) or the
  preface on a cleartext connection's first bytes; anything else stays
  HTTP/1.1 on the same port.
- The connection (`h2/server.mojo`) is one task. A step reads and handles
  frames, runs handlers for complete requests, schedules DATA round robin
  within both windows, and writes frames batched up to 64 KiB; then it waits
  once, with one token registered as the socket's reader and/or writer, the
  deadline timer, the streams' notify slot and each running producer's
  joiner (`raw_set_joiner`). Stream contexts are pooled `Conn`s, so
  `Request`/`Response`/`Stream` are unchanged; responses take any handler
  fields (lowercased, connection-specific ones dropped), plus `date` and
  `content-length`. Cookie crumbs are joined, `host` comes from
  `:authority`. Producers append to their stream and wait while 64 KiB are
  unsent.
- Limits: 100 concurrent streams (REFUSED_STREAM beyond), header lists to
  `max_head` (431; a hard cap fails the connection), bodies to `max_body`
  (413, then RST_STREAM(NO_ERROR)), a per-connection body budget (past it
  only the oldest request gets window, so concurrent uploads queue instead
  of deadlocking), no frame reading while 256 KiB of output wait, token
  buckets for peer resets (Rapid Reset) and for PING/SETTINGS/empty
  DATA/PRIORITY, CONTINUATION size and count. Request, write-stall and idle
  deadlines; GOAWAY then a lingering read (R13) before closing.
- Conformance (`pixi run h2-check`): h2spec 146/146 over TLS and 145/146 in
  cleartext (the invalid-preface case is HTTP/1.1 on a shared port, listed
  as expected), 32 behaviour checks on raw frames (`tests/h2/h2_check.py`:
  exact error codes, limits, timeouts, flow control, producers) on both
  lanes, curl; also under ASAN. 4 in-process tests in `pixi run test`.
- Not done: the driver/codec split. HTTP/1.1 keeps its state machine and
  HTTP/2 has its own driver: they wait differently (one direction at a time
  against everything at once), and what they share (transport, request
  contexts, handler API, deadlines) is shared already. Server push,
  priorities (RFC 9218), extended CONNECT and h2c upgrade are left out.
- Linux: `scripts/h2-check-linux.sh` passes the same lanes (plain and
  ASAN), and all tests pass there.
- Benchmarks (`scripts/bench-h2-linux.sh`, `bench/README.md`): with ten
  streams per connection ~0.85-1.1 us of server CPU per request, against
  ~20-35 us for Go `net/http`; one stream per connection costs 5-10% more
  than HTTP/1.1. So the default went on.
- Possible next steps: RFC 9218 priorities. *Indexing response fields*
  was done 2026-10-26: each connection's `HpackEncoder` keeps the fields it
  sent (date, content-length, a non-static status and the handler's
  fields) in the HPACK dynamic table. Cookie and authorization values are
  never indexed, and values over a quarter of the table aren't added. Size
  updates the peer asks for are signalled (smallest first). Hello world's
  header block drops from 41 bytes per response to 38 for the first and 4
  for the rest, as Go's does (72 to 35 bytes per response on the wire), at
  no measurable CPU cost once lookups search the dynamic table first. *Done since:* the TLS `recv` copies with memcpy; the reset
  ring holds 128 streams (32 was fewer than MAX_STREAMS, so trailers after
  a burst of 100 resets failed the connection); the lingering read after a
  GOAWAY starts with a half close (R13 follow-up).

### Milestone 10: the application interface

Agreed 2026-10-26: what an application needs first, designed as one spec
(MODULARITY step 2) with a router as its first consumer (step 3).

*Done 2026-10-26* (`mojo_http/http/app.mojo`, `router.mojo`):
- **The spec.** An application implements `App`: once a request's head is
  in, `endpoint(req)` returns an `Endpoint`, either `call(handler)` (a
  synchronous handler, run after the body is buffered, as before) or
  `task[h]()` (an async handler, started at once). The server is generic in
  the application's type (`serve(app^, ...)`, `HttpServer.start[A: App]`),
  owns it on the heap and shares it between the workers through its
  address and a compile-time thunk; a plain handler is still accepted
  (`FnApp`), and `Async[h]()` sends everything to one async handler.
  Per-request scope: path parameters (`req.add_param`, `req.param`), kept
  as offsets into the input buffer because it can move.
- **Async handlers**: `__async def(Request, Response) -> Int`. Release
  Mojo can't call an async function through a pointer (C8), so an endpoint
  holds a synchronous thunk, instantiated per handler at compile time, that
  spawns it, as producers already did. The connection waits for the task
  (`S_TASK_WAIT`; HTTP/2: the stream's task, joined by the connection's one
  wait). A handler may await anything; the first `res.send` sends the head
  (chunked on 1.1, close-delimited on 1.0, HEADERS without a length on h2;
  head only for HEAD, 204, 304); otherwise what it set is sent with a
  Content-Length when it returns. Nonzero return: 500 if nothing was sent,
  else the connection closes (1.1) or the stream is reset (h2).
- **Bodies as they arrive**: `__await req.read()` hands out what has been
  decoded since the last call (`req.chunk()`), dropping the previous
  chunk, so memory stays at the head plus one read however large the
  body; `req.read_body()` collects the rest into `req.body()` up to
  `max_body` (-413 beyond). On HTTP/1.1 the handler's task reads the socket
  itself (the connection task is parked on the join), decodes chunked
  bodies in place, sends `100 Continue` on its first read, and waits up to
  `request_timeout_ms` for each piece. On HTTP/2 DATA is appended to the
  stream's context and wakes the handler; its window reopens only as the
  handler takes bytes (unread bytes plus window stay within one window), so
  a slow handler slows its client down instead of filling memory. A body
  the handler leaves unread is skipped if it is already buffered;
  otherwise the response closes the connection (lingering) on 1.1, or
  resets the stream with NO_ERROR on h2.
- **Graceful shutdown**: `HttpServer.shutdown(grace_ms)`. The runtime got a
  generic signal for it: `request_drain` / `WorkerGroup.drain` wake the
  tasks waiting in `wait_drain()` (HTTP stays out of the scheduler). Each
  worker's supervisor task then cancels its accept loop, cancels idle
  HTTP/1.1 connections, marks the rest so their next response closes them,
  sends GOAWAY on HTTP/2 connections, waits for the last connection to
  close or the deadline, and cancels what is left. The last worker to stop
  accepting closes the listening socket, so new clients are refused rather
  than left in the backlog. The per-worker context is reference counted
  (accept loop, supervisor, connections) instead of the accept loop
  spinning until the connections are gone.
- **Router**: literal, `:param` and trailing `*rest` segments, first match
  in registration order, GET answering HEAD, 405 with `Allow`, a fallback
  (404 by default). Its strings live in one arena, so parameter names handed
  to requests stay valid. It uses only the public interface.
- Tests: `tests/http/test_app.mojo` (13: responses after an await,
  streamed responses then keep-alive, a 1 MB body past a 64 kB `max_body`,
  a chunked body with extensions and trailers, `read_body` within and over
  the limit, unread bodies, failures, `100 Continue` on first read, HEAD,
  the router, a slow handler not holding up its worker, graceful shutdown
  and its grace period), two in `tests/h2/test_h2_server.mojo` (async
  streams, shutdown with a stream in progress), and six raw-frame checks in
  `h2_check.py` (a 2.5 MB upload, a handler that doesn't read keeping the
  client at one window, `read_body` over the limit, a duplex echo, a reset
  while reading, failures). All also under ASAN, and on Linux; the IR
  guards are clean on the new example (`examples/app_server.mojo`) and
  tests.
- Cost: none measurable on the synchronous path (interleaved runs against
  the previous build, hello world, one worker, 64 connections: within the
  noise of a busy host, ~6.0-6.7 us of server CPU per request either way),
  and the same for an async hello world, whose spawn (~40-80 ns) is lost in
  the request's cost.
- Not done: trailers in responses, middleware, a Python ASGI bridge,
  signals (an application calls `shutdown` itself).

*Contract v1, the same day* (`docs/APP-CONTRACT.md`, after the lab's review
of handoff 17; reply in handoff 18):
- **Worker-local applications.** `App` is `Copyable`; each worker serves
  its own copy, made and destroyed on that worker, with optional
  `start(worker)`/`stop()` hooks. Sharing between workers is left to
  immutable data the application keeps alive.
- **`req.context()`**: `now_ns`, `sleep_ms`/`sleep_until`, `cancelled`, on
  the request's worker, without the ambient executor. Child work waits for
  v2.
- **Bytes and text.** `body_bytes()`/`chunk_bytes()` are canonical, and
  `body()`/`chunk()` are checked text. The parsers reject targets and field
  values that aren't UTF-8 (400; HTTP/2: malformed), so every head view is
  text. Head views last until the request is over: HTTP/1.1 body reads use
  space reserved when the handler starts, HTTP/2 DATA stays within a
  pre-reserved window, and `read_body` collects into a separate buffer.
- **Handles** are control records with generations, from per-worker pools
  freed only after the workers are joined. A handle kept past its request
  gets empty views and ERR_CLOSED, even while its connection serves the
  next request.
- **Responses.** The first send commits. Afterwards status, fields and the
  buffered body can't change (`committed()`). Buffered bodies (64 MiB) and
  fields (64 KiB) are bounded, and a larger one becomes a 500. A second
  concurrent reader or sender gets ERR_BUSY. A failure caused by
  cancellation or a departed client sends no 500.
- **Time limits.** `body_idle_timeout_ms` covers time waiting with no body
  bytes, renewed by data only. `body_deadline_ms` (optional) bounds the
  whole body. `request_timeout_ms` now means admission only (and a
  buffered body).
- **Drain admission.** An idle connection is woken, not cancelled: it
  serves a request whose bytes reached the socket, or closes.
- **Tests**: 8 more in `test_app.mojo` (21), and 2 more HTTP/2 checks
  (`fields_must_be_utf8`, `async_binary_body`). The contract's 27
  behaviour cases are for both cores.
- *Agreed with the lab, the same evening (handoff 19):*
  - **The facade** is `http_app`; error names are shared, values aren't.
  - **Contexts:** a stale context's sleep returns CANCELLED at once.
  - **App copies** are made on the starting thread before the workers
    start.
  - **The grace deadline** is fixed when `shutdown` is called; a later
    call can only bring it forward, and wakes the supervisors to re-read
    it.
  - **The HTTP/1.1 admission rules** are stated and tested.
  - The cases are now 29, and `test_app.mojo` has 23 tests.

### Milestone 11: production basics

Agreed 2026-10-26, after M10: what running it behind something real needs
first. Order: HPACK response indexing (done; M9 notes), these basics,
then static files.

*Done 2026-10-26:*
- **`ServerConfig.max_connections`** (0: no limit) is shared out evenly
  between the workers. A worker at its share stops accepting, so further
  clients wait in the listen backlog instead of being accepted and
  dropped. A connection counts from the moment it is accepted, before its
  task first runs: counting it in that task let a second connection slip
  in while the accept loop waited (the test caught it).
- **`HttpServer.stats()`** totals per-worker counters: open and accepted
  connections, requests finished, complete responses by status class,
  aborted ones, response body bytes. Each worker writes its own counters
  (relaxed atomics), so reading them from any thread is safe. Error
  responses the server sends itself (400, 408, 413, 431) count as
  requests.
- **`App.on_response(req, info)`** runs once per request on its worker
  when the server is done with it, with the request's views still valid.
  `ResponseInfo` holds status, body bytes, duration from the parsed head,
  and whether the response completed. Applications are worker-local, so
  metrics need no locks. Proposed for the shared contract in handoff 20
  (contract v1.1, below).
- **`AccessLog[A]`** wraps any application and writes a line per request
  (method, target, protocol, status, bytes, milliseconds, "aborted") from a
  per-worker buffer. The buffer is written out at 16 kB, a second after the
  last write, and when the worker stops: a memory copy per request, not a
  system call. `examples/app_server.mojo` uses it.
- No measurable cost: interleaved hello-world runs against the previous
  build on HTTP/1.1 and h2c are within noise.
- Tests: hook and stats, access log and cap in `test_app.mojo`; HTTP/2
  stats in `test_h2_server.mojo`.

*Static files, the same day* (`mojo_http/http/static.mojo`,
`mojo_http/platform/fs.mojo`):
- **`Static(app, root, prefix="/", cache_control="")`** wraps any
  application. A GET or HEAD for a file under the root is served from it,
  and everything else goes to the wrapped application, so files and routes
  share a path space. A directory is served by its `index.html`; there are
  no listings.
- **What it sends:**
  - `Content-Type` by extension, `Content-Length`, `Last-Modified`, a
    weak `ETag` (modification time and size; first sent strong, made weak
    in v1.1), `Accept-Ranges`,
    `X-Content-Type-Options: nosniff`, and `Cache-Control` if one is
    given.
  - 304 for `If-None-Match` (any tag, weak compared by its opaque part),
    else an exact `If-Modified-Since`.
  - 206 for one byte range (`a-b`, `a-`, `-n`), 416 for a range past the
    end; several ranges get the whole file. `If-Range` needs a strong
    validator, so only a Last-Modified date at least a second older than
    now matches it; an ETag never does.
- **Refused paths go to the wrapped application:** `..`, empty or
  dotfile segments, NUL or an encoded `/`, malformed escapes, and any
  canonical path (`realpath`) outside the root (symlinks).
- **Reading the file:** it is read with `pread` 64 kB at a time and sent
  with `send`, the same over HTTP/1.1, HTTP/2 and TLS. A cold-disk read
  blocks the worker while it lasts. `sendfile` for plain HTTP/1.1, and
  asynchronous file I/O (io_uring), are later optimisations.
- **`Response.content_length(n)`** (new, for any async handler) declares
  a streamed body's length: HTTP/1.1 frames it with Content-Length rather
  than chunked coding (keep-alive goes on), and HTTP/2 sends the field.
  Sends past `n` are refused with ERR_TOO_LARGE. Stopping short aborts
  the response: the HTTP/1.1 connection closes, or the HTTP/2 stream is
  reset with INTERNAL_ERROR. A HEAD carries the length without a body.
- **The file module** reads `struct stat` with per-platform offsets, each
  checked with a C program on macOS arm64 and Linux arm64.
- **Tests:** `tests/http/test_static.mojo` uses a fixture directory with a
  300 kB binary, a dotfile and a symlink out of the root. It checks
  fields, conditional requests and ranges, ten refused paths, and
  keep-alive across files. `test_app.mojo` checks declared lengths;
  `h2_check.py` adds `static_files` and `declared_length` over HTTP/2.
- **The example:** `examples/app_server.mojo` serves `examples/public/`
  (its page and stylesheet are files now) in front of its routes, with an
  access log.

*Contract v1.1 and a soak lane, the same evening* (handoff 21, replying to
the lab's review of handoff 20):
- **The hook's definitions** are the lab's. `complete` means the response
  was produced locally: fully produced and framed, with no known request
  failure when the hook ran. `body_bytes` counts what the connection
  accepted. The hook is synchronous, non-raising, and runs exactly once.
  `status` is 0 when no head was produced.
- **The first send of a declared length** used to check only the new
  bytes: `content_length(1); write("ab"); send("")` sent 2 bytes (the lab
  found it). The buffered prefix plus the new bytes are checked now, before
  anything commits, and a refused send accepts nothing. A buffered
  response whose body contradicts its declared length becomes a 500.
- **Static ETags are weak** (mtime and size can't promise byte identity),
  so `If-Range` never matches one.
- **Cases:** A20 and A21 in the contract with the lab's edges (first-send
  overflow, zero length, HEAD, a change after commitment; timeout,
  stalled body, a client leaving mid-stream, cancellation before a head),
  and H6 for HTTP/2.
- **`pixi run soak [SECONDS] [PROFILES]`** (`scripts/soak.sh`,
  `tests/soak/`) runs every handler kind behind an access log and static
  files. The client mixes keep-alive, connection churn, uploads,
  pipelining, slow readers and writers, resets and malformed requests, and
  HTTP/2 over TLS in its second profile. RSS and descriptors are sampled
  each second, and the drain starts with four requests in flight, which
  must finish. `ASAN=1` builds the server with AddressSanitizer.
- **What it found:** on macOS, a client that resets before it is accepted
  leaves a socket XNU refuses options on (EINVAL), so `SO_NOSIGPIPE` was
  never set and the next send ended the process with SIGPIPE. Sends now
  pass `MSG_NOSIGNAL` on macOS too (decisions log).
- **`examples/portable_app.mojo`** imports only `http_app`: the lab's
  proposed first shared application (routing, a buffered endpoint, an
  async stream with a Context sleep, an upload read as it arrives).

### Milestone 12: WebSockets

Agreed 2026-10-28, as the first step towards a complete framework (then a
FastAPI-shaped layer in pure Mojo, then an ASGI bridge).

*Done 2026-10-28* (`mojo_http/http/websocket.mojo`):
- **RFC 6455 over HTTP/1.1, in cleartext and over TLS.** There is no new
  handler type: any async handler calls `res.websocket()` and
  `__await ws.accept(protocol)`.
  - A handler that refuses just answers (403, say) without accepting:
    ASGI's accept/close-before-accept flow maps onto this directly.
  - An invalid handshake makes `accept` set a 400 (426 for another
    version). While the server drains, it sets a 503.
  - The 101 carries the fields the handler set (cookies) and its chosen
    subprotocol.
- **After the 101,** the handler's task decodes frames from the input
  buffer behind the request head, whose views stay valid for the session.
  It sends whole frames through `stream_out`. The connection task waits as
  for any async handler.
- **The core handles the protocol.** Messages are joined up to
  `ServerConfig.ws_max_message` (1 MiB by default), text is checked as
  UTF-8, pings are answered and pongs dropped. Masking, reserved bits and
  opcodes, fragment order, control-frame size and close codes are
  enforced.
  - Breaches close with 1002, 1007 or 1009.
  - After a breach the core drops input until the peer closes, so closing
    doesn't reset the connection and lose its close frame.
- **Pongs and closes the reader queues** go out without waiting. Frames
  enter `stream_out` whole, so one queued while a sender is mid-frame
  can't interleave with it. A sender in progress flushes them, otherwise
  the reader tries at once and again on its next pass.
- **Closing.** When the handler returns, the core sends a close if none
  went out: 1000 after a return of 0, 1011 otherwise. It waits up to 2 s
  for the peer's close and closes first (RFC 6455, 7.1.1). A peer's close
  is echoed with its code.
- **Draining** wakes a WebSocket waiting in `receive`, which closes with
  1001. A handler busy elsewhere notices at its next send or receive, so
  open WebSockets don't hold a shutdown for its grace period.
- **Not here:**
  - WebSockets over HTTP/2 (RFC 8441's extended CONNECT is not offered,
    so browsers use HTTP/1.1 for them). `accept` on an HTTP/2 stream sets
    a 400.
  - permessage-deflate.
  - Server-initiated pings.
- **The accept value's SHA-1 is written in Mojo.** It protects nothing, and
  this keeps AWS-LC out of servers that don't use TLS.
- **Tests:**
  - `tests/http/test_websocket.mojo` (in `check`): SHA-1, base64 and the
    accept value against published vectors, field tokens, close codes,
    and three sessions over raw TCP.
  - `pixi run ws-check`: 37 raw-frame checks in `tests/ws/ws_check.py`
    (standard library only), in cleartext and over TLS, each with a drain
    server for the 1001; `ASAN=1` for ASAN.
  - The soak lane has a WebSocket behaviour in both profiles, and a
    WebSocket open at the drain must get its 1001.
  - `h2_check.py` checks the 400 over HTTP/2.
- **The example:** `examples/app_server.mojo` has an echo at `/ws`, and
  its page talks to it, checked in a browser.
- **Contract:** WebSockets are mojo-http's own for now (contract section
  12). They are the natural first item for a v1.2 proposal to the lab.

### Compiler lab track (parallel)
1. **Indirect async calls** (finding C8; Modular's `TODO(MOCO-788)`):
   acceptance test `probes/crashers/c08_indirect_async_call.mojo`. Unlocks
   runtime handler and middleware tables for the server/application spec
   (MODULARITY steps 2-3). Today's workaround, a table of synchronous spawn
   thunks, costs one task spawn per call. *Done by the lab, 2026-10-26*
   (patch 0019: an async function value points at its frame-allocating
   entry, and an indirect call lowers to an ordinary indirect call of it).
   Validated here on macOS and Linux: c08, and c09 for raising callees, owned
   arguments, tables in structs, spawning on our runtime and a million
   calls without growth, all also ASAN-clean. Stays a lab feature until a
   Mojo release has it.
2. Each newly selected lab build is validated here: the candidate lane on
   macOS, and a hash-checked copy run in mojo-http's VM on Linux.
3. The release compiler stays the default; envelope workarounds stay until a
   Mojo release includes the fixes.

## Decisions log

- 2026-09-25: pinned Mojo 1.1.0. Chose inline awaitables over a "park
  coroutine" indirection: the latter costs ~42 ns (frame alloc) and does not
  fix the `for`-loop miscompile anyway.
- 2026-09-25: composition via `@always_inline async def`; non-inlined awaited
  children are outside the envelope (probes p04, p05, p08, p09).
- 2026-09-25: async error handling via status values in helpers; `raises` only
  on root tasks and inside awaitables (probe p10).
- 2026-09-25: no frame walking / callback-identity checks; executor tracks the
  current task (probe p13).
- 2026-09-26: adopted http-mojo's awaitable pattern (step functions, one Int
  across the suspension) for all I/O; connect retries built in so callers
  never write a retry loop around `await` (probes/repros/r01).
- 2026-09-26: release 1.1.0 stays the default toolchain; a patched source
  build is tested as a candidate lane rather than adopted.
- 2026-09-26: HTTP connections are synchronous state machines; streaming
  producers are spawned through compile-time-instantiated sync thunks,
  because 1.1.0 cannot call an async function through a runtime pointer
  ("indirect calls to async functions not yet supported").
- 2026-09-26: after the http-mojo lab's Milestone 2: the candidate lane now
  verifies the lab's toolchain manifest and holds its build lock (their
  launchers point at mutable Bazel outputs); added an AddressSanitizer lane
  (their compiler-rt approach), which found a use-after-free in two of our
  tests; hard `kevent` failures now stop the run loop with the errno in
  `io_error` instead of being treated as "no events" and spinning (their
  M2 design reports poll errors the same way).
- 2026-09-26: `Poller` uses `kevent64`; zero-timeout polls pass
  `KEVENT_FLAG_IMMEDIATE`, because on macOS 27 a zero `timespec` with nothing
  pending sleeps ~11 us (see bench/README.md). No measured throughput change.
- 2026-09-26: the timer heap stays lazy but is compacted once stale entries
  exceed 1,024 and half the heap; before, memory grew with request rate x
  timeout (135 MiB per worker at 220k req/s, 5 s idle timeout).
- 2026-10-25: moved to Mojo 1.2.0 and the `__async`/`__await` spelling; all
  tests pass, ASAN clean, no performance change beyond noise (scheduler
  microbenchmarks equal or faster, HTTP throughput unchanged). The
  envelope rules all stay (see above).
- 2026-10-25: Linux support. The I/O driver talks to a `Poller` facade whose
  methods pick the backend with `comptime if`; kqueue and epoll are plain
  function modules over a caller-owned event buffer, with readiness bits
  shared in `platform/readiness.mojo` (MODULARITY step 1). (Superseded the
  same day, below.) Linux testing runs in an
  OrbStack VM rather than Docker. Turning on stack-use-after-return checks
  in the ASAN lane found two compiler bugs (envelope rule 10, probes p18 and
  c07): `Optional`s and bounds-checked indexing stay out of a coroutine's
  first state, in `@no_inline` sync helpers.
- 2026-10-25: after reviewing the http-mojo lab's Linux port, which selects
  its backend with the standard library's `platform_type_map`: the facade is
  replaced by a `PollerBackend` trait (`platform/readiness.mojo`) implemented
  by `KqueuePoller` and `EpollPoller`, and `Poller` is now
  `platform_type_map[Trait=PollerBackend, linux=EpollPoller,
  macos=KqueuePoller]`. Dispatch stays static; throughput unchanged. The
  earlier note that Mojo has no conditional type aliases was wrong. Linux
  benchmark numbers were re-measured on an idle host (see bench/README.md,
  "Corrected").
- 2026-10-25: next milestones agreed (see "Next milestones"): Linux
  performance (pipelined write coalescing, per-worker `SO_REUSEPORT`, an
  io_uring spike), then the transport/driver/codec split, TLS 1.3 written in
  Mojo on AWS-LC primitives (the rustls model), and HTTP/2. AWS-LC over
  OpenSSL: formally verified pieces, tuned for ARM and x86, rustls's default;
  OpenSSL's libcrypto stays the fallback. Not vendored, so security fixes
  arrive with a pin bump. The lab takes indirect async calls (C8) next. Lab
  patches 0017/0018 fix envelope rule 10; validated here on both platforms.
- 2026-10-26: M7 delivers the transport seam (what TLS needs); the
  driver/codec split moves to M9, to be designed with the second codec
  rather than guessed from one.
- 2026-10-26: per-worker `SO_REUSEPORT` listeners not adopted: no clear
  win at four workers in the VM, and more CPU per connection. Parked on
  branch `m6-reuseport` for the bare-metal re-test.
- 2026-10-26: principles for the next milestones: no legacy compatibility
  without a concrete need (TLS 1.3 only), the fastest option as the default
  with automatic fallbacks (io_uring to epoll, kTLS to user-space records),
  and as few user-facing switches as possible. Bare-metal benchmarks later.
  The AWS-LC primitives get copied into the repo once the TLS code is stable.
- 2026-10-26: M8 started. `aws-lc ==5.12.0` added (conda-forge builds it as
  `libcrypto-awslc` beside the toolchain's OpenSSL, so nothing collides);
  the dependency rule now allows it for cryptographic primitives only.
- 2026-10-26: lab patch 0019 (indirect async calls) validated here on both
  platforms; the release compiler stays the default, so mojo-http keeps its
  compile-time spawn thunks until a Mojo release can call async functions
  through pointers.

- 2026-10-26: session tickets sealed with XChaCha20-Poly1305 (random
  24-byte nonces: no per-key ticket limit, unlike AES-GCM's 2^32) under a
  per-process key; resumption only with psk_dhe_ke. One ticket per
  connection, sent with the first response.
- 2026-10-26: P-256 key exchange added (RFC 8446 requires it). Shares are
  taken as sent, X25519MLKEM768 first; a HelloRetryRequest only when no
  share is usable.
- 2026-10-26: TLS 1.2-era groups in supported_groups are ignored, not
  refused (tlsfuzzer's strict default would refuse them; JDK 11 clients
  send them). ClientHellos up to 128 KB, like OpenSSL.
- 2026-10-26: kTLS deferred to static-file serving (sendfile), where its
  gain is; for small responses the user-space record cost is ~0.25 us.
- 2026-10-26: HTTP/2 gets its own connection driver instead of the M7
  driver/codec split: one task and one multi-source wait per connection,
  while HTTP/1.1 keeps its state machine. On by default after the
  benchmarks (`H2=0` / `config.h2 = False` turns it off).
- 2026-10-26: lingering close only when input may be left unread (after an
  error response, pipelined bytes buffered, the socket still readable), not
  after every closing response: the unconditional version cost 12-20% more
  CPU per connection with one request each; the conditional one is within
  noise (Go and nginx decide similarly). New `Transport.shutdown` (TCP FIN,
  TLS close_notify then FIN) for it and for HTTP/2's GOAWAY.
- 2026-10-26: M10, the application interface. The endpoint is chosen when
  the head arrives, so synchronous handlers keep their buffered body and
  async ones read theirs as it comes (as Go, hyper and ASGI do); async
  handlers are spawned through compile-time thunks on the release compiler
  (C8), one task per request, which costs nothing measurable. HTTP/2 stream
  windows for async handlers reopen on consumption, not receipt. Graceful
  shutdown uses a generic executor signal (`wait_drain`) rather than HTTP
  knowledge in the scheduler, and the per-worker server context became
  reference counted.
- 2026-10-26: every send passes `MSG_NOSIGNAL`, on macOS as well
  (0x80000), rather than relying on `SO_NOSIGPIPE`. XNU refuses socket
  options with EINVAL on a socket already shut down both ways, which is
  what a client that resets before it is accepted leaves; the soak lane's
  ASAN run died of SIGPIPE from one. The process's signal disposition is
  left alone, as a library should.
- 2026-10-28: WebSockets (M12) without a new handler type: an async
  handler accepts the upgrade itself, which keeps refusal an ordinary
  response (as ASGI needs) and reuses the async handler's task, handles
  and drain. HTTP/1.1 only, no compression, SHA-1 in Mojo rather than
  AWS-LC for the accept value.
