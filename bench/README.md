# Benchmark history

Tools: `pixi run build-tools` builds the Go load generators and reference
servers (`bench/tools/*/`, standard library only) and, on macOS, the C syscall
benchmark into `build/`; `pixi run build-examples` builds the Mojo servers;
`pixi run bench-runtime` runs the scheduler microbenchmarks.

Machine: Apple M4 (4 performance + 6 efficiency cores), macOS 27,
load generator on the same machine unless noted. Single run unless noted.
Mojo 1.1.0 unless a section says 1.2.0 (the pinned toolchain since 2026-10-25).

## Runtime microbenchmarks (`bench/bench_runtime.mojo`)

One executor, one thread, 1M operations each.

| Benchmark | 2026-09-26 baseline | + inline result cells | Mojo 1.2.0 (2026-10-25) |
|---|---|---|---|
| spawn + run + reclaim (detached, 1M live at once) | 230 ns | 182 ns | 168 ns |
| spawn + join (sequential) | 130 ns | **82 ns** | 67 ns |
| yield (task switch) | 7.8 ns | 8.1 ns | 7.9 ns |
| channel ping-pong round trip (2 switches) | 44 ns | 44 ns | 27 ns |
| channel stream, capacity 128 | 10.3 ns | 9.7 ns | 9.8 ns |
| timer insert + fire, 1M live timers (incl. spawn) | 459 ns | 466 ns | 486 ns |

Notes:
- Reference points from `probes/p07_costs.mojo`: inline suspend+resume ~1.9
  ns; 64 B alloc+free through Mojo's allocator ~37-39 ns; root coroutine
  create/run/destroy ~40 ns.
- "+ inline result cells": results up to 32 bytes live inside the pooled task
  record instead of a separate allocation (one fewer ~37 ns alloc/free pair
  per spawn). Spawn is now dominated by the compiler's frame allocation.
- The detached case keeps 1M tasks alive at once, so it also pays for
  growing the record pool and ready queue (cold memory).

## TCP echo (`examples/echo_server.mojo`, Milestone 2)

Load: `bench/tools/echoload/` (Go, dev tooling only) on the same machine,
64-byte request/response round trips, 3 s per point. Baseline:
`bench/tools/echoserver/` (Go stdlib) with `GOMAXPROCS=1`. The Mojo server
is single-threaded.

| Connections | Mojo | Go (GOMAXPROCS=1) | Mojo p50 / p99 | Go p50 / p99 |
|---|---|---|---|---|
| 1 | 62.6k rt/s | 73.8k rt/s | 15.6 / 26.5 us | 12.7 / 26.4 us |
| 64 | 230.7k rt/s | 224.6k rt/s | 272 / 422 us | 282 / 497 us |
| 256 | 224.1k rt/s | 221.3k rt/s | 1.10 / 1.64 ms | 1.13 / 1.95 ms |

After moving the TCP awaitables to step functions (2026-09-26), an
interleaved A/B under identical (noisy) load showed no regression: new
222k / 230k / 236k vs old 228k / 196k / 202k rt/s at 64 connections. Absolute
numbers vary with background load; compare only interleaved runs.

## Multi-worker echo (Milestone 3)

`./build/echo_server PORT WORKERS [CPU_PASSES]`: workers share one listening
socket, one executor per thread.

**Syscall-bound echo does not scale on one machine, because the load generator
saturates first.** At 256 connections x 64 B: 1 worker 232k msg/s at 92%
server CPU, 4 workers 212k msg/s at 188% server CPU (about half of each
worker idle) while the Go client burns 330-390%. Go's own server behaves the
same (GOMAXPROCS=1: 221k, 4: 205k). With 32-deep pipelining both servers
plateau around 6.3-6.9M messages/s (~440 MB/s each way), again client-bound.

**CPU-bound work scales.** 1 KB messages, 40 FNV passes per read, 64
connections:

| Workers | Messages/s | Server CPU | Batch latency p50 / p99 |
|---|---|---|---|
| 1 | 18.4k | 99% | 3.48 / 3.66 ms |
| 2 | 38.7k (2.1x) | 193% | 1.50 / 2.99 ms |
| 4 | 67.0k (3.65x) | 377% | 0.97 / 2.04 ms |

The M4 has 4 performance + 6 efficiency cores shared with the load
generator, so four workers is the useful ceiling for this measurement.

Rechecked 2026-09-26 (256 B messages, 400 passes, 64 connections, 4 s):
1 worker 8.9k msg/s, 2 workers 17.6k (1.97x), 4 workers 32.7k (3.66x).
Setting the workers' QoS class to `USER_INTERACTIVE`
(`pthread_set_qos_class_self_np`) made no difference (32.5-32.7k either way,
three alternating trials). Per-thread CPU with only 16 connections was
2.6 / 2.6 / 2.7 / 1.5 s: the shared edge-triggered listener spreads
connections roughly, not evenly (every worker wakes for each connection and
the first accept wins).

## HTTP/1.1 hello world (Milestone 4)

`examples/hello_server.mojo` vs `bench/tools/httpserver/` (Go `net/http`),
same `Hello, World!` + `Content-Type` response. Load: `bench/tools/httpload/`
(raw TCP keep-alive client that parses responses by Content-Length), same
machine, 3 s per point, 2026-09-26 (load average ~3-5 from other work).

Keep-alive, one request in flight per connection:

| Connections | Mojo, 1 worker | Go, GOMAXPROCS=1 | p99 Mojo / Go |
|---|---|---|---|
| 1 | 65.2k req/s | 54.9k req/s | 25.9 / 27.2 us |
| 64 | 230.0k req/s | 172.8k req/s | 396 / 665 us |
| 256 | 222.2k req/s | 153.0k req/s | 1.59 / 2.60 ms |
| 128 | 225.9k (4 workers: 218.2k) | 161.6k (4 procs: 196.3k) | 0.80 / 1.24 ms |

128 connections, 16 requests pipelined per write:

| Server | Throughput | p99 |
|---|---|---|
| Mojo, 1 worker | 540.5k req/s | 4.17 ms |
| Mojo, 4 workers | 583.8k req/s | 5.03 ms |
| Go, GOMAXPROCS=1 | 223.4k req/s | 36.9 ms |
| Go, GOMAXPROCS=4 | 382.4k req/s | 34.0 ms |

The un-pipelined numbers sit at the same ~230k ceiling as the TCP echo, i.e.
the co-located load generator; the HTTP layer adds little on top of raw TCP.
One Mojo worker outperforms Go on four cores when pipelined, with ~8x better
tail latency. Multi-worker HTTP scaling needs a load generator on another
machine (or CPU-heavy handlers, as in the echo measurements).

## Cross-check against the corpus server's M4 build (2026-09-26)

The corpus server is this project's second Mojo server, whose sources are
kept as compiler test input (`toolchain/fixtures/server-corpus/`). Same
client (`bench/tools/httpload/`), same machine, hello world, 64
connections, 4 s, two alternating trials each. CPU is the server process's
user/system time divided by responses.

| Server | Workers | Pipelining | req/s | user us/resp | sys us/resp |
|---|---|---|---|---|---|
| mojo-http | 1 | 1 | 217-226k | 0.44 | 3.8 |
| corpus server | 1 | 1 | 190-192k | 1.56 | 3.6 |
| mojo-http | 4 | 1 | 205k | 0.93 | 9.3 |
| corpus server | 4 | 1 | 193k | 2.7 | 12.2 |
| mojo-http | 1 | 8 | 535k | (1.86 total) | |
| corpus server | 1 | 8 | 377k | (2.64 total) | |
| mojo-http | 4 | 8 | 621k | (5.2 total) | |
| corpus server | 4 | 8 | 548k | (6.5 total) | |

- Un-pipelined throughput flattens near 200k for both Mojo servers and for Go
  `net/http`: the client/host ceiling. Pipelining shows server headroom.
- At one worker kernel time dominates (3.6-3.8 us of 4.2-5.2 us per response).
  More workers on a client-bound load mostly add kernel time (sleep/wake).
- Measured syscall costs here: kevent EV_ADD+EV_DELETE pair 350-415 ns,
  `recv` returning EAGAIN ~165 ns, 64-byte send+recv pair ~450 ns.
- A zero-timeout `kevent` with nothing pending sleeps ~11 us on macOS 27
  (0.8 us CPU; same in C). `kevent64(..., KEVENT_FLAG_IMMEDIATE)` returns in
  ~0.1 us, so `Poller` now uses `kevent64` throughout (a kqueue cannot mix
  the two calls). No measurable throughput or CPU change in five load shapes,
  in this server or in a patched copy of the corpus server: kept because it
  is what a zero timeout is meant to do.
- Parser, same inputs as the corpus server's parser benchmark: this parser
  takes ~120 ns for a 62-byte head and ~1.2 us for a 645-byte head (the
  other ~120 ns and ~0.92 us). A 16-byte SIMD scan of 632 bytes costs
  ~38 ns vs ~160 ns
  scalar, so both parsers have headroom in line splitting.

## Kernel contention on this host (2026-09-26, macOS 27.0)

`bench/tools/syscall_contention.c`: each worker has its own kqueue and socket
pair and runs a tight loop; every call is checked, workers start together.
Mean per-call cost per worker:

| Operation | 1 thread | 4 threads, one process | 4 processes |
|---|---|---|---|
| kevent EV_ADD + EV_DELETE pair | 517 ns | 5.43 us | 500 ns |
| `recv` returning EAGAIN (AF_UNIX) | 303 ns | 1.26 us | 309 ns |
| blocking 64-byte send + recv, AF_UNIX | 599 ns | 2.90 us | 585 ns |
| blocking 64-byte send + recv, TCP loopback | 7.44 us | 12.9 us | 14.7 us |

- Registration changes and AF_UNIX socket calls from several threads of one
  process contend on per-process kernel state; separate processes do not.
  Persistent registration (what this runtime does) avoids the worst case.
- TCP loopback transfers slow down with four concurrent workers whether they
  are threads or processes: shared network-stack cost, not a thread penalty.
- The first version of this tool ignored send/recv results; over TCP its
  nonblocking recv often returned EAGAIN, so its TCP numbers (and a claimed
  19% thread penalty) were wrong.
- Tight loops are a worst case: they show direction, not the share of a
  server's cost.

## Fixed: timer heap grew with request rate x timeout

The timer heap deletes lazily: a wait that ends before its deadline leaves its
entry until the deadline passes. Under 220k req/s with the default 5 s idle
timeout, one worker's RSS grew from 11 MiB idle to 135 MiB (flat after ~6 s).
With 500 ms timeouts it stayed at 21 MiB, which confirmed the cause.

Fix: the executor counts entries whose wait ended another way
(`TaskRecord.timer_seq`, `Executor.stale_timers`) and rebuilds the heap from
live entries once stale ones exceed 1,024 and half the heap (amortized O(1)).
After: 13 MiB flat at default timeouts, throughput unchanged (216-223k).
`test_stale_timers_are_compacted` covers it.

## Mojo 1.2.0 recheck (2026-10-25)

Same client and method as the cross-check above, 64 connections, hello world,
two trials each:

| Workers | Pipelining | req/s | user us/resp | sys us/resp |
|---|---|---|---|---|
| 1 | 1 | 221-223k | 0.46-0.47 | 3.8 |
| 1 | 8 | 532-534k | 0.31 | 1.55 |
| 4 | 1 | 205k | 0.87 | 8.9 |
| 4 | 8 | 620-624k | 0.47 | 4.7 |

Unchanged from 1.1.0 within noise. The 1.2.0 microbenchmark column above is a
single run; the timer row now includes the stale-timer bookkeeping.

## Linux (epoll) sanity check (2026-10-25)

OrbStack VM on the same M4: Ubuntu 24.04 arm64, kernel 7.2, 9 vCPUs, no CPU
quota. Server, `httpload` (cross-compiled, `GOOS=linux GOARCH=arm64`) and Go
reference server all inside the VM, hello world, 5 s runs, two passes each,
with the host otherwise idle. The client shares the VM's vCPUs, so these are
the limits of this setup, not of the servers.

64 connections, one client process:

| Server | Pipelining | req/s | p50 / p99 |
|---|---|---|---|
| Mojo, 1 worker | 1 | 639-651k | 82 / 240 us |
| Mojo, 1 worker | 8 | 867-873k | 0.54 / 1.4 ms |
| Mojo, 4 workers | 1 | 1.16-1.23M | 40 / 240-270 us |
| Mojo, 4 workers | 8 | 2.65-2.72M | 0.19 / 0.48 ms |
| Go, GOMAXPROCS=1 | 1 | 209-214k | 0.18 / 2.8-3.0 ms |
| Go, GOMAXPROCS=1 | 8 | 293-299k | 1.6 / 5.1-6.0 ms |
| Go, GOMAXPROCS=4 | 1 | 320-323k | 0.09 / 3.5-3.6 ms |
| Go, GOMAXPROCS=4 | 8 | 418-424k | 0.60 / 6.8-7.0 ms |

Server CPU per response (`/proc/<pid>/stat`), and the corpus server's load
shape (16 connections from four client processes):

| Workers | Load | req/s | user / sys us per response |
|---|---|---|---|
| 1 | 4 x 4 connections | 467k | 0.42 / 1.56 |
| 1 | 1 x 64 | 680k | 0.38 / 0.91 |
| 2 | 4 x 4 | 458k | 0.41 / 1.59 |
| 2 | 1 x 64 | 1.17M | 0.42 / 1.12 |
| 4 | 4 x 4 | 614k | 0.51 / 1.56 |
| 4 | 1 x 64 | 1.24M | 0.60 / 1.68 |

Linux's network path is far cheaper than macOS's (~1.3-2 us of server CPU
per response against ~4.3 us), so the user-space work shows: one Mojo worker
serves about three times what Go `net/http` does on one core, and four about
3.8 times Go on four. The corpus server at the 4 x 4 shape spends 2.1 us per
response (its thread CPU time), about the same as this one. Its recorded
throughput is lower, plausibly because its VM's four-core quota is shared
by client and server and its client verifies every response byte; the two
were not measured side by side.

**Corrected.** The first version of this section (committed earlier the same
day) reported 159-183k req/s for one worker, 384k for four and 51-75k for Go:
those runs overlapped a ~40-minute LLVM/MLIR rebuild in another VM on
the same host, so both servers were starved of CPU, Go most of all. Rerun on
an idle host, the same commands give the numbers above.

## Pipelined responses coalesced into one write (M6.1, 2026-10-26)

While more pipelined requests are already buffered, the server appends each
response to its output buffer and sends the batch once it would otherwise
wait for input. Linux VM as above, 64 connections, hello world, 3 s
runs, before and after builds interleaved
(three rounds each). A Bazel build was using about one host core
throughout, so absolute numbers are a little low; the comparison is fair.

| Workers | Pipelining | Before | After |
|---|---|---|---|
| 1 | 1 | 609-628k | 626-635k |
| 1 | 8 | 806-847k | 2.10-2.18M |
| 1 | 16 | 915-928k | 2.62-2.67M |
| 4 | 1 | 1.08-1.19M | 1.13-1.20M |
| 4 | 8 | 2.43-2.67M | 5.96-6.08M |
| 4 | 16 | 2.52-2.66M | 8.12-8.52M |

System calls per response at depth 8, one worker (strace): `sendto` 1.000 ->
0.125, `recvfrom` 0.127 -> 0.125, `epoll_pwait2` 0.002 in both. macOS,
same A/B on a heavily loaded host (load average ~13; unpipelined fell to
~90k for both builds), so ratios only: depth 8 went from 167-202k to
612-621k on one worker and from 286-288k to 582-826k on four.

## Per-worker SO_REUSEPORT listeners (M6.2, 2026-10-26, on a shared VM)

Not adopted on this evidence. Linux has since gone to a socket per worker, by
default with several workers.

Linux VM as above, 4 workers, hello world, 3 s runs, interleaved builds
(all including M6.1): **shared** (one listener for every worker, the
default), **exclusive** (the shared listener registered with
`EPOLLEXCLUSIVE`, an experiment; the flag is allowed only with
`EPOLL_CTL_ADD`, and combines with `EPOLLET`) and **reuseport** (one
`SO_REUSEPORT` listener per worker, branch `m6-reuseport`). The host was busy
(compiler tests; load average 4-7), so only the comparison counts.

Connection per request (`httpload -close -c 64`; the client is the limit,
the server used 1.5-1.9 of its 4 cores). Server CPU from `/proc/<pid>/stat`:

| Listener | Connections/s | Server CPU per connection (user / sys) |
|---|---|---|
| shared | 155-157k | 9.8-10.0 us (2.4-2.5 / 7.3-7.5) |
| exclusive | 150-158k | 9.9-10.4 us (2.4-2.6 / 7.5-7.8) |
| reuseport | 163-164k | 11.4-11.6 us (2.6-2.8 / 8.6-9.0) |

p99 in a separate interleaved set: shared 3.3-3.9 ms, exclusive 3.2-3.3 ms,
reuseport 2.8-3.1 ms. Keep-alive (`-c 64`): shared 838-861k, reuseport
687-814k; reuseport spread CPU over the four worker threads more evenly
(busiest to least busy 1.2-1.4x, against 1.4-2.2x shared). Under strace,
accept calls per connection were 1.06 (shared and exclusive) and 1.13
(reuseport), but strace slows the server until its workers never sleep,
which hides wake-ups; the CPU figures above are the ones to trust.

Reading: at four workers the thundering herd is small, and spreading
connections evenly makes every worker sleep and wake more often (as in the
Milestone 3 measurements). Re-test on bare metal with more cores and a
separate client before deciding.

## HTTPS: TLS 1.3 against Go's crypto/tls (M8, 2026-10-26)

Linux VM as above, hello world, 64 connections, 3 s runs, two rounds
interleaved with Go `net/http` + `crypto/tls` (Go 1.27, TLS 1.3 only, same
ECDSA P-256 certificate). The client is `httpload -tls` (Go `crypto/tls`, no
session cache, so every new connection is a full handshake); both servers
negotiate X25519MLKEM768 and TLS_AES_128_GCM_SHA256. The host was busy
(compiler tests; load average 3-5), so only the comparison counts.
Server CPU from `/proc/<pid>/stat`.

| Server | Load | Rate | Server CPU each (user) |
|---|---|---|---|
| mojo_http, 1 worker | HTTPS keep-alive | 383-411k req/s | 2.00-2.11 us (0.71-0.74) |
| Go, GOMAXPROCS=1 | HTTPS keep-alive | 155-164k req/s | 4.82-5.06 us (3.35-3.62) |
| mojo_http, 4 workers | HTTPS keep-alive | 750-819k req/s | 3.30-3.38 us (1.13-1.24) |
| Go, GOMAXPROCS=4 | HTTPS keep-alive | 222-235k req/s | 7.88-8.91 us (5.51-6.18) |
| mojo_http, 4 workers | new connection per request | 16-17k handshakes/s | 78-81 us (64-66) |
| Go, GOMAXPROCS=4 | new connection per request | 8-9k handshakes/s | 175-177 us (156-160) |
| mojo_http, 1 worker | plain HTTP keep-alive (reference) | 460-467k req/s | 1.79-1.83 us (0.45-0.46) |

TLS adds about 0.25 us of server CPU per keep-alive response here (record
sealing and opening through AWS-LC). A full handshake with post-quantum key
exchange and an ECDSA signature costs about 80 us of server CPU, against
Go's 175 us; Go's figure includes sending session tickets, which this
server didn't do yet.

### Resumption (2026-10-26)

Same VM and method, 4 workers / GOMAXPROCS=4, a new connection per request,
3 s runs, two rounds interleaved. Both servers now send a session ticket on
every connection; `httpload -tls CA -close -resume` shares a client session
cache, so every connection after the first ticket resumes (counted from
`DidResume`: all but a handful per run). Host load 3.7-5 (another VM
was running), so compare within this table only; the full
handshakes ran faster than in the table above.

| Server | Handshake | Rate | Server CPU each (user) |
|---|---|---|---|
| mojo_http | full | 19.3-21.8k/s | 62-74 us (52-61) |
| mojo_http | resumed | 24.1-27.8k/s | 53-61 us (42-48) |
| Go | full | 9.5-9.6k/s | 144 us (128-129) |
| Go | resumed | 11.1-11.2k/s | 117-123 us (103-108) |

Resumption saves about 10 us here, mostly the ECDSA signature and the
certificate's bytes; the post-quantum key exchange, which resumption still
runs (psk_dhe_ke), and the TCP setup and teardown dominate what remains.

## HTTP/2 against Go's net/http (M9, 2026-10-26)

`scripts/bench-h2-linux.sh`: the Linux VM as above, hello world, h2load
(`bench/tools/h2load`, raw frames, standard library only) inside the VM, 64
connections with `m` streams in flight each, 3 s runs, two rounds with the
servers interleaved; h2 is TLS 1.3 with ALPN (same ECDSA certificate as
above), h2c is cleartext by prior knowledge. Go 1.27 `net/http`, which
serves both (h2c through `Protocols`). The host was busy throughout (load
average 6-10: a compiler build and another VM), so only the
comparison counts. Server CPU per request from `/proc/<pid>/stat`; no
errors in any run.

| Server | Load | Rate | Server CPU each |
|---|---|---|---|
| mojo_http, 1 worker | h2c, m=10 | 759-810k req/s | 0.84-0.87 us |
| Go, GOMAXPROCS=1 | h2c, m=10 | 42k req/s | 20.0-20.1 us |
| mojo_http, 1 worker | h2, m=10 | 653-660k req/s | 1.01-1.02 us |
| Go, GOMAXPROCS=1 | h2, m=10 | 32-41k req/s | 20.3-25.7 us |
| mojo_http, 1 worker | h2, m=1 | 133-167k req/s | 3.99-4.61 us |
| Go, GOMAXPROCS=1 | h2, m=1 | 28-33k req/s | 23.0-27.9 us |
| mojo_http, 4 workers | h2, m=10 | 1.71-2.09M req/s | 1.05-1.13 us |
| Go, GOMAXPROCS=4 | h2, m=10 | 75-104k req/s | 30.3-36.2 us |
| mojo_http, 4 workers | h2, m=1 | 335-377k req/s | 4.73-4.81 us |
| Go, GOMAXPROCS=4 | h2, m=1 | 57-59k req/s | 34.3-35.5 us |

Cross-checks:
- nghttp2's own h2load (1.59, one client thread), h2c, m=10, one worker /
  GOMAXPROCS=1: mojo_http 558k req/s at 0.73 us (the client is the limit),
  Go 47k at 17.4 us. So Go's HTTP/2 server does cost about 17-25 us per
  request here (a goroutine per stream and its write scheduler), against
  ~5 us for its HTTP/1.1 over TLS in the table above.
- Against HTTP/1.1 on the same server, back to back (host load 7): one
  stream per connection costs 5-10% more server CPU (TLS 3.6-4.0 us against
  3.5-3.6; cleartext 3.0-3.1 against 2.7-3.0), with the same system calls
  (strace: one `recvfrom` and one `sendto` per request either way). With
  ten streams per connection, one read and one write carry many requests,
  and the cost drops to about 1 us.
- Responses are about twice Go's size on the wire (69 bytes against 33, per
  h2load): Go indexes `date` and `content-type` in the HPACK dynamic table,
  while this encoder never adds entries. A possible saving in bandwidth;
  CPU is not the issue.

## Ideas queued (measure first)

- Connection placement: all workers wake for every connection (thundering
  herd) and placement is first-come. Options: one accept per wakeup, skip
  accepting above a fair share (nginx's `accept_disabled`), or a single
  acceptor handing descriptors to workers; on Linux, one `SO_REUSEPORT`
  listener per worker (kernel hashing) plus `EPOLLEXCLUSIVE`.

- Frame allocation is the floor for spawn (~40 ns). The frame comes from
  `KGEN_CompilerRT_AlignedAlloc` (bundled TCMalloc); a size-classed free list
  would need interposing that symbol. Investigate cost/benefit in M5.
- `spawn()` inside a task pays a TLS lookup (~7 ns); `Executor.spawn` via a
  known executor pointer avoids it.
- Timer heap: 1M live timers is a cache-miss-heavy workload; a hierarchical
  timing wheel would make insert O(1) for connection timeouts (M5).

## HPACK response indexing (2026-10-26)

macOS (M4, host load 3-6), `examples/hello_server.mojo` h2c, one worker,
`bench/tools/h2load -c 16 -m 10 -d 3s`, interleaved with the previous
build (`ea98830`), three rounds:

| Build | req/s | Server CPU per request |
|---|---|---|
| before (literals, never indexed) | 943k / 1,022k / 1,075k | 1.03 / 0.94 / 0.92 us |
| after (dynamic table) | 1,033k / 975k / 1,058k | 0.96 / 0.99 / 0.92 us |

Header block per response: 41 bytes every time before; 38 then 4 after
(Go `net/http`: 38 then 4). A first version that looked each name up in
the static table before searching the dynamic one cost 2-13% throughput;
searching the dynamic table first removed that.

## Soak (2026-10-26)

`pixi run soak 30` (`scripts/soak.sh`, `tests/soak/`): 30 s of mixed client
behaviours per profile, then a drain with requests in flight. `http1` is
cleartext HTTP/1.1. `h2tls` is HTTP/2 and HTTP/1.1 over TLS. Both include
WebSocket sessions since M12. The macOS runs are on the M4; the Linux runs
are in the OrbStack VM.

| Run | Profile | Requests | RSS, middle → end | Descriptors |
|---|---|---|---|---|
| macOS | http1 | 83,904 | 17.9 → 17.9 MB | 15 → 15 |
| macOS | h2tls | 159,946 | 27.5 → 28.1 MB | 15 → 15 |
| macOS, ASAN | http1 | 86,282 | 372.6 → 376.9 MB | 16 → 16 |
| macOS, ASAN | h2tls | 163,899 | 324.6 → 327.0 MB | 16 → 16 |
| Linux | http1 | 74,853 | 17.8 → 17.9 MB | 10 → 10 |
| Linux | h2tls | 46,712 | 28.2 → 28.4 MB | 10 → 10 |
| Linux, ASAN | http1 | 76,967 | 370.5 → 377.0 MB | 10 → 10 |
| Linux, ASAN | h2tls | 47,493 | 318.7 → 317.7 MB | 10 → 10 |

- **Requests** are the server's own count. The Python client sets the rate,
  and in the VM it is slower over TLS.
- **ASAN's RSS** is mostly shadow memory and its quarantine; what matters is
  that it stays flat.
- **Every run ended clean:** no connections open, no unexpected client
  errors, and the four requests in flight at the drain finished.
- **A harness fix:** the drain used to start on the server's own countdown.
  On Linux under ASAN, the client threads took longer to stop than that
  allowed, so the in-flight requests arrived after the listener had closed.
  The client now triggers the drain itself.
- **What it found:** a macOS SIGPIPE crash.

## On AWS with a separate load generator (2026-10-31)

`scripts/aws-bench.sh`: the first numbers with the client on its own
machine, over a real network. The server was a c8g.xlarge (4 Graviton4
vCPUs, Linux 7.0) and the load generator a c8g.2xlarge (8 vCPUs), in one
cluster placement group, on the private network. Commit `79ff489`, hello
world, 10 s per run, no errors in any run. Server CPU per request comes from
`/proc/<pid>/stat` (user + system).

| Server | Load | req/s | p99 | Server CPU each |
|---|---|---|---|---|
| mojo-http, 1 worker | HTTP/1.1, 64 conns | 362k | 263 us | 2.74 us |
| Go `net/http`, GOMAXPROCS=1 | HTTP/1.1, 64 conns | 114k | 1.17 ms | 8.79 us |
| mojo-http, 1 worker | HTTP/1.1, 256 conns | 359k | 822 us | 2.77 us |
| Go, GOMAXPROCS=1 | HTTP/1.1, 256 conns | 101k | 4.59 ms | 9.88 us |
| mojo-http, 1 worker | pipelined x8, 64 conns | 1.54M | 436 us | 0.65 us |
| Go, GOMAXPROCS=1 | pipelined x8, 64 conns | 154k | 6.39 ms | 6.49 us |
| mojo-http, 1 worker | h2c, 64 conns x 10 streams | 1.36M | 652 us | 0.73 us |
| Go, GOMAXPROCS=1 | h2c, 64 conns x 10 streams | 53k | 27.9 ms | 18.7 us |
| mojo-http, 4 workers | HTTP/1.1, 64 conns | 505k | 233 us | 4.63 us |
| Go, GOMAXPROCS=4 | HTTP/1.1, 64 conns | 286k | 751 us | 12.6 us |
| mojo-http, 4 workers | HTTP/1.1, 256 conns | 912k | 528 us | 4.24 us |
| Go, GOMAXPROCS=4 | HTTP/1.1, 256 conns | 284k | 2.78 ms | 13.3 us |
| mojo-http, 4 workers | pipelined x8, 64 conns | 3.50M | 253 us | 0.94 us |
| Go, GOMAXPROCS=4 | pipelined x8, 64 conns | 440k | 3.87 ms | 8.59 us |
| mojo-http, 4 workers | h2c, 64 conns x 10 streams | 3.99M | 268 us | 0.90 us |
| Go, GOMAXPROCS=4 | h2c, 64 conns x 10 streams | 153k | 9.80 ms | 25.7 us |

- **One core:** 3.2-3.5 times Go `net/http` on HTTP/1.1, 10 times
  pipelined, and 25 times on h2c (Go's HTTP/2 server costs about 19 us per
  request). Tail latency is 4-40 times lower.
- **Four workers with only 64 connections** are bound by the round trip: 64
  requests in flight at about 125 us each. With 256 connections, four
  workers serve 2.5 times one worker. CPU per request rises with more
  workers on few connections, because each worker gets fewer events per
  `epoll_pwait2`, so batching drops.
- **The client may be the limit** at the top rates (4M h2c requests per
  second from 8 vCPUs). A larger client would show whether four workers go
  further. The account's 16-vCPU quota kept this pair small.
- `net/http` is Go's standard server, not its fastest (fasthttp wasn't
  measured), and this is hello world: a real handler's own work narrows
  every gap.

## Against Rust: hyper on tokio (2026-10-31)

The same pair of machines and the same matrix, with a Rust reference
added (`bench/tools/rust-hyper`): hyper 1.12.0 on tokio 1.54.1, rustc
1.99.1, built with `target-cpu=native`, fat LTO, one codegen unit. One
worker runs tokio's current-thread runtime, four its multi-thread runtime
with four worker threads. Commit `d530966`, 10 s per run, no errors in any
run.

| Load | mojo-http | hyper | Go `net/http` | mojo-http / hyper |
|---|---|---|---|---|
| **1 worker,** HTTP/1.1, 64 conns | 391k, p99 260 us, 2.53 us CPU | 319k, 286 us, 3.12 us | 118k, 1.10 ms, 8.45 us | 1.23 |
| HTTP/1.1, 256 conns | 377k, 790 us, 2.63 us | 297k, 954 us, 3.35 us | 106k, 4.24 ms, 9.45 us | 1.27 |
| pipelined x8, 64 conns | 1.58M, 481 us, 0.63 us | 1.06M, 659 us, 0.94 us | 160k, 6.11 ms, 6.24 us | 1.49 |
| h2c, 64 conns x 10 streams | 1.39M, 574 us, 0.71 us | 303k, 2.37 ms, 3.29 us | 56k, 26.9 ms, 17.9 us | 4.6 |
| **4 workers,** HTTP/1.1, 64 conns | 549k, 225 us, 4.51 us | 463k, 256 us, 6.27 us | 293k, 733 us, 12.4 us | 1.18 |
| HTTP/1.1, 256 conns | 919k, 560 us, 4.20 us | 650k, 687 us, 5.61 us | 293k, 2.67 ms, 13.0 us | 1.41 |
| pipelined x8, 64 conns | 3.68M, 263 us, 0.89 us | 2.81M, 299 us, 1.32 us | 457k, 3.72 ms, 8.27 us | 1.31 |
| h2c, 64 conns x 10 streams | 3.82M, 326 us, 0.90 us | 629k, 2.18 ms, 6.23 us | 159k, 9.31 ms, 24.6 us | 6.1 |

- **HTTP/1.1:** mojo-http serves 18-49% more requests than hyper, with
  19-33% less server CPU per request, and a lower p99 in every row.
  hyper is the fastest mainstream Rust HTTP library and the base of axum,
  so this is the comparison that matters most.
- **h2c:** hyper's HTTP/2 (the `h2` crate) is far behind its HTTP/1.1: 3.3
  us of CPU per request against 0.94 us pipelined. mojo-http's HTTP/2 costs
  about what its pipelined HTTP/1.1 costs, because it reads and writes a
  connection's streams in batches and indexes the response fields (HPACK).
- **Between runs:** Go's rows are 3-6% above the previous section's, and
  mojo-http's range from 4% below to 9% above. The server code didn't
  change between the two commits, so that is the spread between runs on
  fresh instances.
- The caveats above still hold: hello world, a client that may be the limit
  at the top rates, and a bare library rather than a framework with routing
  and middleware.

## The API layer against axum and FastAPI (2026-10-31)

`MODE=api scripts/aws-bench.sh`, on the same pair of machines: the same two
endpoints written three ways:
- `bench/api_server.mojo`, with `mojo_http.api` ([the API layer](../docs/API.md));
- `bench/tools/rust-axum`: axum 0.8.9 with serde_json 1.0.154 on tokio
  1.54.1, built like the hyper reference (one worker is tokio's
  current-thread runtime);
- `bench/tools/fastapi-bench`: FastAPI 0.162.0 with Pydantic 2.14.2 on
  uvicorn 0.54.0 with uvloop and httptools, CPython 3.14.10, `async def`
  endpoints, no access log (N workers are N processes).

The endpoints:
- **GET** `/items/42?q=hello`: a path input and an optional query input;
  answers a model as JSON.
- **POST** `/items`: decodes the body
  `{"name":"pen","price":1.5,"tags":["office","blue"],"description":"a blue pen"}`
  into a validated model, and answers a model as JSON.

The three return the same bytes. Commit `f1aa89a`, 10 s per run, no errors
in any run. Server CPU per request counts uvicorn's worker processes.

| Load | mojo_http.api | axum | FastAPI | / axum | / FastAPI |
|---|---|---|---|---|---|
| **1 worker,** GET, 64 conns | 282k, p99 311 us, 3.53 us CPU | 219k, 391 us, 4.54 us | 13.9k, 8.80 ms, 72.0 us | 1.29 | 20.3 |
| GET, 256 conns | 273k, 1.04 ms, 3.64 us | 204k, 1.34 ms, 4.87 us | 13.0k, 33.0 ms, 76.8 us | 1.34 | 21.0 |
| POST, 64 conns | 243k, 353 us, 4.10 us | 173k, 597 us, 5.75 us | 13.8k, 8.94 ms, 72.2 us | 1.40 | 17.6 |
| POST, 256 conns | 232k, 1.21 ms, 4.28 us | 162k, 1.70 ms, 6.15 us | 13.0k, 33.1 ms, 76.9 us | 1.44 | 17.9 |
| **4 workers,** GET, 64 conns | 476k, 235 us, 5.49 us | 400k, 275 us, 8.05 us | 50.4k, 2.70 ms, 79.2 us | 1.19 | 9.4 |
| GET, 256 conns | 761k, 556 us, 5.15 us | 500k, 864 us, 7.48 us | 49.9k, 9.94 ms, 80.0 us | 1.52 | 15.2 |
| POST, 64 conns | 457k, 244 us, 6.25 us | 361k, 289 us, 9.95 us | 49.6k, 6.53 ms, 80.1 us | 1.27 | 9.2 |
| POST, 256 conns | 665k, 603 us, 5.90 us | 449k, 1.13 ms, 8.73 us | 49.9k, 9.85 ms, 80.0 us | 1.48 | 13.3 |

- **Against FastAPI:** 18-21 times the requests on one core, with
  about a twentieth of the CPU per request (72-77 us against 3.5-4.3 us),
  and 9-15 times on four workers. FastAPI saturates all four cores even at
  64 connections (50k requests at 80 us each), and its p99 is 11-32 times
  higher. Pydantic's Rust core makes decoding cheap: FastAPI's POST costs
  what its GET costs, and the framework's Python code is the rest.
