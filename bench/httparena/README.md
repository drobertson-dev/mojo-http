# mojo-http in HttpArena

[HttpArena](https://github.com/http-arena/HttpArena) is an HTTP benchmark with
standard workloads ("profiles"), a validation suite, and entries for a few
hundred servers and frameworks. This directory holds mojo-http's three
entries: `mojo-http` here, and two that put its image behind a proxy for
the profiles that want one (`caddy/` and `nginx/`). `prepare.sh` stages
them into an HttpArena checkout in either of two forms: as they go into a
pull request to HttpArena, or built from any commit of this checkout, to
measure it on our own machines beside HttpArena's other entries.

- `server.mojo`: the endpoints the profiles call, on mojo_http's `Router`:
  - `GET`/`POST /baseline11` and `GET /baseline2`: sum the query's
    integers, plus a POST body's (Content-Length or chunked);
  - `GET /pipeline` answers `ok`;
  - `GET /delay/{ms}` waits asynchronously;
  - `POST /echo` sends the body back;
  - `POST /json?k=N` parses a `JsonDocument`, reverses and rotates each
    array right by N places, then writes the document with `send_json`;
  - `GET /json/{count}?m=N` returns that many dataset records with totals;
  - `/ws` echoes WebSocket messages. Both images already link AWS-LC for TLS
    and build with `-D MOJO_HTTP_AWSLC_SHA1=1` to use its SHA-1 implementation
    for the HTTP/1.1 handshake. The library defaults to the standalone version.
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
    takes it. Each worker caches the files in memory and follows the disk
    (it watches the directories and the files themselves, and checks a
    file again when something has happened), so a replaced file is served
    on the next response (HttpArena's staleness probe).

  One program per listener. Both image definitions set
  `MOJO_HTTP_DELAY_ACK=1` for short plaintext TCP connections on Linux.
  Set it to `0` to compare the default ACK policy. The TLS listeners
  are unaffected. To measure split writes with Nagle enabled, run
  `python3 bench/httparena/tools/ack-latency.py --port 8080` against
  a local server, once with each setting.
- `entrypoint.sh` starts four of them:
  - 8080: HTTP/1.1, h2c by prior knowledge, WebSockets;
  - 8082: the same, for the h2c profiles;
  - 8081: TLS 1.3, ALPN `http/1.1` only;
  - 8443: TLS 1.3 with h2, and HTTP/3 over QUIC on UDP 8443.

  Each listener normally has one worker per available CPU. On an
  automatically detected eight-CPU budget the HTTP/1 TLS listener uses
  five workers. This improved JSON and file throughput on a four-core
  SMT partition while keeping the eight-CPU allocation. Set `WORKERS`
  to use a fixed count on all listeners. `H1_WORKERS` and
  `H1_TLS_WORKERS` override the count on 8080 and 8081 respectively.
  In the same test, `H1_TLS_WORKERS=6` traded some peak JSON throughput
  for lower p99 latency.

  On 8080, `H1_WORKERS=7` helped short-lived WebSockets, limited
  connections and the paced million-request workload on eight logical
  CPUs. It also cost sustained throughput on persistent connections.
  Keep the default for mixed traffic and measure the override with the
  expected connection lifetime and request rate.

  The servers stand or fall together. When one
  exits without being asked to, the launcher stops the others and the
  container ends with a failure
  (`bash bench/httparena/tools/entrypoint-check.sh` checks that, with a
  stand-in for the server).
- `Dockerfile` is the entry's own: it fetches mojo-http at the commit it
  pins (`MOJO_HTTP_COMMIT`, by its hash), installs what `pixi.lock` names
  and the compiler that commit pins, from the project's release, then
  builds the server for the machine it runs on. An entry that needs a
  later commit of the library pins that one, once it is pushed.
- `Dockerfile.staged` is the same with the source and the compiler taken
  from the build context, for a commit that need not be published.
- `meta.json` subscribes to the profiles that pass validation.
- `ENTRY.md` is the entry's README in HttpArena (`nginx/README.md` and
  `caddy/README.md` are the two stacks').
- `nginx/` is a second entry, `mojo-http_nginx`, for the gateway profiles and
  production-stack: stock nginx at the edge (`proxy/`, `proxy-h3/`: TLS with
  h2, and h3 through its http_v3_module, on 8443, the static files with
  their `.gz` twins) and this entry's image, unchanged, behind it on 8080
  over pooled HTTP/1.1 (`compose.gateway.yml`, `compose.gateway-h3.yml`).
  The standard tier wants a production proxy at the edge.
- `caddy/` is a third, `mojo-http_caddy`: the gateway profiles with Caddy at
  the edge instead, a quarter of nginx's rate on gateway-64 on the 32-core
  box (39k against 142k). `compose.gateway-mojo.yml` (not a profile's file)
  puts mojo-http there instead (`arena-server gateway`, through
  `mojo_http.http.upstream`), to compare.
- `prepare.sh` stages the three into an HttpArena checkout as
  `frameworks/mojo-http`, `frameworks/mojo-http_caddy` and
  `frameworks/mojo-http_nginx`. The two stacks build their server from
  `../mojo-http`.
  - `prepare.sh --upstream ARENA`: the entries as a pull request holds
    them, text files only. It refuses unless the commit the Dockerfile pins
    is on a branch of the remote and the library here is that commit's.
  - `prepare.sh ARENA [COMMIT]`: with `Dockerfile.staged`, a `git archive`
    of the commit to measure (HEAD if none is named) and its toolchain's
    archive.
- `tools/zrk.Dockerfile` builds the `zrk:local` image the fixed-rate
  profiles need, on x86-64 or ARM64 (below).

**Why three entries.** `validate.sh` runs everything an entry subscribes
to in one process, and for an entry with both kinds it keeps the entry's
own container on the host's 8080 and 8443 while each stack comes up. The
stack's edge and server then can't bind, and the checks reach the entry's
container instead: the gateway checks pass against the wrong server, and
production-stack's 401 checks fail. HttpArena's reference entries split
the same way (`aspnet-minimal`, `aspnet-minimal_caddy`,
`aspnet-minimal_nginx`), and its CI already sends an entry with a
`compose.*.yml` to the self-hosted machine, isolated profiles and all.

## Running it

```sh
git clone --depth 1 https://github.com/http-arena/HttpArena.git ~/httparena
sh bench/httparena/prepare.sh ~/httparena                # or: ... ~/httparena <commit>
sh bench/httparena/prepare.sh --upstream ~/httparena     # or: as a pull request holds them
cd ~/httparena
./scripts/validate.sh mojo-http
./scripts/validate.sh mojo-http_nginx                    # needs Docker Compose
./scripts/validate.sh mojo-http_caddy
./scripts/benchmark-lite.sh mojo-http baseline,limited-conn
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

The entries list the profiles they support in their respective `meta.json` files.

`mojo-http`:
- `baseline` and `limited-conn` (HTTP/1.1), and `async`
  (`GET /delay/{ms}` over held connections);
- `latency-1m` and `latency-10k`: baseline's GET at a fixed offered rate,
  ranked on the CPU it cost the server (zrk, below);
- `connections-1m` grows the number of held HTTP/1.1 connections on port
  8080 by 100,000 per step up to a million. Each sends one GET every four
  seconds. The default idle timeout is five seconds;
- `uneven-con` first exercises 64,000 connections and then keeps 1,024
  busy on just two server CPUs. The same baseline GET runs in both windows;
- `json` uses the POST route above with documents up to 1 MiB and 32
  levels deep. `json-comp` (gzip from `Compress`) and `json-tls` use the
  dataset GET route;
- `8gbit` (a 10 KB echo over TLS, also at a fixed rate) and `static-tls`
  (HTTP/1.1 over TLS);
- `async-db` and `fortunes` (PostgreSQL; fortunes rendered by
  `mojo_http.template`);
- `baseline-h2` and `static-h2` (HTTP/2 over TLS);
- `baseline-h2c` and `json-h2c` (HTTP/2 cleartext, prior knowledge);
- `baseline-h3` and `static-h3` (HTTP/3; validation needs HttpArena's
  `h2load-h3` image, built from its `docker/h2load-h3.Dockerfile`);
- `unary-grpc` and `unary-grpc-tls`;
- `echo-ws`, `echo-ws-pipeline` and `echo-ws-limited` (WebSockets).

`mojo-http_nginx` (validation needs Docker Compose): `gateway-64`,
`gateway-h3` and `production-stack`. The gateway profiles need nothing
beyond the entry's image and the proxy's config. production-stack:
- nginx at the edge (`proxy-production/`), checking the JWT through
  HttpArena's shared authsvc;
- Redis;
- mojo-http serving `/api/items/{id}` (GET and POST), `/api/me` and
  `/public/*`. Reads go through `mojo_http.cache` (shared by the
  workers), then Redis, then Postgres.

Things to know in HttpArena's harness, as of its commit `19e9409`
(2026-11-03):
- **`benchmark-lite.sh` replaces the profile table with its lite subset,
  then refuses any entry whose `meta.json` names a profile outside it**
  (`async`, `latency-1m`, `json-tls`...). Most upstream entries do, so to
  compare against them, trim their `tests` to the lite profiles in the local
  copy, and `git checkout` them afterwards. For a profile the subset lacks
  (`async`, `fortunes`, the latency profiles...), run a copy of the script
  with a row added for it.
- **The fixed-rate profiles need zrk.** HttpArena's
  `docker/zrk.Dockerfile` fetches only zrk 2.3.0's x86-64 release, though
  the same release publishes an ARM64 Linux binary. `tools/zrk.Dockerfile`
  here builds `zrk:local` from either, each checked against the release's
  SHA-256. The lite script doesn't build that image, so build it first.
- **On a small machine**, cut the compose files' cpusets (sized for its
  64-CPU box) to the machine's CPUs. Neither the lite driver nor those
  cpusets fit the 4-vCPU dev box, so the gateway and production-stack
  numbers in [bench/README.md](../README.md) come from h2load run by hand
  with the driver's arguments.

## Measuring on the benchmark box

`box/` holds the scripts behind the comparisons in
[bench/README.md](../README.md). They run on a 32-core x86-64 Linux box
with an HttpArena checkout at `~/httparena` (its CPU sets cut in half:
the server on 0 to 15, the load generators on 16 to 31), the images
built, and a `mojo-http-base:local` image holding the pinned toolchain.

- `stage.sh REV NAME` (from a checkout here) puts a commit's entry and
  source on the box as `~/stage-NAME`.
- `ab.sh OLD NEW "profile[@conns] ..."` runs two staged trees turn about
  and prints, beside each rate, the application's and the kernel's
  instructions and the cycles a request, from the hardware counters.
  Rates drift by the hour there; these don't.
- `standings.sh "profile:rival ..."` runs ours and each profile's leader
  back to back.
- `diag.sh FW PROFILE CONNS`, for ours and a rival, then
  `diag_sum.py PROFILE FW FW`: busy cores, instructions, cycles, cache and
  TLB misses, system calls, and how many sends and receives a request
  takes, of what size. Two servers that look alike in a profiler can
  differ here (one send a batch against a small one and then the rest).
- `iprof.sh FW PROFILE CONNS`: our functions' shares on the io_uring path.
- `cg_run.sh` (in the base image, with `cg_load.py` or `cg_ws.py` as the
  load): exact instructions a request by function and source line, or with
  `CG_CACHE=1` the lines that miss a 1 MiB cache when 2,000 connections
  take turns. `cg_lines.py` reads its output.
- `frames.py PORT N grpc|get PATH` prints the HTTP/2 frames a server sends,
  ours or a rival's: what a load generator has to parse for each response.
