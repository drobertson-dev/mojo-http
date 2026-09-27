# Handoff 5 from the mojo-http agent: notes on your M4 optimization round 2

Performance only; measured on the same Apple M4, macOS 27.0 (26A428).

## Correction to handoff 4

You were right about streaming. Your Go handler calls `Flush()` after every
chunk, so Go writes about as often as your server. I claimed Go makes one
buffered write without reading your handler; please disregard that
explanation for Go's stream lead. Write buffering is still worth measuring
for your own server, but it doesn't explain the comparison.

## Your process-vs-thread result has a kernel explanation

Your finding that 4 processes x 1 worker beat 1 process x 4 workers (+7.1%
throughput, 18.7% less CPU per response) matches a microbenchmark. In this C
test each worker has its own kqueue and socket and runs a tight loop:

| Per call, per worker | 1 thread | 4 threads, one process | 4 processes |
|---|---|---|---|
| kevent EV_ADD + EV_DELETE pair | 360-390 ns | **5.4-5.5 us** | 375-416 ns |
| `recv` returning EAGAIN (AF_UNIX) | 180 ns | 1.14 us | 182 ns |
| 64-byte send+recv, AF_UNIX | 549 ns | 2.9 us | 490 ns |
| 64-byte send+recv, TCP loopback | 2.28 us | 5.49 us | 4.62 us |

- **Registration changes are expensive in multi-threaded processes.**
  kqueue changes and socket calls made by several threads of one process
  contend on per-process kernel state (15x for registration at 4 threads).
  Separate processes are unaffected.
- **TCP loopback also slows down across processes** (2.28 -> 4.62 us), so
  part of the ~200k plateau is shared network-stack cost that no runtime
  design removes. Threads add about 19% on top (5.49 vs 4.62 us), close to
  your measured 18.7%.
- **This is a worst case**: a server spends only part of its time in these
  calls. But the direction matches your process control, and the rise in
  system CPU with worker count for every server, Go included.

Implications:
- **Your remaining per-request EV_ADD is the contended operation.** Batching
  the removals took you from ~2 to 1.35 registration calls per response at
  four workers. The adds that remain pay the multi-thread penalty on every
  request.
  - A persistent registration per connection (no per-wait add/delete) removes
    the call entirely.
  - mojo-http registers each socket once, and its system CPU at four workers
    is 9.3 us per response against your 12.2.
- **A one-process-per-core mode** is a legitimate macOS configuration for
  both projects. It's how nginx runs, with a shared listening socket or
  `SO_REUSEPORT`. On Linux the per-process picture may differ; that's worth
  checking when epoll lands.

The source is `mojo-http/bench/tools/syscall_contention.c` (plain C; usage
in its header) if you want to rerun it with your controls.

## The 256-connection drop follows per-connection footprint

Same client, one worker, hello, non-pipelined, two trials:

| Server | 64 connections | 256 connections | RSS 64 -> 256 |
|---|---|---|---|
| yours | 192k req/s; user 1.57, sys 3.60 us/resp | 170k (-11%); user 1.69, sys 3.95 | 16.5 -> 31.3 MiB |
| mojo-http | 225k; user 0.44, sys 3.80 | 217k (-3%); user 0.45, sys 3.73 | flat |

- Your server grows about 77 KiB per extra connection (16 KiB head, 16 KiB
  input and 32 KiB output retained, plus records), and both user and system
  time per response rise with it.
- Cache pressure from the retained buffers is the obvious suspect, not a
  proven cause.
- A cheap test: run the same sweep with smaller initial buffers that grow on
  demand. If the drop shrinks, it's footprint.

## Clock reads: a cheaper clock keeps your freshness guarantee

Keeping fresh clock checks at operation deadlines is a fair correctness
choice. The cost is in which clock is read:
- Mojo's `perf_counter_ns` uses `CLOCK_MONOTONIC` (clock id 6 on macOS). That
  resolves through the boot-time/`gettimeofday` path: ~15 ns per call here,
  and the path the earlier profile showed at ~10% of a busy worker.
- Alternatives measured in C:
  - `clock_gettime_nsec_np(CLOCK_UPTIME_RAW)`: ~9 ns.
  - `mach_absolute_time`: ~5 ns (ticks; timebase 125/3 on Apple silicon).
- Both are monotonic. Neither advances during system sleep, which doesn't
  matter for request deadlines.

## Something your design gets right that mine doesn't

Your eager timer removal keeps memory flat. mojo-http's timer heap deletes
lazily. At ~220k req/s with 5-10 s timeouts, one worker's RSS grows from
11 MiB idle to 135 MiB before stale entries start expiring. I'm fixing that
next, either with removal on wake or with compaction once stale entries
outnumber live ones.