- **Against axum:** 19-52% more requests than one of Rust's most used
  frameworks, with 22-37% less CPU per request and a lower p99 in every row. The gap
  is wider than hyper's in the hello-world benchmark above, because the
  layer costs mojo-http about 1.0 us (GET) and 1.6 us (POST) per request
  over hello world (2.53 us in the previous section's run), against about
  1.4 and 2.6 us for axum over bare hyper (3.12 us).
- **What the layer costs:** routing, decoding the path and query, building
  the endpoint struct, encoding the model, and for POST validating the
  body, all generated at compile time from the types.
- **The caveats:** four workers with 64 connections are bound by the round
  trip, as in the hello-world runs; these are small endpoints with no
  database, where a framework's own cost is most visible.

## Header parsing and response heads, from a profile (2026-10-31)

A `perf` profile of hello_server on the AWS dev box (c8g.xlarge, one
worker on CPU 0, 64 connections from `httpload` on CPUs 1-3, loopback).
It showed costs in mojo-http's own code:
- **`ord` at run time: 15.7% of user cycles.** `_is_tchar` (9.8%) and
  `Codepoint::ord` (5.9%). On the release compiler, `UInt8(ord(":"))` stays
  a call into the standard library at run time, even on a literal (checked
  in the LLVM IR), and the token check made it for every byte of every
  field name.
- **`_req_end`: 4.3%**, for three atomic read-modify-writes on counters
  only their own worker writes.
- **The header-value loop: about 9%,** byte by byte, with its index spilled
  to the stack (`perf annotate`); the head-end scan another 4%.
- **libc `time()` for the Date header on every response: 1.3%,** plus the
  status line and Date line copied in pieces.

The changes:
- `parser.byte["x"]()`, folded at compile time, replaces `ord` on hot
  paths;
- a two-word bitmask for token characters;
- single-writer counters (a relaxed load and store);
- eight-bytes-at-a-time scans of field values, of response field values,
  and for the head's end;
- request fields checked by length before by name;
- the Date read from the executor's cached clock at most every 10 ms;
- a prebuilt `HTTP/1.1 200 OK` and Date line;
- `ByteBuf.append` inlined;
- the per-worker counters and control pools padded to 128 bytes, so
  workers never share their cache lines.

Each change is checked against a byte-by-byte reference in
`tests/http/test_parser.mojo`. Results: A is `f1aa89a` and B the change,
alternated three times, 5 s each, no errors:

| Load | A req/s | B req/s | A CPU per request | B CPU per request | of which user, A → B |
|---|---|---|---|---|---|
| hello, 1 worker, 64 conns | 257k | 269k (+4.6%) | 3.87 us | 3.69 us | 0.61 → 0.45 us (-25%) |
| API GET (`bench/api_server.mojo`), 64 conns | 213k | 219k (+2.7%) | 4.68 us | 4.55 us | |
| hello, 2 workers, 128 conns | 415k | 414k | 4.13 us | 3.91 us (-5%) | 0.68 → 0.53 us (-22%) |

**The kernel is now the cost.** One `recvfrom` and one `sendto` per
request take about 3.25 us of system time on loopback: 88% of the server's
CPU per request. Loopback charges the server for part of the client's side
too; with a separate client (the AWS pair above), the whole request cost
2.53 us. mojo-http's own code is 0.45 us. Further gains for unpipelined
requests have to come from fewer or cheaper system calls (io_uring,
batched sends), not from the request path. Two workers were limited by the
two-CPU client, so only CPU per request moved.

## The ASGI bridge against uvicorn and Granian (2026-10-31)

`MODE=asgi scripts/aws-bench.sh`, on the same pair of machines: FastAPI
(`bench/tools/fastapi-bench`, the API benchmark's two endpoints) served
four ways, all on CPython 3.14.10 from uv:
- uvicorn 0.54.0 and Granian 2.8.7, each with uvloop and N worker
  processes;
- mojo-http's ASGI bridge, with N workers and one event loop, or as N
  processes;
- the bridge on free-threaded 3.14t, with one event loop per worker.

Commit `434b0f0`, 10 s per run, no errors in any run. Server CPU per
request counts every process.

| Load, 64 conns | uvicorn | Granian | bridge (3.14) | bridge (3.14t) |
|---|---|---|---|---|
| **1 worker,** GET | 13.6k, p99 9.0 ms, 73 us CPU | 15.6k, 4.4 ms, 78 us | 15.4k, 4.3 ms, 72 us | 13.5k, 5.0 ms, 82 us |
| POST | 13.6k, 9.0 ms, 73 us | 10.2k, 16.9 ms, 122 us | 15.8k, 4.3 ms, 71 us | 14.0k, 4.9 ms, 79 us |
| **4 workers,** GET | 51.2k, 3.5 ms, 78 us | 38.6k, 3.7 ms, 100 us | 42.8k (4 processes), 4.0 ms, 93 us | 30.9k (4 loops), 4.3 ms, 129 us |
| POST | 50.9k, 2.4 ms, 79 us | 26.7k, 4.1 ms, 145 us | 43.1k (4 processes), 4.2 ms, 93 us | 33.1k (4 loops), 3.8 ms, 120 us |

With 256 connections the order is the same (results.md has every row). The
bridge with 4 workers but one CPython 3.14 interpreter serves what one
worker does, 15.4-16.1k: the GIL.

- **One core:** the bridge serves 13-16% more than uvicorn, with half its
  p99. It matches Granian on GET, and beats it by 55% on POST, where
  Granian spends 122 us per request. With one worker, the bridge's HTTP
  work runs on a core Python doesn't use.
- **Four cores:** uvicorn's processes are fastest. The bridge's processes
  come within 16%, ahead of Granian. Each bridge process runs two threads
  (HTTP and Python), so every request crosses between them twice, with a
  wakeup each way: 93 us of CPU per request against uvicorn's 78. Once
  every core is busy, that handoff costs more than the HTTP work it moves
  off Python's thread. Running the Mojo executor on the Python thread
  itself, polled from the event loop, would remove it.
- **Free-threaded:** four loops serve 2.3 times one loop, but less than
  four processes. CPython's free-threaded reference counting and FastAPI's
  shared objects cost about 40 us more CPU per request. In an earlier run,
  before the Notice fix (`6291ea0`), the same four loops served 15.8-19.1k
  at 208-248 us per request: the woken worker spun while the poster
  finished its system call.

### Inline mode (2026-10-31, `46b89a5`)

The same benchmark after the bridge's inline mode (HTTP on Python's own
thread, driven from the event loop; now the default). No errors in any run.

| Load | uvicorn | Granian | bridge, inline | bridge, worker thread |
|---|---|---|---|---|
| **4 workers / processes,** GET, 64 conns | 51.8k, p99 2.6 ms, 77 us | 38.7k, 3.6 ms, 100 us | **55.4k, 1.9 ms, 72 us** | (42.8k above) |
| POST, 64 conns | 50.3k, 5.5 ms, 79 us | 26.1k, 5.0 ms, 147 us | **56.1k, 1.6 ms, 71 us** | (43.1k above) |
| GET, 256 conns | 50.3k, 9.9 ms | 41.9k, 12.1 ms | **55.1k, 5.4 ms** | |
| POST, 256 conns | 50.4k, 10.8 ms | 33.2k, 17.3 ms | **54.6k, 5.5 ms** | |
| **1 worker,** GET, 64 conns | 14.0k, 8.8 ms, 71 us | 15.5k, 4.5 ms | 14.4k, 4.7 ms, 69 us | 16.0k, 4.2 ms, 70 us |
| GET, 256 conns | 13.3k, 31.1 ms, 75 us | 15.3k, 18.1 ms | **17.0k, 16.7 ms, 59 us** | 15.4k, 17.5 ms, 72 us |

- **Every core busy:** four inline bridge processes serve 7-12% more than
  four uvicorn workers, with a p99 28-70% lower, and 29% more than the
  bridge's worker-thread processes did. CPU per request is lower than
  uvicorn's (71-72 us against 77-79), with mojo-http's HTTP handling on the
  same thread.
- **One process with spare cores:** a worker thread lets HTTP use a second
  core, which helps at 64 connections (16.0k against 14.4k). At 256
  connections inline does more per turn and leads (17.0k against 15.4k, at
  59 us of CPU per request). Inline stays the default, since a server is
  usually run with a process per core.
- **Free-threaded 3.14t:** unchanged, 30-32k with four loops.

### One process: inline's cheaper turns, and its p99 (2026-11-01)

`c17566e` made each inline turn cheaper: CPython's C API is looked up once,
and drive and take are one call. On AWS (`WORKER_COUNTS=1 MODE=asgi`, a
new pair of the same instance types), inline mode at 64 connections went
from 14.4k to 16.0k GET and 16.2k POST, at 62 us of CPU per request (from
69). That matches a worker thread's 15.6k / 16.3k on one core instead of
two (69-72 us). This pair was slower overall: uvicorn 12.9k (14.0k
before), Granian 15.1k (15.5k).

Its p99 at 64 connections rose, though, from 4.7 to 7.2 ms (a worker
thread: 4.3 ms). The cause was one more change in `c17566e`: the turn
started after a response didn't poll for I/O. On the dev box, one core,
with 25 us of netem delay each way on loopback, FastAPI GET, 64
connections:

| Build | Closed loop: req/s | p99 | p99.9 |
|---|---|---|---|
| before `c17566e` | 16.0-16.2k | 4.07-4.11 ms (6 of 6) | 4.2-5.0 ms |
| `c17566e` (no poll after a response) | 16.5-16.7k | 5.6-6.2 ms in 8 of 10 | 7.0-7.2 ms |
| polling after a response (now) | 16.4-16.7k | **3.95-4.01 ms (10 of 10)** | 4.1-6.4 ms |

**Why.** A trace of every turn shows the batches in lockstep: all 64
requests are read together, run (3.2 ms), and answered together. Without
the poll, each cycle had one place where requests were read: the event
loop's look at the poller, right after the responses were written. A
request that arrived just after that look missed its batch and waited a
whole cycle: the 7.0-7.2 ms p99.9. With the poll, the turn that writes
the responses reads too, and the loop's own look a moment later picks up
the stragglers in time for the same batch. Skipping the poll gained
nothing measurable: the same throughput and CPU per request.

**At a fixed rate** (`httpload -rate`, new: requests at fixed times,
latency counted from when each was due), every build has the same p99
below saturation: 0.40 ms at 8k requests a second, 0.77-0.83 ms at 12k.
At 14k, the core is saturated: an inline turn costs more CPU per request
at lower load (smaller batches), 71 us, so 14k is 99.8% of a core. There
the builds swap places from run to run.

### Free-threaded CPython: where the time goes (2026-11-01)

The dev box, FastAPI GET, 64 connections, closed loop, no netem. CPU per
request counts every process.

| Server | Cores | req/s | CPU per request |
|---|---|---|---|
| bridge, 3.14, inline | 1 | 16.3-16.9k | 59-61 us |
| bridge, 3.14t, inline | 1 | 14.6k | 68.4-68.7 us |
| uvicorn, 3.14 | 1 | 11.9-12.2k | 82-84 us |
| bridge, 3.14, a worker thread | 1 | 11.3-11.6k | 86-89 us |
| bridge, 3.14t, a worker thread | 1 | 9.7-9.8k | 102-103 us |
| bridge, 3.14t, 2 loops (a worker thread each) | 2 | 16.2-17.0k | 118-124 us |
| ... with an application copy per loop | 2 | 17.8-18.1k | 110-112 us |
| ... with `gc.freeze()` / the collector off | 2 | 16.3-17.4k | 115-123 us |
| bridge, 3.14t, 2 processes | 2 | 28.2-28.4k | 70-71 us |
| bridge, 3.14, 2 processes | 2 | 32.5-32.7k | 61 us |
| uvicorn, 3.14, 2 workers | 2 | 24.7-25.2k | 79-81 us |

What it costs to serve FastAPI from threads of one free-threaded
interpreter, rather than from processes:
1. **The free-threaded interpreter itself:** 13-17% more CPU per request,
   on one thread (68.5 against 60 us inline).
2. **Sharing one application between threads:** another 17% with two
   loops (120 against 102.5 us), and more with more threads (four loops on
   AWS: 120-129 us). The profile shows the cost: CPython's atomic
   reference-count operations on objects another thread owns
   (`__aarch64_cas8`, `__aarch64_ldadd8`) take 6.2% of cycles with two
   loops, against under 1% with one, and global loads (`LOAD_GLOBAL_MODULE`)
   cost more. A copy of the application per loop (the module run again
   from its source) recovers about half. The rest is the shared library
   modules, FastAPI's, Starlette's and Pydantic's.
3. **Not the garbage collector:** turning it off gains at most 3%;
   `gc.freeze()` nothing.
4. **Not the bridge's own objects:** giving each loop its own copies of
   what every scope refers to (the ASGI version, the server address, the
   lifespan state) changed nothing measurable.

The bridge's threads also hand each request between a worker thread and a
loop (86-89 us against 59-61 inline, with the GIL), since an inline worker
needs the loop's own thread. A runner that drives an inline worker from
each thread avoids that, but not 1 and 2.

So for FastAPI's throughput, processes win on every CPython: two 3.14t
processes scale 97% (70 us per request) and beat two uvicorn workers by
13%, and two 3.14 processes beat them by 31%. Threads of one free-threaded
interpreter suit an application that needs one process (shared memory, or
state held in the process), and one whose requests spend their time in
code that doesn't touch shared Python objects.

### Server options: what they cost (2026-11-01)

The scope's `client` (from accept), trusted proxy headers (on by default)
and the access log, against main before them. The dev box, one core
(inline), FastAPI GET, 64 connections, closed loop, three rounds each,
interleaved:

| Build | CPU per request | req/s |
|---|---|---|
| main | 59.3, 61.7, 59.2 us | 16.2-16.9k |
| proxy headers on (the default; the client is 127.0.0.1, so trusted) | 60.6, 59.7, 59.9 us | 16.5-16.7k |
| `--no-proxy-headers` | 62.0, 59.9, 60.0 us | 16.1-16.7k |
| `--access-log` (two rounds) | 61.2, 63.7 us | 15.7-16.3k |

The client and the proxy check are within the rounds' noise (about 1.5
us): the worker scans the header names once, and Python looks the client
tuple up by peer. The access log's line is a system call per request.

### Watching for clients that leave (2026-11-01)

While an async handler works, an HTTP/1.1 connection now waits on its
socket as well as on the handler, to notice a client that leaves. The
same one-core FastAPI GET as above, four interleaved rounds:

| Build | CPU per request | req/s |
|---|---|---|
| main before it | 60.4, 60.1, 62.6, 63.0 us | 15.9-16.6k |
| watching | 63.1, 60.5, 60.6, 62.1 us | 15.9-16.5k |

The same within the rounds' noise: a keep-alive client that waits for its
response sends nothing, so the watch costs a registration per request and
no system call.

### Streaming in the bridge: the one-message path (2026-11-01)

The streaming bridge keeps a one-message request and response on its fast
path; the endpoint now waits in a loop for Python's commands. The same
one-core FastAPI GET (one body message each way), eight interleaved
rounds:

| Build | CPU per request | median |
|---|---|---|
| main before it | 60.0-62.2 us (mean 60.8) | 60.6 us |
| streaming | 60.6-63.5 us (mean 61.7) | 60.85 us |

Five streaming rounds matched main; three were near 63 us. So the cost is
at most about 1.5% on average, and none in the median.

## WebSockets in the bridge against uvicorn and Granian (2026-11-01)

The dev box, one core for the server (`taskset -c 0`), the load generator
on the other three: `bench/tools/wsload` (new; Go, standard library), each
connection sending a message and waiting for its echo, 2 s of warm-up and
8 s measured. The same application on every server
(`bench/tools/ws-bench/app.py`): a raw ASGI echo, and FastAPI's
`receive_text`/`send_text` (`receive_bytes`/`send_bytes` for binary).
CPython 3.14.10 and uvloop 0.23.0 for all:
- **the bridge:** inline, one worker;
- **uvicorn 0.54.0** with httptools, `--ws websockets` (websockets 17.4)
  and `--ws websockets-sansio`;
- **Granian 2.8.7** (`--interface asgi --loop uvloop`).

Two to three interleaved rounds each, no errors in any run; ranges across
rounds, with CPU per message.

| Raw ASGI echo | bridge | uvicorn, sansio | uvicorn, websockets | Granian |
|---|---|---|---|---|
| 32 B text, 64 conns | **94.7-96.4k**, p99 0.71-0.73 ms, 10.4 us | 55.5-61.1k, 1.11-1.20 ms, 16.4-18.0 us | 36.2-36.4k, 1.80-1.82 ms, 27.6 us | 30.3-31.4k, 2.98-3.09 ms, 32-33 us |
| 32 B text, 256 conns | **90.1-90.4k**, 3.03 ms, 11.0 us | 54.4-55.4k, 4.77-4.91 ms, 18.2 us | 33.1-34.0k, 8.3-8.8 ms | 50.1-51.0k, 7.4-7.5 ms, 19.8 us |
| 16 KiB binary, 64 conns | **52.4-53.5k**, 1.23-1.30 ms, 18.7-19.1 us | 41.3-44.1k, 1.54-1.63 ms, 22.6-24.2 us | 27.2-27.6k | 28.7-30.5k |

| FastAPI echo | bridge | uvicorn, sansio | uvicorn, websockets | Granian |
|---|---|---|---|---|
| 32 B text, 64 conns | **80.8-81.6k**, p99 0.82-0.85 ms, 12.3 us | 49.1-52.4k, 1.27-1.36 ms, 19.1-20.4 us | 33.8-34.4k, 29.0-29.5 us | 29.0-29.9k, 33.4-34.5 us |
| 32 B text, 256 conns | **77.8-78.5k**, 3.47-3.52 ms, 12.7 us | 48.1-49.3k, 5.60-5.65 ms, 20.5 us | 31.3-31.8k | 45.6-48.2k, 20.8-21.9 us |
| 16 KiB binary, 64 conns | **46.7-47.6k**, 1.42-1.46 ms, 21.0-21.4 us | 37.2-38.3k, 1.74-1.79 ms, 26.1-26.9 us | 24.6-25.7k | 26.0-27.6k |

- **Small messages:** the bridge serves 1.6 times what uvicorn's fastest
  WebSocket implementation does, raw or through FastAPI, with a p99
  35-40% lower. The protocol (framing, unmasking, the writes) runs in
  Mojo; Python builds each message's dict and runs the application.
