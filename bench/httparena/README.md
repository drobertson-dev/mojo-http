# mojo-http in HttpArena, locally

[HttpArena](https://github.com/MDA2AV/HttpArena) is an HTTP benchmark with
standard workloads ("profiles"), a validation suite, and entries for a few
hundred servers and frameworks. This directory is a mojo-http entry for
running it on our own machines, beside its other entries. It isn't submitted
upstream.

- `server.mojo`: the endpoints the profiles call, on mojo_http's `Router`:
  - `GET`/`POST /baseline11` and `GET /baseline2`: sum the query's
    integers, plus a POST body's (Content-Length or chunked);
  - `GET /pipeline` answers `ok`;
  - `GET /delay/{ms}` waits asynchronously;
  - `POST /echo` sends the body back;
  - `/ws` echoes WebSocket messages;
  - `GET /async-db?min=&max=&limit=` queries PostgreSQL
    ($DATABASE_URL) through `mojo_http.pg`: a prepared statement per
    connection, queries pipelined over each worker's pool, its share of
    $DATABASE_MAX_CONN less the three superuser slots;
  - `GET /fortunes` renders the fortune table through `mojo_http.template`
    (`fortunes.html`): the rows, plus one added per request, sorted by
    bytes, escaped;
  - `POST /benchmark.BenchmarkService/GetSum` is gRPC's unary call
    (`mojo_http.grpc`), over h2c on 8080 and h2 on 8443;
  - `/static/{file}` serves `/data/static` through `Static`, with
    `precompressed=True`: a file's `.br` or `.gz` twin for a client that
    takes it. Each worker caches the files in memory and `stat`s the file
    on every request, so a replaced file is served on the next response
    (HttpArena's staleness probe).

  One program per listener, a worker per CPU.
- `entrypoint.sh` starts four of them:
  - 8080: HTTP/1.1, h2c by prior knowledge, WebSockets;
  - 8082: the same, for the h2c profiles;
  - 8081: TLS 1.3, ALPN `http/1.1` only;
  - 8443: TLS 1.3 with h2, and HTTP/3 over QUIC on UDP 8443.
- `Dockerfile` installs Pixi and the pinned toolchain from `pixi.lock`, then
  builds the server for the machine it runs on.
- `compose.gateway.yml` and `compose.gateway-h3.yml`: the gateway profiles'
  stacks, Caddy at the edge (`proxy/`: TLS with h2 and h3 on 8443, the
  static files with their `.br`/`.gz` twins) and mojo-http behind it on
  8080 over pooled HTTP/1.1. The standard tier wants a production proxy at
  the edge. `compose.gateway-mojo.yml` (not a profile's file) puts
  mojo-http there instead (`arena-server gateway`, through
  `mojo_http.http.upstream`), to compare.
- `meta.json` subscribes to the profiles that pass validation.
- `prepare.sh` stages the entry into an HttpArena checkout as
  `frameworks/mojo-http`, with a `git archive` of the commit to measure.

## Running it

```sh
git clone --depth 1 https://github.com/MDA2AV/HttpArena.git ~/httparena
sh bench/httparena/prepare.sh ~/httparena                # or: ... ~/httparena <commit>
cd ~/httparena
./scripts/validate.sh mojo-http
./scripts/benchmark-lite.sh mojo-http baseline,pipelined
```

It needs Docker. `benchmark-lite.sh` is HttpArena's driver for small
machines: load generators in containers, no CPU pinning, threads at half the
cores.

HttpArena's `scripts/lib/system.sh` tunes the host before a run with
`sudo`: the CPU governor, `somaxconn`, `tcp_tw_reuse`, the local port range,
and a 1500-byte loopback MTU. It also restarts Docker and drops the page
cache. On a shared machine, put a `sudo` that refuses first on `PATH`.
Every one of those calls tolerates failure, so the run goes on untuned. The
loopback MTU then stays at Linux's 65536 for every entry, so local numbers
compare with each other, not with HttpArena's leaderboard.

## Profiles

Covered:
- `baseline`, `pipelined` and `limited-conn` (HTTP/1.1);
- `json-comp` (gzip from `Compress`) and `json-tls`;
- `8gbit` (a 10 KB echo over TLS) and `static-tls` (HTTP/1.1 over TLS);
- `baseline-h2` and `static-h2` (HTTP/2 over TLS);
- `baseline-h2c` and `json-h2c` (HTTP/2 cleartext, prior knowledge);
- `echo-ws`, `echo-ws-pipeline` and `echo-ws-limited` (WebSockets);
- `baseline-h3` and `static-h3` (HTTP/3; validation needs HttpArena's
  `h2load-h3` image, built from its `docker/h2load-h3.Dockerfile`);
- `async-db`, `unary-grpc`, `unary-grpc-tls`, `gateway-64` and `gateway-h3`
  (below).

`async` (`GET /delay/{ms}` over held connections) isn't in
`benchmark-lite.sh`'s table; to run it locally, add a row for it (fewer
connections than the full 32,000 if the machine's ephemeral port range is
the default).

Two things in HttpArena's harness, as of its commit `19e9409` (2026-11-03):
- **`benchmark-lite.sh` replaces the profile table with its lite subset,
  then refuses any entry whose `meta.json` names a profile outside it**
  (`async`, `latency-1m`, `json-tls`...). Most upstream entries do, so to
  compare against them, trim their `tests` to the lite profiles in the local
  copy, and `git checkout` them afterwards.
- **`8gbit` needs zrk.** Its pinned release ships only an x86-64 binary, and
  the lite script doesn't build its image. On an ARM64 machine the profile
  validates but can't be measured.

Also covered: `async-db` and `fortunes` (PostgreSQL; fortunes isn't in the
lite driver's table, so add a row for it), `unary-grpc` and `unary-grpc-tls`,
and `gateway-64` and `gateway-h3` (validation needs Docker Compose; on the
4-vCPU dev box, cut the compose files' cpusets to its CPUs). Neither the
lite driver nor the gateway profiles' cpusets fit a 4-vCPU box, so the
gateway numbers in [bench/README.md](../README.md) come from h2load run by
hand with the driver's arguments.

`production-stack` is covered too (`compose.production-stack.yml`):
- nginx at the edge (`proxy-production/`), checking the JWT through
  HttpArena's shared authsvc;
- Redis;
- mojo-http serving `/api/items/{id}` (GET and POST), `/api/me` and
  `/public/*`. Reads go through `mojo_http.cache` (shared by the
  workers), then Redis, then Postgres.

Skipped: the streaming gRPC profiles.

**Validating everything at once.** `validate.sh` runs the entry's own
container, with the certificates, while it brings each compose stack up.
On the host network both want 8443, so the stack's edge can't bind it and
the checks reach the entry's own container instead (which has no auth
wall: production-stack's 401 checks fail). Validate the compose profiles
on their own (a `meta.json` with just them): `gateway-64` and
`gateway-h3` pass 24 of 24 that way, and `production-stack` 15 of 15. The
benchmark itself runs one profile at a time, so it isn't affected. An
entry that needs both at once can bind its edge to the loopback
addresses with `reuseport` and its backend to another port, as anole's
does (not done here).
