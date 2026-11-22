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
| 3: multicore | Done: worker threads, a shared listener, cross-thread stop, messages between workers (`Hub`: topics and bounded mailboxes) |
| 4: HTTP/1.1 | Done: strict parsing, keep-alive, pipelining, Content-Length and chunked bodies, 100-continue, timeouts, streamed responses |
| 5: measured optimization | Ongoing ([bench/README.md](../bench/README.md)) |
| 6: Linux performance | Done: pipelined responses coalesced into one write, a `SO_REUSEPORT` listener per worker, io_uring, optional pinning, measured on a 32-core box with the client on its own cores |
| 7: transport seam | Done: TCP and TLS behind one transport interface. HTTP/1.1 and HTTP/2 keep their own connection drivers |
| 8: TLS 1.3 | Done: the protocol in Mojo on AWS-LC primitives; X25519MLKEM768, X25519, P-256; tickets and resumption; tlsfuzzer and BoGo lanes |
| 9: HTTP/2 | Done, on by default: ALPN h2 and h2c, HPACK with indexed responses, flow control, streamed responses, abuse limits; h2spec 146/146 over TLS |
| 10: application interface | Done: an `App` interface bound at compile time, async handlers, a router, graceful shutdown, on HTTP/1.1 and HTTP/2. The [portable contract](APP-CONTRACT.md) is shared with mojo-native-http (v1 agreed 2026-10-26; v1.1 and v1.2 agreed since) |
| 11: production basics | Done: a connection cap, server statistics, a per-request hook, an access log, static files, a soak lane |
| 12: WebSockets | Done: RFC 6455 over HTTP/1.1 and TLS, HTTP/2 (RFC 8441) and HTTP/3 (RFC 9220), permessage-deflate, a conformance lane, WebSockets in the soak |
| 13: FastAPI-shaped layer | Done: endpoint structs, JSON and validation by reflection, FastAPI's errors, response models, OpenAPI and Swagger UI; answers checked against FastAPI's ([API.md](API.md)) |
| 14: ASGI bridge | Done: Python ASGI applications served unchanged (FastAPI answers exactly as on uvicorn), on every core through processes or free-threaded CPython, with streaming both ways and WebSocket scopes ([ASGI.md](ASGI.md)) |
| 15: outbound HTTP | Done: HTTP/1.1 and HTTPS (a TLS 1.3 client to mojo-native-http's profile) with lookups, a worker-local pool, deadlines and cancellation, checked against h11 and mojo-native-http's wire harness ([OUTBOUND.md](OUTBOUND.md)); bodies streamed both ways with the reader's pace as backpressure, server-sent events, redirects when asked, a WebSocket client, and an HTTP/2 client (connections that carry many streams, used from both ends at once) under the proxy |
| 16: packaging | Done locally: the conda package `mojo-http` (the packages as `.mojoc`, beside the standard library) and the `mojo-http-asgi` wheel (the launcher, the server and its libraries; any CPython 3.12+), each tested from a fresh environment ([BUILDING.md](BUILDING.md#depending-on-it-without-the-source)). linux-64 builds need an x86 host; no channel or upload yet |
| 17: HTTP/3 | Working: QUIC and HTTP/3 with QPACK for the same applications, checked against aioquic; off by default (`ServerConfig.h3`); see Next |
| 18: PostgreSQL | Done: a client in Mojo (`mojo_http.pg`), protocol 3.0 with SCRAM-SHA-256, prepared statements, pipelined worker-local pools, interactive transactions; checked against postgres:18 (`pixi run pg-check`); TLS to the server later |
| 19: gRPC | Done: `mojo_http.grpc`, unary and streaming calls, response trailers on HTTP/1.1, HTTP/2 and HTTP/3; a call's deadline kept by the server (answered and its handler cancelled when it passes); bindings generated from `.proto` files (`tools/proto_to_mojo.py`); checked with grpcio and protoc's own stubs, over HTTP/3 with aioquic, and through the reverse proxy; a client (`GrpcChannel`) and generated service clients, checked against this server and grpcio's |
| 20: reverse proxy | Done: `Upstream`, to HTTP/1.1 upstreams over pipelined worker-local pools (retries of idempotent requests, 502 and 504, TLS, long and unsized bodies passed on as they come, both ways, with backpressure and either side's leaving ending the other, WebSockets by their messages), and to HTTP/2 upstreams as streams carried both ways at once with their trailers, which is gRPC through the proxy |
| 21: templates | Done: `mojo_http.template`, Vue's template syntax rendered on the server over typed data, checked at load ([TEMPLATES.md](TEMPLATES.md)); the reactive and generative uses of the same syntax come later |
| 22: Redis | Done: a client in Mojo (`mojo_http.redis`), RESP2 over pipelined worker-local pools, TLS, pub/sub, `MULTI` and `WATCH` transactions, and a process-wide cache (`mojo_http.cache`); RESP3, cluster and sentinel later |

[Protocols](PROTOCOLS.md) lists what each protocol implements and leaves out.

## Principles

- **Its own compiler.** This repository builds with Mojo 1.2 and its own
  patches ([toolchain/](../toolchain/README.md)), since 22 November 2026. A
  compiler fault is repaired there, not worked around here
  ([what Modular's release gets wrong](ASYNC-ENVELOPE.md)).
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

## The goal for 1.0

The fastest fully featured HTTP server: ahead of the full frameworks and
production servers (nginx, h2o, actix, fiber, bun...) on
[HttpArena](https://github.com/MDA2AV/HttpArena)'s profiles, written in Mojo
except for AWS-LC's cryptographic primitives.

Where the ratios measured against hyper and actix on one 4-vCPU machine
([bench/README.md](../bench/README.md#httparena-locally-on-the-dev-box-2026-11-03))
would place it on HttpArena's 64-core board, as of 2026-11-03:

| Profile | Best full framework or server there | The estimate |
|---|---|---|
| HTTP/1.1 baseline | h2o 3.64M, nginx 3.28M, actix 2.78M | 3.4-3.9M |
| pipelined x16 | fiber 17.2M, actix 16.3M | about 27M |
| HTTP/2 baseline | h2o 15.6M | about 15.4M |
| WebSocket echo | actix 3.34M | about 4.1M |
| HTTP/2 static files | nginx 797k, php-fpm 730k, bun 600k | about 1.1M with the `.br` twins (440k without) |

The board's leaders overall are bare engines (Zig, C, C#) without routing,
validation or TLS. Nothing here is proven at 64 cores yet: the worker model
has only been measured on 4.

## Next

In order:

1. **Response compression, in Mojo: done** (`990353d`), but for brotli.
   `mojo_http.compress` (deflate, gzip, CRC-32, inflate) is faster than
   zlib at every level with output as small or smaller (`pixi run
   compress-check`). `Compress` codes buffered responses whole and
   streamed ones a send at a time, on HTTP/1.1 and HTTP/2
   ([protocols](PROTOCOLS.md)). Brotli comes later, if a measurement
   asks for it.
2. **Static files at nginx's level: done** (`8c9bf93`). Each worker
   caches the files it serves and checks them on every request (inode,
   size, modification and change times, by `stat`; on Linux only after an
   inotify event in a directory on the file's path), so a replaced file is
   served at once; `precompressed=True` negotiates `.br` and `.gz` twins. On the dev
   box, static-h2 went from hyper's rate to 1.13 times it on the same
   bytes and 2.9 times with the twins
   ([bench](../bench/README.md#httparena-locally-on-the-dev-box-2026-11-03)).
   `sendfile` (with kTLS) is left for later: no HttpArena profile serves
   files over plain HTTP/1.1. Against HttpArena's nginx entry on the same
   box (2026-11-04, bench/README.md): static-h2 1.27 times its rate at
   less CPU, static-h3 0.8 times (from 0.6 that morning).
3. **HTTP/3: working, to measure and harden.** QUIC (RFC 9000, 9001,
   9002) and HTTP/3 with QPACK (RFC 9114, 9204) serve the same `App`s
   (`ServerConfig.h3`), checked against aioquic
   ([protocols](PROTOCOLS.md)), and through a lossy proxy since
   2026-11-04 (which found requests dropped when their first packet was
   lost). A graceful shutdown sends GOAWAY and drains, and key updates
   go both ways (2026-11-04). Each request's QUIC and HTTP/3 stream state
   is pooled (0 allocations a request, bench/alloc_census.py), files are
   sent without copies, and `h3_retry` validates addresses with Retry and
   NEW_TOKEN, and path MTU discovery raises datagrams to 1472 bytes
   (2026-11-05).
4. **The database, gRPC and proxy profiles: done** for HttpArena's
   async-db, unary-grpc(-tls) and gateway-64/h3
   ([bench](../bench/README.md#httparena-locally-on-the-dev-box-2026-11-03)).
   fortunes through `mojo_http.template`, and production-stack through
   `mojo_http.redis` and `mojo_http.cache`, and the fixed-rate latency
   profiles: every HttpArena profile (it has dropped its streaming gRPC
   ones), across three entries (bench/httparena/README.md). Left:
   nothing on this list (gRPC's streaming calls, compression and
   deadlines, and TLS to PostgreSQL, Redis and upstreams, came in on
   2026-11-04).
5. **Hardening: under way.** `pixi run alloc-census` counts the heap
   allocations a request costs in steady state, by protocol
   (bench/README.md, "Allocations per request"): none on HTTP/1.1 and
   HTTP/2, one for a static file (its async handler's frame), 10 on
   HTTP/3 and 13 for an HTTP/3 static file (each request's QUIC and
   HTTP/3 stream state, next to pool). The protocol parsers are fuzzed under
   AddressSanitizer with their guarantees checked (`pixi run proto-fuzz`:
   HTTP/1.1 heads and chunked bodies, HPACK, QPACK, QUIC frames, headers
   and parameters, HTTP/3 settings, the TLS ClientHello, inflate and
   deflate, protobuf, RESP; TLS records and the server's handshake after
   the ClientHello, checked against a model of RFC 8446's rules; a QUIC
   connection through a real handshake and then mutated 1-RTT datagrams;
   the outbound client's responses), and whole HTTP/1.1, HTTP/2,
   WebSocket and (since 2026-11-05) HTTP/3 conversations against
   sanitized servers (`pixi run net-fuzz`). The first runs found three
   bugs, fixed (tests/fuzz/README.md): HPACK and QPACK integers that
   wrapped negative, and deflate code lengths no decoder takes; the TLS,
   QUIC and client targets ran clean. The HTTP/3 lanes found a fourth: a
   handler run on a closing connection after a QPACK failure (a worker's
   crash), fixed.
6. **Proof on many cores.**
   - HttpArena's own 64-core runs, through a pull request once the
     repositories are public.
   - Before that, a 64-vCPU AWS instance (the quota needs raising).
7. **The features for 1.0: done, and frozen** (2026-11-19). Six gaps were
   closed, in the order their parts depend on each other:
   - PostgreSQL's interactive transactions (`Postgres.begin`);
   - the API layer's response models, list lengths, times and durations;
   - messages between workers (`Hub`);
   - the outbound client's streams, server-sent events, uploads in
     pieces and redirects;
   - the reverse proxy passing bodies and event streams through as they
     come, and WebSockets, on a WebSocket client of the outbound
     client's;
   - gRPC's deadlines kept by the server, and bindings generated from
     `.proto` files.

   The line drawn for the freeze was one application using them
   together, and its checks: [examples/forms](../examples/forms/README.md)
   and `pixi run app-check` (what it serves, failures, cancellations,
   concurrency, a graceful stop). Left out on purpose, and said so where
   each belongs in [PROTOCOLS.md](PROTOCOLS.md): HTTP/2 server push and
   the h2c upgrade, CONNECT tunnels, TLS 1.2, OCSP stapling, ECH, 0-RTT,
   QPACK's dynamic table, Redis Cluster, RESP3 and Sentinel, PostgreSQL's
   COPY and binary formats, gRPC reflection, HTTP/3 in the ASGI bridge. Between the freeze and 1.0: the sanitizer, fuzz and
   soak lanes over all of it, the many-core run, and a reading of the
   public names.

   What the freeze's own report listed as limits was closed the same day
   (2026-11-19), since each was a hole in something already there rather
   than a new feature: gRPC through the reverse proxy (HTTP/2 upstreams,
   on a new HTTP/2 client), and a gRPC client on the same; Redis transactions (`MULTI`, `WATCH`); the
   server's count of a WebSocket message's fragments (Autobahn: none
   FAILED of 517 now); gRPC's deadlines and proxied WebSockets checked
   over HTTP/3, where a cancelled request now stops its handler; the
   AddressSanitizer lane whole on linux-64; and the proxy's body
   threshold named for what it does (`stream_over_bytes`).
8. **Release.** The packages exist; linux-64 builds, a channel and the
   uploads come with the public release.

After 1.0:
- **The API layer:**
  - help porting handler bodies in code generation
    (`tools/openapi_to_mojo.py`);
  - nested dependencies, and security schemes in the document.
- **Protocol additions:**
  - RFC 9218 priorities.
- **The shared contract:** WebSockets as v1.2, with one shared checker
  for the behaviour cases.
