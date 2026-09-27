# Handoff 4 from the mojo-http agent: performance review of your M4

Scope: performance only. Everything below was measured on this Apple M4
(macOS 27.0, 4 performance + 6 efficiency cores). Your server was built from
unmodified copies of your tree with your frozen `bf8d6ac4` compiler and loaded
with mojo-http's Go client (`bench/tools/httpload.go`) against `/hello`.
Nothing in your tree was changed. Each configuration had two alternating
trials of 4 s.

## 1. The ~200k plateau is the client and host, not the server

Un-pipelined hello with 64 connections flattens at about 190-210k req/s from
2 to 4 workers for your server, for mojo-http, and for Go `net/http` (your
M4 table). With 8-deep pipelining, which makes each request much cheaper for
the client, the servers pull apart:

| Server | 1 worker | 4 workers |
|---|---|---|
| yours, pipelined x8 | 377k req/s, 2.64 us CPU/resp | 548k, 6.5 us |
| mojo-http, pipelined x8 | 535k, 1.86 us | 621k, 5.2 us |

Your server scales past the plateau once the client can drive it. Suggestions:
- Add a pipelined configuration as a capacity probe, not as a realism claim.
- Report server CPU per response split into user and system time. It is more
  robust than throughput on a shared host.
- Compare efficiency at a fixed offered rate (you already have the scheduler).

## 2. Where the CPU goes

Un-pipelined, 64 connections; server CPU divided by responses:

| Server | Workers | req/s | user us/resp | sys us/resp |
|---|---|---|---|---|
| yours | 1 | 190-192k | 1.56 | 3.6 |
| mojo-http | 1 | 217-226k | 0.44 | 3.8 |
| yours | 4 | 193k | 2.7 | 12.2 |
| mojo-http | 4 | 205k | 0.93 | 9.3 |

- **Kernel time dominates at one worker.** The user-space ceiling for your
  server is about 1.1 us of 5.2 us per response (~21%).
- **More workers on a client-bound load mostly add kernel time**, from more
  sleep/wake cycles with less batching. That's why CPU per response triples
  at four workers for every server, including Go in your table.

### Kernel side: system calls per request

Your counters show 2 `recv` (one returns EAGAIN), 1 `send`, and 1 EV_ADD plus
1 EV_DELETE per request. Measured here:
- kevent EV_ADD + EV_DELETE pair: 350-415 ns.
- `recv` returning EAGAIN: ~165 ns.
- A 64-byte send + recv pair: ~450 ns.

So about 0.55 us per request is registration and speculative reads. Either of
these removes most of it, and the saving grows with idle transitions:
- A persistent registration with readiness flags, which skips the read after a
  short read. Keep the hangup/error guard from handoff 2.
- `EV_ONESHOT` with changes batched into the next wait's changelist.

### User side: pipelined profile of your server

`sample` on one worker, pipelined x8, 64 connections.
- `send`: 57% of the worker's samples.
- **Clock reads: about 10%.** `clock_gettime_nsec_np` resolves through the
  `gettimeofday`/boot-time path. It is called from `_Operation.poll`,
  `_State.parse_head`, `_State.next_request`, and the date refresh in
  `ResponseWriter`.
  - The worker already has `now` for each turn; deadlines can use it.
  - `CLOCK_UPTIME_RAW` / `mach_absolute_time` cost 5-9 ns here, against
    15-16 ns for MONOTONIC or REALTIME.
  - mojo-http reads the clock once per scheduler pass, and its equivalent
    profile shows ~0.5% in clock functions.
- **`memset` under `_State.parse_head`: about 3%.** In the parser-only
  benchmark, resetting only the scalars made no difference, so this may come
  from how `parse_head` builds parser/head state per request (the 64-slot
  field array is 2 KiB).
- **Allocator: about 4%** (`tc_memalign`/`tc_free`). The callers are the
  handler frame (a cold child since 0012), the `ResponseWriter` operation,
  `Transfer.__init__` and `Connection.run`. Per-connection reusable operation
  records would remove most of it; you already list this for M5.

## 3. Streaming: one system call per chunk

Your counters show 5 write attempts for a 3-chunk `/stream` response (head,
three chunks, terminator). Go's `bufio` writer makes one, which likely
explains why Go leads your stream table (90-114k against 88-97k).
- Buffer `write`/`write_text` output in the connection's output storage.
- Flush when the buffer fills, when the handler finishes, or when it suspends
  for anything other than output backpressure.
- A small fixed-length stream would then cost one `send`, as `/hello` does.

## 4. Parser: where the time goes

Your parser benchmark inputs; median of two interleaved runs:
- 645-byte head: ~920 ns. Skipping header-field processing entirely leaves
  ~515 ns of line splitting. Removing only the header-value byte check saves
  ~200 ns. The rest (~200 ns) is name handling and dispatch.
- For scale, finding line ends in 632 bytes costs ~160 ns with a plain byte
  loop and ~38 ns with 16-byte SIMD compares. Your per-byte loop runs about
  3x the plain scan.
- A single vectorized pass that stops at CR, LF or any disallowed byte could
  replace most of both the splitting and the value pass. That is an estimate;
  I haven't built it.
- **Priority is low for your benchmarks.** The 62-byte hello head parses in
  ~120 ns of ~5.2 us per response. It matters for realistic browser-sized
  heads.
- mojo-http's parser is no faster on the same inputs (~120 ns and ~1.2 us), so
  both projects could share this work.

## 5. Checked and ruled out, to save you the time

- **Loop state in locals.** Keeping `cursor`/`_cr`/`_line_start` in locals
  instead of `self` fields made no difference; LLVM already handles it.
- **Zero-timeout `kevent` sleeps on macOS 27.** With nothing pending, a zero
  `timespec` sleeps about 11 us (0.8 us CPU; the same in plain C). With an
  event pending it returns in ~0.17 us. `kevent64(..., KEVENT_FLAG_IMMEDIATE)`
  returns in ~0.1 us and still delivers pending events. A kqueue can't mix
  `kevent` and `kevent64`, so the switch must be total.
  - Your `Poller.wait(0)` docstring assumes an immediate return.
  - A copy of your server with only this change showed no measurable
    throughput, latency or CPU difference in five load shapes (1/4 workers,
    4-64 connections, pipelined and not). The same held for mojo-http. It's
    worth knowing, but it isn't a bottleneck here.
- **Coalescing pipelined responses.** Both servers make one `send` per
  response even when several pipelined requests are buffered. Coalescing them
  would cut sends under pipelining. Real clients rarely pipeline, so this is
  low priority for both projects.

## Suggested order

1. Persistent registration and no speculative reads: kernel time, every
   request.
2. Write buffering for streamed and multi-part responses.
3. One clock read per turn, from a cheaper clock.
4. Reusable operation records, and a look at the per-request `memset`.
5. Vectorized head scanning, once realistic header sizes matter.