- **16 KiB messages** were the bridge's weak spot at first: 35.1-35.7k
  raw (28 us a message) and 32.1-33.1k through FastAPI, behind sansio's
  41-44k and 37-38k. The cost was mojo-http's own unmasking, byte by
  byte, with a variable shift per byte. Unmasking eight bytes at a time
  (`websocket.mojo`'s `_unmask`; native WebSocket handlers gain the same)
  took 9 us off each 16 KiB message: 52-53k raw, 1.27 times sansio, and
  47k through FastAPI, 1.24 times. Small messages didn't change
  (95.4-96.2k before and after).
- **uvicorn's two implementations** differ by 1.6 times: `websockets-sansio`
  drives websockets' protocol parser from uvicorn's own transport code;
  `websockets` (the older one, which uvicorn says it will retire) runs the
  library's asyncio protocol, with tasks of its own.

## Recheck on AWS, after the API features (2026-11-03)

`scripts/aws-bench.sh` again, on the same pair of machines as 2026-10-31
(a c8g.xlarge server, a c8g.2xlarge client, one cluster placement group).
The server code includes everything since then: dependency cleanup,
overrides, app and router dependencies, body plans, the OAuth and OpenID
helpers, and the R17 fix. Commits `a7045fc` (hello) and `004bc94` (API,
ASGI), 10 s per run, no errors in any run.

| Load | mojo-http | hyper | / hyper | 2026-10-31, mojo-http |
|---|---|---|---|---|
| **1 worker,** HTTP/1.1, 64 conns | 398k, p99 256 us, 2.48 us CPU | 314k, 286 us, 3.17 us | 1.27 | 391k |
| HTTP/1.1, 256 conns | 386k, 768 us, 2.57 us | 292k, 963 us, 3.41 us | 1.33 | 377k |
| pipelined x8, 64 conns | **2.00M**, 356 us, 0.50 us | 1.08M, 673 us, 0.92 us | 1.85 | 1.58M |
| h2c, 64 conns x 10 streams | 1.33M, 611 us, 0.75 us | 302k, 2.42 ms, 3.30 us | 4.4 | 1.39M |
| **4 workers,** HTTP/1.1, 64 conns | 508k, 228 us, 4.41 us | 438k, 257 us, 6.42 us | 1.16 | 549k |
| HTTP/1.1, 256 conns | 960k, 533 us, 3.99 us | 647k, 676 us, 5.62 us | 1.48 | 919k |
| pipelined x8, 64 conns | 3.75M, 242 us, 0.74 us | 2.72M, 299 us, 1.36 us | 1.38 | 3.68M |
| h2c, 64 conns x 10 streams | 3.72M, 294 us, 0.90 us | 634k, 2.15 ms, 6.19 us | 5.9 | 3.82M |

| Load | mojo_http.api | axum | FastAPI | 2026-10-31, mojo_http.api |
|---|---|---|---|---|
| **1 worker,** GET, 64 conns | 278k, 3.58 us | 223k, 4.46 us | 13.8k, 72 us | 282k, 3.53 us |
| POST, 256 conns | 225k, 4.43 us | 164k, 6.09 us | 13.0k, 77 us | 232k, 4.28 us |
| **4 workers,** GET, 256 conns | 746k, 5.24 us | 514k, 7.23 us | 50.0k, 80 us | 761k, 5.15 us |
| POST, 256 conns | 663k, 5.93 us | 459k, 8.56 us | 49.9k, 80 us | 665k, 5.90 us |

- **hello world:** within the 3-9% spread between runs on fresh instances,
  except one-worker pipelining, 26% up (1.58M to 2.00M); the header
  parsing changes after the earlier run are the likely reason. hyper's
  numbers are unchanged.
- **The API layer** is 0-5% slower than before its new features, its CPU
  per request 1-5% higher at one worker (0.05-0.2 us). axum is
  unchanged, so the lead over it holds: 25-45% more requests with 20-30%
  less CPU.
- **The ASGI bridge** (FastAPI on CPython 3.14, uvloop everywhere):

| Load | uvicorn | Granian | bridge | bridge on 3.14t |
|---|---|---|---|---|
| **1 worker,** GET, 64 conns | 12.6k, p99 9.8 ms | 15.4k, 4.4 ms | 13.3k, 5.0 ms (inline); 15.4k, 4.3 ms (worker thread) | 11.3k, 6.0 ms |
| POST, 256 conns | 11.7k, 38 ms | 8.7k, 48 ms | 16.0k, 28 ms; 14.8k, 29 ms | 14.1k, 18 ms |
| **4 processes,** GET, 64 conns | 51.2k, 2.3 ms | 38.8k, 3.7 ms | 52.5k, 1.5 ms | 30.8k, 3.9 ms (4 loops) |
| POST, 256 conns | 47.8k, 10.4 ms | 29.9k, 21.1 ms | 48.2k, 6.0 ms | 30.4k, 22.2 ms |

  - **Python sets the throughput** (75-85 us of CPU per request, nearly all
    FastAPI's), so the clients' mean latency is the connections over the
    rate for every server. The tail is what differs. p99 over that mean:
    - with four processes, 1.23-1.24 for the bridge, 1.85-2.1 for
      uvicorn, 2.1-2.8 for Granian;
    - with one worker at 64 connections, 1.04-1.05 for the bridge and 1.9
      for uvicorn.

    Each bridge process has its own `SO_REUSEPORT` listener (R12), while
    uvicorn's workers share one socket. That may make its split of the
    connections uneven; not measured yet (count them per worker with
    `ss -tnp`).
  - **One worker at 256 connections** is the exception: the bridge's ratio
    widens to 1.7, uvicorn's too, while Granian's GET stays at 1.07. With
    256 connections waiting on one Python thread, the bridge serves them
    less evenly. To study.
  - **Granian's POST** costs 130-147 us of CPU against about 80 us for its
    GET. Everything else costs the same for both.
  - **Four processes** are 5-12% below 2026-10-31's 55k, more than uvicorn
    moved (1-5%). It may be instance variance; to rerun or profile.

## HttpArena, locally on the dev box (2026-11-03)

[HttpArena](https://github.com/MDA2AV/HttpArena)'s profiles, through its
`benchmark-lite.sh`, with [our entry](httparena/README.md). Its
`validate.sh` passes all 61 checks for the seven profiles it subscribes.
The box is the c8g.xlarge dev machine (4 vCPUs, 8 GB); the load generator
shares its cores, and HttpArena's host tuning was skipped. Two passes
(each the best of three 5-second runs), CPU and memory from
`docker stats`. No 4xx or 5xx anywhere.

| Profile | mojo-http | hyper | actix | axum | go-stdlib | uvicorn | fastapi |
|---|---|---|---|---|---|---|---|
| baseline, 512 conns | **462k / 457k**, p99 3.8-4.1 ms | 359k / 406k | 346k / 360k | 269k / 287k | 148k / 178k | 104k / 115k | 52k / 59k |
| pipelined x16 | **4.53M / 4.55M**, 5.6 ms | 2.73M / 2.71M | 1.96M / 2.05M | 963k / 1.03M | 251k / 271k | 109k / 127k | 57k / 65k |
| limited-conn (10 requests a connection) | **362k / 365k**, 4.0 ms | 300k / 305k | 239k / 265k | 182k / 205k | 122k / 153k | 80k / 83k | 44k / 46k |
| baseline-h2, 512 x 100 streams | **1.81M / 1.82M**, 175 MiB | 603k / 609k, 210 MiB | 344k / 372k | | | | |
| static-h2, 512 x 32 streams | 40.2k / 39.8k, **1.9 GiB** | **48.5k / 49.5k**, 397 MiB | 7.7k / 7.6k | | | | |

| Profile (`f762d3f`, its own runs) | mojo-http | actix | axum | uvicorn | go-stdlib | fastapi |
|---|---|---|---|---|---|---|
| json-comp: JSON of 25-50 items, gzip | **78.9k / 77.5k**, p99 29.7 ms, 325% CPU | 67.1k / 67.8k, 26.0 ms, 309-324% | 43.0k / 43.0k | 40.6k / 41.4k | 30.1k / 29.8k | 15.0k / 14.9k |

| Profile | mojo-http | actix-websocket | go-websocket |
|---|---|---|---|
| echo-ws, 512 conns | **533k / 531k**, p99 3.5 ms | 431k / 433k, 3.7 ms | 238k / 237k, 9.3 ms |

- **Where it leads:**
  - HTTP/1.1 baseline: 1.1-1.3 times hyper;
  - pipelining: 1.7 times;
  - HTTP/2: 3 times;
  - WebSockets: 1.2 times actix's.

  These match the AWS runs, so the shared cores didn't change the order.
- **static-h2 was the one loss** (now fixed, below): hyper served about
  20% more with a fifth of the memory. `-m 32` holds 16,384 streams open, and each costs about
  81 KB (16,384 streams: 1,468 MiB RSS; 4,096: 731 MiB; 512: 220 MiB).
  - `Static` keeps a 64 KB read buffer per response, whatever the file's
    size (`http/static.mojo`, `_new_chunk`).
  - `h2_stream_send` appends the whole chunk to the stream's `resp_body`
    before checking `_STREAM_BUF` (64 KB), so a stream holds up to about
    128 KB. Files under 64 KB (15 of the 20) are therefore held twice.
  - Every response re-reads and copies its file: the file, the chunk,
    `resp_body`, the connection's output, then TLS records. hyper's entry
    serves shared in-memory bytes.
  - Buffers past `_POOL_BUF_MAX` are freed, not pooled, so large files
    allocate and free 64-128 KB a response. glibc keeps that memory: 76%
    of the peak is still resident 10 s after the load ends. Pass 2
    reused it rather than growing.

  Fixed in two steps, measured the same way, at 16,384 streams:

  | Build | server peak RSS | req/s (lite: best of three) | container peak |
  |---|---|---|---|
  | before (`b7e36d9`) | 1,468 MiB | 39.8-40.2k | 1.55-1.9 GiB |
  | `Response.send_file` (`fb1edf1`): read into the send buffer, no chunk | 1,149 MiB | 42.0k | 1.2-1.5 GiB |
  | a file body read by the connection (`7d5c0ce`) | **285 MiB** | **48.4-49.1k** | 597-646 MiB |
  | hyper, for reference | | 48.5-49.5k | 372-397 MiB |

  Then `Static`'s per-worker cache (`8c9bf93`), measured 2026-11-03 at
  `e78dac3`, with hyper rerun in the same session:

  | Build | req/s (best of three) | server CPU | container peak |
  |---|---|---|---|
  | the cache, the files' own bytes | 54.5-55.3k | 197-199% | 673-689 MiB |
  | the cache with `precompressed=True` (the `.br` twins, as the profile sends `Accept-Encoding: br;q=1, gzip;q=0.8`) | **141.2-142.0k** | 240-250% | 494-580 MiB |
  | hyper | 48.6-48.8k | 189-190% | 365-391 MiB |

  - **The cache alone** serves 1.13 times hyper's rate on the same bytes,
    at about its CPU: no `pread` per frame, and no `realpath` per request
    (a `stat` instead).
  - **The twins** cut the bytes per response from about 62 KB to 16 KB
    (11.7 GB for 717k responses, against 18.7 GB for 294k), so the same
    machine answers 2.9 times as many. HttpArena allows them through a
    documented option; hyper's entry serves the files as they are.
  - The container also runs a fourth listener now (8082, for the h2c
    profiles), idle in this profile.
  - Validation passes all 94 checks for the 14 profiles the entry
    subscribes to, the staleness probe (a file replaced on disk, then put
    back with `cp -p`) included.

  - **After the first step,** a stream held one 64 KB buffer instead of a
    chunk plus a copy. The buffers doubled their way to 64 KB and pooled
    contexts kept them.
  - **The second** made the file the stream's body source. The stream
    takes its own descriptor, and `_schedule` reads each DATA frame
    straight from it into the connection's output when the stream's turn
    comes, so a stream sending a file holds no buffer.
  - **The result:** hyper's throughput, at under a fifth of the memory
    before. The HTTP/2 baseline (1.80M) and HTTP/1.1 baseline (458k)
    didn't move.
  - **CPU** is 229% against hyper's 188%: a `pread` per 16 KB frame,
    where hyper's entry serves bytes it keeps in memory. The per-worker
    cache below closes that.
- **HTTP/3** (2026-11-03, `729a84a` and the GSO change after it): the
  entry serves baseline-h3 and static-h3 on UDP 8443, driven by
  HttpArena's ngtcp2 h2load (64 connections). Validation passes 96 of 96
  checks, its two HTTP/3 ones included. No entry in this checkout serves
  HTTP/3, so there is no same-box comparison yet.

  | Build | baseline-h3 | static-h3 |
  |---|---|---|
  | 1200-byte datagrams, a `sendto` each | 495k / 509k, 177-181% CPU, 28 MiB | 34.9k / 34.9k, 256%, 181-187 MiB |
  | 1350 bytes, GSO bursts, `recvmmsg` | 507k / 521k, 175-179%, 28-29 MiB | **61.6k / 62.8k**, 242-269%, 170-184 MiB |

  - The board's leaders (64 cores): baseline-h3 zix 9.09M, nginx 4.85M,
    ioxide 3.71M; static-h3 zix 596k, ioxide 546k, nginx 361k.
  - baseline-h2 is unchanged by the QUIC endpoint idling beside it: in one
    session, 1.69-1.70M with HTTP/3 on, 1.69-1.70M off, and 1.70-1.71M at
    `e78dac3`, before QUIC.
- **HTTP/2 stream contexts pooled per worker** (2026-11-03): each
  connection kept 16 for reuse, so with 32-100 streams in flight most
  requests built and freed a fresh one (about five buffers). A worker-wide
  pool of 256 keeps them. Seen comparing our path with the corpus server's,
  whose 64-per-worker facade pool reuses nearly every time. Interleaved
  A/B, best of three:

  | Build | baseline-h2 | CPU | memory | static-h2 |
  |---|---|---|---|---|
  | `3355968` (16 per connection) | 1.66M / 1.69M | 219-220% | 179 MiB | 142.4k / 144.8k |
  | worker-wide pool | **1.92M / 1.89M** | 182-188% | 79-84 MiB | 145.0k / 142.5k |

- **async** (2026-11-03, `901f7fc`): HttpArena's `GET /delay/10` over held
  connections, through a copy of the lite driver with a row for it (lite
  doesn't carry the profile), at 16,000 connections rather than 32,000: the
  box's default ephemeral port range holds about 28k. Best of three, two
  passes; validation 104/104 with `async` subscribed.

  | Server | req/s | CPU | memory | mean latency |
  |---|---|---|---|---|
  | mojo-http | **153.5k / 157.0k** | 202-204% | 302-373 MiB | 104-115 ms |
  | actix | 125.9k / 123.7k | 217% | 490-502 MiB | 128-130 ms |
  | axum | 104.0k / 101.1k | 214-215% | 523-650 MiB | 164-166 ms |
  | go-stdlib | 83.0k / 84.3k | 246-251% | 683-690 MiB | 165-173 ms (tail to 2.8 s) |

  The ceiling, connections over delay, is 1.6M: every server here is
  CPU-bound on the shared four vCPUs, so this is each one's cost per
  pending request and timer.
- **json-comp** (`/json/{count}` through the API layer's JSON writer, behind
  `Compress` at level 1): 1.16 times actix, 1.8 times axum, 2.6 times
  go-stdlib, every response a 2xx. On the 64-core board, actix's 541k at
  that ratio would put mojo-http near fiber-tuned (659k), the best of the
  full frameworks there. The entry validates 74 of 74, json-comp and
  json-tls included.
- **async-db** (2026-11-03): `GET /async-db?min=&max=&limit=` against
  HttpArena's postgres:18 sidecar (100,000 items, no index on price),
  through `mojo_http.pg`: each worker's share of 253 connections, a
  prepared statement per connection, queries pipelined. Lite driver, 512
  connections, two passes; validation 107/107 with async-db subscribed.

  | Server | req/s | server CPU | memory |
  |---|---|---|---|
  | mojo-http | **30.6k / 30.4k** | 107-108% | 63-65 MiB |
  | go-stdlib | 17.5k / 17.6k | 194-196% | 40-51 MiB |
  | actix (tokio-postgres, a pooled client per request) | 16.4k / 16.5k | 187% | 38-39 MiB |

  Postgres shares the four vCPUs, so this is how much of the database each
  server leaves for itself. Pipelining is the likely difference (not
  profiled yet): a write carries every query queued on a connection and
  Postgres reads them as a batch, where a client per request pays a
  round trip and a backend wakeup per query.
- **fortunes** (2026-11-03): `GET /fortunes`, the fortune table (200 rows
  from Postgres plus one added per request, sorted by bytes) rendered per
  request by `mojo_http.template` from `fortunes.html`, about 24 KB of
  escaped HTML. A copy of the lite driver with a row for it (lite doesn't
  carry the profile), 512 connections, two passes: **18.4k / 18.4k** req/s
  at 232-233% CPU, 104 MiB; async-db in the same session 30.2k. No entry
  in this checkout serves fortunes; validation passes its six checks.
- **unary-grpc and unary-grpc-tls** (2026-11-03): `GetSum` through
  `mojo_http.grpc`, h2load at 512 connections x 100 streams, two passes:
  **1.10M / 1.11M** req/s over h2c (179-181% CPU, 73-74 MiB) and **1.00M /
  1.00M** over TLS (171%, 102-104 MiB). No entry in this checkout serves
  gRPC; validation passes its four checks and the TLS probes.
- **gateway-64 and gateway-h3** (2026-11-03): the gateway stack, edge
  and server on two vCPUs each, HttpArena's URI mix (30% static, 20%
  /baseline2, 35% /json, 15% /async-db, `Accept-Encoding: br, gzip`),
  h2load run by hand with the driver's arguments (the lite driver doesn't
  start compose stacks): 256 connections x 32 streams over h2, 64 over
  h3, two interleaved rounds of 5 s. Every response a 2xx. Validation
  passes all 24 gateway checks with Caddy at the edge.

  | Edge (mojo-http behind it on 8080) | gateway-64 (h2) | gateway-h3 |
  |---|---|---|
  | Caddy 2.10 (`compose.gateway.yml`) | 13.0k / 12.9k | 13.9k / 13.8k |
  | mojo-http, `Upstream` (`compose.gateway-mojo.yml`) | **61.2k / 61.9k** | **45.9k / 43.7k** |

  The standard tier wants a production proxy at the edge, so the entry
  subscribes with Caddy; mojo-http as its own edge is what the engine
  tier would allow, 4.7 times Caddy's rate over h2 and 3.2 times over h3
  on the same cores.
- **Not measured:**
  - `8gbit` validates, but HttpArena's image of its load generator (zrk)
    fetches only the x86-64 binary. zrk publishes ARM64 too; measured
    later, under "HttpArena's fixed-rate profiles";
  - `async` and `json-tls` aren't in the lite driver.
- These compare with each other, not with HttpArena's leaderboard:
  - its tuning was skipped, including a 1500-byte loopback MTU;
  - the hardware is a twentieth of its reference machine.

## HttpArena again, with every profile it has (2026-11-03, evening)

After the last features (`2a85631` and the entry's production-stack), on
the same dev box. Validation, with all 24 profiles subscribed at once:
156 of 161. The five that fail are production-stack's auth checks, because
validate.sh keeps the entry's own container on 8443 while the stack's
edge wants it ([httparena/README.md](httparena/README.md)); production-stack
validated on its own passes 15 of 15, as the gateway profiles do (24 of 24).

One lite pass each (best of three 5-second runs):

| Profile | req/s | CPU | memory |
|---|---|---|---|
| baseline | 445k | 212% | 34 MiB |
| pipelined x16 | 3.90M | 235% | 33 MiB |
| limited-conn | 332k | 187% | 44 MiB |
| json-comp | 74.5k | 316% | 48 MiB |
| async-db | 29.7k | 109% | 63 MiB |
| fortunes | 18.3k | 231% | 106 MiB |
| baseline-h2 | 1.87M | 183% | 79 MiB |
| static-h2 | 142k | 256% | 502 MiB |
| baseline-h3 | 514k | 181% | 29 MiB |
| static-h3 | 62.0k | 242% | 172 MiB |
| unary-grpc | 1.09M | 188% | 73 MiB |
| unary-grpc-tls | 993k | 181% | 102 MiB |
| echo-ws | 522k | 201% | 35 MiB |

The HTTP/1.1 numbers are below the morning's (pipelined 4.53M then).
An interleaved A/B in the same session, the entry at `d469195` (before
the day's features) against now, puts both builds level, so it's the
box's state, not the code:

| | `d469195` | now |
|---|---|---|
| pipelined | 3.90M / 3.98M | 3.97M / 3.93M |
| limited-conn | 357k / 356k | 353k / 353k |
| baseline | 445k / 445k | 441k / 449k |

The stacks (cpusets cut to the box: edge 0-1, cache and authsvc 1,
server 2-3; h2load by hand with the driver's arguments, every response a
2xx):

| Stack | req/s |
|---|---|
| gateway-64, Caddy at the edge | 12.7k |
| gateway-64, mojo-http at the edge | 58.6k |
| gateway-h3, Caddy | 13.6k |
| gateway-h3, mojo-http | 45.3k |
| production-stack (nginx, authsvc, Redis, mojo-http): reads, 256 x 16 | 14.2k / 14.1k |
| production-stack: writes at the same time, 32 x 8 | 6.8k / 5.7k |

HttpArena's aspnet-minimal_nginx was meant as production-stack's
reference, but it doesn't build at this checkout (its Dockerfile copies
`aspnet-minimal/Models.cs`, which isn't there).


## HttpArena's fixed-rate profiles (2026-11-03, night)

HttpArena's latency profiles hold an offered rate fixed (its zrk load
generator, which paces) and rank entries on the CPU it cost them: the
server container's own cgroup usage across the run, divided by the
requests served, the cheapest of three runs kept. They ask what a server
spends on the load most servers actually carry. The entry subscribes to
them now (validation is baseline's), and `bench/httparena/tools/zrk.Dockerfile`
builds zrk's ARM64 release, which HttpArena's own image doesn't fetch.

On the 4-vCPU dev box, through a copy of the lite driver with rows for
these profiles and cgroup accounting added: the server on CPUs 2-3, zrk on
0-1 with two threads, 1,024 connections, 20 s runs. latency-10k is the
profile as defined; the box can't offer latency-1m's million, so its shape
ran at 100k (`ZRK_RATE_LATENCY_1M=100000`). Two interleaved rounds over
every entry here, server CPU per request (p99 latency):

| Server | latency-10k | latency-1m's shape at 100k |
|---|---|---|
| mojo-http | **12.4 / 9.7 us** (47 / 47 us) | **8.3 / 8.1 us** (69 / 89 us) |
| hyper | 12.1 / 12.4 us (66 / 51 us) | 8.2 / 8.7 us (115 / 105 us) |
| actix | 13.9 / 13.5 us (54 / 52 us) | 9.7 / 10.0 us (303 / 152 us) |
| axum | 15.7 / 15.2 us (60 / 73 us) | 11.9 / 12.0 us (146 / 213 us) |
| go-stdlib | 32.8 / 32.9 us (71 / 67 us) | 15.6 / 15.6 us (6.5 / 7.0 ms) |
| uvicorn | 60.0 / 61.6 us (161 / 189 us) | didn't hold it (65% / 63% of the rate) |
| aspnet-minimal | 105.9 / 109.6 us (83 / 375 us) | 19.5 / 19.5 us (12.8 / 63.6 ms) |
| fastapi | 105.3 / 105.7 us (1.1 / 3.1 ms) | didn't hold it (29% / 26%) |

Every other run held at least 98% of its rate (aspnet's second 10k run,
98.4%), the bar HttpArena sets for a comparable CPU figure. mojo-http and
hyper are level within the rounds' spread, both below the full frameworks:
actix spends 1.1-1.4 times as much per request, axum 1.25-1.6, go-stdlib
1.9-3.4. mojo-http's tail is the lowest at 100k. At 10k requests a second,
mojo-http's two workers cost a tenth of a core.

`8gbit` (a 10 KB POST echoed back over TLS, at 50k req/s over 512
connections; 5 s runs) is past what this box can offer: zrk's TLS for both
directions shares the box, and no entry received the whole rate, so by
HttpArena's bar none of these CPU figures is strictly comparable. Server
CPU per request, and the share of the rate delivered:

| Server | per request | of the rate |
|---|---|---|
| mojo-http | **19.3 / 19.4 us** | 97.0% / 97.7% |
| actix | 25.1 / 24.9 us | 97.1% / 97.3% |
| axum | 29.5 / 29.7 us | 85.4% / 85.3% |
| go-stdlib | 48.6 / 50.1 us | 79.0% / 76.1% |
| aspnet-minimal | 61.0 / 55.6 us | 65.2% / 71.6% |
| uvicorn | 68.2 / 68.8 us | 58.7% / 58.2% |
| fastapi | 118.6 / 120.7 us | 33.8% / 33.2% |

mojo-http and actix took nearly the same share of the rate, and mojo-http
spent 0.78 times actix's CPU on it, under one of its two cores.

The same session moved the stack profiles into entries of their own
(`mojo-http_caddy`, `mojo-http_nginx`), as HttpArena's reference entries
split them: validated together, a stack's edge couldn't bind beside the
entry's container, so the gateway checks passed against the entry instead.
Each validates clean on its own now: 122, 24 and 15 checks.

## Allocations per request, and static files against nginx (2026-11-04)

`pixi run alloc-census` (bench/alloc_census.py) preloads a counting shim
(bench/tools/alloc_census.c) into the arena server with one worker, opens
one connection per workload, warms it up (300 requests, so pools fill),
snapshots the counters, sends 2,000 checked requests, and snapshots again:
the difference is what a request costs in steady state, the connection's
setup excluded. It counts the Mojo runtime's allocation calls
(`KGEN_CompilerRT_AlignedAlloc`) and, on macOS, libc's (AWS-LC's
included); `ALLOC_CENSUS_TRACE=N` prints a stack for each one of N bytes
or more. Counts per request, macOS ARM64:

| Workload | before | now |
|---|---|---|
| HTTP/1.1, alone and 16 pipelined | 0 | 0 |
| HTTP/2 (h2c and TLS), one stream at a time | 2.0 | 0 |
| HTTP/2, 32 streams at a time | 0.22 | 0 |
| HTTP/3, one at a time / 32 at a time | 28.5 / 21.0 | 10 / 10 |
| a static file (`Static`, `.br` twins), HTTP/1.1 | 7.7 | 1 |
| the same over HTTP/2 | 20.7 (143 KB requested) | 1 (0.36 KB) |
| the same over HTTP/3 | 103 (565 KB) | 13 (20 KB) |

"Before" is `e3148e1`, but the static rows were counted after the HTTP/2
`_written` fix below (the first one made), and `e3148e1` can't serve the
census's directory. libc's count is 0 everywhere; the 0.01 left on the
baselines is the timer heap regrowing after each compaction, time-based
rather than per request.

What they were, found by the traces:
- **HTTP/2's written-response list** (`_written`) was rebuilt as a fresh
  list on every write, and regrew from empty: 2 a request one stream at
  a time, 7 for 32 streams.
- **Async handlers' contexts never went back to the pool.** HTTP/2 and
  HTTP/3 reserved a flow-control window of room in the request buffer for
  body DATA (64 KiB and 256 KiB, doubled to 128 and 512 KiB) even for a
  GET, which put the context past the pool's 64 KiB limit: it was freed,
  and every such request built a new one (seven buffers, plus the
  reservation). `Static` serves through an async handler, so every static
  file paid it.
- **`stat` allocated twice a call** (the NUL-terminated path, the struct)
  and `Static` stats each file and its twins per request; both are on the
  stack now. Its ETag and Last-Modified are formatted once, when the file
  is cached, not per response.
- **QUIC**: `RangeSet.remove` built two new lists per call (every ACK,
  every read); each sent packet carried its own list of frame records,
  which every ACK and loss check copied; each packet built a 64-byte
  header buffer; each datagram a list of levels. Records now live in one
  list per packet number space, acknowledged and lost packets leave the
  sent list in place, and the rest is on the stack or reused. What's left
  is per stream (QUIC's and HTTP/3's stream state, and their buffers).

The same traces found an HTTP/3 bug, through a new lane of `pixi run
quic-check`: HTTP/3 through a UDP proxy that drops 5% of the datagrams
both ways and delays 5%. A request whose stream number was below the
highest the client had opened was taken for a finished stream and its
frames dropped, so a request whose first packet was lost, while a later
one's arrived, never got an answer (a few in every 50 at once). The
client's streams that are over are now kept in a set, and only those are
ignored.

The HTTP/2 changes, on the dev box: two builds of the arena server
(`e3148e1` and the stream-lookup, response-block-cache and `_written`
changes), four workers over TLS, HttpArena's h2load with baseline-h2's
arguments (512 connections, two threads), the best of three 5 s runs,
two passes in reversed order, server CPU from /proc:

| Build | -m 100 req/s | CPU per request | -m 32 req/s | CPU per request |
|---|---|---|---|---|
| `e3148e1` | 1.928M / 1.935M | 0.94 us | 1.470M / 1.447M | 1.09-1.10 us |
| the changes | 1.903M / 1.889M | **0.74 us** | 1.505M / 1.546M | **0.88-0.89 us** |

- **The stream lookup**: every request's HEADERS searched every active
  stream before checking whether its ID was new (client IDs only grow).
- **The response block cache**: a response like the last one, with the
  encoder's table unchanged since (no insertion, no size change), reuses
  that block instead of searching the table for each field.

A fifth less CPU per request at both loads. Throughput doesn't follow on
this box because h2load shares its four cores and is the limit.

**Static files against nginx**, on the same box: HttpArena's nginx entry
(nginx 1.31.4 with its module, `brotli_static` and `gzip_static`, so it
sends the same `.br` twins; its Dockerfile's `-m64` removed to build on
ARM64) and this entry, through the lite driver, two interleaved passes,
best of three each, CPU from `docker stats`. The morning's runs were the
entry at `e3148e1` with the HTTP/2 changes above; the evening's with
everything in this section.

| Profile | mojo-http, morning | mojo-http, evening | nginx (both sessions) |
|---|---|---|---|
| static-h2 | 142.5k / 143.3k, 249-251% CPU | **154.5k / 153.7k**, 231% | 122.5k / 120.9k / 121.0k / 121.9k, 239-251% |
| static-h3 | 65.1k / 65.2k, 240-261% | **85.2k / 84.1k**, 200% | 108.2k / 107.3k / 105.7k / 106.4k, 224-238% |
| baseline-h3 | | **521k / 516k**, 167-168% | 413k / 402k, 109-125% |

- **static-h2**: 1.27 times nginx's rate, at less CPU than it.
- **static-h3**: from nginx at 1.65 times this entry's rate to 1.25,
  and per core of the server's from 1.8 to 1.08 (42k req/s a core,
  nginx 46k). What's left is QUIC's per-stream state (above) and the
  datagram path.
- **baseline-h3**: 1.27 times nginx's rate, but nginx spends less on
  each: 3.2-3.8k requests per percent of CPU against this entry's 3.1k.
  The night before, at `e3148e1`, the entry did 507-521k at 175-181%.
- HttpArena's 64-core board has nginx at 797k on static-h2 and 361k on
  static-h3; these 4-vCPU numbers compare with each other, not with it.

**Then the stream state pooled** (later that night): each HTTP/3 request's
QUIC and HTTP/3 stream state is reused rather than built (bench/alloc_census.py:
0 allocations a request at 1 and 32 in flight, 1 a static file). On the
box, the lite driver, two passes:

| Profile | before | pooled | pooled, spares bounded to 256 KiB a connection |
|---|---|---|---|
| static-h3 | 85.2k / 84.1k, 200%, 170-174 MiB | 84.4k / 84.5k, 187-199%, 357-363 MiB | 82.9k / 81.5k, 198-219%, 230-250 MiB |
| baseline-h3 | 521k / 516k, 167-168% | 517k / 522k, 159-162% | |

- The client (HTTP/3 h2load on the same cores) is the limit; the gain
  is the server's CPU, 5-7% on baseline-h3.
- Kept unbounded, the spare streams held their response buffers (up to
  64 KiB each, for 64 connections): twice the memory on static-h3. With
  the bound, a static file at 32 in flight costs 6.7 allocations again
  (the streams past the bound are built), and the memory is a third
  above the unpooled server's.

**Then files without copies** (`d6ca80d`, 2026-11-05): a cached file's
bytes stay in the cache's block, which the QUIC send buffer references
until they're acknowledged, and an uncached file is read straight into
the stream. The census at 32 in flight: 6.67 allocations a request -> 1
(the static handler's coroutine frame, as on HTTP/1.1 and HTTP/2). The box
came back from a stop on another host, slower for both servers, so the
previous commit (`ac650f7`) and nginx were measured again beside it, the
lite driver, the same afternoon:

| Profile | `ac650f7` | `d6ca80d` | nginx |
|---|---|---|---|
| static-h3 | 76.6k / 75.8k, 212-217%, 231-237 MiB | 76.0k / 75.6k, 192-227%, 74-85 MiB | 86.9k, 239%, 271 MiB |
| baseline-h3 | 457.6k / 459.0k, 138-140% | 461.3k / 459.0k, 144% | 375.3k, 145%, 195 MiB |

- The same requests a second (h2load is the limit) in a third of the
  memory: the response buffers no longer grow to hold files, so the
  spare streams' bound doesn't bite either.
- Against nginx on this host: 87% on static-h3 (78% the night before, on
  the other host: 82-85k against 106-108k), 1.22x on baseline-h3.

**Then a profile of HTTP/1.1, and path MTU discovery** (2026-11-05). perf
(`-e cpu-clock -a`: the VM has no hardware counters) on the box while the
lite driver ran the arena server, its binary taken out of the image for
the symbols:

- **baseline** (one request a round trip, 512 connections): of the
  server's time, 80% is the kernel's (TCP over loopback, conntrack, epoll,
  the syscalls), 17% ours, 3% libc. Our code isn't what limits it.
- **pipelined** (16 a round trip): 53% ours, and a quarter of that in the
  middleware and routing around the handlers: `Compress` scanning the
  response fields three times before its minimum size test (5.6% of all
  samples), `Router` copying each route's record and scanning the path's
  first segment again for every route (4.2%), `Static` working out every
  request's path (2.7%). Fixed in `f500484` (the size test first; one scan
  of the first segment, routes of another first literal's length passed
  over; the prefix tested on the target).

The same afternoon, `1be6b86` (before both) against `f500484`, two passes
interleaved:

| Profile | `1be6b86` | `f500484` |
|---|---|---|
| pipelined | 3.35M / 3.35M, 239-240% | **3.64M / 3.63M**, 222-225% |
| baseline | 342k / 340k, 187-189% | 352k / 347k, 183% |
| static-h3 | 75.2k / 74.8k | 77.8k / 79.0k |
| baseline-h3 | 456k / 459k, 149-150% | 460k / 457k, 141% |

- pipelined gains 8.6% with 7% less CPU; baseline 2.5%.
- static-h3 gains 4.5% from path MTU discovery (datagrams of 1472 bytes
  rather than 1350; the box's loopback keeps its 65536 MTU, as the
  driver's host tuning is skipped, and the probes stop at a 1500-byte
  link's size anyway). HttpArena's own runs set loopback to 1500, the
  same size.
- baseline-h3 holds its rate on 6% less CPU (the router and middleware
  serve HTTP/3 too).

## A 32-core x86-64 box against HttpArena's leaders (2026-11-07)

The first run on real x86-64 hardware, and the first beside the board's
leaders. An AWS c7a.8xlarge (32 Zen 4 cores, no SMT, Ubuntu 24.04,
kernel 7.0), HttpArena at `558df6d`, its own driver (`benchmark.sh`: best
of three 5 s runs per connection count), its profiles' CPU sets cut to
half of the official machine's: the server on cores 0-15, the load
generator on 16-31 with 16 threads (the official machine, a Threadripper
PRO 3995WX, gives each 32 cores and their SMT siblings). So the numbers
are about a quarter to a half of the board's; the order is what counts.
First, on this box: `pixi run check` 62/62 and `validate.sh mojo-http`
122/122.

Beside us, the standard tier's leaders in each profile (the tier our
entry is in; engine and tuned entries left out): viltrum, plod, aegon,
fib, ktron, httparena-io_uring, dusty, and nginx for reference. Each ran
only the profiles it leads in. Zero 4xx/5xx anywhere.

| Profile | mojo-http | place | the best of the others | ours as % |
|---|---|---|---|---|
| baseline-h2 | **14.77M** | 1 of 5 | viltrum 13.37M | 110% |
| baseline-h2c | **15.40M** | 1 of 3 | plod 13.84M | 111% |
| async-db | **215k** | 1 of 4 | plod 198k | 109% |
| limited-conn | **1.23M** | 1 of 4 | viltrum 1.23M | 100% |
| unary-grpc-tls | 5.66M | 2 of 3 | aegon 5.67M | 100% |
| echo-ws-pipeline | 25.77M | 2 of 2 | viltrum 26.00M | 99% (after `5dc3a69`; 2.34M before) |
| echo-ws-limited | 1.20M | 3 of 3 | viltrum 1.22M | 98% |
| unary-grpc | 5.75M | 2 of 3 | aegon 5.98M | 96% |
| baseline-h3 | 3.96M | 3 of 5 | aegon 4.22M | 94% |
| json-tls | 638k | 4 of 4 | plod 707k | 90% |
| echo-ws | 1.74M | 3 of 4 | aegon 1.94M | 90% |
| static-h3 | 501k | 3 of 5 | fib 562k | 89% |
| baseline | 1.49M | 6 of 7 | aegon 1.80M | 83% |
| static-tls | 476k | 4 of 4 | plod 575k | 83% |
| async (32K connections) | 1.13M | 3 of 5 | viltrum 1.39M | 81% |
| static-h2 | 549k | 4 of 6 | fib 751k | 73% |
| json-comp | 319k | 5 of 5 | aegon 507k | 63% |
| pipelined | 13.05M | 4 of 5 | ktron 22.99M | 57% (86% of plod, 87% of viltrum) |
| fortunes | 90k | 2 of 2 | dusty 166k | 54% |
| json-h2c | 1.25M | 3 of 3 | plod 2.90M | 43% |

nginx came below us in every profile it ran (baseline 1.44M, baseline-h3
3.28M, static-h3 179k, baseline-h2 1.79M).

**Why, from the box:**
- **HTTP/1.1's per-request cost is syscalls.** At a fixed 1M requests/s
  (latency-1m) we spend 11.9 us of CPU a request, viltrum 11.6 us: within
  3%. aegon and plod do better because they use io_uring: on the server's
  cores during baseline, `perf stat` counted 1.9 syscalls a request for
  us (one recvfrom, one sendto: the least an epoll server does), 0.008
  for aegon and 0.025 for plod (io_uring_enter, about a hundred operations
  each). All three ran their cores 93-96% busy. An io_uring backend is
  the lever for baseline, pipelined, json-tls and static-tls.
- **WebSocket pipelining was one write a message**: the profile was nearly
  all kernel. `5dc3a69` holds a burst's replies for one write before the
  worker polls: 2.34M -> 25.77M.
- **json-h2c and json-comp are our JSON writer**: the arena handler copies
  each item, then `to_json` builds a String append by append
  (`String.unsafe_ptr_mut` 8.6%, appends, reallocation, integer formatting
  at the top of the profile), not HTTP/2. json-comp adds our deflate
  (about 14%).
- **static-h2**: mostly the kernel (TLS), then HPACK encoding each
  response's fields.

(The cpu-clock profiles counted the server's cores about 60% idle while
/proc/stat had them 93-96% busy: read their splits, not their idle share.)

## The same box, a day of hill-climbing later (2026-11-08)

The c7a.8xlarge again, HttpArena at `558df6d`, the same half-scale layout
(server on cores 0-15, load generator on 16-31, 16 threads). This build:
`0c8e24f`. Each profile ran us and its leader back to back (best of
three 5 s runs per connection count, as the driver does); one round, since
the box's speed drifts by up to 20% over hours and only pairs taken
together are compared. Zero 4xx/5xx; `validate.sh mojo-http` 122/122.

| Profile | mojo-http | leader | ours as % | 2026-11-07 |
|---|---|---|---|---|
| json-comp | 593k | aegon 512k | see below | 63% |
| echo-ws-pipeline (512 / 4096 / 16384) | **28.3M** / **26.2M** / 22.8M | viltrum 26.1M / 24.9M / 23.3M | 109 / 105 / 98% | 99% |
| fortunes | **182k** | dusty 169k | 108% | 54% |
| static-tls | **570k** | plod 567k | 101% | 83% |
| json-tls | **714k** | plod 710k | 101% | 90% |
| unary-grpc-tls | 5.61M | aegon 5.63M | 100% | 100% |
| static-h3 | 562k | fib 571k | 99% | 89% |
| echo-ws (512 / 4096 / 16384) | 1.94M / 1.82M / 1.53M | aegon 1.97M / 1.90M / 1.66M | 99 / 96 / 92% | 90% |
| static-h2 | 692k | plod 701k | 99% | |
| unary-grpc | 5.71M | aegon 5.85M | 98% | 96% |
| json-h2c | 2.67M | plod 2.79M | 96% | 43% |
| baseline | 1.68M | aegon 1.79M | 94% | 83% |
| pipelined | 14.31M | plod 15.29M | 94% | 86% of plod |
| baseline-h3 | 3.94M | aegon 4.26M | 92% | 94% |
| static-h2 | 675k | fib 739k | 91% | 73% |
| async (32K connections) | 1.18M | viltrum 1.38M | 85% | 81% |

Not re-run here: baseline-h2, baseline-h2c, async-db and limited-conn, which
we led or tied on 2026-11-07 and which nothing since slowed (interleaved
A/Bs). pipelined's overall leader, ktron (23.0M), sends no Date header,
which RFC 9110 requires of an origin server with a clock; we keep it.

json-comp's row is raw requests, at compression level 1. The board scores it
as rps x (fewest bytes per response / yours)^2, and at level 1 our responses
were the largest, so that row was not a lead: see below.

**What moved them** (each change measured against its parent, interleaved,
two rounds; the commit messages have the numbers):
- **io_uring as the event loop's wait** (`a9abe30`) and **TLS records
  sealed in the send queue** (`376c904`): static-tls +8%.
- **inotify instead of a `stat` per static request** (`c40d4ce`): two path
  walks per response, with AppArmor's and overlayfs's checks, were 11% of
  the server's time on static-h2. static-h2 +19 to 29%, static-tls +10%;
  HttpArena's staleness probe still passes ("served in 0s").
- **The send path** (`332a1de`): output of 8 KiB or more swapped into the
  send queue instead of copied (json-h2c +6 to 13%); a cached file's bytes
  sealed straight from the cache, frame headers and payloads in one record
  through a streaming AEAD context (static-h2 +13 to 16%).
- **`TextRef`** (`43a3844`): fortunes made and freed a String per row, and
  23% of the page's own time was those strings' atomic reference counts.
  +41%.
- **The JSON writer** (`0c8e24f`): json-h2c +3 to 5%.
- Tried and dropped: a Go-style `run_next` scheduler slot (fortunes -9 to
  -10%: it breaks Postgres query batching).

**What's left:** async is per-request CPU in the task machinery (an async
handler is a task of its own: frame, spawn, join, wake; about 1.5 us of
user time more a request than viltrum, which answers from a timer
callback) and 3.7 times viltrum's memory per held connection. In
static-h2 and json-h2c about 15-20% of the server's CPU is the kernel
zeroing the TCP send path's pages (Ubuntu's init_on_alloc), the same for
every entry.

### The rest of the board, and each profile's true leader (`b60bc38`)

The table above took its leaders from a shortlist. Reading the board's own
data gave the real ones, and the seven profiles not yet run came next. Same
box, one round each, ours against theirs back to back. `validate.sh`:
`mojo-http` 122/122, `mojo-http_nginx` 39/39.

| Profile | mojo-http | leader | ours as % |
|---|---|---|---|
| static-h2 (256 / 1024) | **710k** / **671k** | viltrum 610k / 583k | 116 / 115% |
| json-h2c (1024 / 4096) | **2.68M** / **2.52M** | viltrum 2.28M / 2.23M | 118 / 113% |
| baseline-h2c (256 / 1024 / 4096) | **15.5M** / **14.5M** / **12.6M** | viltrum 13.7M / 13.4M / 12.0M | 114 / 108 / 106% |
| baseline-h2 (256 / 1024) | **14.7M** / **13.1M** | viltrum 13.7M / 12.3M | 108 / 106% |
| async-db | **227k** | plod 195k | 116% |
| json-tls | **721k** | viltrum 693k | 104% |
| baseline-h3 | **3.95M** | plod 3.85M | 103% |
| static-tls | **571k** | fib 567k | 101% |
| limited-conn | 1.234M | viltrum 1.238M | 100% |
| echo-ws-limited (512 / 4096) | 1.21M / 1.18M | viltrum 1.22M / 1.18M | 99 / 100% |
| echo-ws (512 / 4096 / 16384) | **1.92M** / **1.80M** / 1.56M | viltrum 1.75M / 1.69M / 1.59M | 110 / 107 / 98% |
| baseline | 1.68M | httparena-io_uring 1.72M | 98% |
| json-comp (4096 / 16384) | 452k / 422k at 1,448 B | viltrum 506k / 502k at 1,373 B | 78% (by the board's formula) |

Leading the board's leader isn't leading the box: json-h2c is still 96 / 93%
of plod here, static-h2 91 / 95% of fib, baseline 94% and baseline-h3 92% of
aegon (each from its own back-to-back pair above). The board ran on another machine, and these ratios only hold within
this one.

| Fixed-rate or edge profile | mojo-http | best seen |
|---|---|---|
| latency-10k (score) | 95 | plod 100 |
| latency-1m (score) | 91 | httparena-io_uring 99.7 (mean 10.8 us against 11.5; p99 134 us against 485) |
| latency-500k-8cpu (score) | 86 | plod 90.5 |
| 8gbit | 49.1k | plod 49.5k |
| production-stack | **103k** / 94k | plod 101k / 95k |
| gateway-64, stock nginx at the edge | **142k** / **136k** | plod 137k / 130k |
| gateway-h3, stock nginx at the edge | **91k** / **90k** | plod 85k / 80k |

Compression level, by the board's formula, at `f835665`: level 1 572k at
1,835 B, level 2 435k at 1,448 B (+22%), level 4 323k at 1,333 B (+7%). Level 2
is now `Compress`'s default, so the entry sets nothing.

**Date on pipelined.** The profile's overall leader, ktron (23.3M), sends no
Date header. Without ours, in a throwaway build: 14.2M -> 19.2M (+35%), since
16 responses then fit one 1,448-byte segment; baseline didn't move. That is
still 82% of ktron, so Date explains about 55% of its lead. RFC 9110 requires
the header of an origin server with a clock, and it stays.

### Memory, measured properly for the first time

The driver has always printed it and we hadn't read it. We use 3 to 10 times
the leaders' memory on nearly every profile:

| Profile (connections) | mojo-http | leaders |
|---|---|---|
| baseline (4096) | 278 MiB | aegon 179, httparena-io_uring 404 |
| json-tls (4096) | 729 MiB | plod 112, viltrum 155 |
| json-h2c (1024 / 4096) | 678 / 2150 MiB | plod 87 / 165, viltrum 83 / 258 |
| static-h2 (256 / 1024) | 497 / 1331 MiB | viltrum 110 / 143, plod 144 / 195 |
| async (32000) | 765 MiB | viltrum 206 |

A cgroup breakdown during the runs shows it's nearly all the server's own
anonymous memory, not the kernel's sockets, and idle is small (14-19 MB per
process, four processes). `bench/conn_memory.py` measures a held connection
alone:

| KiB per held connection | h1 | TLS | h2c | h2 over TLS | WebSocket |
|---|---|---|---|---|---|
| mojo-http | 15.7 | 42.1 | 72.3 | 104.3 | 14.2 |
| viltrum | 0.6 | 5.0 | 15.7 | | |

(viltrum serves all of these from one process and its figures were taken in
this order, so each can reuse what the one before freed: h1 is exact, TLS is a
lower bound, and its h2-over-TLS and WebSocket figures aren't comparable and
are left out.)

**After the work on it** (`603d0a9` and `3aef60d`: buffers held only while they
have bytes, by size from a per-worker pool; the receive ring starting small). Each
pair interleaved against the commit before it:

| KiB per held connection | h1 | TLS | h2c | h2 over TLS | WebSocket |
|---|---|---|---|---|---|
| before | 15.7 | 42.1 | 72.3 | 104.3 | 14.2 |
| after | 4.2 | 9.0 | 23.3 | 28.5 | 14.2 |

| Profile (connections) | Memory, MiB | Requests, against before |
|---|---|---|
| baseline (4096) | 278 -> 132 | +1 to +2% |
| pipelined (4096) | 296 -> 146 | +4.6% (one round) |
| limited-conn (4096) | 320 -> 162 | even |
| json-tls (4096) | 758 -> 303 | -0.3, +3.5% |
| json-h2c (1024 / 4096) | 667 / 2100 -> 294 / 1100 | -3.5 / -2.1% over three rounds |
| baseline-h2c (256 / 1024 / 4096) | 245 / 316 / 555 -> 110 / 141 / 288 | +7 / +11 / +13% (one round) |
| static-h2 (256 / 1024) | 494 / 984 -> 404 / 700 | varies by round, from +5 to -10% |
| static-tls (1024) | 481 -> 340 | even |
| unary-grpc (256 / 1024) | 260 / 316 -> 116 / 136 | -0.4 / -0.5% over three rounds |
| echo-ws (512 / 4096 / 16384) | 210 / 290 / 610 -> 89 / 190 / 600 | -2.7 / +0.4 / +7.5% over three rounds |
| async (32000) | 742 -> 695 | +1 to +2.5% |
| baseline-h3 (64) | 71 -> 70 | -0.2% over three rounds |

An async request holds its buffers while its handler runs, and nearly all of async's
32,000 connections are in a request, so that profile gains least. WebSockets hold
theirs for the connection's life.

Three wrong turns, for whoever reads this next: all large buffers in one list (a small
need took a large one while a large need grew another: peak memory grew); exact size
classes alone (a buffer that grew came back at its new size, and the next request
allocated and grew all over: static-h2 -4%); and sizing Deflater's hash table to the
body (no effect on this CPU, though the M1's numbers suggested one).

**From an outside review** of `b1f86f2`, each checked against the code first:
HTTP/3's `events` list grew without limit and nothing read it (removed); a backlog of
datagrams kept a worker from its other tasks (it now requeues itself between turns);
a lingering send's deadline didn't wake a quiet worker; GSO sends allocated three
lists each; plain applications no longer linked without AWS-LC. Nested JSON models
now share the fast key writer. Static's inotify read went from per request to per
reap of the ring: static-h2 about +3 to +4%. Leaving pipelined input in place rather
than moving it forward after each request measured nothing (+9, -0.5, -0.6%) and was
dropped.


### Compression: kept trees and carry-less CRC

Two changes moved json-comp from behind to ahead. Levels 1 to 3 keep the last dynamic
Huffman tree while it has codes for every symbol and costs at most 4% above the block's
entropy, so most blocks skip building one: +9 to +13% at 4,096 connections. (Withdrawn
2026-11-14: a tree kept from one body to the next showed the next body's reader what the
last one held. See "a body's Huffman codes from its own bytes" below.) CRC-32 uses
PCLMULQDQ folding where the target has it (x86-64 here; the table elsewhere): +8 to +10%
in all three rounds.

### Standings at `a05bee3`

20 of the 27 profiles, two rounds, each a back-to-back pair against the rival that led
them on this box (mean over the connection counts the board scores). The other seven
weren't rerun, and carry their figures from `b60bc38`.

| Profile | Rival | Round 1 | Round 2 | Mean | At `b60bc38` |
|---|---|---|---|---|---|
| async-db | plod | 120.6 | 109.6 | **115.1** | 116.2 |
| baseline-h2c | viltrum | 112.7 | 106.9 | **109.8** | 109.3 |
| fortunes | dusty | 109.0 | 108.4 | **108.7** | 107.8 |
| baseline-h2 | viltrum | 108.5 | 108.5 | **108.5** | 106.9 |
| echo-ws-pipeline | viltrum | 103.7 | 103.7 | **103.7** | 104.0 |
| json-comp, raw requests | viltrum | 103.6 | 103.0 | **103.3** | |
| static-h3 | fib | 96.7 | 106.0 | **101.4** | 98.5 |
| json-tls | plod | 101.3 | 101.4 | **101.3** | 100.6 |
| static-tls | fib | 100.8 | 99.9 | **100.4** | 100.6 |
| limited-conn | viltrum | 99.7 | 99.6 | 99.6 | 99.7 |
| echo-ws-limited | viltrum | 99.0 | 98.9 | 98.9 | 99.6 |
| pipelined | plod | 99.7 | 97.9 | 98.8 | 93.6 |
| unary-grpc-tls | aegon | 99.7 | 97.9 | 98.8 | 97.7 |
| unary-grpc | aegon | 98.3 | 97.3 | 97.8 | 97.2 |
| echo-ws | aegon | 98.0 | 95.8 | 96.9 | 95.5 |
| static-h2 | fib | 95.2 | 96.2 | 95.7 | 93.1 |
| baseline | aegon | 95.1 | 94.9 | 95.0 | 93.8 |
| baseline-h3 | aegon | 95.4 | 92.9 | 94.2 | 92.3 |
| async | viltrum | 89.1 | 87.7 | 88.4 | 85.2 |
| json-h2c | plod | 87.6 | 86.5 | 87.0 | 94.4 |

By the board's formula (requests times the square of the smallest body over yours, here
about 1,376 against 1,385 bytes), json-comp is about 102, up from 77.9.

Not rerun: gateway-h3 109.7, gateway-64 104.4, production-stack 100.7, 8gbit 99.2,
latency-10k 95.0, latency-500k 95.0, latency-1m 91.3. Pipelined's rival above is plod; the
profile's leader on this box, ktron, sends no Date header (60.9 at `b60bc38`, not rerun).

