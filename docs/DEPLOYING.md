# Deploying

Run a Mojo HTTP application in a container or as a systemd service.
For networks outside your control, put a mature reverse proxy in front
of the server and review the [security guidance](../SECURITY.md).

## Workers and CPUs

Give the server a worker for each CPU it may use (`workers=` on `serve`; a container's
`cpuset` counts). With that many, each worker stays on its own CPU (Linux), which keeps
its caches and, at a high rate, lowers the tail latency a good deal: 398 to 140 us at
p99 at a million requests a second in [our measurements](../bench/README.md).

If the machine runs other busy work on the same CPUs, set
`ServerConfig.pin_workers = False`, since a pinned worker can't move away from a CPU
that's busy. So too for several server processes sharing the CPUs: give each its own
`cpuset`, or turn it off.

While a server with pinned workers is nearly idle (under two fifths of one CPU in use)
they all run on the first two of its CPUs, and each goes back to its own the moment
more arrives than that. A request to an idle server otherwise wakes a core whose caches
have gone cold since its last one: at 10,000 requests a second over 16 workers, sharing
took a seventh off the CPU a request costs and most of the tail off its latency
([measurements](../bench/README.md)). A flood that arrives while the workers share pays
for it once, in the moment they take to spread: 5% on the mean latency of the 20 s that
followed, in the same measurements. `share_idle_core = false` keeps every worker on its
own CPU always.

The kernel gives each worker about the same number of connections. It can't know
which of them will be busy. When one worker has more work than time and others are
idle, the busy one hands plain HTTP/1.1 connections to the idle ones, each as its next
request begins, until the load is about even. Nothing changes for the client: the
connection stays open and every request is answered in order.
`HttpServer.stats().moved` counts the connections handed on.
`balance_workers = false` keeps every connection on the worker that accepted it.
Connections over TLS and HTTP/2 always stay where they were accepted.

## Settings

Use `ServerConfig.load` to change settings without rebuilding the server.

```mojo
serve(app, "0.0.0.0", 8080, workers=16, config=ServerConfig.load("mojo-http.toml"))
```

Set one field per line in `mojo-http.toml`. Fields you omit keep their
defaults. An unknown field or an invalid value stops startup.

```toml
# The reverse proxy supplies the Date header.
date_header = false
max_body = 10_485_760
```

