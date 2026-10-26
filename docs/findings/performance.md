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
  only the reader would mix time domains. **Corrected**: overstated.
- **Per-connection buffer footprint causing a 256-connection slowdown.**
  Shrinking the buffers cut memory 37% and left the slowdown in place.
  **Corrected**: not the cause.

## P8. On Linux the 200k ceiling is gone

First Linux numbers (2026-10-25), in an OrbStack VM on the same M4 with the
load generator inside the VM: 159-183k req/s on one worker and 384k on
four for ordinary keep-alive requests, 862k pipelined x8 on four. Four
workers going well past the ~200k that every server reached on macOS
supports P1: that ceiling was the macOS host. A sanity check, not a
benchmark; Go's server measured oddly low in the same VM (66-75k at
GOMAXPROCS=1, with a steady ~10 ms p99), uninvestigated, so no Linux
comparison with Go is claimed. Details: [`bench/README.md`](../../bench/README.md).