That makes 12 ahead and 15 behind, four of those within about 1%. These are the frameworks
league's rivals: the engine league's entries were never run on this box. static-h3 moved 9
points between its rounds, so it is level, not ahead. json-h2c is the one that went
backwards, by more than the -2 to -3.5% the memory work cost it in its own pairs; plod
rose in this window too.

## Workers pinned to CPUs (2026-11-09)

The same box, `MOJO_PIN_WORKERS` off against on, otherwise the same tree (`0eec3b5`), two
back-to-back rounds. Change in requests per second, and per connection count where a
profile has several:

| Profile | Round 1 | Round 2 |
|---|---|---|
| baseline-h3 | +3.6% | +2.3% |
| pipelined | +1.4% | +0.9% |
| latency-500k-8cpu | +0.4% | +1.4% |
| baseline | +1.1% | -0.3% |
| echo-ws | -0.1, +0.5, +0.1% | +1.0, +0.5, +0.4% |
| async | +2.1% | -0.9% |
| json-h2c | -0.7, +0.3% | +1.3, +1.7% |
| static-h2 | +1.1, +0.7% | -0.8, -1.1% |

The gain is in tail latency, on the profile that holds a high fixed rate:

| latency-1m | CPU per request | p99 | p99.9 |
|---|---|---|---|
| free, round 1 | 11.78 us | 398 us | 4,550 us |
| pinned, round 1 | 11.57 us | 140 us | 2,731 us |
| free, round 2 | 11.64 us | 371 us | 1,278 us |
| pinned, round 2 | 11.56 us | 121 us | 2,159 us |

p99 is about three times lower, level with the 134 us of `httparena-io_uring`, which also
pins. p99.9 stays noisy. At the gentler latency-10k, nothing moved (p99 78 and 79 us
either way).

So it's the default, when there's a worker for each CPU the process may use. A program
sharing its CPUs with other busy work can turn it off (`docs/DEPLOYING.md`): a pinned
worker can't move away from a busy CPU.

## HTTP/2 output batches, and what the hardware counters add (2026-11-09)

A connection's output now waits for 128 KiB before it's sent, where it waited for 64: at
32 streams a connection, a batch of `/json` answers no longer goes out as two sends. Each
pair is back to back, one figure per connection count:

| Profile | Round 1 | Round 2 |
|---|---|---|
| json-h2c | +6.2, +5.3% | +10.1, +5.3% |
| static-h2 | +2.8, 0.0% | +2.0, 0.0% |
| baseline-h2c | -1.6, +1.0, -0.2% | +6.2, -1.1, 0.0% |
| unary-grpc | +0.3, 0.0% | -1.0, -0.3% |

json-h2c's peak memory at 4,096 connections went down with it, from about 1 GiB to 800-900
MiB: the output buffers stop growing in two steps.

The rate's noise hides anything small, and some things that aren't. `perf stat` reads the
hardware counters on this box under sudo, so a run can also report what a request cost.
Here is baseline-h2c at 256 connections, the same HTTP/2 path on both sides:

| Run | Rate | App instructions/req | Kernel instructions/req | Cycles/req |
|---|---:|---:|---:|---:|
| before, round 1 | 14.43M | 7,133 | 304 | 4,099 |
| after, round 1 | 15.44M | 7,140 | 310 | 3,759 |
| before, round 2 | 14.75M | 7,098 | 304 | 4,007 |
| after, round 2 | 13.93M | 7,111 | 304 | 4,240 |

The rate moves 11% between runs while the instructions stay within 0.6%, so a change's
effect on them shows in one run where the rate needs several. The two don't answer the
same question, though: a copy done with `rep movs` counts as one instruction, and a cache
miss as none. Cycles see those, and move with the rate. So the counters screen an idea and
the back-to-back rate still decides it.

The counters also settled one idea quickly. Connections that keep their buffers, rather
than returning them to the worker's pool while waiting, might have traded memory for speed
and made a setting worth having. They don't:

| Profile | Rate, two rounds | Peak memory |
|---|---|---|
| baseline | -0.4, +1.1% | 131 to 165 MiB |
| echo-ws | -0.8, -0.4% | no change |
| json-h2c, 1,024 connections | -0.5, -1.0% | 304 to 483 MiB |
| json-tls | -1.1, -1.0% | 296 to 474 MiB |

json-tls shows why the counters only screen: 6% fewer application instructions a request,
and 5 to 6% more cycles. A buffer from the pool's warm end beats one the connection has
held while it waited.


## The HTTP/1 request path, and buffers borrowed when a response starts (2026-11-09)

A profile of baseline's application instructions put the router, the target's path and
query, and writing the sum in the top fifteen. Three changes:

- The router remembered one request's method and path, and baseline alternates a GET and
  a POST on one path, so every request scanned the routes again. It now remembers eight,
  each in a slot chosen by the method and the path, so GET, POST, PUT, PATCH and DELETE on
  one path keep their own.
- `Request.path` and `query` each looked for the target's `?`, and every query parameter
  read asks for the query: the request now finds it once.
- `Response.text` takes an integer and writes its digits straight into the body.

The same back-to-back runs as above, two rounds each:

| Profile | Rate | App instructions/req | Cycles/req |
|---|---|---|---|
| baseline, 4,096 connections | +1.3, +0.9% | 7,693 to 6,855; 7,636 to 6,849 | -1.4, -0.9% |
| latency-1m, 1,024 | CPU a request -1.0, -0.8% | 8,339 to 7,915; 8,342 to 7,924 | -1.9, 0.0% |
| limited-conn, 4,096 | -0.4, -0.3% | 8,449 to 7,593; 8,456 to 7,621 | +0.2, -0.2% |
| baseline-h2c, 1,024 | +1.2, +0.6% | 7,210 to 6,758; 7,158 to 6,790 | -10.4, -3.4% |

The kernel's share doesn't move, and it is most of an HTTP/1 request: about 18,700
instructions of a baseline request's 25,600 are the kernel's.

A connection also borrowed its three response buffers (4 KiB of output, a head and a
body) the moment its request arrived, so an async handler's wait held them. They're now
borrowed when the response starts: the head and body by the first write to the response,
the output when it's assembled.

| Profile | Rate | Peak memory |
|---|---|---|
| async, 32,000 connections | +2.3, +0.4% | 701 to 566 MiB; 694 to 566 |
| baseline | +0.7, +0.1% | no change |
| pipelined | +1.1, +0.3% | no change |
| limited-conn | -0.1, 0.0% | no change |

The input buffer was still borrowed at 4 KiB, and an async handler holds its request's
input for its whole wait (the request's views point into it). It's now borrowed at the
size of what io_uring has already received (`Transport.queued`), at least 512 bytes, and
from the pool at exactly that size: with reach-up, while 4 KiB buffers sat in the pool
the small size was never kept and every request took one of those. A connection held in
its handler on its second request: 4.5 to 1.1 KiB (`bench/conn_memory.py wait`). Three
rounds against the commit before:

| Profile | Rate | Peak memory |
|---|---|---|
| async, 32,000 connections | -0.4, +0.3, +1.3% | 566 to 457, 571 to 455, 568 to 452 MiB |
| baseline | -0.7, +1.0, -0.5% | no change |
| pipelined | +0.2, -2.0, -0.8% | no change |
| limited-conn | -0.1, -0.6% | no change |

Two things measured and dropped on the way. Asking a deferred io_uring enter for 256
completions with a zero timeout (a deferred enter otherwise runs at most 20 since kernel
6.13) sends the thread through the kernel's wait: context switches per thousand requests
went from 0.1 to 28 on async and 11 on baseline, and every profile lost 1 to 3%. And the
provided-buffer ring, suspected of holding async's memory, holds little: its buffers'
resident size stays under a megabyte, so a bound on completions run per poll had nothing
to save.

## HTTP/3: the connection's streams (2026-11-09)

A profile of baseline-h3 put the QUIC stream table among the costs: each stream lookup
walked the connection's streams (368 bytes each, so a cache line or more per stream),
each finished stream was removed by moving every one after it, and every packet built
looked through all streams for MAX_STREAM_DATA and RESET_STREAM frames that are almost
never owed. Lookups now walk a list of the streams' IDs, retirement moves each stream at
most once, and the two loops run only when a frame is owed:

| Profile | Rate | App instructions/req | Cycles/req |
|---|---|---|---|
| baseline-h3 | +4.3, +4.8% | 31,041 to 25,911; 30,890 to 25,602 | -20, -21% |
| static-h3 | +9.6, +6.5% | 178,651 to 146,864; 174,811 to 147,075 | -10, -4% |

baseline-h3's server cores went from 45 to 37 Gcycles/s: the load generator now leaves
them room.

The same profile's next item was QPACK: each response field looked for its name and value
by walking all 99 entries of the static table. The table is now grouped by name length,
each distinct name once with its entries chained, so a field compares the few names of
its length and then that name's values (tests/h3/test_qpack.mojo checks every entry
against the walk it replaced):

| Profile | Rate | App instructions/req | Cycles/req |
|---|---|---|---|
| baseline-h3 | -0.5, -0.8% | 25,792 to 19,865; 25,899 to 19,876 | -10, -10% |
| static-h3 | +2.2, +0.5% | 147,912 to 130,763; 138,764 to 125,736 | -1.4, -2.8% |

baseline-h3's rate doesn't move because the load generator is its limit now: the server
cores ran at 34 Gcycles/s of about 59.

## HTTP/1: exact counts, and two of their findings (2026-11-09)

The box's perf has no precise sampling (no IBS under EC2), and its skid had overstated
some costs and hidden others. Callgrind gives exact counts: built for AVX2 (valgrind has
no AVX-512) in the toolchain image, one worker, 20,000 baseline-shaped requests (valgrind
refuses io_uring, so this is the epoll path): 5,707 instructions a request in our code,
of which `_assemble` 593, the Static and Router layers 502, `Response.header_bytes` 482
for one field, `target_valid` 426 for a 21-byte target, two `query_int`s 420, and the
timer heap 223 (its push, and a list that grew again by doubling after every compaction).

Token, path and host bytes are now classified by one 256-entry table generated from the
masks they used (tests/http/test_parser.mojo checks every byte): `target_valid` 12.4 to
7 ns on the M1. And the timer heap compacts in place, keeping its capacity:

| Profile | Rate | App instructions/req |
|---|---|---|
| baseline | +0.9, +0.9% | 6,890 to 6,465; 7,057 to 6,497 |
| pipelined | +2.3, 0.0% | 3,296 to 3,058; 3,280 to 3,048 |
| limited-conn | +0.1, 0.0% | 7,687 to 7,231; 7,680 to 7,230 |
| latency-1m | CPU a request 11.56 to 11.56, 11.72 to 11.60 us | 8,057 to 7,575; 8,060 to 7,564 |

### Standings at `0c5ee87`

The same 20 profiles and rivals as at `a05bee3`, each a back-to-back pair over every
connection count the board scores, two rounds (ours as a percentage of the rival; the
mean over connection counts, then over rounds):

| Profile | Rival | Round 1 | Round 2 | Mean | At `a05bee3` |
|---|---|---|---|---|---|
| async-db | plod | 117.4 | 125.2 | **121.3** | 115.1 |
| fortunes | dusty | 114.6 | 108.2 | **111.4** | 108.7 |
| baseline-h2 | viltrum | 113.9 | 107.9 | **110.9** | 108.5 |
| static-h3 | fib | 105.0 | 116.3 | **110.6** | 101.4 |
| echo-ws-pipeline | viltrum | 111.9 | 107.2 | **109.5** | 103.7 |
| baseline-h2c | viltrum | 109.1 | 108.8 | **108.9** | 109.8 |
| echo-ws-limited | viltrum | 113.9 | 99.6 | **106.7** | 98.9 |
| json-comp, raw requests | viltrum | 104.5 | 102.4 | **103.5** | 103.3 |
| pipelined | plod | 100.9 | 103.4 | **102.2** | 98.8 |
| static-tls | fib | 99.8 | 100.6 | **100.2** | 100.4 |
| json-tls | plod | 101.5 | 97.9 | 99.7 | 101.3 |
| baseline-h3 | aegon | 101.1 | 97.7 | 99.4 | 94.2 |
| limited-conn | viltrum | 98.8 | 99.6 | 99.2 | 99.6 |
| unary-grpc-tls | aegon | 96.6 | 98.3 | 97.5 | 98.8 |
| baseline | aegon | 96.6 | 96.2 | 96.4 | 95.0 |
| unary-grpc | aegon | 95.6 | 96.9 | 96.2 | 97.8 |
| echo-ws | aegon | 88.7 | 97.3 | 93.0 | 96.9 |
| static-h2 | fib | 88.6 | 96.4 | 92.5 | 95.7 |
| async | viltrum | 92.5 | 91.7 | 92.1 | 88.4 |
| json-h2c | plod | 81.9 | 93.5 | 87.7 | 87.0 |

Ten ahead or level and three within 1%, where `a05bee3` had nine and four. The rounds
disagree by as much as 12 points on json-h2c, echo-ws and static-h2 (round 1 low on all
three, in the same stretch of the run), so those three are less settled than the table
makes them look. baseline-h3 moved most: the stream table and QPACK took 40% of its
instructions a request, and its load generator now holds it near aegon.

## Async: exact counts, and the timers (2026-11-10)

Callgrind on async's shape (`GET /delay/1`, 64 connections, the epoll path): 7,254
instructions a request in our code. The timer heap's sift-down took 672 of them: each
sleep went into one heap with every connection's read timeout, nearly all stale, and
came out past them. Allocating and freeing the handler's task took about 1,000, the
runtime's global lookup for the current executor (Mojo has no thread-locals: a named
`_Global`, then `pthread_getspecific`) 430, between `spawn` and the handler's
`sleep_ms`, and the WebSocket check that every request with a task got 305.