| Setting | When to change it |
|---|---|
| `date_header = false` | A proxy supplies `Date`. Leave it enabled for direct connections. |
| `pin_workers = false` | Workers share CPUs with other busy processes. |
| `share_idle_core = false` | Keep each worker on its own CPU even at low traffic. |
| `balance_workers = false` | Keep every connection on the worker that accepted it, even when that worker is overloaded and others are idle. |
| [`h1 = false`](#http2-only-listeners) | Reserve a TCP listener for HTTP/2. |
| `h3 = true` | Enable HTTP/3 over UDP. On the public internet, `h3_retry = true` checks the client address at the cost of a round trip. |
| [`memory_budget`](#memory) | Adjust when workers start closing connections to recover memory. |
| `max_upload` (256 MiB) | Change the total size allowed for a multipart body. |
| `max_upload_memory` (8 MiB) | Limit how much of that body stays in memory before route dependencies run. |
| `ws_max_message` (1 MiB) | Allow larger WebSocket messages. Also check `ws_message_timeout_ms` (30 s). |

### HTTP/2-only listeners

Both `h1` and `h2` default to `true`. If a backend accepts only HTTP/2,
for example a gRPC service behind a proxy, use these settings.

```toml
h1 = false
h2 = true
```

With TLS the listener advertises only `h2` through ALPN. On a cleartext
port, clients must start with the HTTP/2 preface (prior knowledge).
Keep `h1` enabled if a health check or proxy uses HTTP/1.1. Disabling
both protocols prevents startup, even with HTTP/3 enabled.

### Long-lived connections

A service that keeps connections open for minutes (a WebSocket session, a
response streamed as it is computed) needs none of these raised to stay
connected: a WebSocket may idle between messages for as long as it likes,
and a streamed response has no deadline of the server's. The settings
that do end a connection are about a peer that has stopped moving:

| Setting | Default | It ends |
|---|---|---|
| `idle_timeout_ms` | 5 s | a keep-alive connection with no request on it |
| `request_timeout_ms` | 10 s | a request whose head (and, for a synchronous handler, body) is still arriving |
| `body_idle_timeout_ms` | 10 s | an async handler's body read with no bytes arriving |
| `body_deadline_ms` | off | an async handler's body not complete this long after its head |
| `write_timeout_ms` | 10 s | a response, or a WebSocket message, a client isn't reading |
| `ws_message_timeout_ms` | 30 s | a WebSocket message not whole this long after its first byte |

Raise `write_timeout_ms` for clients that read in bursts, and
`ws_message_timeout_ms` with `ws_max_message` for large messages.
None of them has a largest value: a figure past what the clock can count
(146 years of milliseconds) is a timeout that doesn't come.

One setting does bound the application's own time, and only when the
server is told to stop: `shutdown_grace_ms` (10 s), how long a graceful
stop lets requests in progress finish before it cancels them
([below](#stopping)). A service whose responses take longer raises it,
together with whatever its supervisor waits before killing the process
(systemd's `TimeoutStopSec`, Kubernetes'
`terminationGracePeriodSeconds`, `docker stop -t`).
0 is no grace: what is in progress is cancelled at once. There is no
largest value: a figure past what the clock can count (146 years of
milliseconds) means a stop that waits for every request, however long.

## Memory

A per-request body limit still lets many simultaneous uploads fill a
container. `ServerConfig.memory_budget` tells workers when to start
closing connections to recover memory. Usage can briefly exceed this
threshold. Keep a separate container limit.

| Value | Behaviour |
|---|---|
| `0` (default) | Calculate the threshold from the container or machine. |
| Positive integer | Use that many bytes. For example, `536_870_912` sets a 512 MiB threshold. |
| `-1` | Disable connection shedding. Per-request limits still apply. |

**With a finite Linux cgroup v2 limit**, the server counts memory across
the group, including other processes, socket buffers and tmpfs. It
excludes reclaimable file cache.

Just before the first connection, the server recalculates the automatic
budget once. It subtracts memory already in use from the container limit,
then sets aside some of the remaining memory as headroom. This accounts
for models and other data loaded at startup.

| Memory available before the first connection | Headroom |
|---|---|
| At least 1 GiB | One quarter of the available memory |
| 512 MiB to less than 1 GiB | 256 MiB |
| Less than 512 MiB | Half of the available memory |

For example, if a 512 MiB container already holds 300 MiB, the server
reserves half of the remaining 212 MiB. That leaves 106 MiB to grow
before usage reaches the 406 MiB threshold. A model loaded during the first
request uses part of that 106 MiB allowance.

**Without a finite cgroup limit**, the server measures its own resident
memory less shared pages. The automatic budget sits halfway between that
initial usage and the machine’s total RAM. An explicit byte count changes
the threshold and keeps the same measurement scope. If the server cannot
measure memory, it cannot enforce a budget.

**When usage crosses the threshold**, workers close the connections
holding the most memory first. The server aims to bring usage one eighth
of the growth allowance below the threshold. The growth allowance is the
threshold less the memory already in use just before the first
connection, whether the budget is automatic or explicit.

- With the automatic budget in the 512 MiB example, the allowance is
  106 MiB and the target is about 393 MiB.
- With an explicit 3 GiB budget and 2 GiB already in use, the allowance
  is 1 GiB and the target is 2,944 MiB.

Include the memory your application already holds when choosing a fixed
budget. A budget at or below that memory leaves connections no allowance.

Workers skip connections holding less than 16 KiB. If eligible connections
together hold less than an eighth of the memory to recover, the server
leaves them open. Check application caches and other processes in that case.

A large upload can be interrupted. TCP clients see a reset and HTTP/3
clients see `H3_EXCESSIVE_LOAD`. Monitor `HttpServer.stats().shed` for
the total number of connections closed this way across workers. Memory
can take time to return to the OS after a connection closes.

See the [HttpArena checks](PROTOCOLS.md#httparena-checks) for results
with the automatic budget in a 4 GiB container.

## Stopping

`serve` (and `serve_tls`) answer SIGTERM and SIGINT with a graceful
shutdown:
- the server stops accepting connections;
- idle connections close;
- requests in progress get up to 10 seconds to finish (the
  `shutdown_grace_ms` setting), with `Connection: close` (HTTP/2 gets a
  GOAWAY, WebSockets a 1001);
- whatever is left is then cancelled, and the process exits 0.

A second signal during the drain stops the process at once. Container
runtimes and systemd both send SIGTERM first, so their stops are graceful.
A program with its own `main` gets the same with
`HttpServer.wait_for_signal()`, then `shutdown(grace_ms)` and `join()`.

## Rotating certificates

A server started with `start_tls` replaces its certificate and key without
a restart: `server.reload_tls(cert_pem, key_pem)`, with PEM text as
`start_tls` takes it (the chain, leaf first; an unencrypted key).

- New handshakes, HTTP/3's included, present the new certificate.
  Connections already open keep the one they started with, so nothing in
  flight is disturbed. Session tickets keep working across it.
- A pair that doesn't fit (a key for another certificate, a key of an
  unsupported kind, a file that isn't PEM) raises, and the server keeps
  the certificate it had: read both files, call `reload_tls`, and report
  the error if it raises.
- It is safe from any thread, while the workers run. It doesn't watch the
  files or answer a signal by itself: the program calls it. A program with
  its own `main` can call it from a thread of its own (on a timer, or
  after checking the files' modification times), or when a deployment tool
  tells it to; `serve_tls` has no hook for it.
- The client roots for client certificates (`client_auth`) are fixed when
  the server starts; changing them needs a restart.

With certbot, for instance, a deploy hook can tell the program to reload
(over a local control socket or a file the program watches) once the new
files are in place. Certificates renewed weeks before they expire leave
plenty of time for that.

## Client certificates

`start_tls(..., client_auth=ClientAuth.required(read(ca.pem)))` (or
`serve_tls`'s same argument) refuses clients without a certificate from
those roots, over HTTP/1.1, HTTP/2 and HTTP/3; `ClientAuth.optional(...)`
asks without insisting. Handlers read the identity with
`Request.client_certificate()` (its subject, SANs and fingerprint). Behind
a TLS-terminating proxy the server never sees the client's certificate:
terminate TLS here, or have the proxy verify clients and pass what it
found in a header it controls.

## A container

The [Dockerfile](../Dockerfile) builds an application with the pinned
toolchain, which it installs from the archive in `build/toolchain/dist/`
(`pixi run toolchain-install` leaves it there). The image holds only the
binary, the shared libraries it loads from the toolchain and the Pixi
environment, and `examples/public`. It runs as `nobody` and is about
130 MB.

```sh
pixi run toolchain-install                                             # once: the compiler's archive
docker build -t mojo-http-app .                                        # examples/app_server.mojo
docker build --build-arg APP=examples/hello_server.mojo -t hello .     # another program
docker run --rm --init -p 8080:8080 mojo-http-app
```

- **Arguments.** The default command is `/app/server 8080 $(nproc)`, the
  example servers' `PORT WORKERS`. Pass your own after the image name.
  `nproc` follows `--cpuset-cpus` but not `--cpus`, so with a CPU quota,
  give the worker count yourself.
- **`--init`** is optional. Without it the server is PID 1, and still
  drains on `docker stop` (checked). The kernel ignores default-action
  signals sent to PID 1, though, so only with an init process does a second
  signal stop it at once.
- **Files** your application serves or reads go into the image (add `COPY`
  lines) or a volume. The default `WORKDIR` is `/app`.
- **TLS:** mount the certificate and key, and pass their paths. For
  example, `examples/hello_server.mojo` takes `PORT WORKERS CERT.pem
  KEY.pem`.
- **Architecture.** Linux x86-64, the platform the toolchain is built for
  so far ([building](BUILDING.md#the-toolchain)).

## A systemd service

Build on the server (or on a matching Linux machine) with
`pixi run build-examples`, or `mojo build` for your own program; see
[building](BUILDING.md). Then add a unit like this one:

```ini
[Unit]
Description=mojo-http application
After=network-online.target
Wants=network-online.target

[Service]
User=app
WorkingDirectory=/srv/app
ExecStart=/srv/app/build/app_server 8080 4
Restart=on-failure
RestartSec=2
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=read-only
PrivateTmp=true

[Install]
WantedBy=multi-user.target
```

`systemctl stop` and `restart` send SIGTERM, so a restart lets requests in
progress finish (`TimeoutStopSec`, 90 s by default, is well above the
10-second drain). The access log, if the application uses `AccessLog`, is
written out when the workers stop.

## Requirements

- **Linux:** glibc 2.35 or later (Ubuntu 22.04, Debian 12 or later), for
  Mojo's runtime library. A kernel from 5.11 on is preferred
  (`epoll_pwait2`); older ones work through `epoll_wait`. From 5.19 on
  connections use io_uring (multishot receives from 6.0); before that, or
  where io_uring is refused, epoll. Docker's default seccomp profile
  refuses it: run with `--security-opt seccomp=unconfined` (or a profile
  allowing `io_uring_setup`, `io_uring_enter` and `io_uring_register`) to
  have it. `MOJO_HTTP_IO_URING=0` turns it off.
- **Short TCP connections on Linux** can use `MOJO_HTTP_DELAY_ACK=1`.
  This asks Linux to let the first response acknowledge the request on
  plaintext sockets. The server requests an immediate ACK when it needs
  more input for an HTTP/1 request or a WebSocket message. The kernel
  controls subsequent ACK timing. The option defaults to off. Measure
  your clients before enabling it, especially if they use Nagle or the
  first response can take a long time.
- **Copying binaries:** a binary built here loads the Mojo runtime
  libraries from the toolchain's directory in the checkout
  (`build/toolchain/installed/`), and AWS-LC, for TLS, from the Pixi
  environment.
  To run it elsewhere, copy those libraries along (`ldd` lists them) and set
  `LD_LIBRARY_PATH`, as the Dockerfile does.
- **Ports below 1024** need `CAP_NET_BIND_SERVICE` (or a proxy in front).
- **Open files:** each connection uses one descriptor. Raise `LimitNOFILE`
  (systemd) or `--ulimit nofile` (Docker) for many concurrent connections,
  and consider `ServerConfig.max_connections`. At its start the server has
  the kernel make room for `max_connections` descriptors and 1,024 more, or
  for 65,536 without a limit (as many as the open-files limit allows): the
  kernel otherwise doubles a process's table as connections arrive, and in
  a process with several threads every doubling stops all of them from
  accepting for 10 to 16 ms.
