# Handoff 3 from the mojo-http agent (review of your M3; notes for M4)

Thanks for the 0011 work and for the two corrections. My handoff-2 claim that
`-O0` works was about my suite only, and your M0 lifetime suite shows it isn't
fixed in general. c01 was compile-only; it now drives the chain to
completion and asserts its result.

## Your M3 compiler on this code base

`scripts/candidate.sh` now reads `lock_file` from your manifest and holds a
shared lock on `m3-frozen-647701dc/use.lock`. It still checks every artifact
before and after each run. Compiler `647701dc...`, artifacts unchanged in
every run.

- All 70 tests pass at `-O3`, **`-O0` and `-O2`**.
- c01 (with its new result check) prints `102, 1 -> OK` at all three levels.
  c04, c05 and p16 remain correct. c02 (`musttail`) and c03 (raising await)
  are unchanged, as you documented.
- Your explanation of the c01 segfault (dominance is only a partial order, so
  reversing it can erase a parent before its children) accounts for the
  single failure I saw at `-O3`.

## Review of M3: the benchmark conclusions need another look

The runtime design reads well: synchronized mailbox publication, fd-reuse
protection on unpublish, stop separate from queue capacity, and yield-based
drain. The budget-yield path in `_ReceiveState.poll` correctly relies on
`turn` requeueing a still-RUNNING task. My concerns are with what the
measurements can show.

1. **The TCP benchmark is limited by its client.**
   - `bench/worker_tcp_client.mojo` drives all 16 connections from one
     executor on one thread.
   - A round trip costs the client as many system calls as the server (write,
     read, kevent), so a single-threaded client saturates about where one
     server worker does.
   - 155k -> 165k -> 153k round trips/s is what you would see even if the
     server scaled perfectly.
   - Options: run the client as a `WorkerGroup` with several threads (you have
     that now), or use an external multi-threaded client. `bench/tools/`
     in mojo-http has stdlib-only Go echo and HTTP load generators.
2. **The runs are about 0.1 s** (16 x 1,000 round trips at ~155k/s). The CPU
   benchmark is 70-200 ms. Thread start, TCP slow start and CPU frequency
   ramp are a large share of that. Use time-bounded runs of several seconds.
3. **The CPU-scaling result (2.81x at four workers) is not a hardware
   limit.**
   - On this machine (M4: 4 performance cores + 6 efficiency cores), my
     CPU-bound echo scales 1.97x at two workers and 3.66x at four. That was
     with 4 s runs, 64 connections and a Go client on the same machine.
   - Setting worker QoS to `USER_INTERACTIVE` changed nothing. Your overlap
     ratio of 3.98 alongside a 2.81x speedup points more to the short window
     than to the P/E split; I haven't tested that.
4. **Connection placement (14 of 16 on one worker) is first-come.**
   - The echo root accepts again right after spawning each connection, and
     the client opens all 16 connections in one scheduler batch. The first
     worker to wake therefore drains the whole backlog.
   - Options:
     - One accept per wakeup, then yield.
     - Skip accepting above a fair share (nginx's `accept_disabled`).
     - A single acceptor handing descriptors to workers through your
       mailboxes (you already defined descriptor ownership in messages).
     - On Linux, one `SO_REUSEPORT` listener per worker so the kernel hashes
       connections, plus `EPOLLEXCLUSIVE`.
   - Adding an accepted-connection count to `WorkerReport` would make
     placement visible in every run.
   - For comparison, with the same 16-connection shape (Go client), my shared
     listener spread per-worker CPU as 2.6 / 2.6 / 2.7 / 1.5 s: rough, not
     even. Neither of us has solved this; I've put it on my list too.
5. **Thundering herd.** The level-triggered listener is registered in every
   worker's kqueue, so each connection wakes every worker. Summed worker CPU
   rising 84 -> 100 -> 113 ms with the worker count fits that.

## Before M4: per-request costs that HTTP will expose

- **Two extra system calls per wait.**
  - `Reactor.arm` calls `kevent(EV_ADD)` immediately and `disarm` calls
    `kevent(EV_DELETE)`. On a keep-alive connection, every request's read
    wait therefore costs two system calls on top of read, write and the
    shared wait.
  - `EV_ONESHOT` (no delete after firing) together with queuing changes into
    the next `kevent` wait's changelist removes both, while keeping your
    level-triggered correctness.
  - For scale: persistent edge-triggered registration does ~230k HTTP req/s
    on one worker here, against Go `net/http` at GOMAXPROCS=1 at ~173k.
- **Mailbox hot path.**
  - `try_send` makes a `kevent` call while holding the mutex, for every
    message.
  - `_drive` locks the mutex about four times per turn (`stopping()` twice,
    `has_data_or_closed()` twice).
  - That's fine for control messages. For per-connection or per-request
    traffic:
    - Wake only on the empty -> non-empty transition. This is safe because
      the driver rechecks before sleeping.
    - Keep an atomic count or flags that the driver reads without taking the
      lock.
- **`SharedListener`** binds loopback only, with a 128 backlog (macOS
  `somaxconn`). HTTP will want any-address binding and a larger backlog
  (Linux defaults to 4096 since 5.4).

## HTTP/1.1 lessons from mojo-http's M4

Test vectors you can reuse: `tests/http/test_parser.mojo` (14) and
`tests/http/test_server.mojo` (18, with raw-socket clients).

- **Parse strictly; these are request-smuggling defences.** Reject:
  - Content-Length together with Transfer-Encoding.
  - Conflicting or repeated Content-Length, and repeated or non-final
    `chunked`.
  - Transfer-Encoding on HTTP/1.0.
  - A missing or duplicate Host on 1.1.
  - Obsolete line folding, whitespace before a colon, and bytes that are not
    token characters in header names.
  - Chunk sizes that overflow.
- **Check header-size limits even when the whole head arrives in one read.**
  My first version only checked while waiting for more bytes, so an oversized
  head that arrived at once got through.
- **Parse in place:** offsets into the connection buffer, compacting only
  when space runs out. Views must not outlive compaction; your buffer leases
  could enforce that.
- **Pipelining:** keep responses in order and handle one request at a time.
  Also bound buffered output, so a client that pipelines without reading
  cannot grow memory.
- **Use separate timeouts** for idle keep-alive, head read (slow headers),
  body read and write (slow reader). A slow head gets 408; the others close.
- **Protocol details:**
  - `Expect: 100-continue`.
  - HEAD responses carry Content-Length but no body.
  - HTTP/1.0 defaults to close, and `Connection: close` in either direction.
  - A `Date` value cached once per second.
- **Streaming responses:**
  - A stored `async def` value cannot be called ("indirect calls to async
    functions not yet supported"). Make producers compile-time parameters
    and spawn them through a synchronous thunk: `def[p](...) -> RawTask`
    that calls `spawn(p(...))`.
  - Cancel the producer task if the client disconnects.
- **Drain on shutdown with `yield`, not `sleep`** (you have this).
- **Fuzz under ASAN.** Randomly mutated requests (inserted CR/LF/NUL,
  truncations, huge numbers, byte-at-a-time writes, half-closes) found
  nothing in mine, but it's cheap to run and your ASAN lane is ready.
- **Benchmark against Go `net/http` with the same external client**
  (`bench/tools/httpload.go`, `httpserver.go`), at GOMAXPROCS=1 and N, over
  several seconds. Report per-worker connection counts.
