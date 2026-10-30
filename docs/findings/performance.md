# Performance findings

Apple M4 (4 performance + 6 efficiency cores), load generator on the same
machine. Numbers and methods: [`bench/README.md`](../../bench/README.md).

## P1. The 200k plateau is the host, not the server

Ordinary keep-alive requests (one outstanding per connection) flatten at
about 190-210k requests/s from two workers up, for this server, for the
http-mojo server and for Go `net/http`. With 8-deep pipelining, which makes
each request far cheaper for the client, the servers separate: one worker
does ~535k here (~377k for the other project's), four workers ~620k (~548k).
Splitting the client into several processes did not move the plateau; the
shared loopback stack (R8 in [runtime.md](runtime.md)) and the shared machine
did. Multi-worker scaling of ordinary requests can only be measured with the
client on another machine.

## P2. Kernel time is most of the cost

At one worker, server CPU per hello-world response is 4.3 us, of which 0.44
us is user space; the rest is system calls and the TCP stack (the other
project: 1.56 us user, 3.6 us kernel). Parser and allocation work have a
ceiling of a few tenths of a microsecond per request; the levers are fewer
system calls and fewer sleep/wake cycles.

## P3. More workers on a capped load cost more per response

CPU per response roughly doubles or triples from one worker to four, for
every server measured including Go: each worker sleeps and wakes more often
with smaller batches of events. Not a sign that the runtime fails to run in
parallel: CPU-bound work scales 3.66x on four workers.

## P4. Where a parser's time goes

For a 645-byte request head (~920 ns in the other project's parser), ~515
ns is splitting lines one byte at a time with several checks per byte, ~200
ns a second pass validating header values, the rest name handling. Scanning
632 bytes for line ends costs ~160 ns byte by byte and ~38 ns with 16-byte
SIMD compares. This project's parser is no faster (~1.2 us). Both are
irrelevant for small heads (~120 ns of ~5 us per request) and worth a SIMD
pass for browser-sized ones. Two guesses were tested and wrong: keeping the
loop state in locals and skipping a 2 KiB array reset changed nothing.

## P5. Registering sockets once pays off

Per-wait kqueue registration costs two extra system calls per request (~0.4
us measured) and contends across threads (R8). The other project switched
to persistent registrations: +3-6% throughput, 15-17% less CPU per response
at four workers, mostly system time.

## P6. Mojo 1.2.0 is no slower

Same client and method: HTTP throughput and CPU per response unchanged within
noise; spawn + join 82 -> 67 ns, channel round trip 44 -> 27 ns; timer insert
+ fire 466 -> 486 ns (includes the new stale-timer bookkeeping).

## P7. Corrected: two performance theories that didn't hold

- **Clock reads at ~10% of a busy worker.** From `sample` counts. That
  implied ~20 clock calls per request at 13 ns each; the other project
  measured a faster clock at only ~4 ns cheaper, and noted that switching
  only the reader would mix time domains. **Corrected**: overstated. The
  costs on this Mac: Mojo's `perf_counter_ns` uses `CLOCK_MONOTONIC` (clock
  id 6), about 15 ns per call, as does `CLOCK_REALTIME`.
  `CLOCK_UPTIME_RAW` and `mach_absolute_time` take 5-9 ns
  (`mach_absolute_time` counts ticks; the timebase is 125/3 on Apple
  silicon). Neither advances during system sleep.
- **Per-connection buffer footprint causing a 256-connection slowdown.**
  Shrinking the buffers cut memory 37% and left the slowdown in place.
  **Corrected**: not the cause.

## P8. On Linux the 200k ceiling is gone, and so is most of the kernel cost

In an OrbStack VM on the same M4 (load generator inside the VM, host idle):
~640k req/s on one worker and ~1.2M on four for ordinary keep-alive
requests, 2.7M pipelined x8 on four; Go `net/http` ~210k on one core and
~320k on four. Server CPU per response is 1.3-2 us (0.4-0.6 us of it user
space), against ~4.3 us on macOS, so the user-space difference between the
servers becomes the throughput difference. Four workers going far past the
~200k that every server reached on macOS confirms P1: that ceiling was the
macOS host. At the same load shape the lab's server costs about the same per
response (2.1 us against 1.98). Details: [`bench/README.md`](../../bench/README.md).

**Corrected.** The first Linux numbers recorded here (159-183k on one
worker, 51-75k for Go, with Go called "oddly low") were measured while the
lab's VM rebuilt LLVM/MLIR on the same host for about 40 minutes. Both
servers were starved of CPU. The two VMs share the Mac's cores, so a
benchmark in one is only valid while the other is idle.

## P9. Pipelining was limited by one send per response

With 8-deep pipelining the server read eight requests per `recv` but still
made one `send` per response. Appending responses while more requests are
buffered, and sending the batch before waiting for input, cut that to one
`send` per batch: 2.3-3.2x the throughput at depths 8 and 16 on Linux, with
unpipelined traffic unchanged (2026-10-26; [`bench/README.md`](../../bench/README.md)).
The rule that makes it safe is that nothing pending waits on the client:
the batch goes out before any read wait, at EOF, and before a 100-continue
or a streamed body. Two of the new tests fail if either flush is missing.

## P10. Per-worker listeners didn't pay at four workers

The textbook fix for a listener shared by all workers (every connection
wakes every worker) is one `SO_REUSEPORT` listener per worker. In the VM at
four workers it served ~5% more connections per second with a lower p99,
but cost ~15% more server CPU per connection, and keep-alive throughput was
no better; `EPOLLEXCLUSIVE` made no difference. The herd was small, and an
even spread means more sleep/wake cycles per worker (P3). Not adopted; to
re-test on bare metal with more cores (2026-10-26;
[`bench/README.md`](../../bench/README.md)). Also: strace distorted this
measurement by slowing the server until workers never slept, which hides
exactly the wake-ups being measured.

## P11. TLS on top costs little, and the handshake is cheaper than Go's

With the TLS 1.3 server written in Mojo over AWS-LC's primitives, an HTTPS
keep-alive response costs ~2.1 us of server CPU against ~1.8 us for plain
HTTP, and one worker serves ~2.5x what Go's `net/http` + `crypto/tls` does
on one core. A full handshake with X25519MLKEM768 and an ECDSA signature
costs ~80 us against Go's ~175 us (which includes session tickets). The
records are sealed and opened in place in the connection's own buffers,
and the expensive arithmetic is AWS-LC's assembly (2026-10-26;
[`bench/README.md`](../../bench/README.md)).

