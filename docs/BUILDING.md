# Building and testing

## Hosts

Tested on macOS (Apple silicon), and on Linux ARM64 and x86-64 (Ubuntu 24.04).
CI (`.github/workflows/ci.yml`) checks every push to main and every pull
request for hygiene, lint and the generated tables; runs the tests and the
FastAPI comparison on Linux x86-64 for a pull request (38 minutes on the
runner's two CPUs, most of it compiling); once a week, when main has moved
since the last weekly run, those and the tests, probes and crashers on the
patched toolchain and the tests under AddressSanitizer; and any of these,
or the tests on the other two hosts, when started by hand. Every lane has also passed on AWS: Graviton4
(ARM64) and an Intel Xeon Platinum 8488C (x86-64). On Linux, glibc 2.35 or
later is needed (Ubuntu 22.04, Debian 12 or later): this code uses nothing
newer than 2.34, but Mojo's runtime library `libAsyncRTRuntimeGlobals.so`
needs 2.35. `epoll_pwait2` needs a 5.11 kernel; older ones fall back to
`epoll_wait`.

## Prerequisites

- **[Pixi](https://pixi.sh/latest/installation/).** It installs the pinned
  toolchain: Mojo 1.2.0 and AWS-LC 5.12.0 (`pixi.toml`, `pixi.lock`).
- **On Linux,** the system C toolchain (`build-essential` on Ubuntu), which
  Mojo links through.
- **Only for some lanes:**
  - Go, to build h2spec, BoringSSL's test runner and the benchmark tools;
  - Python 3, for the checkers (lanes that need packages make their own
    virtualenv under `build/`);
  - curl, used by `tls-interop` and `h2-check` if present;
  - Docker, for `pg-check` (postgres:18), `redis-check` (redis:7) and
    `ws-autobahn` (crossbario/autobahn-testsuite);
  - [OrbStack](https://orbstack.dev), for the Linux lanes run from macOS.

  Each script's header lists what it needs.

## Building

```sh
pixi install --locked
pixi run build-examples      # build/hello_server, echo_server, app_server, portable_app
./build/app_server 8080 2    # then open http://127.0.0.1:8080/
```

To build your own program against the library, pass the repository root as
an import path. A program that serves TLS also links AWS-LC:

```sh
pixi run mojo build -I . my_server.mojo -o build/my_server
pixi run sh -c 'mojo build -I . -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc \
    -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib my_tls_server.mojo -o build/my_tls_server'
```

### Depending on it without the source

The conda package `mojo-http` holds the three packages, `mojo_http`,
`http_client` and `http_app`, as precompiled `.mojoc` files in the
environment's `lib/mojo/`, beside the standard library, so they import with
no `-I`. A `.mojoc` works only with the compiler that built it, so the
package depends on exactly `mojo-compiler ==1.2.0`, and on `aws-lc`. It
can't be installed beside mojo-native-http's package: both provide
`http_app`.

`pixi run package-conda` builds it for this platform into `build/conda/`
with rattler-build ([recipe/recipe.yaml](../recipe/recipe.yaml)), then tests
it: two examples, `api_server` and `outbound_app`, built in a fresh
environment against the installed package alone, the first serving a
request. Nothing is uploaded. Until it's published, a project uses that
directory as a channel:

```toml
[workspace]
channels = ["file:///path/to/mojo-http/build/conda", "https://conda.modular.com/max", "conda-forge"]

[dependencies]
mojo-http = "*"
```

`pixi run mojo build main.mojo` then builds it. A program that serves TLS
links AWS-LC, as above. The package also puts `mojo-http-lint` on the
environment's path: `mojo-http-lint src/`, run in the environment,
reports in the application's own sources the shapes the stock compiler
gets wrong without an error ([the async envelope](ASYNC-ENVELOPE.md)).

`pixi run package-wheel` builds the other package, for Python
applications: the `mojo-http-asgi` wheel ([the ASGI bridge](ASGI.md)), in
`build/wheel/`. It holds the launcher and `examples/asgi_server.mojo` built
for a baseline machine, not the host: Apple silicon from the M1 on macOS 13,
ARMv8.2 (Graviton2-class) or x86-64-v3 on Linux (`WHEEL_TARGET` overrides).
Beside the server are the libraries it loads (Mojo's runtime, AWS-LC's
libcrypto) and their license files; delocate or auditwheel bundles them, so
the wheel runs with no Mojo or Pixi. It's tagged `py3-none-<platform>`,
since the server loads whichever CPython runs the launcher. On Linux,
Modular's runtime needs glibc 2.35 and GCC 12's libstdc++ (Ubuntu 22.04,
Debian 12). The script then installs the wheel into a fresh uv venv and,
with an environment emptied of Pixi's paths, serves an ASGI application on
CPython 3.14 and 3.14t, checking that every library the server loaded came
from the wheel.

`pixi run package` is the quicker loop: the same `.mojoc` files in
`build/package/lib/mojo/`, a `MANIFEST` of the version, commit, compiler,
platform and digests in `build/package/share/mojo-http/`, and the same two
examples built against them with `-I`:

```sh
mojo build -I build/package/lib/mojo -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc \
    -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib my_server.mojo -o my_server
```

## Tasks

| Command | What it does |
|---|---|
| `pixi run check` | The lint, the generated HPACK tables check, and every test (`tests/`) |
| `pixi run lint [PATH...]` | What Mojo 1.2 gets wrong without saying so, reported (`tools/lint.mojo`, E1 to E10: [the async envelope](ASYNC-ENVELOPE.md)), over this repository or the paths given; with no path, the lint is then checked against its own cases (`tests/lint/`). `--toolchain patched` reports only the rule the patched toolchain's compiler does not repair (E5) |
| `pixi run test [FILTER]` | Tests only, optionally filtered by path substring |
| `pixi run sanitize [FILTER]` | Every test under AddressSanitizer (see below for macOS) |
| `pixi run check-repo` | Repository hygiene: tracked outputs, local paths, documentation links and task names |
| `pixi run probes` | Re-checks the compiler behaviour the runtime relies on (`probes/`) |
| `pixi run tail-scan` | Scans the examples' LLVM IR for two known compiler bugs (C16, C17) |
| `pixi run h2-check` | HTTP/2: h2spec and raw-frame checks, cleartext and TLS; gRPC with grpcio (pinned, in a virtualenv); trailers through curl |
| `pixi run quic-check` | QUIC and HTTP/3 against aioquic (pinned) |
| `pixi run pg-check` | The PostgreSQL client against postgres:18 in Docker, seeded from `tests/pg/data` |
| `pixi run redis-check` | The Redis client against redis:7 in Docker, open and with a password |
| `pixi run ws-check` | WebSockets: raw-frame checks, cleartext and TLS, permessage-deflate's with Python's zlib as the client's coder |
| `pixi run app-check` | The Forms application ([examples/forms](../examples/forms/README.md)): PostgreSQL 18 in Docker, the summarizer, the API on two workers and the gateway, then `tests/app/forms_check.py`: 53 checks of what it serves, failures, cancellations, concurrency and a graceful stop. These passing was the 1.0 feature freeze. `ASAN=1` for ASAN builds |
| `pixi run grpc-codegen-check` | gRPC code generation: `tools/proto_to_mojo.py`'s bindings for `tests/grpc/codegen/kitchen.proto`, served, against the Python that grpcio-tools (protoc) generates from the same file (pinned, in a virtualenv under `build/`); `ASAN=1` for an ASAN build |
| `pixi run grpc-proxy-check` | gRPC through the reverse proxy (an HTTP/2 upstream): grpcio's client, a gateway (`tests/grpc/proxy/gateway.mojo`), and behind it this project's gRPC server and grpcio's own; `ASAN=1` for an ASAN build |
| `pixi run h3-grpc-ws-check` | Over HTTP/3, with aioquic as the client: gRPC calls and their deadlines, the same through a gateway to an HTTP/2 upstream, and WebSockets through the reverse proxy; `ASAN=1` for an ASAN build |
| `pixi run ws-autobahn [CASES...]` | WebSockets: the Autobahn testsuite (`crossbario/autobahn-testsuite`, in Docker) against the ws test server with permessage-deflate, every case or the patterns given (`'12.*' '13.*'`); the counts per section from `tests/ws/autobahn_summary.py`, the reports in `build/autobahn/reports` |
| `pixi run ws-client-autobahn [CASES...]` | The WebSocket client: the Autobahn testsuite's fuzzing server (Docker) against `tests/ws/ws_client.mojo`, sections 1 to 10 or the patterns given; `ASAN=1` for an ASAN build |
| `pixi run ws-proxy-check [CASES...]` | WebSockets through the reverse proxy: the Autobahn testsuite against `tests/ws/ws_proxy.mojo` forwarding to the ws test server, sections 1 to 7 and 10 or the patterns given, then one WebSocket over HTTP/2 (hyper-h2, through uv); `ASAN=1` for ASAN builds |
| `pixi run asgi-check` | The ASGI bridge: `examples/asgi_server.mojo` serving a raw ASGI application and FastAPI itself (from a venv, `build/asgi-venv-<version>`), directly and through the launcher, with its server options (HTTPS, HTTP/2, root path, proxy headers, access log); `ASGI_PYTHON` picks another CPython, a free-threaded one for instance |
| `pixi run api-check` | The API layer: `examples/api_server.mojo` compared with answers recorded from FastAPI (`REFERENCE=1`: a live FastAPI, through uv), and a server generated from FastAPI's document (`tools/openapi_to_mojo.py`) |
| `pixi run compress-check` | `mojo_http.compress` against Python's zlib: a corpus round-tripped both ways at levels 1-9, with size and speed beside zlib's |
| `pixi run proto-fuzz [ITERATIONS] [SEED] [TARGET...]` | Protocol fuzzing under AddressSanitizer: mutated seeds through the HTTP/1.1, chunked, HPACK, QPACK, QUIC, HTTP/3 settings, TLS ClientHello, inflate, protobuf and RESP parsers, with each parser's guarantees checked (`tests/fuzz/README.md`); `ASAN=0` without the sanitizer |
| `pixi run net-fuzz [CASES] [SEED]` | Network fuzzing: generated and mutated HTTP/1.1, HTTP/2 (cleartext and TLS) and WebSocket conversations, and QUIC datagrams and HTTP/3 streams (with and without Retry), against AddressSanitizer builds of the h2, ws and h3 test servers, which must keep answering and log no sanitizer report |
| `pixi run alloc-census [REQUESTS] [WORKLOAD...]` | Heap allocations per request in steady state (`bench/alloc_census.py`): the arena server with `bench/tools/alloc_census.c` preloaded, one connection per workload (HTTP/1.1 alone and pipelined, h2c and h2 over TLS with 1 and 32 streams, HTTP/3 with 1 and 32), a snapshot after warm-up and another after REQUESTS; the Mojo runtime's and libc's allocations counted apart. `ALLOC_CENSUS_TRACE=N` prints a stack for every allocation of N bytes or more after warm-up |
| `pixi run fuzz` | Differential fuzzing of the API layer's parsers against FastAPI, Starlette and Pydantic (needs uv) |
| `pixi run tls-interop` | TLS 1.3 against OpenSSL's `s_client`, AWS-LC's `bssl` and curl |
| `pixi run tlsfuzzer` | TLS 1.3 conformance with tlsfuzzer's scripts |
| `pixi run bogo` | TLS 1.3 conformance with BoringSSL's test runner |
| `pixi run soak [SECONDS] [PROFILES]` | Mixed HTTP/1.1, HTTP/2-over-TLS and WebSocket traffic, with memory and descriptor samples and a shutdown under load |
| `pixi run bench-runtime` | Scheduler microbenchmarks |
| `pixi run bench-linux` | The standard HTTP benchmark in the OrbStack Linux machine |
| `pixi run build-tools` | Go load generators and reference servers and, on macOS, a C syscall benchmark |
| `pixi run build-examples` | The example servers, into `build/` |
| `pixi run package` | The packages as `.mojoc` files in `build/package/lib/mojo`, and a consumer built against them alone |
| `pixi run package-conda` | The conda package for this platform in `build/conda`, built by rattler-build and tested; no upload |
| `pixi run package-wheel` | The `mojo-http-asgi` wheel for this platform in `build/wheel`, with the server and its libraries, then run from a fresh venv on CPython 3.14 and 3.14t; no upload |
| `pixi run toolchain-setup` | The patched toolchain from its recipe ([toolchain/](../toolchain/README.md)): fetch Mojo 1.2.0's source, apply the patches, build, validate, select. Stages: `--prepare-only`, `--build-only`, `--validate-only` |
| `pixi run toolchain-pack` | The selected toolchain as an archive that installs by unpacking (`build/toolchain/dist/`), tried from an empty environment; `--pin` records it in `toolchain/dist.lock.json` |
| `pixi run toolchain-install` | The pinned archive (or the one named), fetched from its release if it is not on disk, checked against `toolchain/dist.lock.json`, unpacked under `build/toolchain/installed/` and tried |
| `pixi run package --patched` | The library precompiled by the patched toolchain, with its seam, in `build/package-patched`, then a consumer built against it alone |
| `pixi run package-conda-patched` | The patched build as two conda packages in `build/conda`, each built by rattler-build and tested: `mojo-http-toolchain` (the pinned archive, as `mojo-patched`) and `mojo-http-patched` (the library precompiled by it); no upload |
| `pixi run test-candidate` | The patched build: tests (with the patched toolchain's seam, `SEAM=stock` for the stock one) and probes with the patched compiler this checkout selected, or the pinned archive it installed (`MOJO_HTTP_TOOLCHAIN=` an unpacked archive elsewhere, `COMPILER_LAB=` another checkout's selection, `MOJO_CANDIDATE=` any launcher); ends PASSED, FAILED or SKIPPED |

The conformance lanes, the soak and `sanitize` accept `ASAN=1` (or are ASAN
lanes), building the server under test with AddressSanitizer. Generated
output goes to the ignored `build/` directory, and lane logs to
`build/conformance/logs`.

## Two toolchains

One source tree builds with either compiler. The stock Mojo release is the
default and needs nothing. The patched toolchain (Mojo 1.2 with this
project's compiler patches) is built from its recipe by `pixi run
toolchain-setup` ([toolchain/README.md](../toolchain/README.md): what it
needs, how long it takes, what it checks), or downloaded and unpacked as
an archive of that build by `pixi run toolchain-install` (a minute; the
same page), and builds the same code with one more include path, put first:

```sh
mojo build -I toolchain/patched -I . app.mojo -o app      # with the patched compiler
```

What differs lives in one package, `mojo_http_toolchain`: the stock
release's at the repository's root (found by `-I .`), the patched
toolchain's in `toolchain/patched/` (found first when that path comes
first). The rest of the code imports its names and branches on them with
`comptime if`. It has to be a package of its own: the stock compiler
rejects code it can't build even in a branch that is switched off, and
crashes on some it accepts, so patched-only code may live only in the
patched copy.

| | Stock | Patched |
|---|---|---|
| An HTTP/1.1 request's async handler | a task of its own, spawned per request, which the connection waits for | awaited in the connection's own task (`DIRECT_HANDLERS`): no task per request |
| A client that leaves while its handler runs | the connection, watching its socket, cancels the handler's task | the socket's guard (`guard_on_hangup`, runtime/io.mojo) cancels the connection's task, which is running the handler |
| HTTP/2 and HTTP/3 streams, WebSockets | a task per handler | the same |
| `mojo_http.api`: an async route's `handle`, an async dependency's `resolve`, an async cleanup | a task of its own each, joined (only a task's root may raise) | awaited where it is called, in the request's own task (`DIRECT_AWAITS`, `await_raising`): no task for any of them |

`pixi run test-candidate` runs the tests and the probes with the patched
compiler and the patched seam. `toolchain/checks/candidate-mojo.py` is that
compiler for a build by hand: `python3 toolchain/checks/candidate-mojo.py
build -I toolchain/patched -I . app.mojo -o app`. An unpacked archive's
`bin/mojo` is the compiler itself, wherever it is put (`python3
toolchain/dist.py installed` prints the installed one's path).

## AddressSanitizer on macOS

On Linux, `pixi run sanitize` uses the toolchain's own ASAN runtime. On
macOS, Mojo needs an upstream compiler-rt build of
`libclang_rt.asan_osx_dynamic.dylib`, because Apple's has a different ABI
marker. Point `ASAN_RT` at one; `scripts/sanitize.sh` explains which
versions work and where it looks by default.

## Linux from macOS

`scripts/linux.sh CMD...` runs a command in an OrbStack Linux machine
(`mojo-http-linux` by default, Ubuntu 24.04 ARM64), after copying the
working tree onto the machine's own disk:

```sh
sh scripts/linux.sh pixi run check
sh scripts/linux.sh env ASAN=1 pixi run ws-check
```

The script's header has the one-time machine setup. OrbStack forwards the
machine's ports to the Mac, so don't run network lanes on both at once.
`scripts/h2-check-linux.sh` and `scripts/bogo-linux.sh` cross-build the Go
tools for those lanes.

## Benchmarks

[bench/README.md](../bench/README.md) has the methods, raw results and their
limits. Loopback results on one machine are not deployment estimates.

`scripts/aws-bench.sh` runs the HTTP benchmark on two temporary AWS
instances in one cluster placement group: a server and a load generator, on
the private network, with Go `net/http` as the reference. It creates and
deletes everything it uses (the instances also terminate themselves after
90 minutes), and writes `build/aws-bench/<time>/results.md`:

```sh
AWS_PROFILE=name sh scripts/aws-bench.sh
```
