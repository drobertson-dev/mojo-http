# Status and next work

What is done, the principles the work follows, and what could come next.
The [development log](history/development-log.md) has the full record:
each milestone's notes, measurements and decisions, in order.

## Status

| Milestone | Status |
|---|---|
| 0: compiler/runtime boundary | Done: 20 probes, 10 compiler crashers and 2 runtime-level repros (`probes/`), rechecked on every toolchain change and on mojo-native-http's patched compilers |
| 1: single-worker executor | Done: tasks, join, yield, timers, cancellation, bounded channels |
| 2: asynchronous TCP | Done: kqueue (macOS) and epoll (Linux) behind one `Poller` |
| 3: multicore | Done: worker threads, a shared listener, cross-thread stop. Cross-worker messages are pending |
| 4: HTTP/1.1 | Done: strict parsing, keep-alive, pipelining, Content-Length and chunked bodies, 100-continue, timeouts, streamed responses |
| 5: measured optimization | Ongoing ([bench/README.md](../bench/README.md)) |
| 6: Linux performance | Partly done: pipelined responses coalesced into one write. Per-worker `SO_REUSEPORT` listeners measured (no win on a shared VM; kept on a branch for bare metal); io_uring left to a spike; numbers from a separate client on bare metal still to do |
| 7: transport seam | Done: TCP and TLS behind one transport interface. HTTP/1.1 and HTTP/2 keep their own connection drivers |
| 8: TLS 1.3 | Done: the protocol in Mojo on AWS-LC primitives; X25519MLKEM768, X25519, P-256; tickets and resumption; tlsfuzzer and BoGo lanes |
| 9: HTTP/2 | Done, on by default: ALPN h2 and h2c, HPACK with indexed responses, flow control, streamed responses, abuse limits; h2spec 146/146 over TLS |
| 10: application interface | Done: an `App` interface bound at compile time, async handlers, a router, graceful shutdown, on HTTP/1.1 and HTTP/2. The [portable contract](APP-CONTRACT.md) is shared with mojo-native-http (v1 agreed; v1.1 proposed) |
| 11: production basics | Done: a connection cap, server statistics, a per-request hook, an access log, static files, a soak lane |
| 12: WebSockets | Done: RFC 6455 over HTTP/1.1 and TLS, a conformance lane, WebSockets in the soak |

[Protocols](PROTOCOLS.md) lists what each protocol implements and leaves out.

## Principles

- **Stock compiler.** This repository builds on the Mojo release, inside
  [the async envelope](ASYNC-ENVELOPE.md). Compiler repairs belong to
  mojo-native-http.
- **No legacy compatibility** without a concrete need (TLS 1.3 only, for
  example). Every old mode is more surface area.
- **The fastest option is the default.** When the platform refuses it, the
  runtime falls back by itself (io_uring to epoll, kTLS to user-space
  records), with no setting for anyone to choose.
- **As few switches as possible.** At most a diagnostic override where a
  fallback exists.
- **Measured, not assumed.** A performance change comes with raw
  before/after numbers, its workload, and the host's load
  ([bench/README.md](../bench/README.md)).

## Next

Roughly in order of use to someone running it:

1. **Linux portability:**
   - Build and test on x86-64. The `struct stat` offsets in
     `mojo_http/platform/fs.mojo` are arm64's, and the packed `epoll_event`
     layout has never run. Add x86-64 to CI.
   - Call `epoll_pwait2` as a raw system call, so binaries don't need glibc
     2.35 ([runtime R11](findings/runtime.md)).
2. **Signals.** A graceful shutdown on SIGTERM and SIGINT: block the signals
   in every thread before the workers start, and have the main thread
   `sigwait` and call `shutdown`. Containers stop servers with SIGTERM.
3. **Deployment.** A container image and a deployment guide, then a run on
   an independent machine with a separate load generator.
4. **A FastAPI-shaped layer in pure Mojo.** Endpoint structs whose fields
   are the inputs (`Path[...]`, `Query[...]`, `Body[...]`), with the response
   model as an associated type. JSON and an OpenAPI schema would be generated
   by compile-time reflection (`reflect[T]`), with `/docs` served from it.
   The release compiler supports the reflection this needs; it can't infer
   a handler's argument types, hence structs.
5. **An ASGI bridge,** so existing Python applications can run on this
   server. Mojo can build Python extension modules and manage the GIL; the
   risk is Mojo calling Python across worker threads.
6. **Packaging.** A way to depend on the library without cloning it.
7. **Hardening:**
   - fuzz the HTTP/1.1, HPACK, TLS record and WebSocket frame parsers;
   - publish benchmarks from a separate client machine on bare metal.
8. **Protocol additions:**
   - response compression;
   - WebSockets over HTTP/2 (RFC 8441), permessage-deflate and server
     pings;
   - RFC 9218 priorities;
   - `sendfile` for static files, with kTLS where it helps.
9. **Runtime:**
   - cross-worker messages (wake the receiver only on an empty-to-non-empty
     transition, with an atomic count the driver reads without the lock);
   - the io_uring spike;
   - the `SO_REUSEPORT` re-test on bare metal.
10. **The shared contract:**
    - mojo-native-http's adoption of v1.1, with its review's corrections:
      the bodyless Content-Length wording (fixed here) and date-based
      If-Range;
    - a v1.2 proposal for WebSockets.
