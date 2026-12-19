# Building and testing

## Hosts

This guide covers building the server from a checkout on Linux x86-64.
CI runs on Ubuntu 24.04. To use the library in your own project, follow
[Getting started](GETTING-STARTED.md).

glibc 2.35 and GCC 12's libstdc++ or later are needed (Ubuntu 22.04,
Debian 12 or later): this code uses nothing newer than glibc 2.34, but the
compiler and Mojo's runtime library need 2.35. `epoll_pwait2` needs a 5.11
kernel; older ones fall back to `epoll_wait`.

CI (`.github/workflows/ci.yml`) checks every push to main and every pull
request for hygiene, lint and the generated tables; runs the tests, the
probes and the FastAPI comparison for a pull request; once a week, when
main has moved since the last weekly run, those and the tests under
AddressSanitizer; and any of these when started by hand.

## Prerequisites

- **[Pixi](https://pixi.sh/latest/installation/).** It installs Python and
  AWS-LC 5.12.0 (`pixi.toml`, `pixi.lock`).
- **The compiler.** `pixi run toolchain-install` installs the
  [pinned toolchain](#the-toolchain) in the checkout.
- **The system C toolchain** (`build-essential` on Ubuntu), which Mojo
  links through.
- **Only for some lanes:**
  - the GitHub CLI (`gh`), signed in, only where an anonymous download is
    refused: `toolchain-install` downloads the compiler's archive from this
    repository's release over HTTPS, and falls back to `gh` (not needed
    when the archive is already in `build/toolchain/dist/`;
    `MOJO_HTTP_TOOLCHAIN_URL` names a mirror);
  - Go, to build h2spec, BoringSSL's test runner and the benchmark tools;
  - Python 3, for the checkers (lanes that need packages make their own
    virtualenv under `build/`);
  - curl, used by `tls-interop` and `h2-check` if present;
  - Docker, for `pg-check` (postgres:18), `redis-check` (redis:7) and
    `ws-autobahn` (crossbario/autobahn-testsuite).

  Each script's header lists what it needs.

## Building

```sh
pixi install --locked
pixi run toolchain-install   # once: the compiler, into build/toolchain/installed
pixi run build-examples      # compile the example servers into build/
./build/app_server 8080 2    # then open http://127.0.0.1:8080/
```

`mojo` in the pixi environment is the project's compiler
(`toolchain/bin/mojo` runs the installed one, and says what to do when
there is none). To build your own program against the library, pass the
repository root as an import path. A program that serves TLS also links
AWS-LC:

```sh
pixi run mojo build -I . my_server.mojo -o build/my_server
pixi run sh -c 'mojo build -I . -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc \
    -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib my_tls_server.mojo -o build/my_tls_server'
```

A build you ship or measure can fix where its functions start:
`--align-functions=64` puts every function of the program on a 64-byte
boundary, a cache line on x86-64, for about 1.4% more program. Without it
a function's place within a line follows the size of all the code before
it, and the same source runs a few percent faster or slower from one
build to the next (a compression loop here by 6%;
[the measurements](../bench/README.md)). The wheel's server and the Docker
image are built with it. It is an option of this project's toolchain;
Modular's `mojo` has none.

### Depending on it without the source

Two conda packages. `mojo-http-toolchain` is the compiler: the pinned
archive's tree, unchanged, under the environment's
`opt/mojo-http-toolchain`, with the command `mojo-patched` (it can share an
environment with Modular's release, whose `mojo` stays what it is).
`mojo-http` is the library: the three packages, `mojo_http`, `http_client`
and `http_app`, as precompiled `.mojoc` files in that toolchain's own
`lib/mojo/`, beside its standard library, so they import with no `-I`. A
`.mojoc` works only with the compiler that built it, so `mojo-http`
depends on exactly the toolchain that built it, and on `aws-lc`.

See [Install the package](GETTING-STARTED.md#install-the-package) for
the channel order, a complete Pixi manifest and a working program.

`pixi run package-conda` builds both for this platform into `build/conda/`
with rattler-build ([recipe/](../recipe/recipe.yaml)), then tests each: the
toolchain's installed files against the archive's own list, and two
examples, `api_server` and `outbound_app`, built in a fresh environment
against the installed packages alone, the first serving a request. Nothing
is uploaded; that directory is a channel too
(`file:///path/to/mojo-http/build/conda` in place of the address above).

A program that serves TLS links AWS-LC, as above. The package also puts `mojo-http-lint`
on the environment's path: `mojo-http-lint src/`, run in the environment,
reports in the application's own sources an address taken where its value
is last mentioned ([the lint](ASYNC-ENVELOPE.md#the-rule-that-remains)).

`pixi run package-wheel` builds the other package, for Python
applications: the `mojo-http-asgi` wheel ([the ASGI bridge](ASGI.md)), in
`build/wheel/`. It holds the launcher and `examples/asgi_server.mojo` built
for a baseline machine, not the host: x86-64-v3 on Linux (`WHEEL_TARGET`
overrides). Beside the server are the libraries it loads (the toolchain's
Mojo runtime, AWS-LC's libcrypto) and their license files; auditwheel
bundles them, so the wheel runs with no Mojo or Pixi. It's tagged
`py3-none-<platform>`, since the server loads whichever CPython runs the
launcher. It needs glibc 2.35 and GCC 12's libstdc++ (Ubuntu 22.04,
Debian 12). The script then installs the wheel into a fresh uv venv and,
with an environment emptied of Pixi's paths, serves an ASGI application on
CPython 3.12, 3.13, 3.14 and 3.14t, checking that every library the server
loaded came from the wheel and that no file in it names the machine it was
built on.

`pixi run package` is the quicker loop: the same `.mojoc` files in
`build/package/opt/mojo-http-toolchain/lib/mojo/`, a `MANIFEST` of the
version, commit, compiler, toolchain, platform and digests in
`build/package/share/mojo-http/`, and the same two examples built against
them with `-I`:

```sh
mojo build -I build/package/opt/mojo-http-toolchain/lib/mojo -Xlinker -L$CONDA_PREFIX/lib \
    -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib my_server.mojo -o my_server
```

## Tasks

| Command | What it does |
|---|---|
| `pixi run check` | The installed toolchain's files against the pin, the lint, the generated HPACK and QPACK tables checks, and every test (`tests/`) |
| `pixi run lint [PATH...]` | What the compiler accepts and the program then gets wrong, reported (`tools/lint.mojo`: an address taken where its value is last mentioned), over this repository or the paths given; with no path, the lint is then checked against its own cases (`tests/lint/`) |
| `pixi run test [FILTER]` | Tests only, optionally filtered by path substring; `pixi run test --reached` runs those a change in the working tree can reach |
| `pixi run sanitize [FILTER]` | Every test under AddressSanitizer; `--reached` as for `test` |
| `pixi run lanes [--since REF] [--all] [NAME...]` | The check lanes a change reaches (`scripts/lanes.py`: below), one at a time, logs in `build/lanes/`; `--all` every lane, or the ones named |
| `pixi run lanes-affected [--since REF] [PATH...]` | Which lanes a change reaches, and why, without running them |
| `pixi run check-repo` | Repository hygiene: tracked outputs, local paths, documentation links and task names |
| `pixi run probes` | The reproductions of what Modular's Mojo gets wrong (`probes/`), with the project's compiler: each must give the right answer. `pixi run -e stock probes-stock` runs them with Modular's release, to show the faults |
| `pixi run upstream-reports` | The reproductions of the reports written for Modular ([docs/upstream-reports/](upstream-reports/README.md)), with the project's compiler: each must give the right answer. `pixi run -e stock upstream-reports-release` and `pixi run -e nightly upstream-reports-nightly` run them with Modular's release and its nightly, and rewrite the reports' index from what those show |
| `pixi run h2-check` | HTTP/2: h2spec and raw-frame checks, cleartext and TLS; gRPC with grpcio (pinned, in a virtualenv); trailers through curl |
| `pixi run quic-check` | QUIC and HTTP/3 against aioquic (pinned) |
| `pixi run pg-check` | The PostgreSQL client against postgres:18 in Docker, seeded from `tests/pg/data` |
| `pixi run redis-check` | The Redis client against redis:7 in Docker, open and with a password |
| `pixi run ws-check` | WebSockets: raw-frame checks, cleartext and TLS, permessage-deflate's with Python's zlib as the client's coder |
| `pixi run app-check` | The Forms application ([examples/forms](../examples/forms/README.md)): PostgreSQL 18 in Docker, the summarizer, the API on two workers and the gateway, then `tests/app/forms_check.py`: 53 checks of what it serves, failures, cancellations, concurrency and a graceful stop. `ASAN=1` for ASAN builds |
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
| `pixi run package` | The packages as `.mojoc` files in `build/package`, laid out as the conda package is, and a consumer built against them alone |
| `pixi run package-conda` | The two conda packages for this platform in `build/conda`, each built by rattler-build and tested: `mojo-http-toolchain` (the pinned archive, as `mojo-patched`) and `mojo-http` (the library precompiled by it); no upload |
| `pixi run package-wheel` | The `mojo-http-asgi` wheel for this platform in `build/wheel`, with the server and its libraries, then run from a fresh venv on CPython 3.14 and 3.14t; no upload |
| `pixi run toolchain-setup` | The toolchain from its recipe ([toolchain/](../toolchain/README.md)): fetch Mojo 1.3.0's source, apply the patches, build, validate, select. Stages: `--prepare-only`, `--build-only`, `--validate-only` |
| `pixi run toolchain-pack` | The selected toolchain as an archive that installs by unpacking (`build/toolchain/dist/`), tried from an empty environment; `--pin` records it in `toolchain/dist.lock.json` |
| `pixi run toolchain-install` | The pinned archive (or the one named), fetched from its release if it is not on disk, checked against `toolchain/dist.lock.json`, unpacked under `build/toolchain/installed/` and tried: the compiler everything here is built with |
| `pixi run toolchain-check` | The installed toolchain's files against the pin; prints its compiler's path |
| `pixi run test-candidate` | Tests and probes with one build of the toolchain, its files checked before and after: the one this checkout built and selected (`toolchain-setup`), else the pinned archive it installed (`MOJO_HTTP_TOOLCHAIN=` an unpacked archive elsewhere, `MOJO_CANDIDATE=` any launcher); ends PASSED, FAILED or SKIPPED. What a new build of the toolchain has to pass before it is pinned |

**Builds that are kept.** Each test file is a program of its own, and
building them is most of what a test run takes. `tests/run.sh` builds a
program again only when what it is built from has changed since the build
it still has: its own source and every Mojo file it imports, the compiler
(file by file, so a toolchain rebuilt in place or one on trial counts as
another), the flags, and the locks of what is linked. Every test is still
run every time. How the sources are found, and how that is held to the
compiler, is in `tests/buildkey.py`; three things to know:

- Nothing is kept until `pixi run python3 tests/buildkey.py prove` has
  passed for the compiler and the tool at hand (it builds every test
  program from a tree in which only that program's sources are Mojo, a
  few minutes). A new compiler, or a change to the tool, needs it again;
  until then every build is made, as on a fresh checkout and in CI.
- `TEST_CACHE=0` builds everything. Use it for the run before a push.
- `pixi run python3 tests/buildkey.py why tests/http/test_parser.mojo`
  lists what a program is built from, and `... reached [PATH...]` the
  test programs a change reaches.

**Which checks to run.** The whole sweep, every lane after the tests and the
sanitizer, takes about an hour, and most changes cannot reach most of it.
`scripts/lanes.py` knows what each lane builds and which parts of the
library its traffic goes through (`h3` for QUIC and HTTP/3, `h2`, `tls`,
`ws`, `core` for the event loop and the HTTP core, and so on), so it can
tell which lanes a change reaches: a change to `mojo_http/quic/` reaches the
tests and the sanitizer runs that build it, `quic-check`,
`h3-grpc-ws-check` and `net-fuzz`, not the PostgreSQL or gRPC lanes. A
change to what everything is built with (the toolchain, the locks,
`pixi.toml`, the two selectors) reaches every lane, and so does a file no
lane names that is not documentation. Three steps:

1. While working: `pixi run test --reached`, then `pixi run lanes` (what the
   working tree reaches).
2. Before a push to main: `TEST_CACHE=0 pixi run check` and
   `pixi run lanes --since origin/main`.
3. At a milestone, before a release, and after a change to the toolchain,
   the event loop or the HTTP core: `pixi run lanes --all` and
   `pixi run sanitize`.

`LANES_LOCK=FILE` makes `lanes` hold FILE with `flock` while it runs (the
lanes listen on fixed ports, so two runs on one machine would collide).
`python3 scripts/lanes.py lint` checks that the table names every Mojo
program the lanes' scripts mention.

The conformance lanes, the soak and `sanitize` accept `ASAN=1` (or are ASAN
lanes), building the server under test with AddressSanitizer. Generated
output goes to the ignored `build/` directory, and lane logs to
`build/conformance/logs`.

## The toolchain

Everything here is built with one compiler: Mojo 1.3 with this project's
patches ([toolchain/README.md](../toolchain/README.md): what the patches
repair, how the toolchain is built and validated, how it is packed). A
checkout pins one build of it by the SHA-256 of its archive
(`toolchain/dist.lock.json`), and `pixi run toolchain-install` fetches that
archive from this repository's release, checks it, and unpacks it under
`build/toolchain/installed/` (a minute, 69 MiB). In the pixi environment
`mojo` is `toolchain/bin/mojo`, which runs that compiler and no other.

- `MOJO_HTTP_TOOLCHAIN=DIR` makes `mojo` an unpacked archive somewhere
  else, for one command: a new build on trial.
- `python3 toolchain/dist.py installed` (`pixi run toolchain-check`) checks
  the installed files against the pin and prints the compiler's path. An
  unpacked archive's `bin/mojo` is the compiler itself, wherever it is put.
- Building the toolchain from its recipe (`pixi run toolchain-setup`) is
  only needed to change the compiler: Bazel, a C++ toolchain and most of
  an hour.

Modular's own Mojo 1.3.0 does not build this code: it rejects, or
miscompiles, what the patches make work (awaiting a function that raises,
calling an async function through a value, and the shapes in
[the record of its faults](ASYNC-ENVELOPE.md)). Modular's release (1.2.0
then) was the default compiler up to 0.0.3, the last release built with
it.
`pixi run -e stock probes-stock` installs it in an environment of its own
and runs the reproductions with it.

## AddressSanitizer

The toolchain carries no ASAN runtime of its own. For `--sanitize
address`, `mojo` (toolchain/bin/mojo) links the locked compiler-rt of
`toolchain/sanitizer.toml`, which it installs under
`build/toolchain/sanitizer` on first use (a pixi environment of its own),
and gives the program a run path to it. So `pixi run sanitize` and
`ASAN=1` on a check lane need nothing set.

## Linux from macOS

`scripts/linux.sh CMD...` runs a command in an OrbStack Linux machine
(`mojo-http-linux` by default, Ubuntu 24.04 ARM64), after copying the
working tree onto the machine's own disk. Until the toolchain is built for
Linux ARM64 there is no compiler for that machine, so these scripts
(`scripts/linux.sh`, `h2-check-linux.sh`, `bogo-linux.sh`,
`bench-linux.sh`) wait for it; an x86-64 machine works as any Linux host
does.

## Benchmarks

[bench/README.md](../bench/README.md) has the methods, raw results and their
limits. Loopback results on one machine are not deployment estimates.

`scripts/aws-bench.sh` runs the HTTP benchmark on two temporary AWS
instances in one cluster placement group: a server and a load generator, on
the private network, with Go `net/http` as the reference. It creates and
deletes everything it uses (the instances also terminate themselves after
90 minutes), and writes `build/aws-bench/<time>/results.md`. The server is
built on its instance with the toolchain's archive, sent from this machine,
so its type must be x86-64 until the toolchain is built for ARM64
(`SERVER_TYPE=`; the script checks before it starts anything, and its
toolchain steps have not been run on AWS yet):

```sh
AWS_PROFILE=name sh scripts/aws-bench.sh
```

## Releasing

A release is a version, a tag, and the wheel a runner builds from that tag.

1. Set the version in `pixi.toml`, `python/pyproject.toml` and
   `python/mojo_http_asgi/__init__.py`, and head the newest section of
   [CHANGELOG.md](../CHANGELOG.md) with it. Run `pixi run check`,
   `pixi run asgi-check` and `pixi run -e package package-wheel`, and
   commit.
2. Tag that commit on `main` and push the tag:

   ```sh
   git tag -a v0.0.4 -m "mojo-http 0.0.4" && git push origin v0.0.4
   ```

3. Build the packages on a runner from the tag
   ([release.yml](../.github/workflows/release.yml): it builds the wheel
   and the two conda packages, installs and runs each, and keeps them as
   artifacts):

   ```sh
   gh workflow run release.yml --ref v0.0.4
   ```

   With `-f publish=true` the same run uploads the wheel to PyPI. That uses
   PyPI's trusted publishing, so no token is stored: the PyPI project
   `mojo-http-asgi` names this repository, the workflow `release.yml` and
   the environment `pypi` as its publisher. With `-f conda=true` it
   uploads the conda packages to the prefix.dev channel
   `drobertson-dev/mojo-http`, whose repository access names this
   repository and the same workflow, so no key is stored for that either.

   Run it once without either input before the run that uploads. The wheel
   and the conda packages are built by separate jobs, and one upload does
   not wait for the other package's check: 0.0.8's conda packages went
   out while its wheel failed, so that version has no wheel.
4. Make the GitHub release from the tag, with the run's wheel attached:

   ```sh
   gh run download <run id> -n wheel-linux-x86_64 -D build/release
   gh release create v0.0.4 --verify-tag --title "mojo-http 0.0.4" --notes-file notes.md build/release/*.whl
   ```

The toolchain has its own releases, tagged `toolchain-<version>-<recipe>`,
which `toolchain/dist.lock.json` pins ([toolchain/README.md](../toolchain/README.md));
a library release doesn't make one.
