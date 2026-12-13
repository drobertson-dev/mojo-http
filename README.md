# mojo-http

[![Ask DeepWiki](https://deepwiki.com/badge.svg)](https://deepwiki.com/drobertson-dev/mojo-http)

A native Mojo HTTP server and runtime built around compiler-generated
coroutines, its own cooperative scheduler, and nonblocking I/O on io_uring
(epoll and kqueue where it is not available). Each worker owns its executor
and connections.

![mojo-http's composite score in each of HttpArena's seven families, beside the untuned frameworks of the Flagship and Emerging leagues](docs/images/families-dark.png)

From [HttpArena](https://github.com/http-arena/HttpArena)'s official run of
this project's entry: one build, the framework's defaults, no setting
changed between profiles. [Benchmarks](#benchmarks) has every profile.

It is built with **its own toolchain: Mojo 1.2 with this project's compiler
and standard-library patches**, whose recipe is in this repository
([toolchain/](toolchain/README.md): what the patches repair, and what
validates them). `pixi run toolchain-install` unpacks a built one into the
checkout; the ASGI wheel and the conda packages bring it with them.
Modular's own 1.2.0 release does not build this code.

The toolchain is a bridge, not a fork. Each patch repairs one fault of
Modular's release and has a reproduction that Modular's own compiler can
be run against (those of a few recent repairs are kept back while Modular
looks at them), so at every Mojo release the toolchain moves to it, the
patches that release has made unnecessary are dropped, and the rest are
carried over. When a release of Modular's builds this code and gets every
reproduction right, the project goes back to Modular's compiler and the
toolchain is retired.

## Quick start

Install [Pixi](https://pixi.sh/latest/installation/). The host is Linux
x86-64 (Ubuntu 24.04 with a system C toolchain; glibc 2.35 or later): the
one platform the toolchain is built for so far. Linux ARM64 and Apple
Silicon macOS follow when it is built for them.

From a clone of this repository:

```sh
pixi install --locked
pixi run toolchain-install   # the compiler, downloaded from this repository's release
pixi run check
pixi run build-examples
./build/hello_server 8080 4
```

Expect [warnings about experimental coroutine support](docs/BUILDING.md#building)
when Mojo 1.2 compiles the examples with `async` and `await`.

From another terminal:

```sh
curl http://127.0.0.1:8080/
curl -N http://127.0.0.1:8080/stream
```

On Linux, install the system C/C++ tools (`build-essential` on Ubuntu).
Independent protocol suites and reference benchmarks also need Go and Python;
their script headers document additional setup.

## An application

```mojo
from mojo_http.http import Request, Response, Router, serve


def hello(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.text(String("Hello, ", req.param("name"), "!"))


def main() raises:
    var app = Router()
    app.get("/hello/:name", hello)
    serve(app^, "127.0.0.1", 8080, workers=4)
```

## A FastAPI-shaped API

```mojo
from mojo_http.api import Api, HTTPException, Path, Query, Route, serve


@fieldwise_init
struct Item(Copyable):
    var name: String
    var price: Float64
    var description: Optional[String]


struct ReadItem(Route):
    comptime Out = Item
    var item_id: Path[Int]
    var q: Query[Optional[String]]

    def handle(self) raises -> Item:
        if self.item_id.value != 1:
            raise HTTPException(404, "Item not found")
        return Item("pen", 1.5, self.q.value.copy())


def main() raises:
    var api = Api(title="Items")
    api.get[ReadItem]("/items/{item_id}")
    serve(api^, "127.0.0.1", 8000, workers=4)
```

An endpoint's fields are its inputs. Compile-time reflection fills and
validates them, encodes the result as JSON, and generates the OpenAPI
document (`/openapi.json`, Swagger UI at `/docs`). Errors come back as
FastAPI's 422s, and `mojo_http.testing.TestClient` tests it as FastAPI's
`TestClient` does. [The API layer](docs/API.md) covers models, inputs,
dependencies, state, testing and limits; `pixi run api-check` compares
[api_server.mojo](examples/api_server.mojo) with the same API written in
FastAPI.

## A Python ASGI application

```sh
pip install mojo-http-asgi                    # into the application's environment
mojo-http main:app --port 8000 --workers 4    # FastAPI, Starlette, ...: as uvicorn
```

[The ASGI bridge](docs/ASGI.md) serves an unchanged Python application:
HTTP/1.1 and HTTP/2 in Mojo workers, the application in CPython. FastAPI
itself, served this way, answers `api-check` exactly as it does on uvicorn.
The `mojo-http` launcher runs it from the application's own Python
environment, and on a free-threaded CPython it checks that no import has
turned the GIL back on.

## More examples

[app_server.mojo](examples/app_server.mojo) demonstrates static files, routing,
async streaming, uploads, a WebSocket, access logging and graceful shutdown.
[portable_app.mojo](examples/portable_app.mojo) imports only the portable
`http_app` interface and none of the server's internals.
[observed_app.mojo](examples/observed_app.mojo) keeps live metrics and an
access log through `App.on_response` and `http_app.observe`.

[examples/forms](examples/forms/README.md) is a whole application: a form
builder's backend on PostgreSQL, behind the reverse proxy, with a
WebSocket feed, a summary streamed from another service, and a gRPC side
generated from its `.proto` file. `pixi run app-check` runs it and checks
it as one, failures, cancellations and concurrency included.

## Benchmarks

[HttpArena](https://github.com/http-arena/HttpArena) runs every entry on
one 64-core machine, with the same load and connection counts for each. The
figures here are from its official run of [this project's
entry](bench/httparena/README.md) ([pull request
1893](https://github.com/http-arena/HttpArena/pull/1893)), the same binary
for all 26 profiles, beside the leaderboard's current results.

Profile by profile, against the best untuned framework that ran each:

![Each of the 26 profiles beside the best untuned framework that ran it: mojo-http is ahead on 21](docs/images/profiles-dark.png)

And in requests per second, beside frameworks in wide use:

![Requests per second on eight profiles, beside ntex, actix, fiber, Vert.x, Drogon, Bun, ASP.NET and others](docs/images/rps-dark.png)

The [benchmark history](bench/README.md) has this project's own
measurements, workload by workload, and what each change did to them.

## Architecture

Every layer is Mojo, from the io_uring driver to the FastAPI-shaped layer;
the one outside dependency is AWS-LC, for cryptographic primitives.

![The layers, from the application down to the toolchain, and four of the design's ideas: requests parsed in place, pinned workers that fold onto two cores when idle, backpressure by buffer starvation, a cache-aware buffer pool](docs/images/architecture-dark.png)

[Architecture](docs/ARCHITECTURE.md) describes each layer and the rules
between them.

## Included

- A worker-local runtime with task ownership, join, yielding, cancellation,
  timers, bounded channels and native threads.
- Nonblocking TCP, HTTP/1.1 persistence and streaming, HTTP/2 with HPACK and flow
  control, and graceful service shutdown.
- WebSockets (RFC 6455) over HTTP/1.1 and TLS, HTTP/2 (RFC 8441) and
  HTTP/3 (RFC 9220), with permessage-deflate (RFC 7692) when enabled.
- HTTP/3 over QUIC (off by default; graceful drain, key updates, Alt-Svc, Retry),
  response trailers, and gRPC (unary and streaming calls, compressed
  requests and replies, deadlines the server keeps; a client for calling
  other services) with a Protocol Buffers codec and bindings, server and
  client, generated from `.proto` files.
- PostgreSQL and Redis clients (pipelined worker-local pools; SCRAM-SHA-256,
  pipelined and interactive transactions and LISTEN/NOTIFY for
  PostgreSQL; pub/sub and `MULTI`/`WATCH` transactions for Redis; TLS to
  both), a process-wide cache,
  messages between workers, and a reverse proxy to HTTP/1.1 and HTTP/2
  upstreams, plain or over TLS, one or a balanced group, that passes
  long bodies, event streams and WebSockets through as they come, and
  gRPC calls with their trailers.
- Server-rendered [templates](docs/TEMPLATES.md) in Vue's syntax over
  typed data, checked when they load.
- Native Mojo TLS 1.3 protocol state on AWS-LC primitives, including
  X25519MLKEM768 exchange, ticket resumption, client certificates (mutual
  TLS, over HTTP/1.1, HTTP/2 and HTTP/3) and certificate reload without a
  restart.
- Routing, bounded request bodies, static-file helpers, logging and server metrics.
- A FastAPI-shaped layer: endpoint structs, JSON and validation by
  reflection, FastAPI's error format, OpenAPI and Swagger UI.
- Middleware around any application: hooks before the handler, before the
  response's head and after the response, or an async wrapper; with CORS,
  trusted hosts, an https redirect, signed sessions, rate limits, request
  ids and security fields.
- An ASGI bridge for Python applications (FastAPI, Starlette).
- An outbound HTTP/1.1 client, plain and HTTPS (TLS 1.3, certificates
  always verified), with a worker-local pool, streamed bodies both ways,
  server-sent events, redirects when asked, and WebSockets; and an
  HTTP/2 client beneath the proxy. The database clients and
  the proxy use its TLS sessions, verified unless their configuration says
  otherwise (PostgreSQL's sslmode, `rediss://?verify=`), and present a
  client certificate when a server asks.

Application dependencies are Mojo/stdlib and platform system libraries, plus
pinned AWS-LC cryptographic primitives. There is no Python (outside the optional ASGI bridge), external scheduler,
event loop, third-party HTTP parser or libssl in the application.

The [protocol profile](docs/PROTOCOLS.md) records the implemented bounds and
omissions. The [benchmark history](bench/README.md) includes workloads and
measured limits; local loopback results are not deployment performance
guarantees.

## Security review

Before 0.0.6 the whole project went through a security audit and
adversarial review by Anthropic's Claude Mythos model, run in an isolated
environment under Anthropic's Cyber Verification Program. It covered the
protocol implementations (HTTP/1.1, HTTP/2 and gRPC, QUIC and HTTP/3,
TLS 1.3, WebSockets), the runtime, the application layer and the ASGI
bridge, the outbound clients, and the compiler and standard library the
project is built with. It went in rounds: a review, the fixes, then an
independent check of the findings and their fixes.

- What it found in this project's own code is fixed and tested; the
  [changelog](CHANGELOG.md) describes each fix. The few costs that remain
  by design are documented where they apply, as the cost of some
  unanchored patterns is in the [API guide](docs/API.md).
- What it found in Mojo 1.2.0's compiler and standard library is repaired
  in this project's [toolchain](toolchain/README.md), which builds
  everything here and every package released from here, and has been
  passed on to Modular.

[SECURITY.md](SECURITY.md) lists the other checks behind the code and says
how to report a vulnerability.

## Development commands

| Command | Purpose |
|---|---|
| `pixi run check` | The toolchain's files, the lint, generated-table checks and tests |
| `pixi run check-repo` | Repository hygiene and documentation links |
| `pixi run test FILTER` | Tests selected by path substring (`--reached`: those a change in the working tree can reach) |
| `pixi run sanitize FILTER` | AddressSanitizer checks; see `scripts/sanitize.sh` |
| `pixi run proto-fuzz` | Protocol parsers (HTTP/1.1, HPACK, QPACK, QUIC, TLS, inflate...) fuzzed under AddressSanitizer |
| `pixi run net-fuzz` | HTTP/1.1, HTTP/2, WebSocket and HTTP/3 conversations fuzzed against AddressSanitizer servers |
| `pixi run alloc-census` | Heap allocations per request in steady state, HTTP/1.1, HTTP/2 and HTTP/3 |
| `pixi run fuzz` | The API layer's parsers fuzzed against FastAPI, Starlette and Pydantic |
| `pixi run probes` | The reproductions of Modular's compiler faults, all right on this toolchain |
| `pixi run tls-interop` | Independent TLS clients |
| `pixi run mtls-check` | Client certificates and certificate reload against OpenSSL, Python's ssl, curl and aioquic |
| `pixi run tlsfuzzer` / `pixi run bogo` | Pinned TLS conformance suites |
| `pixi run h2-check` | h2spec, independent H2 checks, and gRPC with grpcio |
| `pixi run grpc-codegen-check` / `grpc-proxy-check` | Generated gRPC bindings against protoc's; gRPC through the reverse proxy, to this server and to grpcio's |
| `pixi run quic-check` | QUIC and HTTP/3 against aioquic |
| `pixi run h3-grpc-ws-check` | gRPC and proxied WebSockets over HTTP/3 |
| `pixi run pg-check` | The PostgreSQL client against postgres:18 in Docker |
| `pixi run redis-check` | The Redis client against redis:7 in Docker |
| `pixi run ws-check` | WebSocket (RFC 6455, RFC 7692, RFC 8441) checks, cleartext and TLS, HTTP/1.1 and HTTP/2 |
| `pixi run ws-autobahn` / `ws-client-autobahn` / `ws-proxy-check` | The Autobahn testsuite against the server, the WebSocket client, and through the reverse proxy |
| `pixi run app-check` | The Forms application, checked as one (needs Docker) |
| `pixi run api-check` | The API layer's answers compared with FastAPI's |
| `pixi run asgi-check` | The ASGI bridge: a raw ASGI app, and FastAPI itself |
| `pixi run soak SECONDS PROFILES` | Mixed H1 and H2/TLS traffic, resource samples and shutdown |
| `pixi run bench-runtime` | Runtime microbenchmarks |
| `pixi run build-tools` | Go reference/load tools and, on macOS, the C syscall benchmark |
| `pixi run test-candidate` | Tests and probes with a new build of the toolchain, before it is pinned |

[Building and testing](docs/BUILDING.md) has every task and its prerequisites.

Mojo async support is experimental, and Modular's 1.2.0 compiler gets a
number of async shapes wrong: [the record of them](docs/ASYNC-ENVELOPE.md)
is what this project's toolchain repairs, and the probes keep each one
executable. One rule is the language's own and stays: an address kept as an
`Int` does not keep its value alive. The lint (`pixi run lint PATH`, or
`mojo-http-lint` from the package) reports it in an application's own code.

## Layout and documentation

```text
mojo_http/   platform, runtime, TCP, HTTP, TLS, HTTP/2 and API library
http_app/    portable application interface
http_client/ portable outbound HTTP client interface
examples/   HTTP and TCP applications
tests/      behavior, protocol and lifetime checks
probes/     compiler behavior and failure reproducers
bench/      benchmarks, load tools and reference history
scripts/    build, sanitizer and conformance commands
docs/       design, reference and compiler fault reports
```

- [Architecture](docs/ARCHITECTURE.md)
- [Building and testing](docs/BUILDING.md)
- [The FastAPI-shaped layer](docs/API.md)
- [The ASGI bridge](docs/ASGI.md)
- [Outbound HTTP](docs/OUTBOUND.md)
- [Deploying](docs/DEPLOYING.md): a container image, a systemd service, graceful stops
- [Protocols, limits and omissions](docs/PROTOCOLS.md)
- [What Modular's Mojo 1.2.0 gets wrong in async code](docs/ASYNC-ENVELOPE.md)
- [Portable application contract](docs/APP-CONTRACT.md)
- [Modularity](docs/MODULARITY.md)
- [Compiler probes](probes/README.md)
- [Security](SECURITY.md), [changes](CHANGELOG.md) and [third-party notices](THIRD_PARTY.md)

## License

Copyright 2026 David Robertson. [Apache 2.0 with the LLVM exception](LICENSE).