Timers that come in deadline order (one duration's: the read timeouts, a handler's
fixed sleep) now go in FIFO lanes beside the heap, O(1) a push and a pop. The handler's
task is spawned on its request's own executor, the entry sleeps through
`req.context().sleep_ms` (the request's worker, and cancelled with it), and the parser
notes an Upgrade field so the WebSocket check stops at once without one. Four rounds
against the commit before, in a stretch where the box ran slow (server cores at 53 to
54 Gcycles/s of about 59; containerd had used six hours of CPU):

| Profile | App instructions/req | Cycles/req, four rounds |
|---|---|---|
| async | 8,290 to 7,376; 8,285 to 7,432; 8,287 to 7,331; 8,198 to 7,411 | -1.1, +0.9, -4.6, 0.0% |
| baseline | +16, +96, +67, +160 | -3.2, 0.0, -0.5, +1.8% |
| limited-conn | +2% | +5.4, 0.0, -3.6, +0.8% |
| echo-ws, two rounds | -9, +1% | -4.6, -0.1% |

The rates moved with the box more than with the change. The timer queue then got a
running count, so asking whether it's empty no longer adds up its lanes.

## HTTP/2: where json-h2c's memory goes (2026-11-10)

json-h2c is level with plod at 1,024 connections and 94 to 95% at 4,096, with the same
instructions a request, 6 to 7% more cycles and about 900 MiB against plod's 190. Three
guesses failed first (output gathered to 32 KiB, response buffers handed back at a
stream's close, 512-byte stream inputs: worse or no change). Measuring did better: a
cgroup sample put it in our own anonymous memory, not the kernel's sockets, and
`bench/tools/alloc_census.c` got a live mode (`ALLOC_CENSUS_LIVE=1`: each snapshot adds
what's live by size class) with size-bounded, sampled stack traces. One worker under
h2load with json-h2c's requests, 256 connections, 32 streams each: about 30 MB live of
the 83 MB it grew, the rest the allocator keeping what 128 KiB output batches churned
(65,000 in six seconds); the largest live items a 20 KiB slot table every connection
made for 128 streams, and a read buffer doubled to 32 KiB because each read reserved a
whole frame's room behind a partial one.

The slot table now starts at 16 and doubles as streams open, and an HTTP/2 read asks for
what io_uring has received. One worker: 61 to 49 MB at 256 connections, 110 to 87 MB at
1,024. On the box, two rounds:

| Profile | Rate | Peak memory |
|---|---|---|
| json-h2c, 4,096 | +0.2, -1.0% | 905 to 785, 926 to 774 MiB |
| json-h2c, 1,024 | +0.3% (round 2 unsaturated) | 402 to 326, 412 to 311 MiB |
| static-h2, baseline-h2c, unary-grpc | even within the box's noise | |

The cycles at 4,096 don't move with it, so that gap is something else.

## Compression: a body's Huffman codes from its own bytes (2026-11-14)

A review turned down sharing Huffman tables between unrelated bodies, because one
response's coding would then depend on earlier ones, and named our compressor as doing
it. It did: since 6913977, levels 1 to 3 kept each worker's last dynamic tree for the
next body while it fit within 4% of that body's entropy, and a dynamic block's header
carries its tree. A check (one Deflater, level 2): a 50-item list with a private note
appended, then the same list without it. The second body's header codes the bytes found
only in the note.

| Note in the first body | Bytes the second body's header codes, not in it |
|---|---|
| `Q` | Q |
| `PIN 8086` | N P |
| `zebra` | b z |
| `QXJ8vK2pZWmY` | J K Q W X Y Z |

The shorter codes also follow the first body's counts. Over 400 less similar bodies
the tree was kept 8 times and coded nothing absent, so it takes bodies of a kind back to
back, which is what an attacker timing requests, or a proxy's shared upstream
connection, provides. A kept tree now lasts only for the blocks of one body
(`tests/compress/test_gzip.mojo` checks that a body comes out the same whatever came
before it).

The kept tree was worth +9 to +13% on json-comp because json-comp's three bodies (25, 40
and 50 items) share one tree: gcannon gives each connection one of them for its 25
requests, and a worker serving hundreds of connections sees them mixed, every one fitting
the last one's tree. Building a tree for each body costs what keeping one saved, so the
builder was made cheaper, with output byte for byte the same (567 outputs: every input
at every level, small windows, streamed pieces):

| Step (json-comp's 40-item body, M1) | Before | After | How |
|---|---|---|---|
| Codes from lengths, three alphabets | 655 ns | 145 ns | lengths counted once, by the length builder, not again over every symbol |
| Joining the two lightest, 77 steps | 372 ns | 304 ns | both picks chosen from the first two of each queue at once, as selects |
| Code-length symbol counts | 208 ns | ~50 ns | four tallies in turn, so an add doesn't wait on the last |
| Leaf depth counts | 145 ns | 31 ns | counted a run at a time |
| Run-length coding of the lengths | 281 ns | 180 ns | into storage sized beforehand, not appends |
| Whole tree, codes included | 2,850 ns | 1,770 ns | |

The sort of the used symbols (340 ns for 78) and the joining, whose every step reads the
node the step before made, are most of what's left. Per body, json-comp's three in a
mixed order: 6.7 us with the kept tree, 8.3 us now (8.7 before the builder work), and
1,291 bytes against 1,297.

On the box, `1dadf5f` against its parent, two rounds: json-comp -6.5% and -8.0% at
4,096 connections, -7.6% and -9.7% at 16,384, with 283k application instructions a
request where the kept tree had 259k. That's most of the kept tree's gain given back,
as expected.

Some of it has come back since, again with every output byte the same (the 567 cases):

| Change | Per body (M1) |
|---|---|
| The lazy step's search takes only a match longer than the one in hand: a candidate that differs that many bytes in is passed over on one compare | 8.25 to 8.0 us |
| A match's code and its extra bits in one write, with no branch on whether it has any | |
| The block's symbols written with the bit writer's state in locals and no branch on when to flush: eight bytes stored every time, the pointer moved past the whole ones | to 7.5 us |
| The frequency tables cleared by `memset`; the two-codes check stops at the second it finds | |

In all 10% fewer cycles a body on the M1, and on the box 283k to about 269k
instructions a json-comp request. Keeping the match loop's state in locals, with the
tables passed by address to free functions, ran 7% fewer instructions on the M1 and
none fewer on x86-64 (sixteen registers: the values were spilled either way), and no
faster on either, so the loop stays as it reads best.

## What the rivals do in the kernel, and a TLS batch in one send (2026-11-14)

Profiles of our own server had stopped saying why static-h2 trailed fib by 4 to 8%. A
comparison of both servers under the same load did (`bench/httparena/box/diag.sh`: busy
cores, hardware counters, system calls and the size of every send and receive on the
server's cores, for ours and then the rival). On the six profiles we trailed, at
`1dadf5f`, a request cost:

| Profile, connections | Requests/s, ours / rival | App instructions | Kernel instructions | Cycles | Sends a request, size |
|---|---|---|---|---|---|
| echo-ws, 512 | 1.900M / aegon 1.929M | 2,138 / 1,683 | 18.8k / 18.7k | 31.0k / 30.5k | 0.90, 7 B / 0.90, 7 B |
| unary-grpc, 256 | 5.72M / aegon 5.86M | 12.8k / 22.5k | 0.46k / 0.38k | 4.8k / 8.2k | 0.010, 4.0 KB / 0.009, 3.7 KB |
| static-h2, 1,024 | 683k / fib 707k | 36.4k / 76.5k | 9.5k / 7.9k | 86.1k / 82.5k | 0.137, 129 KB / 0.032, 519 KB |
| async, 32,000 | 1.263M / viltrum 1.346M | 7,547 / 5,805 | 19.6k / 20.2k | 46.6k / 43.6k | 0.97, 103 B / 0.99, 118 B |
| baseline, 4,096 | 1.710M / aegon 1.786M | 6,623 / 4,265 | 19.1k / 19.5k | 34.3k / 33.0k | 0.93, 103 B / 0.95, 103 B |
| json-h2c, 4,096 | 2.624M / plod 2.806M | 39.8k / 40.9k | 1.9k / 1.8k | 22.4k / 20.9k | 0.033, 113 KB / 0.033, 113 KB |

What it says, profile by profile:

- **echo-ws, baseline**: the kernel does the same work for both, nine tenths of the
  cycles; the whole gap is our own instructions a request (the io_uring layer is about
  900 of echo-ws's 2,138).
- **unary-grpc**: the load generator's cores are full for both, and ours are half idle.
  What limits the rate is what h2load parses for each response
  (`bench/httparena/box/frames.py` prints a server's frames): aegon's HEADERS carry two
  fields, ours carried five.
- **async**: our code runs at 0.65 instructions a cycle there. With 2,000 connections a
  worker, each is cold when its turn comes: what a request touches there is measured
  next.
- **json-h2c**: fewer instructions than plod and 7% more cycles, with a quarter more
  cache misses and three times the TLB misses, and only at 4,096 connections.
- **static-h2**: fib hands the kernel a whole batch of 32 responses in one send. We sent
  the first 16 KB TLS record on its own and then the rest, and 6% of our cycles were one
  `memcpy` loop in libc.

That last one was the send queue. Over TLS a batch is sealed a record at a time into the
connection's io_uring send queue, and the queue was handed to a send operation when its
first bytes arrived: the first record went alone, and the others queued behind it for a
second send a turn later. That second queue began at one record's size and doubled as
records were added, copying what it held each time. It was also allowed one record past
256 KiB, the largest buffer the pool keeps, so a full queue grew once more, to 512 KiB:
a copy of all of it into storage that then went back to the allocator.

Now a queue becomes a send just before the ring's entries go to the kernel, so everything
a turn of the worker's tasks wrote goes in one; a writer that knows how much is coming
says so (`Transport.expect`), and the queue takes one buffer of that size; and the queue
stays within the pool's largest size. Against `1dadf5f`, two rounds each:

| Profile | Before | After | Change |
|---|---|---|---|
| static-h2, 1,024 connections | 666k, 669k | 802k, 791k | +20.5%, +18.2% |
| static-h2, 256 | 682k, 703k | 862k, 907k | +26.3%, +29.2% |
| static-tls | 555k, 553k | 569k, 569k | +2.5%, +2.9% (the load generator's limit; cycles a request -4.8%, -9.5%) |
| baseline-h2, 1,024 | 12.89M, 13.15M | 12.63M, 12.91M | -2.0%, -1.8% (not saturated: its rate moves more than that between runs) |

static-h2's kernel instructions a request went from 9.6k to 7.6k and its cycles from 88k
to 74k. fib ran 707k in the same hour.

Every send now takes this path, so the profiles it wasn't for were run too (two rounds):
baseline +1.5% and -0.1%, echo-ws -0.2% and -0.3%, pipelined -1.5% and -1.3%, json-h2c
at 1,024 connections -0.1% and -1.9%, json-tls +0.4% and -2.3%, unary-grpc-tls -2.7% and
-1.5% (the last two limited by their load generators). A send costs about 60 more
instructions (its source goes on a list, and is taken off it), of baseline's 6,600 and
echo-ws's 2,100; pipelined's and json-h2c's instructions didn't move.

The gRPC finding is `b6ac68e`: two fields fewer in a reply's HEADERS, unary-grpc +1 to
2.5% and unary-grpc-tls +2.5 to 3.6%.

## JSON: buffers the size of the last response, and short strings (2026-11-14)

Line counts for a json-comp request (`bench/httparena/box/cg_run.sh`) put 53k of its
application instructions in writing the JSON, and two things in it stood out.

A response's body buffer began at 256 bytes for every HTTP/1.1 response and doubled to
the body's size: for a 6 KB body five or six allocations and 8 KB of copying, for
fortunes' 24 KB page seven; the output buffer began at 4 KiB the same way. Buffers came
back to the worker's pool at the size they'd grown to, but the next response asked for
the small size again and took a small one. Now a worker remembers the size of the last
buffered body a handler wrote, the next response's buffer starts there (the pool has one
that size, from the last), and the output buffer is taken at the response's own size.

Strings shorter than eight bytes (most tags and categories) were checked for escapes
and copied a byte at a time. They're now read as two loads that overlap, tested as one
word and stored the way they were read; up to sixteen bytes are copied as two words
rather than through `memcpy`.

Against the commit before, two rounds:

| Profile | Change | Application instructions | Memory |
|---|---|---|---|
| json-comp, 4,096 connections | +4.8%, +7.5% | 267k to 258k | 265 to 155 MiB |
| json-h2c, 4,096 | +1.4%, +2.6% | 40.2k to 37.5k | |
| json-h2c, 1,024 | -0.8%, +0.2% | 39.7k to 36.7k | 320 to 257 MiB |
| json-tls | +1.5%, -0.1% | 43.3k to 38.2k | |
| fortunes | +0.1%, -1.1% | 595k to 583k | 252 to 161 MiB |
| baseline | +2.3%, +0.8% | | |

json-h2c at 1,024 connections ran 7.6% fewer instructions in the same cycles: what
limits it isn't instructions (see the next section). json-tls is limited by its load
generator; its cycles a request fell 2 to 6%.

## HTTP/2: a turn's output, a megabyte at a time (2026-11-15)

json-h2c matched its leader at 1,024 connections and fell behind at 4,096, on fewer
instructions a request. The difference was where its output sat. A worker's turn ran up
to 256 tasks before it went to the kernel, and each task that answered a connection
left an output batch queued until then: at 4,096 connections (256 a worker) with
batches of up to 128 KiB, as much as 32 MiB a turn. The pool keeps 8 MiB of large
buffers, so most of a turn's were allocated and freed, and every one was written cold:
a core's own cache holds 1 MiB.

Two fixes were tried against the same tree, two rounds each:

| | json-h2c, 4,096 | Memory | json-h2c, 1,024 | static-h2, 1,024 |
|---|---|---|---|---|
| The pool keeps 32 MiB | +2.6%, +3.3% | 780 to 992 MiB | +0.5%, +1.1% | +9.8%, -7.9% |
| A turn sends at most 1 MiB | +15.0%, +15.2% | 759 to 384 MiB | +7.7%, +6.1% | +9.3%, +25.1% |

The second is in: the executor stops running tasks once a megabyte is queued for
sending (`IoDriver.turn_bytes`, `TURN_SEND_MAX`), hands the ring's entries to the
kernel, and the buffers that come back are the ones the next tasks write into. Cycles a
request at 4,096 connections went from 22.8k to 19.8k on the same instructions.
baseline-h2c, whose responses are a few bytes, didn't move (+0.5%, -1.1%), and nothing
changes where less than a megabyte is queued in a turn, which is every HTTP/1.1
profile. static-h2's two rounds differ because the profile itself runs at one of two
rates from run to run; both moved the same way.

## JSON: a remembered route's parameters, and integers of up to four digits (2026-11-15)

Two more from the line counts, measured together.

Every json request's path is `/json/:count`. The router remembered which route a path
matched but walked the route's pattern again to record the parameter; a slot now keeps
where up to two parameters were in the path, and the same path again takes them from
there. `Router.endpoint` is also no longer inlined into `Static`'s, where the compiler
copied each of the router's fields out and back around it for every request.

`ByteBuf.append_int` counted a number's digits and wrote them from the end, through a
call. Up to four digits (most counts, prices and lengths) are now written where the
number is asked for, with one division at most; `append_str` and `append_byte` are
inlined too.

Against the tree before both, two rounds:

| Profile | Change | Application instructions |
|---|---|---|
| json-h2c, 1,024 connections | +5.4%, +1.7% | 37.0k to 33.9k |
| json-comp, 4,096 | +1.7%, -0.5% | 258k to 252k |
| async | +0.2%, -0.8% | 7,370 to 7,100 |
| baseline | +0.3%, +0.0% | 6,610 to 6,540 |

Only json-h2c is limited by its own instructions; the others spend theirs in the
compressor, the database's round trip or the kernel, and held their rates.

## The connection's record (2026-11-15)

With thousands of connections a worker comes back to each one cold: its record has left
the cache since its last request. Callgrind's cache model (`CG_CACHE=1`, 2,000
connections, a 1 MiB last level) counted the lines a request brings back: 86 on async
(59 read, 27 written), 36 on baseline, most of them the connection's record and its
I/O source, touched twice a request.

`Conn` had grown in the order its fields were added, 1,048 bytes over 17 lines, with
what every request uses spread across all of them and Bools between Ints (each takes
eight bytes there). It's now laid out by use: the connection and its socket, the
request being read, the handler, the response, the flags together, then the chunked
decoder and what few requests need. `IoSource` likewise. Nothing but the order changed.

| | Before | After |
|---|---|---|
| `Conn` | 1,048 bytes | 968 |
| `IoSource` | 248 bytes | 224 |
| Last-level misses a request, async (model, `Conn` only) | 86 | 81 |
| The same, baseline | 36 | 32 |

On the box the rate didn't change: async -0.7% and -0.2%, baseline -1.8% and +0.1%,
limited-conn +0.0% and -0.2%, echo-ws at 16,384 connections -0.3% and -2.2%, all inside
what two runs of one build differ by. These profiles spend most of their cycles in the
kernel, and four or five fewer misses in our code don't show against that. So this is in
for the 104 bytes a connection and for a record that reads in the order it's used, not
for speed.

A lazier reset of the chunked decoder (only after a chunked body) was tried with it
and left out: it saved a line written per request in the model and nothing on the box,
and a decoder that could carry one request's state into the next is not worth that.

## Copies: the standard `unsafe_memcpy` finishes a byte at a time (2026-11-15)

**Update for Mojo 1.3.** [Patch 0082](../toolchain/NOTES.md#code-generation-on-mojo-130)
moves this change into the standard library. The HTTP buffer now calls
`unsafe_memcpy` for every length. The measurements below used the earlier
implementation.

A trial that didn't pay showed something that did. `Response.header` was given a memo
(a line checked once goes in again unchecked), and the line counts said the remembered
path cost as much as the checked one: 110 of its instructions were the copy of a
26-byte line into the response's fields.

The standard library's `unsafe_memcpy` is written in Mojo, and compiled for x86-64 it
is this: up to 16 bytes, two moves that overlap; past that, 32 bytes a step and then
the rest **one byte at a time**, five instructions each. So 26 bytes are 26 trips round
a loop, every longer copy ends with up to 31 of them, and a literal over 32 bytes
keeps the loop too (`mojo build --emit asm`; the same on ARM64, where 26 bytes cost 122
instructions against 41 through the C library).

`copy_bytes` (`mojo_http/http/buffer.mojo`) does 16 bytes or fewer the standard way,
in place, and gives anything longer to the C library's `memcpy`. The compiler knows
that one by name, so a length fixed at compile time still becomes plain moves (a
40-byte literal: two 32-byte moves that overlap, no call). `ByteBuf.append` uses it,
and with it every response head, field, frame and body; so do the other copies of
unknown length on a request's path (HPACK's table, HTTP/2 file frames, TLS plaintext,
the receive ring, JSON strings, templates, the PostgreSQL and Redis writers, QUIC).

Against the same tree without it, two rounds:

| Profile | Change | Application instructions | Cycles a request |
|---|---|---|---|
| static-h2, 1,024 connections | +7.7%, +9.9% | | -7.1%, -9.1% |
| json-h2c, 1,024 | +2.1%, +3.0% | -3.5%, -1.2% | -2.0%, -3.0% |
| baseline-h2 | +1.6%, +0.4% | | |
| pipelined | +1.3%, +0.3% | -12.8%, -10.9% | -1.3%, -0.4% |
| baseline | +0.4%, -0.0% | -8.0%, -6.9% | -0.4%, +0.0% |
| async | -0.3%, +1.1% | -6.4%, -5.5% | +0.3%, -1.0% |
| fortunes | -0.0%, -1.2% | -7.6%, -6.6% | +0.2%, +1.2% |
| json-comp, 4,096 | +0.2%, +0.1% | -0.8%, -0.8% | |
| json-tls | +0.0%, -0.7% | -3.6%, -4.3% | -1.5%, -2.0% |
| baseline-h2c, 4,096 | -0.2%, -0.1% | -2.6%, -3.0% | -6.2%, -6.2% |

static-h2 copies each 16 KiB DATA frame's bytes, which the C library moves in a few
instructions. Where the rate didn't move the instructions still went: a byte loop is
cheap in cycles (fortunes dropped 40,000 instructions a request and no cycles), and
baseline, async and fortunes are held by the kernel or the database. json-tls and
baseline-h2c are held by their load generators; their cycles a request are the gain.

The memo itself was dropped: with the copy fixed it saved about 170 instructions on a
response that sets one field, on profiles where the kernel takes nine cycles in ten.

## HTTP/1.1: the request parser (2026-11-15)

The parser was the largest single thing in our own code on every HTTP/1.1 profile:
about 1,700 of the 5,400 instructions a baseline request takes in the line counts, for
a request of 58 bytes. Measured alone (`bench/parse_cost.mojo`: three million parses
of one request, instructions from `/usr/bin/time -l` on the M1), each field line cost
about 300. Four things were wrong, none of them in what it checks.

**Its loops kept their counters in memory.** The parser was inlined into the function
that steps a connection, which has more values alive than x86-64 has registers; the
compiler kept the parser's own loop counters on the stack, loading and storing them
for every byte: 13 instructions a byte of a field's name. The scans are now three small
functions that are never inlined (`_run_end`, `_value_end`, `find_head_end`), and the
head's parser is one too: 6 instructions a byte, in registers. It's worth a look
wherever a loop is written inside a very large function (`mojo build --emit asm` shows
`(%rsp)` in the loop).

**The search for the end of the head stopped at every line.** It skipped eight bytes
at a time while they held no LF and then went a byte at a time past each one. It now
tests a word for an LF with another two bytes on, which only the terminator has, so a
line's own ending isn't noticed.

**The target was walked twice**, once to find its end and once to judge its bytes. A
path and query with no escape in it is now judged as it's passed.

**Field names were compared a byte at a time, each byte lowered first.** The six names
that matter to framing are compared a word at a time with the case bit set, which is
exact for the bytes a name or a value can hold (`word_is`; the test tries every token
character in every place). A value is scanned to its CR in words, and `Connection`
with one option (`keep-alive`, which browsers send with every request) no longer
searches the value twice.

Instructions to parse one request, on the M1 (`bench/parse_cost.mojo`):

| Request | Before | After |
|---|---|---|
| `GET /baseline11?a=1&b=2`, `Host` | 1,224 | 747 |
| `POST`, with `Content-Type` and `Content-Length` | 2,415 | 1,453 |
| `GET /pipeline`, `Host` | 977 | 651 |
| `GET /json/50?m=7` with five fields, `Connection: keep-alive` among them | 3,313 | 1,908 |

On the box, against the tree before it, two rounds:

| Profile | Change | Application instructions a request |
|---|---|---|
| pipelined | +3.9%, +1.0% | 2,730 to 2,296 |
| baseline | +0.5%, +0.6% | 6,160 to 5,488 |
| limited-conn | +0.5%, -0.4% | 6,970 to 6,316 |
| async | -1.8%, +0.9% | 6,685 to 6,354 |
| json-comp, 4,096 connections | +0.2%, +1.4% | unchanged (the compressor's) |
| echo-ws, 512 (no request parsed a message) | -0.6%, -0.9% | unchanged |

pipelined, where our own code is most of a request, gained; the profiles the kernel
holds kept their rates within what echo-ws, which this doesn't touch, moved by.
baseline's instructions of our own started this round of work at 6,620 a request
against aegon's 4,270.

### Standings at `620b419`

The same 20 profiles and rivals as at `0c5ee87`, each a back-to-back pair over every
connection count the board scores, two rounds (ours as a percentage of the rival; the
mean over connection counts, then over rounds):

| Profile | Rival | Round 1 | Round 2 | Mean | At `0c5ee87` |
|---|---|---|---|---|---|
| static-h2 | fib | 141.1 | 134.9 | **138.0** | 92.5 |
| async-db | plod | 136.1 | 124.3 | **130.2** | 121.3 |
| static-h3 | fib | 119.8 | 114.7 | **117.3** | 110.6 |
| json-h2c | plod | 114.5 | 116.5 | **115.5** | 87.7 |
| fortunes | dusty | 113.3 | 113.2 | **113.2** | 111.4 |
| baseline-h2c | viltrum | 107.0 | 108.6 | **107.8** | 108.9 |
| baseline-h2 | viltrum | 107.8 | 107.6 | **107.7** | 110.9 |
| json-comp, raw requests | viltrum | 106.1 | 105.5 | **105.8** | 103.5 |
| echo-ws-pipeline | viltrum | 104.7 | 105.0 | **104.9** | 109.5 |
| pipelined | plod | 103.8 | 102.5 | **103.2** | 102.2 |
| json-tls | plod | 101.3 | 101.2 | **101.2** | 99.7 |
| limited-conn | viltrum | 100.5 | 99.4 | 99.9 | 99.2 |
| static-tls | fib | 99.2 | 100.3 | 99.7 | 100.2 |
| unary-grpc-tls | aegon | 98.1 | 100.4 | 99.3 | 97.5 |
| echo-ws-limited | viltrum | 99.3 | 99.1 | 99.2 | 106.7 |
| baseline-h3 | aegon | 100.3 | 97.7 | 99.0 | 99.4 |
| baseline | aegon | 97.7 | 99.5 | 98.6 | 96.4 |
| unary-grpc | aegon | 98.5 | 97.8 | 98.1 | 96.2 |
| echo-ws | aegon | 97.5 | 95.7 | 96.6 | 93.0 |
| async | viltrum | 95.3 | 93.1 | 94.2 | 92.1 |

Eleven ahead, five within 1%, and none more than 6% behind; `0c5ee87` had ten ahead and
its last four between 88 and 93. The three that had been furthest back moved most:
static-h2 (a turn's sends as one, the megabyte a turn, the C library's copy of each
DATA frame), json-h2c (the megabyte a turn, buffers sized from the last response, the
router and the integers) and echo-ws. Round to round the rival's number moves as much
as ours: async-db's two rounds are 12 points apart on a profile the database holds.

What's left behind is all of one kind. baseline, echo-ws, the two gRPC profiles and
async are held by the kernel or by the load generator, where the only thing between
us and the leader is our own instructions a request (baseline 5,490 against aegon's
4,270) and each hundred of them is worth about a tenth of a percent. async is the
furthest: 32,000 connections each waiting 10 ms in a handler, which for us is a task
of its own (a spawn, a frame and a join for every request).

## JSON: plain fields written in place (2026-11-15)

With the parser and the copies out of the way, a JSON response is mostly its writer:
48k of the 62k instructions `/json/50` takes in the line counts, about 960 an item.

The writer goes through a model by compile-time reflection, and each value was a call:
`encode_bytes` for the field's type, `write_string_bytes` for a string. Each call took
the output buffer with it. A `mut` argument that is a small struct isn't passed by
address: its four fields go in as arguments, come back through a block on the stack,
and are read back by the caller, with the callee's registers saved and restored around
it. For a five-letter string or a three-digit number that was most of the cost.

Now a string of 16 bytes or fewer with nothing to escape, an integer and a Bool are
written where they're asked for, and only a compound type (a model, a list, a map) is
a call: one for a model, however many plain fields it has. An integer over four digits
still calls, but a function that is given the address to write at and returns the
length, so nothing of the buffer travels. Digit pairs are stored as one 16-bit move.

Instructions to write the response (`bench/json_cost.mojo`: fifty items, 9 KB, M1):

| | Before | After |
|---|---|---|
| A response | 54,560 | 40,230 |
| An item (nine fields, three or four tags, a nested model) | 1,091 | 805 |
| A key and an integer | 58 | 39 |
| A key and a short string | 97 | 62 |

On the box, against the tree the standings above were taken at, two rounds:

| Profile | Change | Application instructions a request | Cycles a request |
|---|---|---|---|
| json-h2c, 1,024 connections | +6.3%, +8.8% | 32.8k to 27.1k | -5.9%, -8.0% |
| json-h2c, 4,096 | +5.3%, +7.9% | 33.4k to 27.3k | -4.9%, -7.4% |
| json-comp, 4,096 | +4.3%, +2.7% | 253k to 244k | -4.3%, -2.8% |
| async-db | +1.5%, +0.6% | 260k to 255k | -1.5%, -0.7% |
| json-tls | +0.3%, +0.2% | 33.9k to 28.1k | -3.5%, -2.7% |

json-tls is held by its load generator (the server's cores are two thirds busy), so
its gain is in the cycles. With these, json-h2c stands at about 123% of plod and
json-comp at about 109% of viltrum, taking the standings' figures and these changes
together rather than a fresh pair.

Not done: one check for room a field rather than one a value. Without any checks the
response takes 33,700 instructions rather than 40,200, so the most that could be had
is 16%, for a second, unchecked form of every writer.

## Thousands of connections: a task's memory asked for before its turn (2026-11-16)

async was the profile furthest behind at `620b419` (94% of viltrum): 32,000
connections, each waiting 10 ms in its handler. Side by side under the same load
(`perf stat` on the server's cores, application and kernel apart), for one request:

| | Ours | viltrum |
|---|---|---|
| Requests a second | 1,259,545 | 1,365,096 |
| Instructions: ours, the kernel's | 6,305, 18,740 | 5,729, 18,090 |
| Cycles: ours, the kernel's | 8,910, 35,370 | 5,367, 35,470 |
| Cache misses: ours, the kernel's | 98, 202 | 30, 202 |
| The process's own memory | 273 MiB | 27 MiB |

The kernel does the same work for both, to the cycle and to the miss. The whole gap is
in our code, and it isn't instructions (a tenth more) but waiting: 98 misses a request
against 30, and 0.7 instructions a cycle where viltrum's code runs 1.1. A worker with
2,000 connections comes back to each one cold. Its task's record, its frame and
the connection's own record have left the cache since its last turn, and they were
read one after another, each waiting for the last. By function the misses are spread
over everything that touches a connection first: stepping it, beginning its response,
its handler's frame, the wake.

The executor knows which tasks are next: they're in its ready queue. Before it runs
the one in front it now asks for the record of the task eight places back, and for
the one four places back (whose record has arrived by then) its frame and eleven
lines of what it works on, which a task names once (`task_hint`: a connection's
task and its handler's name the connection's record, laid out since `0f477db` with
what a request touches first). The lines arrive together while other tasks run.

Against the tree before it, two rounds:

| Profile | Connections | Change | Cycles a request |
|---|---|---|---|
| async | 32,000 | +6.0%, +6.4% | 46.4k to 43.8k |
| echo-ws | 16,384 | +3.7%, +3.6% | 38.4k to 37.1k |
| echo-ws | 512 | +0.0%, -0.4% | unchanged |
| baseline | 4,096 | -0.1%, +0.2% | unchanged |
| limited-conn | | -0.4%, +0.5% | unchanged |
| json-tls | 4,096 | -0.6%, +1.1% | unchanged |

It pays where a worker has thousands of connections and costs 40 to 100 instructions
a request where it doesn't.

The same was then asked for earlier still: a source's lines a few completions ahead in
the io_uring loop, a task's record as its waiter is collected, and a few entries ahead
in a timer lane. On top of the above, async +1.4% and +0.5% and nothing elsewhere,
which is what two runs of one build differ by. Left out.

### The profiles those two touch, paired again at `b0ef790`

The JSON writer and the executor's fetch came after the standings at `620b419`. The
eight profiles they could move, each against its leader again, two rounds:

| Profile | Rival | Round 1 | Round 2 | Mean | At `620b419` |
|---|---|---|---|---|---|
| json-h2c | plod | 120.9 | 122.4 | **121.7** | 115.5 |
| json-comp, raw requests | viltrum | 111.2 | 110.2 | **110.7** | 105.8 |
| json-tls | plod | 100.8 | 100.4 | **100.6** | 101.2 |
| limited-conn | viltrum | 100.1 | 100.3 | **100.2** | 99.9 |
| echo-ws-limited | viltrum | 99.4 | 99.7 | 99.5 | 99.2 |
| async | viltrum | 98.6 | 98.8 | 98.7 | 94.2 |
| baseline | aegon | 99.0 | 97.8 | 98.4 | 98.6 |
| echo-ws | aegon | 98.3 | 97.7 | 98.0 | 96.6 |

With the twelve not paired again taken from the standings: twelve ahead, four within
1% (static-tls, echo-ws-limited, unary-grpc-tls, baseline-h3), and four between 1 and
2% behind: async, baseline, unary-grpc and echo-ws. Nothing is further back than 2%;
at `0c5ee87`, six days before, the last four were between 7 and 12% behind.

async gained 4.5 points against viltrum where the A/B against ourselves said 6: its
remaining 1.3% is still misses in our own code (a waiting connection's state is
spread over more lines than viltrum's whole process uses for it), and the next step
there is to hold less for each connection, not to fetch it sooner.

## All 27 profiles, and the same code on a second compiler (2026-11-17)

### The seven that had never been paired

HttpArena has 27 profiles. Twenty have been paired against their leaders on this box
since `0c5ee87`; the fixed-rate ones and the three that run behind nginx
(`mojo-http_nginx`) had only single runs from the week before. At `b0ef790`, each
against the best entries seen for it, two rounds.

By rate (ours as a percentage of the rival, the mean over the connection counts):

| Profile | Rival | Round 1 | Round 2 | Mean |
|---|---|---|---|---|
| gateway-h3 | plod | 109.7 | 109.9 | **109.8** |
| gateway-64 | plod | 107.5 | 106.7 | **107.1** |
| production-stack | plod | 102.6 | 102.3 | **101.6** over four (then 101.9, 99.5) |

The fixed-rate profiles aren't ranked on rate. HttpArena scores them
(`scripts/latency_score.py`): half on the server's CPU for a request, a quarter each on
the p99 and the mean latency, every term against the best in the field, times the
share of the offered rate delivered. Scored against the entries run beside ours
(`bench/httparena/box/lat_field.py`), ours as a percentage of the best other score:

| Profile | Field | Round 1 | Round 2 | Mean | Best |
|---|---|---|---|---|---|
| 8gbit | plod | 101.8 | 102.4 | **102.1** | ours |
| latency-500k-8cpu | plod, viltrum | 98.6 | 96.6 | 97.6 | plod |
| latency-10k | plod, ktron | 96.9 | 96.7 | 96.8 | plod |
| latency-1m | httparena-io_uring, plod, ktron, viltrum | 96.5 | 96.6 | 96.5 | httparena-io_uring |

What the scores are made of (round 1, then round 2):

| Profile | Entry | CPU a request | p99 | Mean |
|---|---|---|---|---|
| 8gbit | ours | 30.74, 31.06 us | 107, 112 us | 88.3, 78.1 us |
| | plod | 32.00, 32.06 | 106, 106 | 87.3, 85.4 |
| latency-1m | ours | 11.53, 11.30 | 167, 130 | 76.3, 71.9 |
| | httparena-io_uring | 11.01, 10.92 | 125, 105 | 74.9, 66.1 |
| | plod | 11.18, 10.84 | 414, 360 | 74.3, 69.2 |
| | ktron | 11.33, 10.79 | 419, 285 | 77.8, 74.7 |
| | viltrum | 12.06, 11.64 | 258, 292 | 79.6, 72.1 |
| latency-10k | ours | 19.62, 19.69 | 77, 79 | 65.2, 67.9 |
| | plod | 18.57, 18.70 | 77, 76 | 62.7, 64.0 |
| | ktron | 18.78, 19.18 | 76, 77 | 63.2, 69.5 |

On latency-1m ours is second of the five: it spends 3 to 5% more CPU than the three
cheapest, and its p99 is a third of plod's and ktron's. On latency-500k-8cpu no entry
holds the rate on this box (four cores here, where the board's host adds their SMT
siblings): ours delivered 86.9 and 86.4% of it, plod 87.5 and 87.8%, viltrum 78 and 79%.

production-stack's first two rounds were thrown away. HttpArena's shared `authsvc`
image compiles a placeholder `main.rs` to cache its dependencies and then the real
one; rebuilt from a newer `rust:1-alpine`, cargo took the real source for unchanged
and shipped the placeholder (a 418 KB binary that exits at once), so every entry's
requests failed at the edge. `touch src/main.rs` before the second build, on the box
only, and the rounds above have only 2xx. Its second connection count is the one
that moves: 101.1, 100.5, 97.9 and 97.5% of plod over the four rounds, where the first
held 104.0, 104.2, 105.8 and 101.5%.

### Where that leaves the 27

| | Profiles |
|---|---|
| Ahead (16) | static-h2 138, async-db 130, json-h2c 122, static-h3 117, fortunes 113, json-comp 111, gateway-h3 110, baseline-h2c 108, baseline-h2 108, gateway-64 107, echo-ws-pipeline 105, pipelined 103, production-stack 102, 8gbit 102, json-tls 100.6, limited-conn 100.2 |
| Within 1% (4) | static-tls 99.7, echo-ws-limited 99.5, unary-grpc-tls 99.3, baseline-h3 99.0 |
| 1 to 2% behind (4) | async 98.7, baseline 98.4, unary-grpc 98.1, echo-ws 98.0 |
| 2 to 4% behind (3) | latency-500k-8cpu 97.6, latency-10k 96.8, latency-1m 96.5 |

Twelve of these are from the sweep at `620b419`, eight from the pairs at `b0ef790`
above and seven from this section. Nothing is further back than 3.5%.

### The same code on the patched compiler

The patched compiler is Mojo 1.2 with fixes to the compiler and the standard
library (34 patches then; `docs/ASYNC-ENVELOPE.md` has what they change for the probes).
This tree builds on it unchanged and its tests pass. Whether it is also faster: the
entry at `b0ef790` built by each compiler, back to back, two rounds.

| Profile | Requests a second | Application instructions a request |
|---|---|---|
| async | -1.1%, -0.5% | +2.3%, +2.1% |
| baseline | -0.2%, 0.0% | -0.2%, -0.6% |
| pipelined | -0.3%, +0.1% | 0.0%, +0.6% |
| json-comp, 4,096 connections | +0.4%, 0.0% | -1.3%, -0.6% |
| static-h2, 1,024 | -1.1%, +1.2% | +2.2%, -1.7% |
| json-h2c, 1,024 | -0.9%, +6.0% | +0.5%, -3.6% |

Nothing: the pairs differ by what two runs of one build do (json-h2c's second round
is the stock build's run reading low, 2.66M where its first was 2.81M). The patches
are about what the compiler gets wrong, and this code already stays clear of that.

What the patched compiler allows that the stock one refuses is calling an `async def`
through a value, so a connection's task can await its handler where today it spawns a
task for it (a record, a frame and a join for each request, then a wake to come
back). A first cut of that, HTTP/1.1 only and without the watch for a client that
leaves, against the same tree spawning, both built by the patched compiler:

| Profile | Requests a second | Application instructions a request | Cycles a request |
|---|---|---|---|
| async | **+4.8%, +5.1%** | 6,752 to 6,227; 6,753 to 6,204 | -4.8%, -4.7% |
| async-db | +2.0%, -0.4% | -1.1%, -0.1% | -2.4%, +0.3% |
| fortunes | -3.8%, -0.9% | +6.8%, +2.7% | +5.4%, +1.0% |
| baseline, which has no task | -1.7%, -0.2% | +2.0%, +1.0% | +1.4%, +0.4% |

async is the profile where every request waits in its handler, and there it is worth
5%: from 98.7% of viltrum to about 103.5%. The two database profiles don't gain, and
fortunes loses a little in this cut, which wasn't looked into. The stock compiler
rejects the call even inside a `comptime if` that is false, so this can't be a switch
in one source: it would be a second module for the patched build, chosen by the
include path.

## The fixed-rate profiles: where a quiet server's time goes (2026-11-18)

The three latency profiles are the furthest behind, and for one reason: ours spends 3
to 5% more CPU on a request than the cheapest entries. At 10,000 requests a second over
1,024 connections a worker handles one request and goes back to sleep, 600 times a
second, so nothing that pays under load (batches, fetching ahead) applies.

The cores' counters are no use at that rate: other things run on them. The container's
own are (`bench/httparena/box/lowrate.sh`: `perf stat` on its cgroup, application and
kernel apart, and its system calls by `bpftrace`; `perf` there triples the cgroup's CPU
time while it's attached, so the run's own figure stays the one to compare). For one
request:

| | Ours | plod | httparena-io_uring |
|---|---|---|---|
| **latency-10k** | | | |
| Instructions: ours, the kernel's | 8,250, 27,200 | 7,150, 27,600 | 4,130, 27,100 |
| Cycles: ours, the kernel's | 9,160, 56,600 | 6,540, 57,900 | 8,870, 55,700 |
| Cache misses in our code | 138 | 113 | 89 |
| `io_uring_enter` calls, context switches | 1.99, 0.97 | 1.99, 0.97 | 1.98, 0.96 |
| **latency-1m** | | | |
| Instructions: ours, the kernel's | 5,840, 19,800 | 5,050, 19,800 | 3,130, 19,700 |
| Cycles: ours, the kernel's | 2,530, 35,200 | 2,000, 34,700 | 1,810, 34,700 |
| Calls, switches | 0.76, 0.04 | 0.75, 0.04 | 0.72, 0.04 |

Three things in it. The kernel does the same for everyone, to within 2%, and it is 86%
of the cost at the low rate: every entry makes two calls a request (one to submit the
response, one to sleep) and takes one context switch. The whole difference between
entries is their own code: 2,600 cycles a request more than plod's at 10,000 a second,
which is the 5%. And everything runs cold. After a sleep our code gets 0.9 instructions
out of a cycle where under load it gets 2.3, and the kernel's gets 0.5, so the cost
follows how much distinct code and memory a request touches, not any loop.

By function (`lowprof.sh`: where the cycles, instructions and misses fall; shares
only, since sampling at this rate slows the run threefold) nothing stands out except
by that measure: applying the completion that woke the worker is 11% of our cycles
for 2.7% of our instructions (the first touch of the connection's records), the
router's remembered-route tables 5% for 2.9%, the read 4% for 1.1%.

Exact counts, by callgrind on the same request at one a wake-up (the epoll path, since
valgrind refuses io_uring): 5,370 instructions. Parsing the head 1,060, the handler 920
(two `query_int` at 210 each, a response field 210), finding the route 520, and about
500 for buffers: each request borrowed an input buffer and three for its response
from the worker's pool (130 of the handler's 920 are that, at its first use of the
response) and gave four back when the connection went idle again (280), each a list
operation with its bounds and size checks.

### One call a sleep

Every entry measured makes two `io_uring_enter` calls for a request at the low rate:
one hands the kernel the response's send, the next puts the worker to sleep. The
second can do the first's work too (it takes entries to submit), except that the
send's own completion, posted as the kernel takes it, would end the sleep before it
began.

So a worker with nothing left to run now keeps its entries for the call that puts it
to sleep, and asks that call for one completion more than its sends will post. That
count has to be exact, so those sends are asked not to wait for room in the socket's
buffer (`MSG_DONTWAIT`): the kernel then ends each inside the call, sent whole, in part
or not at all, and one that didn't go whole is finished by a send that waits, as all
of them were before. Only small sends, only when the worker is about to sleep, and
not one a shutdown is waiting behind (its FIN goes when the completion is applied,
which is now after the sleep: the first cut delayed the end of a stream by 0.1 s, and
`ws_check.py` has a check for that now). If a send ever outlived the call that
submitted it, which no kernel should allow, the worker would see it on waking and
stop using them.

In the Linux VM, a request a wake-up, counted by strace: 2.00 calls a request before,
1.00 after. On the box against the tree before it, two rounds (the box's first round
ran slow for both builds):

| Profile | CPU a request | p99 |
|---|---|---|
| latency-10k | 23.61 to 22.71 us (-3.8%), 19.69 to 19.20 (-2.5%) | 95 to 101, 78 to 79 us |
| latency-1m | 13.10 to 12.88 (-1.7%), 11.51 to 11.36 (-1.3%) | 329 to 434, 116 to 121 |
| 8gbit | 34.87 to 34.23 (-1.8%), 30.55 to 30.18 (-1.2%) | 146 to 135, 115 to 104 |
| latency-500k-8cpu | 10.93 to 10.88 (-0.5%), 9.36 to 9.22 (-1.5%); rate +0.4%, +1.6% | |
| baseline, by rate | -0.5%, +0.6% | |
| async, by rate | (the old build's first run read 23% low), -0.7% | |

Nothing at full load, where a worker never sleeps and the path is the old one.

### Buffers kept by waiting connections: instructions that bought nothing

The 500 instructions a request spent borrowing and returning buffers looked like the
next thing to take. First cut: the first 256 waiting connections on a worker kept
their four buffers, and their next request borrowed nothing. Against the tree before
it, two rounds:

| Profile | Application instructions a request | Cycles a request | Rate, or CPU a request |
|---|---|---|---|
| baseline | 5,608 to 5,070; 5,713 to 5,146 (-10%) | -0.6%, 0.0% | +0.5%, -0.2% |
| limited-conn | 6,380 to 5,873; 6,338 to 5,919 (-7%) | -0.8%, +1.6% | +0.7%, -0.9% |
| latency-10k | | | CPU +0.4%, +1.5% |
| latency-1m | | | CPU -1.2%, -0.7% |

A tenth fewer instructions and not a cycle saved, for 22 MiB more at 4,096
connections. The pool hands out the buffer it was last given, still in the cache from
the request before; a connection's own buffers were last touched when that connection
last had a request, 100 ms earlier on the latency profiles. The misses cost what the
instructions had.

So the buffers go back to the pool as before, but the three a response uses (its
fields, its body, the output) go and come as one set, last in first out
(`BufPool.give_set`, `take_set`): one push and one pop where there were three of each
through the size lists, the same warm memory, and nothing held by a waiting
connection. The input buffer still goes singly, so a request waiting in its handler
holds only that.

### The kernel's side at the low rate

`kprof.sh` (the kernel's cycles on the server's cores, by task and symbol) for ours
and plod at latency-10k: no symbol has over 1.5% of them, and the two lists are the
same list: TCP, the scheduler's bookkeeping around each sleep, connection tracking
for the container's network, AppArmor's hook on each send. 43% of the kernel's cycles
there are the idle task's, which no container is charged for. There is no hot spot to
remove; what an entry controls is how often it calls in.

### Two fetches ahead that fetched nothing

Applying the completion that wakes a quiet worker is 11% of its cycles for 3% of its
instructions: the first touch of the connection's records, one after another. Two
ways of asking for that memory before it's needed were written: a woken task's frame
and connection asked for at its wake when the ready queue is short (the executor's
look-ahead only works on a queue), and a source's own lines, its reader's record and
the connection asked for as soon as its completion is seen. The final tree with both
against the same tree without, two rounds: latency-1m CPU a request -0.1%, -0.2%;
async +0.3%, 0.0% by rate; baseline +1.0%, -4.4% (baseline's runs that hour were 4%
apart for either build). Nothing to keep them for, so they aren't in.

### One timer entry a task

Every wait with a deadline pushed an entry onto the worker's timer queue, which for a
connection waiting on its next request is one a request, and an entry whose wait
ended early stayed in the queue until it reached the front. A task now keeps one
entry (`Executor.arm_timer`): a later wait whose deadline is no earlier uses the one
already queued, and when that comes due the executor looks at the deadline of the
wait the task is in and puts the entry back for it. A connection's read timeout
costs a queue entry once in a timeout's length, not once a request.

Against the tree before it, two rounds:

| Profile | Application instructions a request | Rate, or CPU a request |
|---|---|---|
| baseline | 5,169 to 4,965 (-3.9%), 5,128 to 5,009 (-2.3%) | +1.3%, -0.5% |
| echo-ws | -0.5%, -0.4% | -0.7%, -0.3% |
| latency-10k | | CPU +0.1%, -0.3% |
| latency-1m | | CPU -0.2%, -0.3% |

### A far deadline is the ring's entry, not the sleep's

A worker asleep in its ring gave the call its next deadline as a timeout, and the
kernel set a timer for it and took it down again around every sleep, though the
deadline was a connection's read timeout, seconds off, and all but never came. A
deadline more than a second away is now a timeout entry in the ring itself
(`IoDriver._tick`), submitted once and left until it completes, and the sleep has no
timeout of its own; the executor no longer reads the clock before such a sleep
either. Sends submitted with a sleep (above) are bounded the same way, by an entry
at most a second ahead. In the Linux VM, by strace: still one `io_uring_enter` a
request, and one timeout entry a second.

| Profile | CPU a request, or rate |
|---|---|
| latency-10k | 22.53 to 22.28 us (-1.1%), 22.57 to 22.28 (-1.3%) |
| latency-1m | -0.3%, +0.5% |
| baseline, by rate | -0.9%, +0.3% |

### A nearly idle server's workers share two cores

latency-10k was 3% behind for the CPU a request costs, and everything above took that
down a percent at a time. The profile's own description says what it measures: "what
it costs while nearly idle... poll loops, timers, wakeups". Sixteen workers each on
its own CPU is the arrangement for load, and for 10,000 requests a second it is the
dearest there is: every request wakes a different core, 600 times a second each, and
that core runs the kernel's way out of idle and then the whole request on caches gone
cold in the 1.6 ms since its last one (above: our code gets 0.9 instructions from a
cycle there, 2.3 under load).

What it would cost otherwise, measured first with nothing changed in the server: the
same build started with fewer workers, and the sixteen-worker build with its threads
confined to a few CPUs by `taskset` once the run was under way
(`bench/httparena/box/packrun.sh`). latency-10k, the second and third runs of each:

| Arrangement | CPU a request | Mean latency | p99 | p99.9 |
|---|---|---|---|---|
| 16 workers, each on its own CPU | 18.55 us | 74.2, 71.5 us | 78, 77 us | 3,679, 1,950 us |
| 16 workers, all on one CPU | 16.18 | 60.3, 63.1 | 85, 83 | 104, 198 |
| 16 workers, all on two CPUs | 15.60 | 57.2, 58.0 | 73, 73 | 90, 100 |
| 16 workers, all on four CPUs | 16.06 | 59.1, 62.5 | 73, 73 | 92, 117 |
| 4 workers | 15.80 | | 74 | 93 |
| 2 workers | 15.23 | | 73 | 104 |
| 1 worker | 14.84 | | 74 | 97 |

A sixth less CPU, a fifth off the mean, and the tail gone: the 2 ms at p99.9 is a core
coming out of its deeper idle state (the box's C2: 0.8 ms to leave), which a core
woken every 200 us never enters. Two CPUs beat one because a worker that wakes while
another is running has somewhere to go; four are already colder.

Fewer workers can't be the answer, since the same 1,024 connections carry a million
requests a second in latency-1m and nothing at accept time tells the two apart. Moving
connections between workers would work and is a large change. Where the workers'
threads run is neither: `runtime/share.mojo`. While the process uses under two fifths
of a CPU its pinned workers are all allowed the first two of their CPUs and no others;
their connections, rings and tasks stay where they are. Each goes back to its own CPU
the moment a worker wakes to find eight tasks to run (it has been kept waiting, or a
burst has come), or a look at the process's CPU time, every 10 ms while sharing, finds
over two thirds of a CPU in use. Sharing again takes half a second of quiet, and
longer each time the quiet doesn't last. `ServerConfig.share_idle_core` turns it off.

### What reading the clock costs after a sleep

By function, the profile of a quiet worker had 4% of its cycles in the C library's
`clock_gettime` path for under 1% of its instructions. Measured alone
(`bench/tools/clock_after_sleep.c`, on a core of the box): reading the monotonic
clock straight after a 1.6 ms sleep takes 230 ns at the median, the same reading
straight after it 30 ns, and after a 0.1 ms sleep 30 ns again. The kernel keeps what
the reading needs on a page it rewrites at every tick (1 ms here) from the core that
keeps time, so a core that sleeps longer than a tick finds it gone and fetches it
from across the machine. The executor read the clock twice a turn; the ring timeout
above took one away.

The other is now read from the processor's counter (`WorkerClock`,
`platform/clock.mojo`): where the kernel itself keeps time by that counter (x86-64
Linux with the TSC as its clock source), an executor reads the system's clock once a
second, takes the rate from that reading and the one before, and between them reads
only the counter. A reading interrupted part-way is not measured from, a rate that
isn't the last one's (to 500 parts in a million, the most a clock is steered by) is
measured again, and three of those turn it off. Everywhere else, and for the first
tenth of a second, it reads the system's clock as before.

In the server it is worth less than the probe promised. Against the tree before it,
every worker on its own CPU, two rounds: latency-10k CPU a request 18.74 to 18.70 us
and 18.64 to 18.52 (-0.2%, -0.6%), latency-1m 11.14 to 11.13 and 11.21 to 11.16
(-0.1%, -0.4%): a fifth of what 230 ns a wake would be. Why the reading costs a
worker less than it cost the probe wasn't looked into.

The server doing it itself, against the tree before (which also lacks the clock and
the literal fields below), two rounds:

| Profile | CPU a request | p99 | Rate |
|---|---|---|---|
| latency-10k | 18.65 to 16.11 us (-13.6%), 18.68 to 16.39 (-12.3%) | 78 to 74, 78 to 75 us | |
| latency-1m | 11.32 to 11.05 (-2.4%), 11.06 to 11.02 (-0.4%) | 124 to 122, 119 to 124 | |
| latency-500k-8cpu | 9.23 to 9.25 | | -0.1% |
| baseline | application instructions 5,203 to 4,816 | | +3.6% |

A run's median fell from 62 to 51 us. Its mean and p99.9 fell less than the confined
runs' above, because that first cut started every run spread: the load generator
closing the last run's 1,024 connections at once is a crowd, and the half second of
quiet was then counted from the next run's first request. Quiet is now counted by the
clock, the silence between runs included, with one look inside the new traffic before
the workers share (a look that ends a silence can't tell a trickle from the start of
a flood). Against the first cut, runs after the first of each three: mean 58.0 to 61.7
us where it had 57.3 to 70.2, p99.9 94 to 360 us where it had 101 to 6,902, the same
CPU.

What sharing costs is the moment it has to stop. Thread masks sampled through the
runs (`bench/httparena/box/masks.sh`) show a latency-10k run sharing from about 0.1 s
after its first request to its end, and a latency-1m run never sharing: after the
silence between runs the first look can't decide and the next finds the load. Twice
in three 20 s runs something does spread a sharing server for half a second: the box
holds every core up for about 30 ms now and then, under any entry (plod's and ktron's
worst latency there is 29 to 34 ms too, their p99.99 8 to 16 ms), and the load
generator's catching up afterwards is a burst. For a server that really is sharing
when a flood arrives, a trickle of 2,000 requests a second was kept up between
latency-1m's runs: its workers were on two CPUs when each run's million a second
began and on their own within the sampler's 20 ms, and those runs' mean latency was
86 to 90 us where the same trickle and flood at a server that never shares gave 81 to
84, with p99.9 2.7 to 3.4 ms for 1.9 to 2.5. That is the price, once, of a flood
after quiet.

Sharing at a high rate is no use at all. latency-1m with the sixteen workers
confined to fourteen CPUs spent 3.5% less CPU a request and had a p99 of 1 ms where
it has 125 us; on thirteen, 3 ms; on twelve, 29 ms. HttpArena's score takes several
times more for the p99 than it gives for the CPU, and so would anyone.

### A field written out in the program is checked once

`res.header("Content-Type", "text/plain")` cost about 410 instructions of a request's
5,400 (callgrind): 130 of them borrowing the response's buffers, which any first
touch of the response pays, and 280 checking that the name is a token, that the value
has no byte that may not be sent, and that neither is a field the server owns, with
the same answer every time. A name and value that are both literals now take an
overload of their own (a literal picks it by itself). Their bytes can't change, so
each worker judges such a pair once and knows it again by where the bytes are; a pair
it refuses is judged, and refused, every time. With the clock's change, in the tree
measured above: latency-1m's application instructions 5,696 to 5,459 a request,
baseline's 5,203 to 4,816.

### The three fixed-rate profiles against their leaders again

At the tree with all of the above (`stage-share2` on the box), two rounds, scored as
HttpArena scores them:

| Profile | Ours | Leader | Ours of the best other |
|---|---|---|---|
| latency-10k | 100.0, 100.0 | plod 92.2, 92.6 (ktron 91.0, 92.2) | **108.5%, 108.0%** (was 96.8%) |
| latency-1m | 96.8, 96.4 | httparena-io_uring 99.1, 98.9 (ktron 97.3, 95.5; plod 93.8, 94.4) | 97.7%, 97.5% (was 96.5%) |
| latency-500k-8cpu | 86.2, 88.5 | plod 93.9, 92.2 | 91.8%, 96.0% (was 97.6%) |

| Profile | Entry | CPU a request | p99 | Mean |
|---|---|---|---|---|
| latency-10k | ours | 16.02, 16.01 us | 74, 73 us | 62.0, 61.0 us |
| | plod | 18.59, 18.61 | 76, 77 | 66.5, 62.3 |
| | ktron | 18.89, 18.68 | 78, 76 | 69.3, 63.8 |
| latency-1m | ours | 10.99, 11.11 | 127, 127 | 76.0, 74.0 |
| | httparena-io_uring | 10.93, 10.95 | 118, 106 | 64.8, 66.6 |
| | ktron | 10.73, 10.70 | 205, 323 | 69.2, 69.4 |
| | plod | 10.88, 10.97 | 379, 319 | 72.9, 69.2 |
| latency-500k-8cpu | ours | 9.20, 9.24 | | rate 432,884, 431,161 |
| | plod | 8.94, 9.10 | | rate 446,135, 438,031 |

And the tree as committed (the two attempts below taken out of it, and the two
fetches above), which HttpArena's validation passes (122 of 122), two rounds again:

| Profile | Ours | Leader | Ours of the leader |
|---|---|---|---|
| latency-10k | 99.2, 100.0 | plod 93.8, 92.5 | **105.8%, 108.1%** |
| latency-1m | 97.5, 96.7 | httparena-io_uring 100.0, 100.0 | 97.5%, 96.7% |
| latency-500k-8cpu | 89.6, 90.4 | plod 92.0, 92.4 | 97.3%, 97.9% |

latency-10k has gone from 3% behind to 6 to 8% ahead. At latency-1m the CPU is within
1 to 2.5% of httparena-io_uring's, and what is left is the mean latency: a heavier tail (our
p99.9 3 to 7 ms in these runs, its 1.5 to 2.4), with runs of ours that match it (mean
66 us, p99.9 1.4 ms) and runs that don't. latency-500k-8cpu is a saturated four cores
on this box, where plod delivers 1.5 to 3.5% more.

What the entries' own counters say of those two (`lowrate.sh`, a request):

| | Ours | plod | httparena-io_uring |
|---|---|---|---|
| **latency-1m** | | | |
| Instructions: the entry's, the kernel's | 5,203, 20,149 | 5,182, 20,292 | 3,116, 20,335 |
| Cycles: the entry's, the kernel's | 2,540, 34,242 | 2,108, 34,377 | 1,933, 34,188 |
| Cache misses in the entry's code | 37.0 | 13.8 | 47.6 |
| `io_uring_enter` calls | 0.68 | 0.99 | 0.97 |
| **latency-500k-8cpu** | | | |
| Instructions: the entry's, the kernel's | 4,991, 17,543 | 4,291, 16,310 | |
| Cycles: the entry's, the kernel's | 1,398, 29,380 | 1,431, 28,648 | |
| Cache misses: the entry's code, the kernel's | 33.1, 188.5 | 22.9, 160.5 | |

At a million a second the kernel does the same for all three, we call it least, and
our code runs the same instructions as plod's in a fifth more cycles: 37 cache misses
a request to its 14, the connection's records again (eleven lines of the connection's
own, the socket's source, the task's record and frame). At saturation our code is no
dearer than plod's and the kernel is, by 730 cycles a request, with the same
instructions on the cores (18,931 to 18,830 by symbol, `kinstr.sh`) and 17 more cache
misses. By symbol those are the send's first touches of the socket
(`tcp_sendmsg_locked`, `tcp_current_mss`, the security hook) and the count kept on
the socket's file for every send (`fget` and `fput`: 3.6 misses a request to plod's
0.7).

Two things were tried against the saturated profile, and neither paid.

A sleep's call asks for a completion more than its sends post, and the kernel takes
that count as how many arrivals it may hand over in one go (20 unless asked for
more), so a busy worker's turns could be growing past what its cache holds. With at
most 16 sends riding on a sleep's call, latency-500k-8cpu was 0.7% slower in both
rounds, baseline +1.9% and -0.3%, and the turns it was meant to shorten were 33
requests long without it, not hundreds.

The ring's file table, which both leaders use: a table of slots registered with the
worker's ring, a slot for each connection, its receives and sends naming the slot
instead of the fd, so that the kernel takes no count on the socket's file for each
operation. One round against the tree before it: baseline -2.7% (cycles a request
+2.9%), latency-500k-8cpu -1.1%, limited-conn -0.4% with 3.2% more application
instructions (a registration and its undoing for every connection). On this kernel
(7.0) a registered file is a node of the table with a count of its own, taken and
dropped for each operation as the file's was, and one more line of memory to fetch
than the file. Both are out again.

And for the latency at a million a second, the kernel's side was traced for ours and
httparena-io_uring (`resid.sh`, `pieces.sh`: bpftrace on the socket's wake-up, read
and send, and on each `io_uring_enter`; the tracing slows both alike). A request
waits 17 us from arriving to being read in ours and 13 in theirs, then 19 us from
read to reply for 13. The two servers' turns are the same shape (61% of ours and 63%
of theirs take one request, and both send before they read), and what differs is the
time between two calls: 3.3 us in ours, 2.2 in theirs. They make 0.97 calls a request
to our 0.66 (a quarter of theirs neither send nor read anything), so a request's share
of that time is the same in both, 2.1 to 2.2 us, and so are the page faults (none),
interrupts and preemptions that land in it (`faults.sh`). Ours comes in longer
stretches between calls, and a request that arrives during one waits for its end; how
much of the 10 us that explains, and what the rest is, isn't settled.

### Where that leaves the 27 (2026-11-18)

The nine rate profiles that were within 2% either way, against their leaders again
at the committed tree, two rounds (requests a second; three connection counts for
echo-ws, two for echo-ws-limited and the gRPC pair):

| Profile | Leader | Ours of the leader | At `b0ef790` |
|---|---|---|---|
| async | viltrum | **100.6%, 100.4%** | 98.7 |
| static-tls | fib | 99.8%, 102.3% | 99.7 |
| unary-grpc-tls | aegon | 99.8, 99.6; 100.5, 99.7 | 99.3 |
| limited-conn | viltrum | 98.6%, 98.6% | 100.2 |
| echo-ws-limited | viltrum | 98.8, 98.3; 98.9, 98.5 | 99.5 |
| baseline-h3 | aegon | 99.2%, 97.7% | 99.0 |
| echo-ws | aegon | 97.4, 99.3, 96.3; 98.7, 96.9, 97.7 | 98.0 |
| baseline | aegon | 97.3%, 97.9% | 98.4 |
| unary-grpc | aegon | 98.6, 95.4; 98.0, 96.9 | 98.1 |

Several read a point lower than they did two days ago, and that is the hour, not the
code. The box has a slow stretch and a fast one (baseline runs at 1.45M requests a
second in one and 1.75M in the other, for every entry), the earlier pairs were taken
in the slow one and these in the fast one, and the leaders gain a little more from it.
The tree before this section's changes against the committed one, in the same hour,
two rounds: limited-conn -0.2%, +0.1%; echo-ws-limited -0.2%, +0.4%; unary-grpc
-0.7%, +0.6%; baseline -1.9%, +2.2%, on 10% fewer application instructions a request
for baseline and limited-conn. A tenth of our own instructions is worth nothing where
every core is full: there the kernel's work is nine tenths of a request and what
differs between entries is how it is asked for.

With the fixed-rate profiles above and the fifteen not run again:

| | Profiles |
|---|---|
| Ahead (18) | static-h2 138, async-db 130, json-h2c 122, static-h3 117, fortunes 113, json-comp 111, gateway-h3 110, baseline-h2c 108, baseline-h2 108, **latency-10k 107**, gateway-64 107, echo-ws-pipeline 105, pipelined 103, production-stack 102, 8gbit 102, static-tls 101, json-tls 100.6, **async 100.5** |
| Within 1% (1) | unary-grpc-tls 99.9 |
| 1 to 2% behind (3) | limited-conn 98.6, echo-ws-limited 98.6, baseline-h3 98.5 |
| 2 to 3% behind (5) | echo-ws 97.7, baseline 97.6, latency-500k-8cpu 97.6, unary-grpc 97.2, latency-1m 97.1 |

Two more are ahead than were, latency-10k by the most any profile moved in a day, and
nothing is further back than 3%. What is left is all of one kind: the kernel's share
of a request at saturation, and the mean latency at a million a second.

## A request's own cycles: structs copied whole (2026-11-18, evening)

### What latency-1m's last three points are made of

HttpArena scores a fixed-rate profile half on CPU a request, a quarter on p99 and a
quarter on mean latency, each against the field's best. From the pairs above (ours at
97.1% of httparena-io_uring): CPU, 11.16 to 11.20 us against 10.89 to 10.93, is 1.2
points; the mean, 71 to 74 us against 62 to 65, about 1.2 (that term falls with the
logarithm); p99, 127 to 155 us against 106 to 126, about 0.4.

The runs' own percentiles (`latdist.py` over the logs, an entry's two better runs of
three):

| | p50 | p75 | p90 | p99 | p99.9 |
|---|---|---|---|---|---|
| ours | 59 to 61 us | 71 to 73 | 83 to 89 | 127 to 155 | 1.9 to 6.9 ms |
| httparena-io_uring | 55 to 58 | 65 to 70 | 75 to 85 | 106 to 150 | 1.4 to 4.4 ms |

The whole distribution sits about 3 us higher, with a tail a little heavier. A worker
at this rate is busy seven tenths of the time, so a request waits for the ones before
it, and 2.4% more CPU a request is about 1.5 us more of that wait: the latency follows
the CPU. And the kernel's cycles are the same for all three entries (34.2k a request),
so the CPU gap is our own code's: 2,540 cycles a request against httparena-io_uring's
1,933 and plod's 2,108. Against plod that is the same instructions (5,203 and 5,182),
37 cache misses to 14 and 432 cycles more: about 19 cycles a miss. Against
httparena-io_uring it is 2,087 more instructions (it misses 48 times).

One more thing in those logs. An entry's first run of three is unlike its others for
most of them: ours has a mean of 128 to 172 us and a p99.9 of 24 to 35 ms in every
pair, as it had before this month's work; plod's and ktron's first runs are worse than
that; httparena-io_uring's is like its second and third. HttpArena scores the best run
of three, so it costs nothing there. What it was is below ("A server's first thousand
connections").

### Where they go

Exact counts, where valgrind can run (`cg_run.sh`: one worker, the epoll path, GET and
POST by turns): 4,082 instructions a request. The parser 970, the handler's two query
integers 440, the connection's step 365, the buffers' round trip to the pool 205, the
router 190, the assembled head 171, **the response hook 165**, `Static` 112. With
2,000 connections and a 1 MiB last-level cache (`CG_CACHE=1`), a request brings back
22 lines of memory: 11 of the connection's record, 3.6 of its socket's source, 2.6 of
its task's record, 1.4 of the task's frame and 2 off the heap.

On the real path (`iprof.sh` and the like at a million a second; the counter's
interrupt lands late on this processor, so shares by function are rough): the ring's
driver about 760 instructions a request and the worker's loop about 440, which
valgrind doesn't see; the misses spread over the loop (the task), the connection's
step, the ring's reap (a completion's operation, its source, its task: each found
through the one before) and whatever first reads the request's head.

### A struct copied whole

The response hook's 165 instructions were for a method of five lines. Compiled
(`mojo build --emit asm`), it loaded all thirty fields of the entry's app, router and
all, called what it had to, and stored all thirty back, on every request.

Two things in the stock compiler do this.

- **A struct handed to a call for changing (`mut self`, a `mut` argument) goes one
  field at a time, and comes back the same way**, when the call isn't inlined and the
  struct isn't generic. An inline array goes one element at a time. A TLS direction's
  keys, with a 12-byte IV and a 32-byte key as arrays, were some fifty arguments in
  and fifty back for every record sealed or opened; a request's head, fifteen each
  way for every request parsed; the router, seventeen.
- **A method that changes its own struct, reached through a pointer, with a write
  inlined into it through an address the compiler can't tell from the struct's**, has
  every field of the struct loaded before and stored back after. `Static.on_response`
  drops its reference to a cached file's block, a count at an address that came out
  of a call.

`bench/tools/copy_runs.awk` finds both in the assembly: functions with a long
unbroken run of plain moves between memory and registers. What it found on the paths
that matter, and what was done:

| Where | Was | Now | How |
|---|---|---|---|
| The response hook (every request of an app with `Static`) | 147 instructions | 22 | `shared_release` never inlined |
| `RecordKeys.seal`, `open` (every TLS record) | 317, 218 | 214, 108 | the IV as two numbers, the key in memory of its own |
| `TlsTransport.send`, `recv` | 743, 1,429 | 400, 1,117 | the same |
| The head's parser (every HTTP/1.1 request) | 766 | 627 | a connection's head parsed through its address |
| `Router.endpoint` (every routed request) | 706 | 511 | the router's tables in memory of their own; the router is two words |

(Static counts of the compiled functions; a request runs part of each.) Still as they
were, off the measured paths: `HpackEncoder.field` (a response's block is usually the
last one's again), `h3_turn`, `QuicConn.on_datagram`, `Deflater._flush`.

The nonce a record is sealed with is now two stores of the IV with the sequence
number in its last eight bytes, where it was twenty single bytes. Getting there showed
a hole in the tests: a first version took a local's address as its last use, the
compiler dropped the local, and both ends of a seal-then-open test computed the same
garbage and agreed. `tests/tls/test_record.mojo` now seals a record the way RFC 8446
5.3 spells it, with the key and IV from the traffic secret and a nonce worked out a
byte at a time, and expects `seal` to write those bytes.

### A WebSocket's memory

Following the allocator (`bench/tools/alloc_census.c`, live mode) for a held WebSocket
connection found a 65,536-byte buffer for each: its input. A request an async handler
will read from is given 32 KiB of room behind its head before the handler starts, so
that no later read moves the head the handler's views point into, and a buffer with a
head in it that must hold 32 KiB more doubles to 64. A request body needs that room.
A WebSocket never reads more than a page at once, behind at most a frame's header not
yet decoded, so it now gets a page and 64 bytes (an 8 KiB buffer), and its reads are
held to the room there is. Its four own buffers (a page for messages, 128 bytes each
for a ping and a close reason, 32 for the subprotocol) start from nothing.

| A held WebSocket connection | Asked of the allocator | Resident (`conn_memory.py`) |
|---|---|---|
| Before | about 80.7 KB (the next row and the 4.3 KB it removed) | 16.9 KiB |
| Its own buffers from nothing | 76.4 KB | 12.9 KiB |
| And a page of input room | 15.9 KB | 12.5 KiB |

Most of the 64 KiB was never touched, so little of it was resident on a fresh server;
what was asked for is what a server that has churned through connections ends up
holding. The echo-ws container's peak at 16,384 connections went from 515 and 532 MiB
to 492 and 472.

The first step, two rounds in alternate order: echo-ws at 16,384 connections +1.7%
and +2.3%; at 512 and 4,096 connections, and echo-ws-limited and echo-ws-pipeline,
within what the order of the two runs moves them (+-2%, which a first round run
old-then-new had shown as +2% across the board: `ab.sh` and `standings.sh` now
alternate).

### A receive queue read in part

`uring_recv` made a new list whenever a read took some of a connection's queued
buffers and left others. They move down in the list they are in. Not on any measured
path (a small request drains its queue); found by an outside reading of the code.

### The ring by its place in its thread's table: measured, left out

Both leaders enter their ring by its registered place in the thread's table of rings
(`IORING_REGISTER_RING_FDS`), which spares the kernel a lookup of the descriptor and
a count on its file at every call. Written (with the unregistering a dropped ring
needs, or a thread's sixteen places run out), and measured with the TLS change above,
two rounds: latency-1m +0.4% and -0.9% CPU a request, latency-10k +4.8% and +0.4%.
Nothing to see at a million a second and nothing good at ten thousand, for forty
lines; not committed.

### The day against the morning

This morning's tree (`a33af81`) against this section's (`bf15a67`), two rounds, the
order reversed in the second:

| Profile | Round 1 | Round 2 | The entry's own instructions a request |
|---|---|---|---|
| pipelined | +4.4% | +2.9% | 2,059 to 1,764; 2,039 to 1,770 |
| baseline | -0.2% | -0.4% | 4,835 to 4,643; 4,950 to 4,662 |
| echo-ws (512, 4,096, 16,384 connections) | +0.8%, -0.2%, -1.3% | 0.0%, +0.2%, +0.1% | |
| latency-10k, CPU a request | 17.91 to 17.33 us (-3.2%) | 17.72 to 17.21 (-2.9%) | |
| latency-1m, CPU a request | 12.47 to 12.37 us (-0.8%) | 12.44 to 12.48 (+0.3%) | 5,326 to 5,038; 5,340 to 5,050 |

(The box ran a ninth slower today than yesterday, 52 thousand million cycles a second
on its sixteen server cores for 59, so these CPU figures don't compare with
yesterday's.) Where the entry's own instructions are the work, a seventh fewer of
them is 3 to 4% more requests. Where the kernel's are, they are nothing again:
baseline doesn't move, and at a million a second 290 fewer instructions a request are
a quarter of a percent of the CPU, which is what 0.35 cycles an instruction says they
should be. A first comparison of the hook's fix alone had shown baseline +2.1% and
+2.3%; this one says that was the box. Where every request is cold, at ten thousand a
second, not copying the app and the head about is 3% of the CPU.

On the TLS profiles, the keys' change with the ring's (above), two rounds: static-tls
+2.1% and +1.1%, unary-grpc-tls +0.8% and +0.4% at 256 connections and +1.5% and
+3.5% at 1,024, json-tls +0.1% and -1.4% (its load generator is the limit), on 180 to
430 fewer instructions a request.

### A server's first thousand connections

The first run of ours after it starts, traced (`longcalls.sh`: bpftrace on every
system call of the server's threads that takes over 3 ms): as the load generator's
1,024 connections arrive, all sixteen workers stand in `accept` for 8 to 16 ms, four
times one after another, and two in `io_uring_setup` for 14. A listening socket that
doesn't block can't make `accept` wait. The kernel's table of the process's
descriptors can: it doubles as descriptors are taken, and in a process with several
threads each doubling waits out an RCU grace period, with every thread that wants a
descriptor meanwhile waiting behind it. So four times, for some 50 ms in all, no
worker accepted or answered anything, at a million requests a second. The second and
third runs find the table already grown. httparena-io_uring's accepted sockets go
into its rings' own tables (direct accept), which is why its first run is like its
others.

The server now has the kernel make that room once, as it starts and before a worker
exists (`reserve_descriptors`: a descriptor copied to the far end of the room and
closed): for `max_connections` and 1,024 more, or 65,536 without a limit, which is
half a megabyte of the kernel's memory. The same hour, a fresh server's three runs:

| | Run 1: mean, p99.9, the generator's worst lag | Run 2 | Run 3 |
|---|---|---|---|
| Before | 132 us, 23.1 ms, 78 ms | 84 us, 3.4 ms, 61 ms | 76 us, 1.9 ms, 52 ms |
| With the room made at the start | 74 us, 2.4 ms, 46 ms | 87 us, 3.7 ms, 51 ms | 80 us, 2.6 ms, 44 ms |

Traced again, no `accept` and no `io_uring_setup` takes 3 ms. It scores nothing on
HttpArena, which keeps the best of three runs; it is what a server that has just
started, or one whose connections have just outgrown a power of two, does to the
requests it already has.

### Against the leaders again (2026-11-18, night)

The tree at `bf15a67` (HttpArena's validation: 122 of 122), two rounds against each
leader, ours first in the first and the leader first in the second. The box changed
pace several times during these (the same entry delivered 439,000 and 382,000
requests a second on latency-500k-8cpu an hour apart, and baseline ran at 1.57M in
one round and 1.8M in the next for both entries), so a pair is only as good as the
minutes it was run in.

| Profile | Leader | Ours of the leader | Yesterday |
|---|---|---|---|
| latency-10k | plod | 105.9%, 108.5% | 105.8, 108.1 |
| latency-1m | httparena-io_uring | 98.6%, 94.8% | 97.5, 96.7 |
| latency-500k-8cpu | plod | (77.0%: the pace changed between the two runs), 98.9% | 97.3, 97.9 |
| baseline | aegon | 100.2%, 102.9% | 97.3, 97.9 |
| unary-grpc | aegon | 105.6, 100.9; 101.5, 99.6 | 98.6, 95.4; 98.0, 96.9 |
| unary-grpc-tls | aegon | 100.6, 97.9; 99.9, 101.0 | 99.9 |
| limited-conn | viltrum | 100.1%, 98.7% | 98.6, 98.6 |
| echo-ws-limited | viltrum | 99.1, 99.2; 99.3, 99.7 | 98.8, 98.3; 98.9, 98.5 |
| baseline-h3 | aegon | 98.1%, 99.6% | 99.2, 97.7 |
| echo-ws | aegon | 97.9, 98.7, 96.7; 95.3, 100.1, 97.6 | 97.4, 99.3, 96.3; 98.7, 96.9, 97.7 |

Read with the day's own comparison above, which is the same code both sides: today's
changes moved pipelined, latency-10k and the TLS profiles, and nothing else by more
than the box moves it. So baseline and unary-grpc reading 2 to 4 points higher than
yesterday is not this code. What the two days together say is that seven of these
are level with their leaders to within what this box can tell (baseline, unary-grpc,
unary-grpc-tls, limited-conn, echo-ws-limited, baseline-h3, latency-500k-8cpu), and
two are behind: echo-ws by 2 to 3%, and latency-1m by 3 to 4%, which is 2.4 to 4.6%
more CPU a request and the latency that follows it.

## A second machine, and a day of features against the build before them (2026-11-19)

The hill-climb stopped at `e50c8e3`. Since then: the six features agreed for
1.0 and the application that uses them, an HTTP/2 client, HTTP/2 upstreams in
the proxy, a gRPC client, Redis transactions, and three fixes in the servers
(a stream's one waiting task on HTTP/2 and HTTP/3, a cancelled HTTP/3 request,
a body read by another task). None of it was meant to change what a request
costs. This is the check that it didn't, at `af714df`.

The machine is not the bench box: a Ryzen 7 9800X3D (8 cores, 16 threads) under
WSL2, kernel 6.18. HttpArena at `558df6d` with the server on CPUs 0-7 (four
cores and their siblings) and the load generators in Docker on 8-15, the host
tuned by hand as the harness would (`lo` at MTU 1500). The entry validates 122
of 122 at both commits. The leaders weren't run again; against them this
machine's standings are the night before's (19 ahead, 3 level, 5 behind), and
the box's remain the ones to quote.

**The repository's own set** (`hello_server`, HTTP/1.1 at 1 to 16 workers,
pipelined, a connection a request, HTTP/2 with one and ten streams; two rounds
each side): 15 runs, median 0.0%, every one within 1% except 16 workers on 8
cores (+4%, the load generator sharing them).

**All 27 profiles, two runs each side.** The two runs at `e50c8e3` are a night
apart from the two at `af714df`.

| Profile | Connections | `e50c8e3`, two runs | `af714df`, two runs | Change of the means |
|---|---|---|---|---|
| baseline | 4096 | 1.22M, 1.22M | 1.22M, 1.22M | +0.1% |
| pipelined | 4096 | 8.28M, 8.24M | 8.35M, 8.26M | +0.6% |
| limited-conn | 4096 | 585k, 580k | 592k, 589k | +1.5% |
| json-comp | 4096 | 240k, 240k | 241k, 240k | +0.2% |
| json-comp | 16384 | 233k, 231k | 229k, 228k | -1.4% |
| json-tls | 4096 | 396k, 395k | 393k, 389k | -1.2% |
| 8gbit | 512 | 46.97, 48.18 us a request | 49.31, 49.71 us a request | CPU +4.1% |
| static-tls | 1024 | 243k, 255k | 250k, 250k | +0.3% |
| async-db | 1024 | 115k, 117k | 113k, 112k | -3.4% |
| fortunes | 1024 | 109k, 108k | 107k, 109k | -0.2% |
| baseline-h2 | 256 | 7.63M, 7.66M | 7.53M, 7.50M | -1.7% |
| baseline-h2 | 1024 | 7.22M, 7.14M | 7.02M, 7.11M | -1.6% |
| static-h2 | 256 | 1.18M, 1.17M | 1.19M, 1.18M | +0.6% |
| static-h2 | 1024 | 1.03M, 994k | 1.01M, 1.02M | +0.5% |
| baseline-h2c | 256 | 8.37M, 8.47M | 8.23M, 8.22M | -2.3% |
| baseline-h2c | 1024 | 8.06M, 8.08M | 7.96M, 7.99M | -1.2% |
| baseline-h2c | 4096 | 7.42M, 7.16M | 7.02M, 6.93M | -4.3% |
| json-h2c | 1024 | 2.72M, 2.68M | 2.78M, 2.76M | +2.7% |
| json-h2c | 4096 | 2.50M, 2.51M | 2.57M, 2.56M | +2.6% |
| baseline-h3 | 64 | 2.25M, 2.23M | 2.23M, 2.23M | -0.5% |
| static-h3 | 64 | 458k, 458k | 467k, 469k | +2.2% |
| gateway-64 | 512 | 53k, 51k | 51k, 52k | -0.7% |
| gateway-64 | 1024 | 44k, 44k | 44k, 45k | +1.5% |
| gateway-h3 | 64 | 47k, 47k | 48k, 48k | +1.2% |
| gateway-h3 | 256 | 49k, 49k | 49k, 49k | -0.2% |
| production-stack | 256 | 35k, 35k | 35k, 34k | -1.1% |
| production-stack | 1024 | 26k, 26k | 25k, 26k | -0.3% |
| unary-grpc | 256 | 4.13M, 4.10M | 4.04M, 4.08M | -1.4% |
| unary-grpc | 1024 | 3.85M, 3.86M | 3.86M, 3.87M | +0.3% |
| unary-grpc-tls | 256 | 3.92M, 3.87M | 3.86M, 3.85M | -1.1% |
| unary-grpc-tls | 1024 | 3.67M, 3.69M | 3.62M, 3.62M | -1.5% |
| echo-ws | 512 | 1.34M, 1.34M | 1.33M, 1.33M | -0.5% |
| echo-ws | 4096 | 1.28M, 1.27M | 1.27M, 1.27M | -0.5% |
| echo-ws | 16384 | 940k, 923k | 919k, 931k | -0.6% |
| echo-ws-pipeline | 512 | 18.15M, 18.06M | 17.78M, 17.93M | -1.4% |
| echo-ws-pipeline | 4096 | 17.96M, 18.10M | 17.83M, 18.01M | -0.6% |
| echo-ws-pipeline | 16384 | 12.58M, 14.82M | 12.35M, 12.44M | -9.5% |
| echo-ws-limited | 512 | 558k, 583k | 560k, 566k | -1.3% |
| echo-ws-limited | 4096 | 601k, 575k | 581k, 585k | -0.8% |
| latency-1m | 1024 | 7.12, 7.05 us a request | 7.13, 7.13 us a request | CPU +0.6% |
| latency-10k | 1024 | 46.87, 47.17 us a request | 46.48, 46.85 us a request | CPU -0.8% |
| latency-500k-8cpu | 1024 | 10.77, 10.86 us a request | 10.78, 10.81 us a request | CPU -0.2% |
| async | 32000 | 514k, 514k | 512k, 511k | -0.4% |

39 rate settings: median -0.5%, 32 of them within 2%. The widest, echo-ws-pipeline
at 16,384 connections, is one run of the old build that came in at 14.8M beside
three at 12.4 to 12.6M. Server CPU a request is where it was (baseline 5.5 us,
baseline-h2c 0.56 to 0.59 us, unary-grpc 1.0 us, async 13.4 to 14.1 us).

**What moved, run turn about.** A night between the runs is not a comparison,
so the settings that looked lower were run again, old build then new, twice:

| Profile | Connections | `e50c8e3` | `af714df` |
|---|---|---|---|
| async-db | 1024 | 119.5k, 120.3k | 120.8k, 119.0k |
| json-tls | 4096 | 400k, 393k | 396k, 402k |
| unary-grpc-tls | 256 | 3.85M, 3.87M | 3.87M, 3.87M |
| unary-grpc-tls | 1024 | 3.65M, 3.66M | 3.65M, 3.63M |
| baseline-h2 | 256 | 7.54M, 7.56M | 7.47M, 7.52M |
| baseline-h2 | 1024 | 7.17M, 7.15M | 7.10M, 7.17M |
| baseline-h2c | 256 | 8.28M, 8.24M | 8.28M, 8.22M |
| baseline-h2c | 1024 | 8.07M, 8.10M | 7.95M, 8.01M |
| baseline-h2c | 4096 | 7.18M, 7.13M | 7.02M, 6.79M |

async-db's 3% was the night, not the code (both builds gave 120k, where the
old one had given 115k and 117k). One setting was lower both times.

### A flag in the wrong place

baseline-h2c at 4,096 connections: 3% lower over five runs each (7.08M against
6.86M). The only change on that path since `e50c8e3` is one `Bool` in the
connection's record (`settled`, for a gRPC call answered at its deadline), put
among the other flags, where it moved the fields after them. An HTTP/2 stream
has such a record too, so 4,096 connections of streams is where a record's
layout shows. With the flag at the record's end, and every older field back
where it was:

| baseline-h2c | 256 connections | 1024 | 4096 |
|---|---|---|---|
| `e50c8e3` (five runs) | 8.28M | 8.05M | 7.08M (6.90 to 7.25) |
| `af714df` (five) | 8.22M | 8.01M | 6.86M (6.76 to 7.02) |
| the flag last (three, turn about with the other two) | 8.25M | 8.01M | 7.06M (6.95 to 7.12) |

In each of the three rounds the build with the flag last was ahead of the one
without, by 1.2 to 5.3%. A field added to a record that every connection has
goes at its end unless it is measured elsewhere.

## The patched toolchain's direct handlers (2026-11-21)

On the patched toolchain an HTTP/1.1 connection's task awaits its async
handler instead of spawning a task per request (`mojo_http_toolchain`,
docs/BUILDING.md "Two toolchains"). The HttpArena entry's server built both
ways at the same commit, natively on the WSL machine, server on CPUs 0-3 with
four workers, `build/httpload` on CPUs 8-15, turn about:

| Endpoint | Connections | Stock | Patched | |
|---|---|---|---|---|
| `/delay/10` (HttpArena's `async`) | 16,000 | 414.4k req/s, 8.92 us/req | 429.4k req/s, 8.58 us/req | +3.6%, -3.8% CPU (6 rounds; patched ahead in 5) |
| `/delay/0` | 256 | 643k req/s, 6.07 us/req | 643k req/s, 6.09 us/req | level (3 rounds) |
| `/baseline11` (no async handler) | 256 | 652k req/s | 653k req/s | level (3 rounds) |

The saving is a task per request in flight, so it shows where thousands are
(each one's frame and record no longer allocated, scheduled and joined),
not with a few hundred connections answered at once. An earlier version
measured +4.8 and +5.1% on `async` on the AWS box (2026-11-18).

### The API layer's direct awaits (2026-11-22)

`mojo_http.api` ran an async route's `handle`, each async dependency's
`resolve` and each async cleanup as a task of its own, joined, because the
stock compiler cannot await a function that raises. On the patched
toolchain each is now awaited where it is called
(`mojo_http_toolchain.await_raising`): an async route with one async
dependency went from two tasks a request to none
(`tests/api/test_api_seam.mojo` counts them). The same server built with
the patched toolchain before and after the change, on the WSL machine, turn
about; `h2load --h1` on CPUs 8-15:

| Route | Load | Before | After | |
|---|---|---|---|---|
| an async route with an async dependency that waits 10 ms | 16,000 connections, four workers on CPUs 0-3, 10 s | 170.1k req/s, 20.7 us/req, 198 MiB | 207.2k req/s, 17.6 us/req, 160 MiB | +22%, -15% CPU, -19% memory (4 rounds, every one) |
| the same route, not waiting | 64 connections, one worker | 96.9k req/s, 10.2 us/req | 97.1k req/s, 10.1 us/req | level (4 rounds; the spread is 4%) |
| an async route alone | 64 connections, one worker | 101.2k req/s, 9.7 us/req | 98.6k req/s, 9.9 us/req | level |
| a synchronous route (control) | 64 connections, one worker | 100.5k req/s | 98.5k req/s | level |

Memory held by a request in flight, from a fresh server with 10,000
requests waiting 4 s on that route: 7.25 kB each before, 6.75 kB after (a
task fewer alive while it waits; the dependency's has ended by then).

As for the direct handlers, the saving shows where thousands of requests
are in flight and not where a few dozen are answered at once: at 64
connections a request is two system calls and ten microseconds, of which
the tasks were a small part.


## A Host that is checked, and HttpArena's validator as it is now (2026-11-28)

The HTTP/1.1 parser now holds a Host to `uri-host [ ":" port ]`
(`host_valid`: a name, an IPv4 address or a bracketed IP literal, then
perhaps a colon and digits). `bench/parse_cost.mojo`, the instructions of a
parse counted with valgrind (`--tool=cachegrind --cache-sim=no`, the
program's own cost taken off), before and after:

| Request | Before | After | |
|---|---|---|---|
| 0: the baseline GET | 755 | 858 | +103 |
| 1: the baseline POST | 1,516 | 1,611 | +95 |
| 2: the pipelined GET | 653 | 756 | +103 |
| 3: the JSON GET, five fields | 1,993 | 2,080 | +87 |

`Host: localhost:8080` is fourteen bytes: a table load and a test for each
of the name's nine, a range test for each of the port's four, in a function
of its own. Written inline in the parser the same loops cost 125
instructions: there the compiler keeps the value's address and the table's
on the stack and loads both again for every byte. No rate was measured.

HttpArena's `validate.sh` at its commit `ce84005` (2026-11-27), on the WSL
machine (16 CPUs), the stacks' CPU sets cut to fit: `mojo-http` passed 122
checks of 122, `mojo-http_nginx` 39 of 39 and `mojo-http_caddy` 24 of 24.
Since the last run here HttpArena has retired `latency-500k-8cpu` and added
`connections-1m`, `connections-1m-tls` and `connections-5m`, which these
entries don't subscribe to and haven't been run on.

## Large responses: a full send queue is written to the socket at once (2026-12-07)

HttpArena's run of 2026-11-30 (v0.0.5 on a Threadripper PRO 3995WX, the server
on 64 threads of 32 cores) has one pattern in every profile with large responses
(static-h2 at both connection counts, static-tls, json-h2c): with every thread
busy this server stops at 12.9 to 14.0 GB/s of responses and the leaders reach
16 to 23. A worker there has half of a core's 512 KiB of L2; the limit on a
turn's output (`TURN_SEND_MAX`, a megabyte, above) was sized where a worker had
a megabyte of its own.

This machine can't show that gap (a Ryzen 7 9800X3D under WSL2, 1 MiB of L2 a
core and 96 MiB of L3: static-h2 here is 1.17M requests a second on eight
threads). What it can do is put two workers on a core: the entry's eight
workers on CPUs 0 to 7 are four cores' sibling pairs. Loads are h2load's from
`bench/httparena`, in a network namespace of their own, four runs of five
seconds a point, the variants in order and then reversed; the counters are
`perf stat`'s for the server's user side.

### The limit swept

Against a megabyte, eight workers on four cores:

| `TURN_SEND_MAX` | static-h2, 256 | static-h2, 1,024 | json-h2c, 1,024 |
|---|---|---|---|
| 128 KiB | +4.2% | +19.3% | -13.9% |
| 256 KiB | +2.8% | +6.9% | -10.3% |
| 512 KiB | +1.1% | +3.0% | -4.5% |
| 2 MiB | -3.3% | -3.4% | +1.4% |
| 16 MiB | -10.7% | -5.2% | -3.6% |

Instructions a request are the same in every row; cycles are what move. 32 and
64 KiB do no better than 128. With four workers, a core each, 128 KiB is 6 to 7%
worse than a megabyte on static-h2 too. So no constant serves both loads, and
the right one depends on whether workers share a core.

### A limit each worker steers for itself: built, and it doesn't work

Each worker compared its limit with half and with twice of it on its own time a
byte queued, and moved to the cheaper. At samples of 4 ms and of 50 ms the
workers wandered and nothing was gained. With all workers switched together
every three seconds the difference is plain, 452 to 465 ns a KiB at 128 KiB
against 545 to 565 at a megabyte, but it takes 0.25 to 1.25 s to settle after a
switch, and it is there only when two workers share a core. One worker trying a
setting for milliseconds measures nothing; a controller would have to move every
worker at once and hold each trial for seconds.

### What the small limit was buying

A connection's output waits in its queue (`tx_pend`, `_TX_HIGH`: 256 KiB) for
the worker's next trip to the kernel. On static-h2 a connection has up to 32
responses to write at once, about 480 KiB: its writer filled the queue, was told
not yet, and waited a turn. A turn of a megabyte so ended with four full queues
in four buffers, the first of them long out of a shared core's cache when the
kernel copied it. A smaller limit made that fewer buffers; it also made every
other load's turns shorter.

Now a queue that fills with no send in flight is written there and then
(`IoDriver._tx_through`: `send` with `MSG_DONTWAIT`). If the socket took it all,
the writer goes on into the same storage; if it took part or nothing, the rest
is the queued send's, which waits for room, as before. A queue that never fills
is sent as it was: json-h2c's batches, and every HTTP/1.1 response in these
profiles.

Main (`ed29b99`) against the change:

| Eight workers, two a core | Requests a second | CPU a request | Cycles a request | Memory |
|---|---|---|---|---|
| static-h2, 1,024 | 875k to 952k | 9.07 to 8.02 us | 31.1k to 26.7k | 602 to 501 MiB |
| static-h2, 256 | 1,149k to 1,158k | 6.31 to 6.10 us | 19.3k to 18.6k | 296 to 225 MiB |
| json-h2c, 1,024 | 2,873k to 2,873k | 2.77 to 2.77 us | 10.55k to 10.54k | 161 to 162 MiB |
| json-h2c, 4,096 | 2,738k to 2,733k | 2.91 to 2.92 us | 11.02k to 11.03k | 286 to 287 MiB |

| Four workers, a core each | Requests a second | Cycles a request |
|---|---|---|
| static-h2, 1,024 | 596k to 600k | 19.2k to 20.0k |
| static-h2, 256 | 670k to 699k | 15.3k to 15.1k |
| json-h2c, 1,024 | 1,674k to 1,679k | 7.9k to 7.9k |

With eight workers the server is not the limit on static-h2 here (it idles part
of a core waiting for h2load), so the rate says less than the CPU a request
does. At 1,024 connections the changed server's runs fall in two groups, about
890k requests a second at 7.0 to 7.4 us and 950k to 990k at 8.1 to 8.4; main's
are all at 9.0 to 9.1. With four workers the server is the limit, and the rate
is the measure.

With the change the turn's limit matters little to static-h2 (128 KiB, 1 MiB
and 4 MiB: 7.68, 7.85 and 8.24 us a request at 1,024 connections) and json-h2c
still wants a megabyte or more, so `TURN_SEND_MAX` stays where it was and
nothing is steered.

static-tls is not helped: an HTTP/1.1 connection has one 15 KiB response to
write, which fills no queue (336k requests a second before and after; wrk is
the limit here). Its instructions a request are the same with four workers and
with eight, 25k to 26k, while its cycles go from 13.1k to 23.7k and its cache
misses from 249 to 528: that load's cost on a shared core is somewhere else,
not yet found.

### One writer's turn

A writer whose reader keeps up would never find its queue full, and never give
up its turn. So a source writes through `_THROUGH_MAX` times (four queues, a
megabyte) and then waits for the ring like any full queue; the count starts
again when the ring has its sends (`_rearm`).

The first bound tried was the turn's: no writing through once the turn had
queued `TURN_SEND_MAX`. With eight workers it cost nothing. With four it was
9.7% and 8.5% slower than main on static-h2 (596k to 538k, 666k to 609k), where
the change without a bound is level or ahead. Counters in the driver, a worker
and a second: 4,267 queues written through, 3,343 refused and their writers
parked, 9,108 sends through the ring of 137 KiB on average; without the bound
7,633 written through, none parked, 4,811 sends of 117 KiB. A writer stopped at
the turn's limit sends the rest of its batch a turn later as a small send of
its own, and the kernel's cost on this path is by the segment: `TCPOrigDataSent`
against the bytes gives 49 KiB a data segment for main, 51.6 without a bound and
44.7 with the turn's, and the rates stand in the same proportion (0.912 against
0.909). The bound that is in is a source's own, which the profiles' batches
never reach: with four workers +0.7% and +4.4% on static-h2 against main, as
without one.

### Tried and left out

| | |
|---|---|
| Writing through at 64 KiB, every queue | json-h2c -13%: a system call a batch where the ring took them all in one |
| The full queue handed to the ring at once, not to `send` | +6.5% on static-h2 at 1,024 and no more: the buffer is the kernel's until its completion is reaped |
| The emptied queue's storage back to the pool at once | Slower: the next record takes a small buffer and grows it |
| TLS records written through from 64 or 128 KiB | The same CPU a request, a lower rate |
| `MSG_MORE` on a write that more follows | +1.5% with four workers, inside the noise, and a tail the kernel then holds needs a flush when nothing follows after all |

### Every profile

Main against the change (as it was before the bound, which no profile reaches),
order old, new, new, old: the median of 33 settings is -0.2% and +0.1% in the
two pairs. The largest differences are the run's own: fortunes -6.5% and +11.0%
(main against main: -9.9%), echo-ws at 16,384 +10.8% and +0.5% (main against
main: +10.5%). limited-conn is +3.3% and +3.8%, a load whose responses never
fill a queue: not this change's doing, and not explained.

What this is worth on the hardware of the official run is not known: the
mechanism is the one that hardware's caches make dearer, but nothing here
measures by how much.

## 0.0.5 against 0.0.6: one load dearer, one moved by where its code landed (2026-12-07)

HttpArena's run measured 0.0.5; 0.0.6 has 27 commits to the library since and
a toolchain with thirty more patches. Every profile of the main entry, order
old, new, new, old: the median of 33 settings is -0.1% and +0.2%. Both pairs
agree on a few: json-comp -3.6% and -4.1% at 4,096 connections, json-h2c -1.2%
to -1.9%, fortunes lower (six passes of it alone: 114.1k, 110.7k, 111.1k
against 110.0k, 108.3k, 108.7k); limited-conn, pipelined and async-db a little
higher.

Four builds tell a library change from a toolchain one: each version's source
with each version's toolchain. Instructions a request, counted by callgrind
(one worker, eight connections; `bench/httparena/box/cg_load.py`):

| Load | 0.0.5 | 0.0.6 | 0.0.5's source, 0.0.6's toolchain | 0.0.6's source, 0.0.5's toolchain |
|---|---|---|---|---|
| baseline | 4,662 | 4,762 | 4,664 | 4,760 |
| JSON | 37,425 | 36,875 | 37,430 | 36,868 |
| json-h2c | 27,972 | 27,637 | 27,955 | 27,633 |
| json-comp | 272,650 | 272,124 | 272,674 | 272,135 |
| fortunes | 588,551 | 618,284 | 600,920 | 608,941 |

Only fortunes does more work in 0.0.6: 12,000 instructions from the toolchain
(the copies and bounds checks inlined into the page's handler) and 20,000 from
the library (the review's checks of each row from the database). The baseline's
hundred are the review's too, counted before. The JSON loads do less.

### json-comp: the same machine code, somewhere else

Under the profile's own load (4,096 connections, counters for the server's user
side) the four builds run the same 240,000 instructions a request and take
different times over them:

| | 0.0.5 | 0.0.6 | 0.0.5's source, 0.0.6's toolchain | 0.0.6's source, 0.0.5's toolchain |
|---|---|---|---|---|
| Requests a second | 301.1k | 284.1k | 287.6k | 294.6k |
| Cycles a request | 78.4k | 84.8k | 83.6k | 80.6k |
| `Deflater.compress` starts at (mod 64) | 0 | 48 | 32 | 16 |

A cycle profile puts the difference in `Deflater.compress` (34.8k cycles a
request against 38.4k), `Deflater._symbols` and the handler. `compress` is the
same 1,180 instructions, byte for byte, in all four; what differs is its
address, and the rate falls with how far into a 64-byte line the function
starts. Functions are placed on 16-byte boundaries, so which of the four a
build gets depends on the size of everything linked before it. The entry's
Docker build is fixed for a given commit: 0.0.5's has it at 0, 0.0.6's at 48.
This is also why builds of neighbouring commits have wandered by a few percent
on this profile with no step to find.

Nothing in the library was changed for it. A function's alignment can't be
asked for in Mojo, and the linker can't give it (the compiler emits one code
section). In a trial build of the compiler that puts every function on a
64-byte boundary, 0.0.6's source gives 300.3k requests a second and 79.4k cycles
a request on json-comp (its ordinary build: 284.6k and 85.0k), nothing else
measured moves (baseline, json-h2c, static-h2), and the program is 1.4% larger.

### `--align-functions=64` (2026-12-08)

The trial became an option of the toolchain (patch 0077, `toolchain/NOTES.md`):
`mojo build --align-functions=64` starts every function the program defines
at a multiple of 64 bytes. The server's assembly without the option is byte
for byte what the toolchain before it gives, and with it differs in one line
a function, its alignment (1,220 of them). In the linked program all but
four of some 1,230 functions start on a 64-byte boundary; the four are in
objects the linker adds (`_start`, `_fini`, `deregister_tm_clones`,
`__udivti3`).

json-comp at 4,096 connections, two passes of two runs each, the order
mirrored, counters for the server's user side:

| | Requests a second | Cycles a request | `Deflater.compress` starts at (mod 64) |
|---|---|---|---|
| 0.0.6 | 278.3k | 86.2k | 48 |
| 0.0.6 with the option | 298.2k | 79.7k | 0 |
| main (`94cbc7a`) | 296.5k | 80.6k | 16 |
| main with the option | 299.0k | 79.6k | 0 |

Main's own build shows the lottery as well: two commits on from 0.0.6 the
same function falls 16 bytes into a line and not 48, and the profile is 6%
faster with nothing in its path changed. The option is what keeps the next
commit from moving it again. The wheel's server and the Docker image are
built with it, and a comparison of two builds on this page from here on is
made with it, so that a difference is the code's.

The table is from the compiler as it was being changed. The toolchain as
released (`931cd5138c59`) gives the same on the branch's own source: 295.7k
requests a second without the option and 298.7k with it (80.7k and 79.6k
cycles a request).

The other loads, main without and with the option (four runs of each, the
order mirrored), in thousands of requests a second: baseline 1,370 and 1,375;
JSON over HTTP/2 2,898 and 2,883; static files over TLS 337.1 and 337.6; JSON
over TLS 582.0 and 586.7; fortunes with four workers 120.8 and 124.3 (78.1k
cycles a request against 80.6k). Static files over HTTP/2 at 1,024
connections and async-db each run in two modes here whatever the build (a
server's first run 888 and its second 965; PostgreSQL's 95 and 110), and each
build gives the same rate and the same cycles a request in either. The
program is 1.4% larger (2,122,560 bytes against 2,093,888).

### Fortunes: a page at half the cost

The page is 201 rows of an id and a message (24.6 KB), read from PostgreSQL,
sorted and rendered by `mojo_http.template`. 618,000 instructions a request,
about 3,000 a row. The server run on this machine itself (eight workers on
CPUs 0 to 7, PostgreSQL and gcannon on 8 to 15), its user side counted and
sampled, a build for x86-64-v3:

| | Cycles a request | Instructions a request |
|---|---|---|
| 0.0.5 | 197,600 | 527,000 |
| 0.0.6 | 202,900 | 563,900 |
| `escape_html` sixteen bytes at a time, into room made once; integers two digits at a time | 171,700 | 468,300 |
| Loops step by address; ordinary text escaped in one pass; a cell read without a slice; messages compared eight bytes at a time | 136,000 | 369,400 |
| Rows stored through a function over their address, room made once and remembered for the statement; the description checked for the first row; a field's output an instruction of its own | 111,900 | 295,900 |
| A few bytes of static text moved as sixteen | 106,600 | 299,000 |
| Every write inside its list's length (for a build that checks) | 110,300 | 300,700 |

Where the time was, from the samples:

- `escape_html`, 21.7%. Every message here holds a few of & ' " and the old
  scan (eight bytes at a time, five tests a word) fell to bytes at the first,
  with an append for each stretch and each entity. Now a vector compare gives
  a bit for each of sixteen bytes, a window with none is stored whole, and an
  entity is one eight-byte store from a table.
- The row's storage, 12%: `q[].rows.add_row(...)` is a `mut` method on a struct
  reached through a pointer, and the compiler moved the struct's fields into
  place and back around each of 201 calls (the "copies" section above). The
  work is now in `rows_add`, over the address.
- The template's loop, 15%: for each row an indirect call for the element's
  address, a call to load it, and for each `{{ f.id }}` three checked look-ups
  to find it was a field of the loop's item. Both are settled when the template
  is compiled or the loop begins.
- The sort, 13%: `memcmp` through the C library for each of 1,750 comparisons.

On this machine none of this shows in the profile's rate. With eight workers
PostgreSQL and the load generator fill their eight threads (PostgreSQL 6.2
cores, gcannon 1.8) whatever the server does: main 122.7k requests a second
with 7.3 cores of the server, the change 105k to 110k with 5.4. The lower rate
is PostgreSQL's: the server now hands it queries as fast as it answers, across
all 248 connections of the pool, and it does less with each of its cores so
(with three connections a worker, as a 64-worker machine has, main gives 134k
and the change 120k to 134k). With the server the limit, four workers: 63.1k
requests a second become 121.0k, on the same four cores. The official run has
the server the limit too (every entry at 3,200% to 3,360% of its 32 threads):
ours 204k requests a second at 157.6 us of CPU each, the leaders 282k (115.6)
and 258k (129.2).

async-db, the other profile on the client: 89,800 instructions a request become
60,600 and 67,100 cycles 56,200; its rate here is PostgreSQL's too (68.0k and
68.3k).

## What a held connection keeps (2026-12-08)

HttpArena's `connections-1m` and `connections-1m-tls` hold a million
keep-alive connections with a request on each every four seconds, and a
quarter of their score is memory a connection: the server container's, which
includes what the kernel keeps for its sockets. Measured here on 0.0.6 (a
million plain, 400,000 over TLS: this machine has 24 GB): 6.32 and 9.86 KiB.
The board's best are 4.64 and 5.35.

### Whose memory it is

The container's memory by kind (`memory.stat`) at 100,000 plain connections:
283 MiB anonymous, 383 MiB kernel (374 of it slab). So 3.8 to 3.9 KiB a
connection is the kernel's: a TCP socket, its inode, its file and the
io_uring request waiting on it. Another entry's server on this machine has
the same 388 MiB. No entry on the board is under 4.6 KiB, so the leaders keep
under a kilobyte of their own a plain connection, and the server's share is
the part to work on: 2.5 KiB plain, about 6 over TLS.

### Counted, block by block

Mojo's heap is not glibc's. The runtime has a TCMalloc of its own behind
`KGEN_CompilerRT_AlignedAlloc`, and only AWS-LC allocates with `malloc`; a
different `malloc` preloaded changes nothing, which is what a trial of one
had shown the day before without saying why. `bench/tools/heap_live.c`,
preloaded into the server, interposes both, keeps each live block's size, and
writes a histogram of live blocks by exact size every two seconds
(`alloc_census.c` counts allocations a request; this says what stays). At
100,000 connections, the blocks that number one a connection:

| Bytes asked | What | Allocator's class |
|---|---|---|
| 944 | the connection's record (`Conn`) | 1,024 |
| 512 | the list of the last head's fields (64 numbers) | 512 |
| 328 | the socket's record (`IoSource`) | 336 |
| 192 | its task's record | 192 |
| 120 | its task's frame | 128 |
| 8 | its task's result | 8 |

and over TLS, besides those:

| Bytes asked | What | From |
|---|---|---|
| 1,752 | the session's record (`TlsConn`) | Mojo's heap, class 1,792 |
| 2 x 600 | the two AEAD contexts | AWS-LC |
| 120 + 56 | the transcript's hash state | AWS-LC |
| 2 x 32 | the two keys | Mojo's heap |

The workers' tables (operation slots, timers, the registry) add about 280
bytes a connection at this count. One more line stood out: 32,622 live
blocks of 2,048 bytes in the TLS listener, which is its eight workers' pools
full of them. A handshake's flight was written to a buffer that grew from
nothing and was given to the pool when the connection first waited, and
nothing took such a buffer out again; a worker's pool keeps 8 MiB of small
buffers, so that is what each came to hold. 64 MiB here; on a machine with 64
workers it would be half a gigabyte.

### What changed

- The list of fields goes to the worker's pool when the connection waits with
  nothing buffered, with its buffers, and `_head_arrived` takes one before it
  parses. Freeing it and allocating it again a request was tried first: 515
  more instructions and 13% more cycles a request on plain requests at 4,096
  connections (an allocator call is about 250 instructions from here). The
  pool: 150 more instructions, the same cycles, two fewer cache misses.
- `Conn` carried its transport's ten functions, always its context's own. It
  reads them there (`conn_tx`): 864 bytes, the 896 class.
- `TlsConn` is 952 bytes, the 1,024 class: the protocol chosen and the server
  name as lists (256 bytes each were set aside), the client's certificate
  parsed when first asked for (168 bytes of empty strings and lists
  otherwise), a QUIC session's own state in a record a QUIC session makes,
  and its eleven flags together.
- The transcript's hash state is freed when the client's Finished is taken.
- The handshake's output buffer is taken from the pool it goes back to.
- A session that waits a second or more after it last waited frees the AEAD
  context of its reading keys, and the next record makes it again from the
  key (`RecordKeys.park`, `_rest`); see below for why not both.

### Result

`conn.sh` (upstream's `conn_hold.py`, a private network namespace, eight
server threads), KiB a connection, the server's own share in brackets:

| | 0.0.6 | now | the board's best |
|---|---|---|---|
| plain, 1,000,000 held | 6.32 | 5.70 (1.89) | 4.64 |
| TLS, 400,000 held | 9.86 | 7.51 (3.66) | 5.35 |

(TLS was 8.09 before the reading context was freed.) Every window of both
ramps passes, as before. CPU a request is 23.7 us plain, as before, and 43.5
over TLS where it was 42.9: the contexts made again, and the allocator behind
them. p50 is 119 and 154 us (151). At 4,096 busy
connections, main and this built the same way, four runs of each with the
order mirrored: plain requests 1,371k requests a second and 1,368k (2,284 and
2,311 cycles a request), HTTP/2 cleartext 7.38M and 7.49M (2,398 and 2,372),
JSON over TLS 506k and 510k (18,295 and 18,166). Each is inside the one
percent that two runs of one build differ by. With the reading context freed,
against the build before it, eight runs of each: JSON over TLS 520k and 522k
(17,864 and 17,774 cycles), static files over TLS 260k and 265k (32,495 and
32,512). Four runs of each had shown 4% between them one way and nothing the
next time: on the TLS loads here four runs are not enough to tell 2% from
none.

### The contexts: one of the two

AWS-LC's `EVP_AEAD_CTX` is 600 bytes whatever the cipher, and a session has
two. The key is kept beside each already (`seal_gather` makes a context of its
own from it when first used), so a context can be freed and made again: 69 ns
for AES-128-GCM here, 77 for AES-256-GCM, 14 for ChaCha20-Poly1305.

Not both, though. Made again at record 3 of a stream and given the nonces
that follow, the AES-GCM contexts for TLS 1.3 (`EVP_aead_aes_128_gcm_tls13`)
seal records 3 and 4 and refuse 5, 6, 7, 9, 10 and 11. They take the first
nonce they seal for the stream's first, and refuse a later one that is not
above the last relative to it: the library's own check that a nonce is never
used twice. Opening has no such state, and ChaCha20-Poly1305 none either way.
The state can be carried from one context to another only by two functions
the library exports and doesn't declare. So a waiting session frees its
reading context, both for ChaCha20-Poly1305, and `seal_gather`'s own; an
AES-GCM session keeps the one it seals with.

When: a session that waits for its peer a second or more after it last did so
(the first wait after the handshake counts). No timer and nothing to walk: a
session whose requests follow each other never has a second behind it, and one
with a request every four seconds frees and makes one context a request. What
this misses is a session that was busy and then stops for good: it keeps its
contexts until its idle timeout closes it.

The same reading of the library found a fault that was there before: a stream
whose first record under a key was sealed from pieces left the AEAD context to
start at a later record, and it refused its third (CHANGELOG). The first
record under a key now goes through the AEAD context.

### What is left

Over TLS the context an AES-GCM session seals with is 600 bytes that stay.
Freeing it too would take sealing with the plain AES-GCM context and holding
nonces to their order here in place of the library (records sealed from pieces
are outside its check as it is), or the two functions it doesn't declare: not
done. `TlsConn` would need 64 bytes less for the
next class down (its key schedule carries a second copy of the suite and the
hash of nothing: 88 bytes). On the plain side `Conn` needs 96 bytes less for
the 768 class (a chunked body's decoder is 88 of it, used by few requests),
and the leaders' figures say that a record this size is the difference: a
connection that waits needs perhaps a third of `Conn`, and the rest is one
request's state.

## HTTP/3: what the client pays for (2026-12-08)

HttpArena's run of 0.0.5 has this server at 78% of the best on both HTTP/3
profiles (baseline-h3 6.66M requests a second against 8.55M; static-h3 14.4
GB/s against 18.4), and nobody's server busy: ours used 25 of its 64 threads
on baseline-h3, the leader's 19. The load is h2load with ngtcp2 and nghttp3:
64 connections, 64 requests in flight on each, one connection a client thread.

Here, in a network namespace with loopback at the official MTU of 1500, eight
server threads and eight for h2load, against the leader's current entry (valk,
built from HttpArena's main):

| baseline-h3 | this server (0.0.7) | valk |
|---|---|---|
| 64 connections, 8 client threads | 2.25M | 2.52M |
| 8 connections, one a client thread | 1.19M | 1.53M |

### Two limits, neither the server's CPU

With eight connections a client thread, h2load uses all eight of its cores
and the rate is what it can take: about 3,000 ns of its own time a request.
Sampled while it ran against each server (it runs as this user for that, and
its libraries' symbols come from the image), its time a request differs in
two places only:

- `nghttp3_qpack_huffman_decode`, 2.85% of its time with this server and none
  with valk: our `date`, 29 bytes Huffman-coded to 22, undone for every
  response. valk sends its date as it is.
- everything that runs once a field (the decoder's read, nghttp3's checks,
  h2load's own callback, which looks its stream up in a hash table for each):
  150 to 240 ns a field. We send four (`:status`, `date`, `content-length`,
  `content-type`), valk three: its answers carry no `content-type`.

And its own figures showed a third: a request took 1.46 ms on average, which
at 2.26M a second is 3,300 in flight where 4,096 were asked for. This server
allowed a client 100 open streams and counts a stream until its response is
acknowledged; the client acknowledges every other packet, a packet carries 25
to 30 responses, so the streams answered and not yet acknowledged used up the
36 spare ones and the client waited for MAX_STREAMS.

With one connection a client thread neither side is busy (the client five
cores of eight, the server under three): the rate is 64 divided by the time a
batch takes to come back, and there the server's own time for the batch
counts. Ours was 1.9 us of CPU a request, valk's 1.44.

### What changed

- 256 streams where there were 100: full concurrency (request time 1.72 ms at
  2.37M a second); 1,024 does no more.
- The date goes as it is: 31 bytes of field where there were 24.
- The date's field is coded once a second and kept; a handler's fields that
  are the bytes of the response before are not coded again (the static
  table's lookup for each was 8% of the server's time).

Four runs of each, the order mirrored:

| | before | after | valk |
|---|---|---|---|
| baseline-h3, 64 connections on 8 threads | 2.25M | 2.39M | 2.52M |
| baseline-h3, 8 connections, one a thread | 1.19M | 1.35M | 1.53M |
| the server's cycles a request (64 connections) | 7,650 | 7,100 | |
| static-h3, 64 connections | 462k | 455k | 487k |

By itself the limit was worth 4.7% at 64 connections and the plain date 1.3%
more.

### What is left

With 64 connections the 5% to valk is the `content-type` its answers don't
have. With one connection a thread it is the server's time: an HTTP/3 request
costs 7,100 cycles of our own code here, three times an HTTP/2 one, and 2% of
it is cryptography. The profile's larger items: `h3_turn` with what is
inlined into it (11%), the Huffman decoding of the request's own fields (8%:
path, authority and user-agent arrive coded), `build_request_head` (7%), the
QUIC stream's send buffer and packet filling (4% each), the bookkeeping of
what a sent packet carried (4%). Visiting only the streams that something
came for, in place of every stream of the connection each turn, was tried and
changed nothing: the time in `h3_turn` is the requests' own.

Not done: QPACK's dynamic table. It would make the date one byte, but the
client's cost for a field is mostly not its bytes, and the plain date has
most of what there was to have.

static-h3's official distance (everyone but the leader at 14 to 15 GB/s) does
not show here: with 64 connections the client is the limit for both servers
(7.0 and 7.4 GB/s), and with one connection a thread this server is ahead
(4.2 GB/s against 3.6 and less).

## HttpArena, production stack and WebSockets (2026-12-13)

*The entry as released keeps the framework's defaults. Four settings measured
in this section are not in it: see "The entry as released" at the end.*

Local Linux runs under WSL2 on a Ryzen 7 9800X3D, Mojo 1.2.0, comparing
`85fedd4` with the server built from `16f5c16` and the production stack
through `57b59b4`. HttpArena `e5ffc44` supplied the profiles and competitor
sources. Separate server and client CPU sets, MTU 1500. These are local
medians. An Arena ranking needs the Arena machine.

### Production stack

PostgreSQL and both h2load clients shared four logical CPUs. Authsvc and
Redis had two each. With eight left, the first controlled test moved two
from the application to nginx, from 4/4 to 6/2. Across two runs per point
that raised throughput from 49,008 to 83,301/s at 256 connections and from
40,756 to 71,336/s at 1,024. The proposed split on 64 CPUs is unmeasured.

Next came the connection lifetimes, Redis pool and static files. The
edge hit its 10,000-request limit during runs. An upstream socket could
also outlive the server's idle deadline. One traced run lost 11 POSTs
that way. With a million requests allowed downstream and three seconds
idle upstream, eight 12-second runs completed 7.64 million requests
without errors. Each run checked auth, reads, update, invalidation and
expiry first.

One pipelined Redis connection per worker cut median Redis CPU per
completion from 23.92 to 1.14 µs at 256 and 7.94 to 0.95 at 1,024. Keep
both cache layers. Reusing static file descriptors at nginx with a
one-second validity check added 2.5% and 4.5%. Here are four 12-second
runs per point at 6/2. Rates sum reads and writes, each divided by
elapsed time.

| Server | 256/s | of which writes/s | 1,024/s | of which writes/s |
|---|---:|---:|---:|---:|
| Before reusing file descriptors | 88,947 | 4,052 | 79,518 | 4,469 |
| With reuse | 91,174 | 4,053 | 83,087 | 4,888 |
| libuvcpp | 87,305 | 3,233 | 81,325 | 3,664 |

At 256 one worker was idle in the slowest run (75,755/s). Turning off
`multi_accept` kept every worker busy but lost 18% of the writes at
1,024. The shared listener and accept policy stay as they were.

### WebSockets

GCannon 0.12.0, eight CPUs each for the server and client, two runs per
build in reverse order after three seconds of warm-up. Pipeline depth 16,
15 seconds. Plain echo and ten messages per connection, 10 seconds.

| Frames/s | Connections | Before | After | Peer | Peer locally |
|---|---:|---:|---:|---|---:|
| Pipeline | 512 | 19,317,869 | 20,363,188 | ntex | 20,275,478 |
| Pipeline | 4,096 | 19,373,202 | 19,905,988 | ntex | 17,562,459 |
| Pipeline | 16,384 | 13,244,806 | 13,653,687 | ntex | 12,858,334 |
| Ordinary | 512 | 1,494,121 | 1,497,480 | ntex | 1,460,698 |
| Ordinary | 4,096 | 1,378,282 | 1,376,132 | ntex | 1,254,373 |
| Ordinary | 16,384 | 951,791 | 952,243 | ntex | 907,207 |
| Short-lived | 512 | 806,117 | 807,407 | dusty | 842,959 |
| Short-lived | 4,096 | 783,633 | 780,393 | mq-bridge | 796,241 |

Pipeline rose 3.8% across sizes. At 512 the bytes compacted per frame
fell from 82.5 to zero. Both runs still needed one send per 16 frames.
At 4,096 the frame parser's share of user cycle samples went from 31%
to 20%. System time accounts for 86% of the resulting CPU cost there.
Ordinary echo throughput held. Short-lived echo remains behind. The
handshake uses fewer instructions, and the combined build reduced peak
memory 8.7% and 4.6% at the two sizes. Neither unrolling SHA-1 nor
switching to epoll consistently improved throughput.

### Other profiles

Eight lazy HPACK slots for alternating short responses raised JSON h2c
throughput 9.6% at 1,024 and 8.5% at 4,096. At the latter size CPU per
request fell 7.6% and peak memory rose 5.2%. Prebuilt static headers and
skipping the empty static policy both regressed at least one size. The
original static handler stays. In six runs per build at each point,
static HTTP/2 at 1,024, JSON over TLS at 4,096 and plaintext unary gRPC
at 256 were within 1% on throughput.

The new JSON document route served 54,464/s at 4,096 connections,
GCannon 0.16.1, seed 2026, 15 seconds. All 24 validator cases and
182 sampled live responses passed. The existing baseline handler also
serves the uneven connection profile. With 64,000 sockets open, leaving
only 1,024 active on two workers dropped the rate from 682k to 179k/s.
No busy connection closed. That is within 0.4% of the previous build
in the skewed window. GenHTTP-ioxide managed 987k/s there.

All 13 windows of the plaintext connection ramp passed. At one million
the selected window delivered 250,007/s, p50/p99 of 121/295 µs, 23.99 µs
of server CPU per request and 5.76 KiB per connection, with no errors or
reconnects. Under the same limits morojs held the million at 250,003/s,
140/5,025 µs and 4.64 KiB per connection.

A separate test, `latency-1m`, offers a million requests per second to
1,024 connections. The median p99 over nine runs per build rose from
5.43 to 8.10 ms while both served 995k/s at 6.78 µs of CPU per request.
In the last four runs per build, sampling each worker's time running and
waiting to run, the two medians were 5.55 and 5.59 ms. The worst of those
eight had the longest wait on the run queue and the longest scheduling
delay at the generator. The cause of the earlier difference is open.
On `8gbit` both cleared the full-rate threshold all five times but CPU
per request rose 1.4% and p99 from 264 to 273 µs.

## HttpArena short connections and fixed rates (2026-12-13)

*The entry as released keeps the framework's defaults. Four settings measured
in this section are not in it: see "The entry as released" at the end.*

Follow-up to the production and WebSocket run above. Same Ryzen 7
9800X3D under WSL2, four physical cores with SMT per side, loopback
MTU 1,500. The previous release is the 16f5c16 server at 7bb190a. The
new staged image is 8b337f3. The comparison field comes from HttpArena
e5ffc44 (December 12). All rates below were measured locally.

Each throughput cell is the median of four fresh runs, two in each
order, with 2 seconds of warmup and 8 seconds measured. GCannon 0.16.1
reconnected after ten messages or requests. The TLS client was wrk
using the seven rotating JSON requests.

| Profile | Connections | Previous /s | New /s | Peer | Peer /s | vs peer |
|---|---:|---:|---:|---|---:|---:|
| Short-lived WebSockets | 512 | 807,924 | 832,715 | dusty | 828,677 | +0.49% |
| Short-lived WebSockets | 4,096 | 766,235 | 795,076 | dusty | 779,672 | +1.98% |
| Short-lived WebSockets | 4,096 | 766,235 | 795,076 | mq-bridge | 784,009 | +1.41% |
| Limited HTTP/1 | 4,096 | 790,555 | 833,836 | GenHTTP-ioxide | 798,806 | +4.39% |
| JSON over TLS | 4,096 | 448,973 | 527,615 | ntex | 473,448 | +11.44% |
| JSON over TLS | 4,096 | 448,973 | 527,615 | morojs | 467,646 | +12.82% |

The two-size mean for short-lived WebSockets was 813,896/s against
804,174 for dusty (+1.21%). The ranges overlapped at both sizes. At
512 connections dusty still had a lower p99 and a smaller memory peak.
A difference this small needs a repeat on the actual host.

### Where the gains came from

The entry uses the linked AWS-LC SHA-1 implementation for the handshake.
Both images set `MOJO_HTTP_DELAY_ACK=1` for accepted plaintext TCP
connections on Linux. When a request or WebSocket message is incomplete
the server asks for an immediate ACK before waiting. Pure ACKs per
connection dropped from 2.0 to about 1.1 for short-lived WebSockets at
512 and from 2.0 to 1.0 for limited HTTP/1.

An upgrade takes an input buffer of the size it returns to the pool.
Starting the 101 in a 256-byte output buffer when no output is pending
saved another 61 MiB of anonymous memory at 16,384 live WebSockets
(216.9 to 155.7 MiB). Two runs per build checked every handshake and
binary echo, plus 736 frames per run across length boundaries. Reducing
space behind the handshake as well hurt short-lived throughput at both
sizes. The extra poll for the number of queued input bytes could go
away altogether. The frame reader already has room behind the request
head and the transport uses all the free space. Skipping that poll and
the decoder on empty input saved 4% of user instructions per short-lived
frame. Across all changes, instructions fell 25% and 26% at the two sizes.

The TLS reader can take the last authenticated record in place. With
eight CPUs detected automatically, the HTTP/1 TLS listener uses five
workers. Server CPU for JSON over TLS fell from 12.16 to 8.93 µs per
request. Its p99 rose from 9.40 to 13.23 ms, against 59.40 ms for ntex
and 41.51 ms for morojs. Six workers traded some rate for lower p99
in the separate worker sweep. See [listener settings](httparena/README.md).

### Fixed rates

These are medians of four runs per build. The earlier starting point
85fedd4 is included to check the two regressions recorded above. Each
score uses the pinned Arena formula and only the four builds for that
profile. Scores from a different comparison field are not interchangeable.

| Profile | Build | Requests/s | CPU µs/req | Mean µs | p99 µs | Score |
|---|---|---:|---:|---:|---:|---:|
| latency-1m | 85fedd4 | 993,759 | 6.82 | 815.7 | 7,577 | 92.77 |
| latency-1m | previous | 994,787 | 6.83 | 565.1 | 3,093 | 99.98 |
| latency-1m | new | 995,008 | 6.84 | 573.9 | 3,601 | 99.17 |
| latency-1m | GenHTTP-ioxide | 994,889 | 7.42 | 1,479.0 | 27,712 | 77.60 |
| 8gbit | 85fedd4 | 49,610 | 48.54 | 170.7 | 250.0 | 93.26 |
| 8gbit | previous | 49,571 | 47.29 | 177.1 | 273.0 | 93.69 |
| 8gbit | new | 49,523 | 42.22 | 167.2 | 260.5 | 99.85 |
| 8gbit | lute | 49,565 | 77.62 | 182.8 | 295.5 | 75.62 |

All 16 TLS echo trials cleared 47,500/s. CPU per request drove the
recovery in score. P99 remained 10.5 µs above 85fedd4.

At a million GETs/s the new p99 ranged from 3.009 to 12.948 ms over
the four 20-second runs. The previous build ranged from 3.039 to
3.473 ms. The original slowdown from 85fedd4 to the previous build
did not repeat, but the new median was 0.508 ms higher than the
previous build here. Across the 16 trials, p99 tracked the largest
total time a server worker spent waiting to run (Spearman 0.93).
This association alone cannot distinguish scheduler load from the
server's effect on it.

Four more 20-second trials per setting on the same staged binary gave
p99 medians of 3.844 ms with delayed ACKs enabled and 5.275 ms with
them disabled. The slowest p99 was 14.604 and 79.968 ms respectively.
Disabling the option did not reliably fix the tail. Seven plaintext
workers improved both the fixed-rate and short-lived results here.
At 4,096 persistent connections the same setting lost 16.0% of GETs,
16.3% of WebSocket echoes and 17.4% of pipelined echoes. Keep eight
by default. Use `H1_WORKERS` for the separate plaintext setting.

A second client (GCannon at 1M/s, 1,024 connections) gave 6.295 ms
median p99 on the staged build and 2.810 ms on the previous one in
four runs each. CPU per completion was within 0.2%. The two slower
staged runs had a worker with 267 and 277 ms of cumulative run-queue
wait, against 54 and 77 ms in the faster two. Two trials with delayed
ACKs off gave 5.075 ms. These separate trials do not enter the scores.

### Other checks

Against the previous version, the six persistent WebSocket cases
were between −0.05% and +3.33% in rate. Peak memory at 4,096 fell
about 20% for both ordinary and pipelined echoes. The latter's p99
rose 7.4% there. A separate 8 KiB binary client checked every reply
and measured 391,561/s at 64 connections (−0.90%, 479 µs p99 against
501 µs). Compressed JSON fell 0.65% at 4,096 and 0.24% at 16,384.
Unweighted static content over HTTP/1 TLS improved 25.95% at 1,024,
with three trials per build, and its p99 fell from 8.18 to 6.63 ms.

The production stack passed its checks throughout. At 256 connections
the four-run medians rose from 85,934 to 93,603/s. Two of the four
previous runs had an idle nginx worker. Comparing only runs with all
six workers active gave a difference of +0.36%. At 1,024 connections
the two-run medians were 79,935 and 80,767/s (+1.04%).

All 13 windows passed on the way to one million open connections,
with 250,002/s, 313 µs p99, 5.73 KiB per connection and no reconnects
or errors in the selected window. The previous pass recorded 295 µs.

### Static files at the gateway

The first HTTP/2 gateway check fell 13.3% at 1,024 connections. After
seven samples per build both versions showed a wide range. Both were
within 0.3% of morojs on the average of the two size medians. Reusing
open files from the read-only mount, as in the production stack,
helped both gateways. This affects only the static alias. File entries
are valid for one second and removed after a minute of inactivity.

These are four-run medians against the same staged server with the
original nginx configuration. Two blocks reversed the order and gave
each size six seconds per run.

| Gateway | Connections | Original /s | Reuse /s | Rate change | nginx CPU change per request |
|---|---:|---:|---:|---:|---:|
| HTTP/2 | 512 | 60,272 | 63,404 | +5.20% | −5.04% |
| HTTP/2 | 1,024 | 56,145 | 65,416 | +16.51% | −14.71% |
| HTTP/3 | 64 | 54,735 | 55,811 | +1.97% | −2.13% |
| HTTP/3 | 256 | 55,930 | 57,594 | +2.98% | −2.79% |

The HTTP/2 ranges at 1,024 overlapped. At 512 all four runs with reuse
beat all four without. Each of the four configurations passed 205
checks on the TCP listener including identity, gzip, ranges,
conditional responses, replacement and removal. HTTP/2 and HTTP/3
timed requests completed with no errors.

In the separate local comparison with morojs, two trials per size and
build, the mean of the two size medians was 67,607 against 61,858/s
on HTTP/2 (+9.29%) and 56,978 against 55,056/s on HTTP/3 (+3.49%).
These results use the gateway configurations at e8df900, with the
same staged server as the direct comparisons above.

## The entry as released (2026-12-13)

HttpArena's entries are declared `mode: standard`: the framework's
defaults, and only the settings its own production guide recommends. Four
things the two sections above measured are outside that, and the released
entries do not have them:

- five workers on the HTTP/1 TLS listener when eight CPUs are seen. No
  profile on HttpArena's machine gives the server eight CPUs (the database
  profiles give 32, the rest 64), so the rule could only ever change a
  local number: it is where the 17% on JSON over TLS above came from;
- `MOJO_HTTP_DELAY_ACK=1` in the images;
- the build option `-D MOJO_HTTP_AWSLC_SHA1=1`;
- nginx's `open_file_cache` on the static mount, which serves a replaced
  file's old bytes for up to a second.

The library keeps the delayed-ACK setting and the SHA-1 option, off unless
asked for. The entry with Caddy at the edge is gone as well: it ran the two
gateway profiles at a quarter to a half of nginx's rate.

What that leaves, measured with HttpArena's own driver at `e5ffc442`
(gcannon 0.16.1), main at `85fedd4` against the released entry, two passes
each in the order new, main, main, new. Server on CPUs 0-7 (four cores and
their siblings), load generators on 8-15, loopback at its default MTU, host
untuned. Requests a second, the mean of the two passes:

| Profile | Connections | main | released | change |
|---|---:|---:|---:|---:|
| baseline | 4,096 | 1,207,782 | 1,214,344 | +0.5% |
| limited-conn | 4,096 | 621,515 | 633,268 | +1.9% |
| json (new upstream) | 4,096 | | 56,452 | |
| json-comp | 4,096 | 305,018 | 307,803 | +0.9% |
| json-comp | 16,384 | 247,052 | 248,194 | +0.5% |
| json-tls | 4,096 | 477,592 | 479,557 | +0.4% |
| static-tls | 1,024 | 287,530 | 285,207 | -0.8% |
| async-db | 1,024 | 67,004 | 67,846 | +1.3% |
| fortunes | 1,024 | 98,652 | 99,180 | +0.5% |
| baseline-h2 | 256 | 7,048,081 | 7,063,558 | +0.2% |
| baseline-h2 | 1,024 | 6,956,172 | 6,955,306 | 0.0% |
| static-h2 | 256 | 1,097,206 | 1,114,943 | +1.6% |
| static-h2 | 1,024 | 863,775 | 868,420 | +0.5% |
| baseline-h2c | 256 | 7,711,372 | 7,704,804 | -0.1% |
| baseline-h2c | 1,024 | 7,619,872 | 7,664,298 | +0.6% |
| baseline-h2c | 4,096 | 7,128,423 | 6,991,413 | -1.9% |
| json-h2c | 1,024 | 2,837,265 | 3,043,234 | +7.3% |
| json-h2c | 4,096 | 2,619,022 | 2,749,932 | +5.0% |
| baseline-h3 | 64 | 2,352,309 | 2,353,332 | 0.0% |
| static-h3 | 64 | 436,498 | 440,406 | +0.9% |
| unary-grpc | 256 | 3,808,660 | 3,801,846 | -0.2% |
| unary-grpc | 1,024 | 3,723,048 | 3,701,627 | -0.6% |
| unary-grpc-tls | 256 | 3,640,688 | 3,622,997 | -0.5% |
| unary-grpc-tls | 1,024 | 3,523,813 | 3,543,222 | +0.6% |
| echo-ws | 512 | 1,310,249 | 1,312,505 | +0.2% |
| echo-ws | 4,096 | 1,259,826 | 1,269,276 | +0.8% |
| echo-ws | 16,384 | 926,938 | 947,725 | +2.2% |
| echo-ws-pipeline | 512 | 18,531,748 | 18,921,952 | +2.1% |
| echo-ws-pipeline | 4,096 | 17,732,813 | 18,309,350 | +3.3% |
| echo-ws-pipeline | 16,384 | 12,951,979 | 13,597,860 | +5.0% |
| echo-ws-limited | 512 | 648,573 | 647,013 | -0.2% |
| echo-ws-limited | 4,096 | 618,625 | 618,219 | -0.1% |

Thirty-one settings: the median change is +0.5%. The one below -1% is
baseline-h2c at 4,096, where one of the released entry's two passes read 4%
under the other. The gains are where the library changed: the HPACK slots
(json-h2c) and the one-pass frame decoder (pipelined echo). JSON over TLS,
limited connections and short-lived WebSockets are level with main: their
gains above were the four settings.

Peak memory fell where WebSockets are held: echo at 4,096 connections 167
to 125 MiB, connections of ten messages 108 to 64 MiB at 512 and 202 to
140 MiB at 4,096 (means of the two passes). JSON over TLS, 192 to 182 MiB.

Fixed rates, each pass: latency-1m 7.17 and 7.17 us of CPU a request on
main with p99 9.1 and 9.7 ms, 7.15 and 7.15 us released with p99 10.1 and
9.7 ms; 8gbit 47.7 and 46.4 us on main, 46.3 and 46.3 us released, p99 263
and 277 us against 267 and 260; latency-10k 45.2 and 45.7 us against 46.2
and 45.2. The wider p99 at a million requests a second that the section
above left open does not show as a difference between the two here: on
these eight CPUs both run at nine to ten milliseconds.

The proxied profiles, both entries on the same twelve CPUs split in each
one's own proportions (main: nginx 5, Redis 1, authsvc 2, server 4;
released: 7, 1, 2, 2), load generators and PostgreSQL on the other four:

| Profile | Connections | main | released | change |
|---|---:|---:|---:|---:|
| gateway-64 | 512 | 65,704 | 70,255 | +6.9% |
| gateway-64 | 1,024 | 30,203 | 30,757 | +1.8% |
| gateway-h3 | 64 | 123,614 | 124,438 | +0.7% |
| gateway-h3 | 256 | 117,666 | 116,900 | -0.7% |
| production-stack | 256 | 58,662 | 101,580 | +73.2% |
| production-stack | 1,024 | 48,086 | 87,107 | +81.2% |

No response was a 5xx in any run. The production stack's gain is its
configuration on equal CPUs: the larger share for nginx, a request limit
that no longer closes busy connections, upstream connections retired before
the server's idle timeout, one pipelined Redis connection a worker. Its
split for the 64-CPU machine (36, 2, 10, 16) is still an estimate: nothing
here has 64 CPUs.

Not in this comparison: `async` and `uneven-con` (more connections than this
host's untuned port range) and `connections-1m` (its own tool).

### The compliance suites

HttpArena's opt-in protocol suites, run here with its `scripts/spec.sh`
against the released entry (the `/spec` route they call is in the entry's
server; its validator checks the route on 8080, 8443 and 8082: 161 checks
pass with it, none fail):

| Suite | Tool | Passed | What missed |
|---|---|---:|---|
| HTTP/1.1 | Http11Probe `d91311d` | 169 of 170 | A chunk size of more than fifteen hex digits is answered 413 and the connection closed; the probe wants 400. *Since `3167585`: 400, and 170 of 170.* |
| HTTP/2 | h2spec 2.6.0 | 145 of 146 | An invalid preface on the cleartext port, which also speaks HTTP/1.1, is answered as the HTTP/1.1 request it then is. On the TLS port the case passes. |
| WebSocket | Autobahn 25.10.1 | 127 of 244 | One behaviour, 117 times: after a protocol failure the server sends its close frame and leaves the TCP connection for the client to close (Autobahn waits a second, closes it, and scores the close "failed by client"). The frames' handling is right in every case. *Since `94fb084` the server ends its side once the close frame is out: 244 of 244.* |
| HTTP/3 | h3spec v0.1.15 | 54 of 85 | The server refuses or ignores what it should, but does not close with the error the standard names: eight transport cases (reserved bits, a frame on a stream of the wrong kind, a packet with no frames) and twenty-three HTTP/3 and QPACK ones (malformed requests answered instead of reset, critical streams, push identifiers). |

The entry subscribed to the first two when this was measured. Since then
each miss has been put right, and the entry takes all four suites. On the
commit that added the last of them (`7c82359`, upstream's validator 161
checks passed and none failed):

| Suite | Passed | What changed |
|---|---:|---|
| HTTP/1.1 | 170 of 170 | The chunk size above; and eight of the probe's fifteen warnings, below. |
| HTTP/2 | 146 of 146 | The entry's port 8082, which the h2c profiles alone use, is a listener for HTTP/2 alone (`ServerConfig.h1` off): what doesn't open with the preface is closed. A port shared with HTTP/1.1 still answers it as HTTP/1.1, which is right for it. |
| WebSocket | 244 of 244 | The server ends its side after a failure. Four cases (6.4.1 to 6.4.4) are "non-strict": text that stops being UTF-8 partway is failed, though not at the byte where it does. |
| HTTP/3 | 85 of 85 | QUIC's and HTTP/3's refusals carry the errors the standards name: a malformed request is reset with H3_MESSAGE_ERROR where it was answered 400, critical streams and control frames are held to their rules, trailers are read and checked. |

Http11Probe's 170 passes held fifteen it marks as warnings: answers the
standard allows and the probe would rather were stricter or kinder. Eight
were worth a change and are gone: a chunk extension that is a bare
semicolon, has a character no token has, or is white space with no
semicolon is refused (three cases); one empty line before the request
line is skipped; `OPTIONS *` is answered 204; an unknown method 501; an
empty `Host` beside an absolute-form target is accepted, the target
carrying the authority; a `Transfer-Encoding` that begins with a comma is
400. Seven stay, as answers this server means: two `Content-Type` fields
are the application's to judge; a 100 KB method is a head too large (431)
before it is a bad method; `%00` and `%0d%0a` in a path are valid escapes
of a path that isn't there (404), and nothing here decodes a path into a
header; `Content_Length` and `Transfer_Encoding` are fields of their own,
passed on as sent and never read as the framing fields; and a WebSocket
upgrade of another version is not an upgrade, so the route answers as it
does any GET, where the probe would like a 426.

What the HTTP/3 changes cost a request was measured before they went in
(HttpArena's baseline over HTTP/3, one connection a client thread, the
server's own instructions a request): 17,530 before them, 18,130 with
them, 17,610 after two changes. All of it came with one commit. Its check
that a request names its origin searched the request's fields, where the
function that builds the head has the answer in hand: the rule is checked
there. And the field decoder, called from a second place for trailers,
was no longer compiled into the request's path: it is again. The rate is
the same within what runs differ by (1.31 to 1.32 million requests a
second on both).

An independent read of the HTTP/3 changes found two older faults beside
them, both fixed with them: the server's control stream was dropped once
its SETTINGS were acknowledged, so a graceful shutdown's GOAWAY was never
sent; and a stream the client reset never gave its unread bytes back to
the connection's flow control.

### The resilience suite

HttpArena's opt-in attacks (`scripts/resilience.sh`), each against a fresh
container held to 4 GiB and two CPUs, here with 20,000 attacking
connections where its own machine uses 32,768 (this host's port range is
untuned). Thirty-two of the thirty-seven it could run were survived: the
server kept answering its liveness probe, memory stayed bounded, nothing
hung or crashed. Among them every HTTP/2 flood (CONTINUATION, HPACK bomb,
rapid reset, settings, ping, empty frames), the header and chunk-extension
floods, slow bodies and headers, the TLS handshake flood, the abort storm
and descriptor exhaustion.

Five ended with the container out of memory:

| Attack | What it does |
|---|---|
| slow-read | asks for responses and does not read them |
| pipelining-flood | sends requests one after another and does not read the answers |
| window-stall | HTTP/2 streams whose flow-control window is never opened |
| tiny-chunk-flood | request bodies in one-byte chunks on every connection |
| ws-fragment-bomb | WebSocket messages in fragments that never finish |

They are one gap seen five ways. What a connection may hold is bounded (a
send queue, a body's limit, a message's limit), and the bounds are
generous; nothing bounded what all of a worker's connections hold
together, so twenty thousand connections each within its own limit pass
4 GiB. Sampled by kind twice a second (`anon` is the server's heap, `sock`
the kernel's socket buffers, both charged to the container), the last
reading before the kill:

| Attack | Seconds to the kill | anon, MiB | sock, MiB |
|---|---:|---:|---:|
| slow-read | 3 | 2,225 | 1,236 |
| pipelining-flood | 3.5 | 3,342 | 552 |
| window-stall | 2 | 3,746 | 5 |
| tiny-chunk-flood | 5 | 3,261 | 440 |
| ws-fragment-bomb | 3 | 3,236 | 645 |

A heap histogram of three of them, at a size that fits: the pipelining
flood holds 690 KiB a connection (the send queue, the send in flight,
input read ahead); a stalled HTTP/2 stream 22 KiB, a hundred of them a
connection; the slow reader's memory is the kernel's, 175 KiB a
connection here, until the kernel stops taking it and the send queue
fills. (This host's loopback MTU is 65,536; the suite's own machine runs
1,500, where the kernel's share should be less.)

**With the memory budget** (`ServerConfig.memory_budget`, on by default;
docs/DEPLOYING.md has the rules): the server compares the kernel's own
count of what the container holds with three quarters of its limit, and
past that closes the connections holding the most. All thirty-seven are
survived, on the whole suite and on two more passes of these five:

| Attack | Peak, MiB of 4,096, three passes | Liveness probes failed |
|---|---|---|
| slow-read | 3,091, 3,084, 3,086 | none |
| pipelining-flood | 3,103, 3,099, 3,137 | 1 of 19, 1 of 19, 1 of 21 |
| window-stall | 3,359, 3,335, 3,393 | none |
| tiny-chunk-flood | 3,182, 3,130, 3,101 | none |
| ws-fragment-bomb | 3,302, 3,269, 3,245 | none |

The budget is 3,072 MiB there; what is over it is what arrives between
one look and the next and what a shed takes to give back. The pipelining
flood loses a probe or two in its first seconds in every pass, with and
without the budget's later rules (the suite counts an attack as survived
with up to half its probes lost). A build that times its workers shows
where the time goes: with four thousand tasks ready on each of the two
workers, a task waits up to a quarter of a second for its turn, a walk of
the connections takes 2 to 6 ms, and the probe that failed connected in
under a millisecond and had no byte of an answer two seconds later. A new
connection needs several turns before it is answered, behind the
thousands dialled just before it. That is the flood's weight on two CPUs,
and what shortens a turn there (a connection working through a deep
pipeline giving way sooner) is the next thing to measure.

Three things the measurements decided, each of which was first built the
other way and failed:

- **The trigger is the kernel's count, the choice of what to close the
  server's own.** A count of its own buffers does not see the kernel's
  share or another process's; the kernel's count does not come down when
  a shed frees memory, because the allocator keeps pages (62 MiB held, 19
  of 24 groups dropped, 11 MiB live, and the count stayed at 30 for the
  two seconds it was watched). So after a shed the server closes more only
  when more is held than the shed left, or when its connections' own
  total, added up once a second, has grown.
- **The look is between tasks, not a task.** A task with a timer was late
  behind thousands of runnable ones (peaks of 3.3 to 3.9 GiB) and woke
  every idle worker; a look between batches of 256 tasks was late by a
  batch (3.7 GiB); a batch cut to four made the worker reap input faster
  than it dealt with it (two attacks killed). Near the budget the look
  comes after every four tasks of an ordinary batch.
- **Connections are closed only when they are what fills the memory.** A
  server whose own memory passes the budget, a model it has loaded, would
  otherwise have every connection of 16 KiB or more reset for ever.

What it costs a server that never reaches its budget, main against the
budget on five loads, four runs each in both orders (the server's own
instructions a request, and the rate):

| Load | Instructions a request | Requests a second |
|---|---|---|
| baseline, 512 connections | 5,268 to 5,255 | 1.376M to 1.384M |
| json-comp, 512 | 239.3k to 240.1k (+0.3%) | 252.8k to 250.7k |
| HTTP/2 cleartext, 256 | 6,064 to 6,072 | 8.64M to 8.63M |
| baseline over HTTP/3, 8 | 17,539 to 17,550 | 1.292M to 1.308M |
| static over HTTP/2, 256 | 33,336 to 33,513 (+0.5%) | 1.111M to 1.117M |

Nothing outside what two runs of one build differ by.

The entry opts into the suite. Six more attacks need a `/parse` route the
entry does not have yet (decompression, hash collisions, JSON nesting and
big numbers, multipart).

## JSON on Mojo 1.3

On 20 December 2026 we compared the same HTTP Arena application at two
library revisions. Both used the `9710545` adapter, build flags, defaults
and pinned Mojo 1.3 toolchain. `7d2bda4` includes the router, request
decoding, HTTP/2 dispatch, HPACK and JSON writer changes up through the
reservation of space for nested fields. This measures their combined
effect. Later changes are outside this comparison.

The workload is the `json-h2c` URI list from
[HTTP Arena at `3433ebf3`](https://github.com/http-arena/HttpArena/tree/3433ebf3eb09a8be177a36f4fe1f0b130abbd6f9).
The handler reads the count and multiplier, computes the totals and
serializes a new response for each request. The client command was

```sh
h2load -i /requests/json-h2c-uris.txt -p h2c -c 4096 -t 64 -m 32 -D 5s
```

The server ran on logical CPUs 0–7 and the client on 8–15 on one Ryzen
7 9800X3D under WSL2. Each build had one server start and three timed
attempts, 15 seconds apart, without a warmup. We ran `9710545` first.
Rates use successful responses divided by measured duration. CPU columns
give average logical CPUs used. The last two columns give server CPU
microseconds per response from the container counters.

| Revision | Attempt | Requests/s | p99 | Server CPUs | Client CPUs | User µs | System µs |
|---|---:|---:|---:|---:|---:|---:|---:|
| `9710545` | 1 | 2,543,778.5 | 58.56ms | 7.492 | 5.038 | 2.11275 | 0.93754 |
| `9710545` | 2 | 2,538,342.0 | 54.48ms | 7.467 | 5.062 | 2.14669 | 0.89432 |
| `9710545` | 3 | 2,541,211.1 | 54.55ms | 7.493 | 5.035 | 2.17226 | 0.87868 |
| `7d2bda4` | 1 | 3,223,056.1 | 64.73ms | 7.227 | 7.441 | 1.44572 | 0.86697 |
| `7d2bda4` | 2 | 3,092,646.5 | 89.09ms | 7.337 | 7.604 | 1.44382 | 0.99761 |
| `7d2bda4` | 3 | 3,293,470.5 | 59.18ms | 7.341 | 7.58 | 1.43549 | 0.86866 |

All six attempts completed without request failures. The best rate rose
29.5%. Server user time fell on all three attempts. Client use rose to
7.58 of eight logical CPUs on the fastest attempt and p99 varied more
across the three runs. The client has little spare capacity at these
rates. These are local measurements on one host.

## POST JSON on four logical CPUs

On 21 December 2026 we compared three library revisions on one Ryzen 7
9800X3D under WSL2. The server used CPUs 0–3 and the client used CPUs
4–15 with eight threads. All three builds used the same pinned 1.3
compiler and server application. `9710545` is the original 1.3 checkout.
`bc81fb0` includes the earlier buffer and routing changes. `94a4e94`
adds the new `JsonDocument` implementation.

The client draws from 4,096 generated requests. For every request the
handler parses the whole document, reverses each array, rotates it by the
number in the URL and writes the document back. We used HTTP Arena
`3433ebf3` and gcannon v0.16.1 over loopback at MTU 1,500.
Each server started fresh. The client ran for 15 seconds to warm it up
and then measured another 15 seconds with 4,096 connections, one request
in flight per connection and up to 25 requests on each.

```sh
gcannon http://localhost:8080 --raw-dir /requests/json --seed 2026 -c 4096 -t 8 -d 15s -p 1 -r 25
```

The table shows the three builds with the pinned compiler from a larger
comparison in their original order. The second round reversed the order.
Rates use completed responses divided by the client duration. Server CPU
time comes from the container's cgroup around that client run, including
startup and shutdown of the load generator. Divide by completions for CPU
time per response.

| Round | Revision | Completed | Requests/s | p99 (ms) | Server CPU (µs) | Checked |
|---:|---|---:|---:|---:|---:|---:|
| 1 | `9710545` | 657,556 | 43,837.1 | 255.00 | 58,314,918 | 136 |
| 1 | `bc81fb0` | 657,627 | 43,841.8 | 260.60 | 58,382,822 | 148 |
| 1 | `94a4e94` | 913,387 | 60,892.5 | 194.50 | 57,140,123 | 201 |
| 2 | `94a4e94` | 912,433 | 60,828.9 | 195.20 | 57,218,482 | 205 |
| 2 | `bc81fb0` | 676,076 | 45,071.7 | 247.50 | 58,397,578 | 148 |
| 2 | `9710545` | 661,340 | 44,089.3 | 257.60 | 58,334,292 | 145 |

All 4,478,419 completed responses had a 2xx status. The live JSON checker
verified 983 sampled results with no mismatches or checker errors. Against
`bc81fb0`, throughput rose 36.9%, server CPU per response fell 28.5% and
p99 fell 23.3%. Against `9710545`, throughput rose 38.4%, server CPU per
response fell 29.2% and p99 fell 24.0%. These are geometric means of the
two paired ratios on this machine.

## HTTP/2 on four logical CPUs

On 20 December 2026 we compared two later revisions with the original
Mojo 1.3 checkout `9710545`. All used its pinned compiler, the same Arena
application and the default server settings. The server ran on CPUs 0–3
of a Ryzen 7 9800X3D under WSL2. The load generator ran on separate cores
on the same machine. The client used the request lists from HTTP Arena
`3433ebf3` over loopback.

Each row is a fresh server. The table follows run order within each
comparison. Rates divide successful completions by the elapsed duration
reported by h2load, including setup. The last column is the container's
CPU time over the measurement window. Divide by completions to get the
cost per response. Changes below use the geometric mean of the ratios
from each round. They include all changes since `9710545`.

### JSON at 4,096 connections

The client used CPUs 8–15. We sampled socket progress on CPU 6 every two
seconds starting at second one. Each run started without a warmup.

```sh
h2load -i /requests/json-h2c-uris.txt -p h2c -c 4096 -t 8 -m 32 -D 13s
```

| Round | Revision | Seconds | Completed | Requests/s | p99 (ms) | Server CPU (µs) |
|---:|---|---:|---:|---:|---:|---:|
| 1 | `9710545` | 13.17 | 18,842,144 | 1,430,686.7 | 118.96 | 51,779,505 |
| 1 | `b753024` | 13.17 | 26,927,258 | 2,044,590.6 | 83.22 | 51,496,789 |
| 2 | `b753024` | 13.22 | 27,131,936 | 2,052,340.1 | 77.25 | 51,505,446 |
| 2 | `9710545` | 13.20 | 18,774,752 | 1,422,329.7 | 115.93 | 51,822,219 |

All four runs finished without errors. Throughput rose 43.6% and server
CPU time per response fell 30.8%. Request p99 fell 31.7%.

### Static files at 1,024 connections

The client used CPUs 4–15. We first ran the same command with `-D 2s`
to warm the server. Each build occupied each position once in a six-build
rotation. This table includes the original checkout and `40e7735` from
each round.

```sh
h2load -i /requests/static-h2-uris.txt -H 'Accept-Encoding: br;q=1, gzip;q=0.8' \
  -c 1024 -t 64 -m 32 -D 8s
```

| Round | Revision | Seconds | Completed | Requests/s | p99 (ms) | Server CPU (µs) |
|---:|---|---:|---:|---:|---:|---:|
| 1 | `9710545` | 8.12 | 3,319,239 | 408,773.3 | 123.60 | 32,133,081 |
| 1 | `40e7735` | 8.14 | 4,970,090 | 610,576.2 | 61.90 | 32,242,246 |
| 2 | `40e7735` | 8.17 | 4,984,402 | 610,085.9 | 62.95 | 32,258,950 |
| 2 | `9710545` | 8.12 | 3,355,397 | 413,226.2 | 122.71 | 32,166,445 |
| 3 | `40e7735` | 8.13 | 4,925,870 | 605,888.1 | 63.28 | 32,201,883 |
| 3 | `9710545` | 8.12 | 3,372,782 | 415,367.2 | 128.17 | 32,116,389 |
| 4 | `9710545` | 8.12 | 3,364,473 | 414,344.0 | 124.85 | 32,200,303 |
| 4 | `40e7735` | 8.13 | 4,982,743 | 612,883.5 | 60.50 | 32,241,539 |
| 5 | `40e7735` | 8.13 | 4,965,538 | 610,767.3 | 59.64 | 32,181,026 |
| 5 | `9710545` | 8.14 | 3,386,949 | 416,087.1 | 120.65 | 32,174,910 |
| 6 | `9710545` | 8.12 | 3,409,708 | 419,914.8 | 119.51 | 32,063,112 |
| 6 | `40e7735` | 8.13 | 4,935,778 | 607,106.8 | 61.02 | 32,230,359 |

All twelve runs finished without errors. Throughput rose 47.0% and server
CPU time per response fell 31.9%. Request p99 fell 50.1%. These local
measurements use fewer server CPUs and a different processor from the
published Arena runs.

## Uneven load on eight workers

On 21 December 2026 we measured what a server does when a few of its
connections carry all the traffic and they are all two workers' (see
[Workers and CPUs](../docs/DEPLOYING.md#workers-and-cpus)). The load is
HTTP Arena's uneven-con at an eighth of its size: 8,000 keep-alive
connections send the baseline GET in a closed loop for a ten-second window,
the even one. The generator (gcannon 0.16.1, `--skew-keep 2`) then reads
which of the server's CPUs answers each connection. The connections of all
but two CPUs go quiet, and a set number stay busy on those two, half on
each. Ten seconds later it measures the same window again, the skewed one.

The server ran on CPUs 0–7 of a Ryzen 7 9800X3D under WSL2 with eight
workers, the generator on CPUs 8–15 with eight threads, over loopback in
the server's network namespace. `bc81fb0` keeps every connection on the
worker that accepted it. `9446aae` hands connections from a busy worker to
idle ones. Both were built with the pinned compiler and ran the Arena
application with default settings. Server CPU is the container's over each
window. Each row is a fresh server.

| Busy connections | Revision | Even window (req/s) | Skewed window (req/s) | Server CPU, skewed | p99, skewed (µs) |
|---:|---|---:|---:|---:|---:|
| 64 | `bc81fb0` | 1,307,608 | 146,937 | 199% | 640 |
| 64 | `9446aae` | 1,284,967 | 914,877 | 729% | 166 |
| 64 | `9446aae` | 1,309,428 | 983,048 | 741% | 146 |
| 256 | `bc81fb0` | 1,295,533 | 172,172 | 195% | 2,098 |
| 256 | `9446aae` | 1,299,098 | 1,429,815 | 797% | 378 |
| 256 | `9446aae` | 1,299,662 | 1,418,034 | 797% | 407 |
| 1,024 | `bc81fb0` | 1,292,502 | 171,956 | 191% | 8,003 |
| 1,024 | `bc81fb0` | 1,282,401 | 179,232 | 189% | 7,857 |
| 1,024 | `9446aae` | 1,280,244 | 1,418,932 | 795% | 1,062 |
| 1,024 | `9446aae` | 1,305,868 | 1,426,405 | 793% | 1,402 |

Every run finished without a failed request or a reconnect, and the server
closed no busy connection. Without the hand-off two workers answer
everything and six sleep. With it all eight work: six to seven times the
requests with 64 busy connections, and about eight times with 256 or 1,024,
where the skewed window is a little faster than the even one because fewer
connections share each worker. With 64 connections each worker ends up
with about eight, and how evenly they fall varies from run to run: 0.87 to
1.30 million a second over six runs of this and the two revisions before
it. In every run the idle timeout (five seconds by default) closed the
quiet connections, with either revision.

### Requests that cost much more than others

A worker can also fall behind with no more requests than the rest, when the
ones it gets are expensive. We measured that with the load HTTP Arena has
proposed as uneven-cost, at an eighth of its size: all 8,000 connections
send four requests a second each, and 256 of them ask for a request that
keeps the worker's thread busy for 5 ms. For this measurement only, the
Arena application was given that route (`GET /spin/5000`) on both
revisions. In the even window the 256 are spread over the workers. Then
the generator puts them all on two workers, waits 60 seconds and measures
again. Each of the two is then asked for two and a half times the
processor time it has.

| Revision | Window | Costly requests answered | Their p50 (ms) | Their p99 (ms) | Other requests' p50 (ms) | Other requests' p99 (ms) |
|---|---|---:|---:|---:|---:|---:|
| `bc81fb0` | Even | 99.99% | 9.1 | 32.5 | 5.3 | 31.3 |
| `bc81fb0` | Skewed | 37.8% | 784.0 | 913.8 | 0.1 | 885.5 |
| `9446aae` | Even | 100% | 8.3 | 44.1 | 5.1 | 37.5 |
| `9446aae` | Skewed | 99.99% | 22.2 | 112.3 | 8.1 | 93.2 |
| `9446aae` | Even | 100% | 9.5 | 59.3 | 6.7 | 56.0 |
| `9446aae` | Skewed | 100% | 18.9 | 76.8 | 9.2 | 71.4 |

Without the hand-off the two workers answer little more than a third of the
costly requests, a second late, and the cheap requests that share those
workers wait with them. With it every request is answered. Over a run of
about 100 seconds the server moved some 2,400 connections.

This load is why a worker measures itself over a quarter of a second
before it compares itself with the others. With a window of 20 ms, which
was enough for the load of small requests above, a 5 ms request is a
quarter of a window: each worker read as idle in one window and full in the
next, and the workers handed 1,000 to 2,000 connections a second to
whichever had just looked idle, evenly loaded or not. The median latency
of the even window was then 17 ms where it is 5 ms.

### Even loads

On even loads the hand-off has nothing to do, and should cost nothing. The
table gives user-space instructions per request for the same two revisions
on Arena's baseline and compressed-JSON loads, eight workers, two runs
each, with the request rates beside them.

| Load | Connections | `bc81fb0` instructions | `9446aae` instructions | `bc81fb0` req/s | `9446aae` req/s |
|---|---:|---:|---:|---:|---:|
| Baseline | 16 | 5,897 and 5,812 | 5,964 and 5,974 | 167,159 and 158,933 | 159,410 and 162,797 |
| Baseline | 512 | 5,524 and 5,535 | 5,473 and 5,504 | 1,407,308 and 1,400,082 | 1,402,215 and 1,392,398 |
| Baseline | 4,096 | 5,511 and 5,546 | 5,548 and 5,552 | 1,366,823 and 1,366,026 | 1,365,935 and 1,368,324 |
| JSON, compressed | 4,096 | 209,817 and 210,254 | 210,336 and 210,127 | 281,775 and 282,026 | 281,135 and 279,564 |

Instructions differ by 2% at 16 connections, where each request wakes a
worker and the worker now marks that it slept, and by less than 1%
elsewhere. Rates differ by half a percent or less at 512 connections and
more. At 16 connections two runs of one revision differ by more than the
revisions do. Over one of these runs of about fifteen seconds the server
moved 11 connections at 16 and none at 64, 512 or 4,096.

## Every scored load against 0.0.9 (2026-12-21)

The build of 0.0.11 against the release HttpArena last measured, 0.0.9, and
against Plod at the revision its board had on 20 December, on every load the
board scores by throughput. All three are Arena images with their default
settings, on one Ryzen 7 9800X3D under WSL2: the server on CPUs 0 to 3 (0
and 1 for HTTP/3), the load generator on 4 to 15, a loopback with Arena's
1500-byte MTU. Each figure is the mean of two runs of 7 seconds after 2 of
warming up, from two rounds in opposite orders; a build got a fresh server
for each family of loads in each round.

| Load | Connections | 0.0.9 (requests/s) | 0.0.11 | Change | CPU a request | Plod |
|---|---:|---:|---:|---:|---:|---:|
| `async` | 32,000 | 203,600 | 207,123 | +2% | −1% | 225,388 |
| `baseline` | 4,096 | 256,784 | 267,524 | +4% | −4% | 265,024 |
| `baseline-h2` | 256 | 7,066,551 | 8,770,730 | +24% | −19% | 8,445,340 |
| `baseline-h2` | 1,024 | 7,152,567 | 8,772,849 | +23% | −19% | 8,521,518 |
| `baseline-h2c` | 256 | 7,242,254 | 8,889,016 | +23% | −19% | 8,858,266 |
| `baseline-h2c` | 1,024 | 7,312,246 | 9,143,780 | +25% | −20% | 9,024,686 |
| `baseline-h2c` | 4,096 | 6,697,760 | 8,346,170 | +25% | −20% | 8,402,750 |
| `baseline-h3` | 64 | 1,480,894 | 2,210,978 | +49% | −33% | 1,922,714 |
| `echo-ws` | 512 | 259,819 | 261,142 | +1% | −1% | 249,840 |
| `echo-ws` | 4,096 | 264,482 | 283,836 | +7% | −7% | 270,724 |
| `echo-ws` | 16,384 | 203,067 | 201,724 | −1% | 0% | 305,884 |
| `echo-ws-limited` | 512 | 196,690 | 201,334 | +2% | −2% | 191,816 |
| `echo-ws-limited` | 4,096 | 210,610 | 212,227 | +1% | −1% | 205,379 |
| `echo-ws-pipeline` | 512 | 4,042,144 | 4,143,353 | +3% | −3% | 3,858,318 |
| `echo-ws-pipeline` | 4,096 | 4,155,567 | 4,198,170 | +1% | −1% | 3,951,903 |
| `echo-ws-pipeline` | 16,384 | 3,331,204 | 3,212,874 | −4% | +3% | 4,568,652 |
| `json-comp` | 4,096 | 110,730 | 112,628 | +2% | −2% | 110,783 |
| `json-comp` | 16,384 | 106,388 | 109,360 | +3% | −4% | 116,705 |
| `json-h2c` | 1,024 | 1,415,112 | 1,927,584 | +36% | −27% | 1,282,242 |
| `json-h2c` | 4,096 | 1,379,030 | 1,843,758 | +34% | −26% | 1,236,123 |
| `json-tls` | 4,096 | 211,386 | 219,149 | +4% | −4% | 186,886 |
| `limited-conn` | 4,096 | 236,488 | 233,284 | −1% | +1% | 224,100 |
| `static-h2` | 256 | 512,910 | 687,682 | +34% | −25% | 628,259 |
| `static-h2` | 1,024 | 457,473 | 668,180 | +46% | −31% | 610,891 |
| `static-h3` | 64 | 167,169 | 265,119 | +59% | −39% | 152,510 |
| `unary-grpc` | 256 | 4,121,126 | 5,879,856 | +43% | −32% | 4,688,784 |
| `unary-grpc` | 1,024 | 4,146,394 | 5,774,474 | +39% | −29% | 4,612,689 |
| `unary-grpc-tls` | 256 | 4,045,844 | 5,652,219 | +40% | −32% | 4,631,744 |
| `unary-grpc-tls` | 1,024 | 4,001,377 | 5,401,188 | +35% | −28% | 4,468,921 |

A build's two runs are mostly within 5% of each other, but not always:
0.0.9's were 20% apart on `static-h3`, and 7 to 14% on `baseline` and on
`echo-ws` and `echo-ws-pipeline` at 4,096. So a change of a few percent here
is no change: that is `async`, `baseline`, `json-comp`, `json-tls`,
`limited-conn` and all the WebSocket loads. Plod leads clearly on `echo-ws`
and `echo-ws-pipeline` at 16,384 connections, which this release leaves as
they were.

The board's own machine has 64 workers and older cores with less cache, so
these shares do not carry over as they are.
