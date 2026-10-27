# mojo-http

A native Mojo server runtime built from the ground up: compiler-generated Mojo
coroutines driven by its own cooperative scheduler, one executor per worker
thread, nonblocking kqueue (macOS) or epoll (Linux) I/O, and an HTTP/1.1
and HTTP/2 server on top.

**Dependency rule:** Mojo source and the Mojo standard library, plus calls into
the operating system's own libraries (sockets, kqueue/epoll, pthreads) through
FFI, plus [AWS-LC](https://github.com/aws/aws-lc) for cryptographic primitives
only (the TLS 1.3 code is written in Mojo on top of it, with post-quantum
X25519MLKEM768 key exchange by default and session resumption from
tickets).
No Python, no libuv or Tokio, no bundled task scheduler, no third-party HTTP
parser. The pixi dependencies are the pinned toolchain, **Mojo 1.2.0
(2016d0cd)**, and AWS-LC 5.12.0 (conda-forge `aws-lc`). It runs on the stock release compiler; no patched compiler is
required. Mojo 1.2 renamed the experimental async keywords to `__async` and
`__await`, which this code uses.

```mojo
from mojo_http.http import Request, Response, Router, serve
from mojo_http.runtime import sleep_ms


def hello(req: Request, res: Response):  # synchronous: the fastest kind
    res.header("Content-Type", "text/plain")
    res.text(String("Hello, ", req.param("name"), "!"))


__async def events(req: Request, res: Response) -> Int:  # async: may await
    var i = 0
    while i < 5:
        if __await res.send(String("event ", i, "\n")) != 0:
            return 1  # the client went away
        _ = __await sleep_ms(200)
        i += 1
    return 0


__async def upload(req: Request, res: Response) -> Int:
    var total = 0
    while True:
        var n = __await req.read()  # the body as it arrives, any size
        if n <= 0:
            res.text(String(total, " bytes"))
            return 0
        total += n  # req.chunk_bytes() holds the n bytes


def main() raises:
    var app = Router()
    app.get("/hello/:name", hello)
    app.get[events]("/events")
    app.post[upload]("/upload")
    serve(app^, "0.0.0.0", 8080, workers=4)
```

**Status:** an experiment in what Mojo can do today, shared as-is. It is not
maintained on any schedule and comes with no support commitment. Issues and
pull requests are welcome, but may sit for a long time or go unanswered; forks
are encouraged. Mojo's async support is itself experimental, so don't use this
in production.

## Quick start

Requires [pixi](https://pixi.sh) on macOS with Apple silicon or on Linux
(kqueue and epoll backends respectively). On Linux Mojo links through the
system C toolchain (e.g. `apt-get install build-essential`). Tested on Linux
arm64 (Ubuntu 24.04); x86-64 needs the packed `epoll_event` layout, which is
written but has not been built or run.

```sh
pixi install
pixi run check                 # lint + all 196 tests
pixi run build-examples        # build/hello_server, echo_server, app_server, portable_app
./build/hello_server 8080 4    # port, workers
curl -i http://127.0.0.1:8080/
curl -N http://127.0.0.1:8080/stream
# HTTPS (TLS 1.3, post-quantum key exchange): port, workers, cert, key
./build/hello_server 8443 4 tests/tls/data/test_ecdsa_cert.pem tests/tls/data/test_ecdsa_key.pem
curl --cacert tests/tls/data/test_ecdsa_cert.pem --resolve example.test:8443:127.0.0.1 https://example.test:8443/
# HTTP/2 on the same ports: h2 over TLS through ALPN, h2c by prior knowledge
curl --http2-prior-knowledge http://127.0.0.1:8080/
```

| Task | What it does |
|---|---|
| `pixi run check` | Async-hazard lint plus every test (`tests/`) |
| `pixi run test [FILTER]` | Tests only, optionally filtered by path substring |
| `pixi run sanitize [FILTER]` | Every test under AddressSanitizer (on macOS this needs an upstream compiler-rt; see `scripts/sanitize.sh`) |
| `pixi run probes` | Re-check the compiler behaviour the runtime relies on (`probes/`) |
| `pixi run test-candidate` | Tests and probes with a patched compiler from the http-mojo lab, if present (needs a build from Mojo source of 2026-10-02 or later, for the `__async` keywords) |
| `pixi run bench-runtime` | Scheduler microbenchmarks |
| `pixi run tls-interop` | HTTPS (TLS 1.3) interop: the hello server against openssl, bssl and curl; `ASAN=1` for an ASAN build |
| `pixi run tlsfuzzer` | TLS 1.3 conformance: 37 tlsfuzzer scripts against the hello server (fetched at a pinned commit into `build/`); `ASAN=1` for an ASAN build |
| `pixi run bogo` | TLS 1.3 conformance: BoringSSL's test runner through `tests/tls/bogo/shim.mojo` (pinned commit; needs Go 1.27; `scripts/bogo-linux.sh` for the Linux VM) |
| `pixi run h2-check` | HTTP/2 conformance: h2spec (pinned commit, built with Go) plus `tests/h2/h2_check.py` and curl against `tests/h2/h2_server.mojo`, cleartext and TLS; `ASAN=1` for an ASAN build |
| `pixi run soak [SECONDS] [PROFILES]` | Soak: mixed HTTP/1.1 and HTTP/2-over-TLS clients (keep-alive, churn, uploads, pipelining, slow readers and writers, resets, malformed requests) for SECONDS per profile, sampling memory and descriptors and shutting down under load; `ASAN=1` for an ASAN build |
| `pixi run tail-scan` | Guards for compiler bugs C16 and C17: no LLVM `tail` call may get a stack address, and no stack slot may be used after its lifetime ends |
| `pixi run bench-linux` | Standard HTTP benchmark in the OrbStack Linux machine; records the Mac's load and warns when the host was busy |
| `scripts/bench-h2-linux.sh` | HTTP/2 benchmark there (h2c and h2 against Go, with `bench/tools/h2load`) |
| `scripts/h2-check-linux.sh` | `pixi run h2-check` in the Linux machine (h2spec built here for it) |
| `scripts/linux.sh CMD...` | From macOS, run a command (e.g. `pixi run check`) in an OrbStack Linux machine; setup in the script header |
| `pixi run build-tools` | Go load generators and reference servers, C syscall benchmark (needs `go`, `clang`) |

`examples/app_server.mojo` serves `examples/public/` (static files) in
front of a `Router` with synchronous and async handlers, a streamed
response and an upload of any size, logs each request, and shuts down
gracefully after an optional number of seconds (`PORT WORKERS [SECONDS]`):
run it from the repository root and open http://127.0.0.1:8080/.
`examples/portable_app.mojo` imports only the `http_app` facade, so it is
meant to run unchanged on this core and on the lab's: routing, a buffered
endpoint, an async stream with a Context sleep, an upload (`PORT`).
`examples/echo_server.mojo` is a TCP echo server (`PORT WORKERS [CPU_PASSES]`).

## Status

| Milestone | Status |
|---|---|
| 0: compiler/runtime boundary | Done: 20 probes, 10 compiler crashers, 2 runtime-level repros (`probes/`), rechecked on every toolchain and on the lab's patched compilers |
| 1: single-worker executor | Done: tasks, join, yield, timers, cancellation, bounded channels |
| 2: asynchronous TCP | Done: kqueue (macOS) and epoll (Linux) behind one `Poller` |
| 3: multicore | Done: worker threads, shared listener, cross-thread stop; cross-worker messages pending |
| 4: HTTP/1.1 | Done: strict parsing, keep-alive, pipelining, Content-Length and chunked bodies, 100-continue, timeouts, streaming responses |
| 5: measured optimization | Ongoing (`bench/README.md`) |
| 6: Linux performance | Partly: pipelined responses coalesced into one write; per-worker `SO_REUSEPORT` listeners measured (no win on a shared VM; kept on a branch for bare metal); io_uring left to a spike; benchmark hygiene; bare-metal numbers with a separate client still to do |
| 7: transport and codec split | Transport seam done (TCP, TLS behind one interface); HTTP/1.1 and HTTP/2 keep their own connection drivers (`docs/PLAN.md`, M9) |
| 8: TLS 1.3 | Done: the rustls model on AWS-LC primitives; X25519MLKEM768, X25519, P-256; tickets and resumption; tlsfuzzer and BoGo lanes |
| 9: HTTP/2 | Done, on by default: ALPN h2 and h2c, HPACK (response fields indexed, as compact as Go's), flow control, streaming producers, abuse limits; h2spec 146/146 over TLS, on macOS and Linux |
| 10: application interface | Done: an `App` spec bound at compile time, async handlers (await anything, stream the response, read the body as it arrives, beyond `max_body`), a router, graceful shutdown; HTTP/1.1 and HTTP/2. The contract shared with the http-mojo lab is `docs/APP-CONTRACT.md` (v1 agreed; v1.1 proposed) |
| 11: production basics | Done: a connection cap, server statistics, a per-request hook for metrics and logs, an access log, static files (conditional requests, ranges, safe paths), a soak lane (macOS and Linux, normal and ASAN) |

## Performance

Apple M4, load generator on the same machine (details, methodology and
caveats in [`bench/README.md`](bench/README.md)):

- Task switch ~8 ns, spawn + join ~82 ns, channel message ~10 ns.
- HTTP hello world, 64 keep-alive connections, one worker: **~220-230k
  req/s vs Go `net/http` at GOMAXPROCS=1 ~173k**, at ~4.3 us of server CPU per
  response (0.44 us of it in user space). Pipelined x8 before responses were
  coalesced: ~535k on one worker, ~620k on four (coalescing roughly triples
  this; to be re-measured on an idle host).
- CPU-bound work scales 3.66x on 4 workers.
- Ordinary (un-pipelined) request/response throughput flattens near 200k
  req/s for every server tried on one machine, Go included: the shared host
  and loopback stack are the limit there, so multi-worker HTTP scaling needs
  a separate client machine to measure.
- Linux (an OrbStack VM on the same M4, 9 vCPUs, load generator inside the
  VM): ~640k req/s on one worker and ~1.2M on four, against Go `net/http` at
  ~210k (one core) and ~320k (four). Pipelined, with the responses to each
  batch sent in one write: x8 ~2.15M on one worker and ~6M on four, x16
  ~8.3M on four.
- HTTPS (TLS 1.3, post-quantum key exchange), same VM: ~400k req/s
  keep-alive on one worker against ~160k for Go `net/http` + `crypto/tls`
  on one core, ~2.1 us of server CPU per response (TLS adds ~0.25 us);
  on four workers, ~20k full handshakes/s against Go's ~9.5k (~65 us of
  server CPU each against ~145 us) and ~25k resumed from a ticket against
  ~11k (~55 us against ~120 us). Server CPU
  per response is 1.3-2 us there, against ~4.3 us on macOS. The macOS ceiling
  near 200k is gone, which fits the host diagnosis above. Proper Linux
  numbers still need real machines and a separate client.
- HTTP/2, same VM (host busy, so comparisons only): ~760-810k req/s h2c and
  ~650k h2 over TLS on one worker with ten streams per connection (~1 us
  of server CPU per request), ~1.7-2.1M on four, against Go `net/http` at
  ~32-42k (one core) and ~75-104k (four), where each request costs Go
  ~20-35 us.

## Architecture

```text
mojo_http/platform/   FFI: sockets, poller (kqueue, epoll), pthreads, TLS, clock
mojo_http/runtime/    coroutine bridge (_coro), tasks, executor, timers,
                      channels, I/O driver, worker groups
mojo_http/net/        nonblocking TCP: listener, stream, connect; transports
mojo_http/http/       parser, chunked coding, server, streaming; the
                      application interface (app) and a router
mojo_http/tls/        TLS 1.3 (handshake, records, tickets) on AWS-LC
mojo_http/h2/         HTTP/2: frames, HPACK (tables generated from RFC 7541),
                      connections and streams
```

- **Tasks are root coroutines owned by an executor.** Records are pooled with
  generations, and waits carry `(record, generation, wait_seq)` tokens, so
  stale or duplicate wake-ups are ignored and "message or deadline" selects
  need no extra bookkeeping.
- **Every wait is a step-function awaitable**: a `@no_inline` synchronous
  step makes one attempt and returns `IO_PENDING` when it registered a wait;
  the coroutine keeps only that Int across its suspension.
- **Edge-triggered readiness (kqueue or epoll), registered once per
  socket**, with per-socket readiness flags; events are applied only between
  task resumptions, so readiness cannot be lost.
- **One executor per worker thread**, shared-nothing. Workers share one
  listening socket; a connection stays on the worker that accepted it.
- **HTTP connections run a synchronous state machine** (head, 100-continue,
  body, handler, write, next request). Requests are parsed in place: handler
  views point into the connection buffer, with no copies.
- **An HTTP/2 connection is one task with one wait** at a time, registered
  with everything that can move it on (socket, deadline, streaming
  producers). Each stream decodes into a pooled request context, so
  handlers are the same for both protocols.
- **The application is chosen at compile time** (`serve(app^, ...)` is
  generic in its type) and asked for an endpoint once a request's head is
  in: a synchronous handler, called after the body is buffered, or an async
  one, started at once as its own task on the worker. Release Mojo can't
  call an async function through a pointer, so an async endpoint is a
  compile-time thunk that spawns it (`docs/PLAN.md`, Milestone 10).
- **Shutdown drains**: `shutdown(grace_ms)` stops accepting, closes idle
  connections, lets requests in progress finish (HTTP/2: GOAWAY) and
  cancels the rest at the deadline; `stop` cancels at once.

The design, milestones and decisions log are in [`docs/PLAN.md`](docs/PLAN.md);
how to make the pieces swappable (an ASGI-like spec for Mojo) is in
[`docs/MODULARITY.md`](docs/MODULARITY.md). What the project learned along the
way, including the corrections, is in [`docs/findings/`](docs/findings/).

## Mojo async caveats (1.1.0 and 1.2.0)

Mojo's async lowering is unfinished (Mojo 1.2 marks it unstable): this
project found silent miscompiles and compiler crashes, and rechecked every
one on 1.2.0, where all but one `for`-loop shape remain. The runtime stays
inside the subset that works, and `docs/PLAN.md` ("The async envelope") lists
the rules for code written on top of it. The important ones:

- No `__await` inside `for` loops; use `while` (`pixi run lint` checks this).
  1.2.0 fixes `for i in range(n)` but not `range(a, b)` or iterating a `List`.
- In a loop that awaits, leave with `return` from inside the loop if more than
  one loop-modified value is needed afterwards.
- Compose async helpers with `@always_inline __async def`, or `spawn` +
  `join`. Mark them explicitly: 1.2.0 inlines fewer awaited children on its
  own, and non-inlined children hit several of the bugs.
- Awaited helpers cannot be `raises`; awaitables return statuses instead.
- In a loop that reassigns a value with a destructor, don't read its fields
  directly before the reassignment (`while not chunk.done:`): 1.1.0 destroys
  it twice. Use a method or a local flag (probe p17; synchronous code too).
- Before a coroutine's first suspension, don't create an `Optional` or index
  a `List` (its bounds check builds one): 1.2.0 crashes, or, with indexing
  on both sides of a suspending loop, silently reads a dead stack slot
  (probes c07, p18). Do it in a `@no_inline` sync helper.
- Don't read the fields of a `String` local (`var s = "text"` makes one)
  or of a struct after an `__await` inside a loop: 1.2.0 fails to compile
  it ("Instruction does not dominate all uses!", probe p16). Build such
  strings in the loop body before the await, use `comptime` literals, or
  do the work in a `@no_inline` helper.
- `spawn` only accepts coroutines that borrow nothing (pass Ints, pointers,
  handles), which turns dangling references into compile errors.
- A cancelled task's `sleep` returns `CANCELLED` immediately without waiting:
  loops must check the status.

## Related work

A parallel project, **http-mojo**, patched the Mojo compiler's coroutine
lowering while this one was built on the release compiler. With its candidate
compiler nearly all of the bugs above are fixed (see "Candidate compiler lane"
in [`probes/README.md`](probes/README.md)); none of those fixes is upstream yet
(checked against Modular's open-source compiler on 2026-10-25), so the rules
stand. Modular's own async design work is tracked in modular/modular#7211.
The notes this project sent to that one, including
later corrections, are in [`docs/handoffs/`](docs/handoffs/), and bug
reports for upstream Mojo (with reproductions) are in
[`docs/upstream-reports/`](docs/upstream-reports/).

## Repository layout

```text
mojo_http/        the library (platform, runtime, net, http, tls, h2)
http_app/         the portable application facade (docs/APP-CONTRACT.md)
examples/         hello_server and app_server (HTTP), echo_server (TCP)
tests/            behaviour and lifetime tests, one program per file
probes/           compiler probes, crashers and runtime-level repros
bench/            microbenchmarks, results history, load tools (Go, C)
tools/            the async-hazard lint
scripts/          ASAN and candidate-compiler lanes, tool builds
docs/             plan and decisions, modularity notes, findings, handoff
                  notes, upstream bug reports, evidence
```

## License

Copyright 2026 David Robertson. Licensed under the Apache License v2.0 with
LLVM Exceptions, the same license as Modular's open-source Mojo code; see
[`LICENSE`](LICENSE).
