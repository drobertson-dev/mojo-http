# Deploying

How to run a mojo-http application on a server: in a container, or as a
systemd service. Either way, put a mature reverse proxy in front of it if it
faces a network you don't control ([security](../SECURITY.md)).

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

## Settings

What a deployment changes without a rebuild can go in a file:

```mojo
serve(app, "0.0.0.0", 8080, workers=16, config=ServerConfig.load("mojo-http.toml"))
```

It has a line for each field of `ServerConfig` to change, and the rest keep their
defaults:

```toml
# Behind Caddy, which adds its own.
date_header = false
max_body = 10_485_760
```

A name that isn't a field, or a value of the wrong kind, stops the server at startup, so
that a typo can't leave a setting at its default without a word.

The defaults are what to run unless there's a reason. These are the reasons:

| Setting | When | What it does |
|---|---|---|
| `date_header = false` | Behind a proxy that adds its own (nginx and Caddy do). Leave it on if clients reach the server directly: RFC 9110 asks for it. | Clients sending many pipelined requests: +35%, since a batch takes fewer packets. Otherwise no measurable difference. |
| `pin_workers = false` | Other busy work shares the CPUs. | See above. |
| `share_idle_core = false` | The first two of the server's CPUs have other work that an idle server's workers shouldn't crowd. | See above. |
| `h1 = false` | A listener for HTTP/2 alone: a gRPC service, a backend that a proxy reaches over h2c. | No HTTP/1.1 is spoken there: in cleartext a connection opens with HTTP/2's preface or is closed, over TLS `h2` is the one protocol offered. |
| `h3 = true`, with `h3_retry = true` on the open internet | Clients that can use HTTP/3. | Retry proves a client's address before its handshake, for a round trip. |
| `max_upload` (256 MiB), `max_upload_memory` (8 MiB) | Forms with files (`mojo_http.api`) larger than that, or a machine that should hold less for a client it hasn't authenticated yet. | The first bounds a multipart body, mostly on disk; the second is how much of one body is in memory before the route's dependencies have run. |
| `ws_max_message` (1 MiB), `ws_message_timeout_ms` (30 s) | WebSocket messages larger than that (documents, images, a model's context), or large ones over slow links. | A connection may hold a message of that size while it arrives; the timeout is from a message's first byte to its last. |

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

### Memory

Every limit above is one connection's: a megabyte of body, a megabyte of
WebSocket message, a few hundred kilobytes of response a client has not
read yet. Twenty thousand connections each within its limits hold more
than most machines have, and the kernel's own buffers for their sockets
are charged to the same container. `memory_budget` is the limit on the
sum.

| `memory_budget` | The budget |
|---|---|
| `0` (the default) | In a container with a memory limit: the limit less a quarter of it (less 256 MiB in a small one, and never under half). With no limit: half of the machine's memory, for this process alone. |
| a number | That many bytes, for everything in the container. |
| `-1` | None. |

What is compared with it is the kernel's own count of what the container
holds and cannot give back: the processes' memory, the socket buffers and
tmpfs files, not the page cache. So other processes in the container
count, and so does this one's memory that is nobody's buffer.

Under the budget nothing changes. Past it, each worker closes the
connections holding the most, heaviest first: its share of what is held
over seven eighths of the budget. A connection's weight is what it holds:
a request or a WebSocket message being received, responses not yet sent
or not yet acknowledged, its HTTP/2 or HTTP/3 streams' share of both. TCP
connections are reset and HTTP/3 connections closed with
H3_EXCESSIVE_LOAD, and what they held is freed at once: nothing more is
sent to them, since what they were holding is the point. The server says
so on its output, once a second at most, and `HttpServer.stats().shed`
counts the connections closed this way.

Two kinds of connection are never closed for it:

- **One holding less than 16 KiB.** Closing it gives nothing back, and it
  is what an ordinary request looks like: requests go on being answered
  while a flood is shed.
- **Any, when the connections are not what fills the memory.** If those
  holding 16 KiB or more hold less between them than an eighth of what
  would have to be freed, the memory is the application's (a model it
  has loaded, a cache, the Python process behind the ASGI bridge) or
  another process's, and closing connections would cost each its request
  and give back next to nothing. A service that means to hold most of
  its container in its own memory needs no setting for that; it can also
  give the budget as a number, or turn it off.

What a shed frees does not all show at once: the allocator keeps some of
the pages it is given back, and the kernel goes on counting them. So
after a shed the server closes more only for a reason:

- more is held than that shed left, by the kernel's count, which is a
  flood going on;
- or the connections' own total, which each worker adds up once a second
  until the container is back under the budget, has grown: connections
  can grow back into the kept pages without the kernel's count moving;
- or the count is past a ceiling, a quarter of the way from the budget to
  the container's limit, where it closes at every look whatever came
  before: there is too little room left to be wrong in.

Back under the budget, the next time past it starts afresh.

A worker looks when it is busy and at most every 50 ms, every 10 ms close
to the budget: between two batches of the work it is doing anyway. A
worker with nothing to do is not woken to look, since nothing of its
grows; so a budget that is never reached costs a comparison a turn and
one small read every 50 ms of work. Only while the budget is passed does
each worker wake once a second for it.

An honest connection can be among the heaviest: a large upload in
progress while a flood fills the memory is closed with the rest. That is
the price of staying up.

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
