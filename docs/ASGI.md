# The ASGI bridge

`mojo_http.asgi` serves a Python ASGI application with mojo-http:
- **Frameworks:** FastAPI, Starlette, or Django with its ASGI handler.
- **HTTP** runs in mojo-http's workers: HTTP/1.1, HTTP/2, TLS 1.3,
  timeouts, limits, graceful shutdown.
- **The application** runs in CPython, unchanged.
- **The protocol subset** is ASGI's HTTP, with request and response
  bodies streamed under flow control, WebSockets, and lifespan
  ([below](#what-the-application-sees)).

From the application's own Python environment, as uvicorn is run:

```sh
pip install mojo-http-asgi                    # once, into the application's environment
mojo-http main:app --port 8000 --workers 4    # instead of: uvicorn main:app --port 8000 --workers 4
```

The wheel includes the server and its runtime libraries. It needs Linux
x86-64-v3, glibc 2.35 or later and CPython 3.12 or later with a shared
`libpython`. Free-threaded builds are supported. The launcher loads
Python from the current environment. See [the package guide](../python/README.md)
for interpreter requirements and [Building](BUILDING.md#depending-on-it-without-the-source)
to build a wheel locally.

The application's own middleware (Starlette's sessions, CORS, gzip and
trusted hosts, a function under `@app.middleware("http")`) is part of the
application and runs in Python as it does under uvicorn: the bridge
carries what it says. `pixi run asgi-check` serves a FastAPI application
with all of those
([tests/asgi/middleware_app.py](../tests/asgi/middleware_app.py)) and
checks 21 answers against what uvicorn gave. `mojo_http.middleware`
(sessions, rate limits, CORS in Mojo) is for applications written in Mojo
and has no part in this.
From a checkout instead: `pixi run build-examples`, then
`pip install -e /path/to/mojo-http/python`.

The application, its packages and its environment stay as they are
([the launcher](#the-launcher)). Or from Mojo:
`serve_asgi("main:app", "0.0.0.0", 8000, workers=4)`.

## The launcher

`python/` is a small Python package, `mojo-http-asgi`, with the
`mojo-http` command (standard library only). It takes uvicorn's common
options:
- **`APP`**, `--host` (default 127.0.0.1), `--port` (8000), `--app-dir`.
  The host is IPv4 or IPv6 (`::1`, brackets optional); `::` takes IPv4
  clients too, whose `client` is then their IPv4 address.
- **`--uds PATH`:** a Unix-domain socket instead, as uvicorn's: mode 0666,
  replacing a stale socket file, removed at the stop. While it serves,
  the server holds `PATH.lock` beside it (an `flock`, removed at the stop
  too), so a second server on the same path is refused even while the
  first is still starting. The scope's
  `client` is None and its `server` `(PATH, None)`; proxy headers count
  from it only with `--forwarded-allow-ips '*'`, as in uvicorn. With
  `--workers N`, the supervisor binds it and every process shares it.
- **`--workers N`:** N processes, each with its own interpreter and
  application, as in uvicorn.
- **`--worker-mode thread`:** N event loops on threads of one
  free-threaded interpreter instead ([below](#free-threaded-cpython)). It
  implies `--require-free-threaded`.
- **`--require-free-threaded`:** refuse to serve unless the GIL is off
  ([the GIL check](#the-gil-check)).
- **`--ssl-certfile FILE --ssl-keyfile FILE`:** HTTPS
  ([below](#https-http2-proxies-and-the-access-log)).
- **`--http2` / `--no-http2`:** HTTP/2, on by default.
- **`--root-path PATH`:** where a proxy mounts the application, as in
  uvicorn.
- **`--max-body BYTES`:** the largest request body the application may
  receive, 1 MiB by default ([below](#what-the-application-sees)).
  uvicorn has no such limit: an application that takes large uploads
  needs it raised.
- **`--ws-max-size BYTES`:** the largest WebSocket message, received or
  sent: 16 MiB by default, as uvicorn's option of that name.
- **`--timeout-graceful-shutdown SECONDS`:** how long a stop lets
  requests in progress finish before cancelling them: 10 by default
  (uvicorn's option of that name waits without end unless set).
- **`--config FILE`** loads [server settings](DEPLOYING.md#settings).
  In the 0.0.7 launcher, `--no-http2` can disable HTTP/2 and
  `--ws-per-message-deflate` can enable compression. For the reverse
  changes, set `h2 = true` or `ws_deflate = false` in the file.
- **`--proxy-headers` / `--no-proxy-headers`, `--forwarded-allow-ips
  LIST`:** take the client and scheme from a trusted proxy. On by default
  for 127.0.0.1 (or `$FORWARDED_ALLOW_IPS`), as in uvicorn.
- **`--access-log`:** a line per request on standard output. Off by default;
  uvicorn's is on.
- **`--ws-per-message-deflate`:** accept a WebSocket client's
  permessage-deflate offer (`ServerConfig.ws_deflate`; [the
  protocol](PROTOCOLS.md#compression-permessage-deflate-rfc-7692)). Off by
  default; uvicorn's is on.
- **`--loop auto|asyncio|uvloop`:** the event loop, as uvicorn's; `auto`,
  the default, is uvloop if it is installed. The server names the loop it
  runs on stderr.
- **`--server PATH`:** the `asgi_server` program. The default is
  `$MOJO_HTTP_ASGI_SERVER`, else the wheel's own, else `build/asgi_server`
  in the checkout the launcher was installed from (editable).

Options it doesn't have (`--reload`, `--log-level`, ...) are refused.

What it does:
1. **It finds the running interpreter's shared libpython**, which the
   server loads (Mojo's Python interoperability is CPython as a library).
   Python from uv, Homebrew, python.org, pyenv built with `--enable-shared`,
   or a Linux distribution's libpython package all have one.
2. **It replaces itself with the server**, so signals reach the server
   directly.
3. **The server's bridge becomes that interpreter** before it imports the
   application:
   - its `sys.executable`, prefixes and `sys.path` (a venv's packages);
   - its site directories' `.pth` files, such as editable installs' import
     hooks;
   - the environment as it was, so the application's own subprocesses see
     nothing of the launch.

`tests/asgi/launch_check.py` checks all of this from inside an
application served from a venv.

## Using every core

Python code runs on as many threads as there are interpreters without a
GIL. There are two ways to give the application more than one core, and
they combine:
- **Processes:** the launcher's `--workers N`, or
  `serve_asgi(processes=N)`, or the fifth argument of `asgi_server`, runs N
  complete servers. Each has its own workers and its
  own CPython, and they share the port through SO_REUSEPORT
  (`ServerConfig.reuse_port`). On Linux the kernel spreads connections
  between them; macOS accepts the binding but doesn't spread.
  - **Supervision:** a supervisor process passes SIGTERM or SIGINT on to
    each server as one SIGTERM, and returns once all have drained. The
    servers have their own process group, so a terminal's Ctrl-C isn't
    taken twice.
  - **A server that exits once it serves** (a crash, say) is replaced
    within 100 ms, as uvicorn replaces a worker that dies, and the
    supervisor says so on stderr. "Serves" means its application has
    started: each server says so to the supervisor on a pipe.
  - **A server that exits before that** couldn't start, and would fail
    the same way again: say its application doesn't import, its lifespan
    startup failed or the port is taken. The supervisor stops the others
    and exits with an error, within 100 ms.
  - **State:** this is uvicorn's `--workers`, with the same consequence:
    each process has its own application state.
- **Free-threaded CPython:** one event loop per worker in one process
  (below).

`pixi run asgi-check` serves FastAPI itself through the bridge. All 42
answers of [the API checks](API.md#compatibility-with-fastapi) are FastAPI's
exactly, the OpenAPI document included. It also runs a raw ASGI
application through 36 checks of what the bridge gives and takes. It then
runs both again through the launcher, from a venv, along with failures that
must stop the server: an application that doesn't import, a failed
lifespan startup, and the GIL checks. Last come the server options over
each transport (HTTPS with HTTP/2, a root path, trusted and untrusted
proxies, the access log), the HTTP semantics over TLS, and HTTP/2's own
cases: the split-Cookie cases (`tests/compat/h2-cookie-cases.json`), and a
stream reset. The checkers don't assume buffering, so they can check a
streaming server too, and report in one result format
([tests/asgi/README.md](../tests/asgi/README.md)).

## Which Python

Mojo's Python interoperability is CPython itself: a Mojo program loads
`libpython` when it starts and calls CPython's C API. The launcher picks
the CPython it's run with. Without it, the bridge runs whatever CPython it
finds:
- **`MOJO_PYTHON_LIBRARY`** names a `libpython` exactly; set it in
  production.
- **Otherwise** Mojo finds a `python3` on `PATH` and uses its library.
- **The application's packages** (FastAPI and so on) must be installed for
  that same version. `PYTHONPATH` can point at them. A venv's `.pth` files
  aren't run this way, so an editable install may not import.

`scripts/asgi-check.sh` shows both setups, with the Pixi environment's
CPython 3.14 or another (`ASGI_PYTHON`).

### Free-threaded CPython

On a free-threaded CPython (3.14t), the application runs on every core: the
bridge starts one event loop per worker, each on its own thread. This
build has no GIL. To use it:
- point `MOJO_PYTHON_LIBRARY` at its `libpython3.14t`;
- install the application's packages for it. FastAPI, pydantic-core (which
  has a `cp314t` wheel) and uvloop all keep the GIL off.

`serve_asgi(loops=...)` overrides the count; with the GIL on, one loop is
the default, since more would only take turns. `ASGI_PYTHON=$(uv python
find 3.14t) pixi run asgi-check` runs the checks this way. With the
launcher:

```sh
python3.14t -m venv .venv && .venv/bin/pip install mojo-http-asgi fastapi
.venv/bin/mojo-http main:app --workers 4 --worker-mode thread
```

Processes still serve more than loops in one process, on either CPython
([bench/README.md](../bench/README.md#free-threaded-cpython-where-the-time-goes-2026-11-01)).
On two cores, two 3.14t processes serve 28.3k FastAPI requests a second
(70 us of CPU each), against 16.6k (120 us) for two loops in one process:
- **The free-threaded interpreter** costs 13-17% more CPU per request on
  one thread.
- **Threads sharing one application** cost another 17% with two loops,
  for atomic reference counting on the objects they share. That cost
  grows with more threads.
- **The garbage collector** is not the cost: turning it off gains at most
  3%.

Threads are for an application that needs one process, for its memory or
its in-process state.

### The GIL check

The GIL can come back on. A free-threaded CPython turns it on when it
imports an extension module that doesn't declare it can run without one,
and the whole process then runs with it. The bridge checks twice: once the
application is imported, and once its lifespan startup is done (a module
imported there counts too).
- **By default,** if the GIL is on, it says so on stderr, naming the
  modules that turned it on, and serves:
  `mojo_http: the GIL is on (after importing main:app): importing
  old_ext turned it on, as it doesn't declare support for running without
  the GIL. PYTHON_GIL=0 keeps it off, at your own risk`.
- **With `--require-free-threaded`** (`serve_asgi(require_free_threaded=True)`),
  or `--worker-mode thread`, the server refuses to start instead.
  `PYTHON_GIL=0` overrides the module's declaration; whether the module is
  then safe is for its authors to say.

A module imported later, while serving, isn't checked. `asgi-check` builds
such a module (`tests/asgi/gil_ext.c`) and checks all three cases.

Mojo 1.2's `PythonModuleBuilder` crashes on free-threaded CPython: it lays
out CPython's module struct with the default build's object header, and
this build's header is larger. So the bridge builds its functions from
`PyMethodDef`s, whose layout is the same in both builds, and sets them on a
plain `types.ModuleType`.

## How it works

By default the HTTP side runs **inline**: one mojo-http worker on Python's
own thread, driven from the event loop.
- **Driving.** The loop watches the worker's poller fd and its next timer,
  and runs the worker without blocking (`HttpServer.drive`) whenever
  either is due.
- **The handoff.** A request is queued in plain memory and taken by Python
  right after the turn. A response makes its task ready directly
  (`post_notice_here`): no lock, no system call, no thread switch.
- **Why it's the default.** It is the fastest use of a core.

With `inline=0` the HTTP side has worker threads of its own instead.
Free-threaded CPython's several event loops need that, one worker each;
there the two sides meet across threads, also in plain memory:
1. **A worker** queues the request for Python. Bodies that have already
   arrived and bodies with a known length of at most 64 KiB can be
   delivered in one message. Larger or unknown-length bodies can stream
   in pieces. The configured body limit applies in both cases. The first
   record in an empty queue wakes the event loop through a pipe.
2. **The event loops** run the application on asyncio (uvloop if it is
   installed): the main thread's loop, plus one per further worker on a
   free-threaded CPython. Each worker queues to one loop. The loop takes
   its queued records, builds each ASGI scope, and runs the application on
   it.
3. **The response:** once the application has sent all of it, the bridge
   copies it into the record and posts the notice. That wakes the worker
   through its executor's inbox (`remote_wake`), and the worker sends the
   response.

A record is freed by whichever side lets go of it last. A request
cancelled by a timeout or a shutdown lets go first; the application's
late answer then wakes nothing.

**Streams** use the same record, in both modes:
- **A streamed body** (one over 64 KiB by its Content-Length, or of
  unknown length) is read by a reader task of the request's own, a piece
  each time the application's `receive()` asks for one. The client is read
  no faster than the application takes its body.
- **A streamed response:** each body message with `more_body` is copied
  into the record and the worker is woken. It writes the piece (chunked,
  or with the application's Content-Length), then takes the next. Once
  64 KiB isn't written yet, `send()` waits until it's down to 16 KiB.
- **The other direction** is a marked entry on the loop's queue: a piece
  of the body is in, the response drained, or writing failed. A rearmed
  `Notice` wakes the worker or the reader each time.

**WebSockets** use the same record too, and mojo-http's own WebSocket
support (`mojo_http/http/websocket.mojo`): the handshake, framing,
fragments, pings, the limits and the closing handshake are native, as for
any mojo-http application.
- **Before the application,** the worker checks the handshake: a bad one
  gets its 400 or 426 without reaching Python.
- **The worker's task** carries out what the application sends, in order:
  the accept (its subprotocol and fields), each message, the close. It
  writes them as `send()` gives them, under the same 64 KiB bound.
- **A reader task** reads one message ahead: one after the accept, and the
  next each time the application's `receive()` takes one. The end (the
  client's close, a dropped connection, the drain) reaches the application
  as `websocket.disconnect`.
- **The rules on what's sent** (a subprotocol the client offered, close
  codes and reasons, the message limit) are checked natively too. Python
  turns their verdicts into exceptions.

## What the application sees

ASGI 3.0, the HTTP and lifespan protocols:
- **`http.request`:** a body that's all here, or of at most 64 KiB by its
  Content-Length, comes in one message. A larger one, or one of unknown
  length (chunked, or HTTP/2 without a content-length), comes in pieces,
  each read when the application asks for it.
  - **`max_body` holds either way** (1 MiB by default). A declared length
    past it gets a 413 before the application runs. A streamed body that
    grows past it gets a 413 if the response hasn't started, and the
    application's next `receive()` says `http.disconnect`.
- **`receive`** after the body returns `http.disconnect` once the
  response is complete, the request is cancelled or the server stops;
  until then it waits. Each request waits on its own: cancelling one
  `receive` (a timeout, or Starlette's disconnect listener in a
  `StreamingResponse`) affects no other request. Once the response is
  complete it says `http.disconnect` whatever is left of the body: an
  upload the application answered without reading is not read for it
  afterwards.
  - **What counts as a client leaving:** once its request has arrived
    whole, a client that closes its connection or its sending side (a FIN,
    or over TLS a close_notify) or resets it, over HTTP/1.1 or HTTP/2; an
    HTTP/2 stream reset; and a request cancelled by a timeout or the stop.
    The request is cancelled, and its response, if the application still
    sends one, is dropped. An earlier pipelined request is answered whole
    first; a client that half-closes and waits gets no answer. This is the
    application contract's
    [client departure](APP-CONTRACT.md#client-departure-v12).
- **The response:**
  - **One body message** goes out whole, with a Content-Length: the fast
    path, as for a FastAPI JSON response.
  - **With `more_body`,** pieces are written as they come: chunked, or
    framed by the application's Content-Length. That covers server-sent
    events and long downloads.
  - **`send()` returns** once a piece is in the send buffer, as ASGI asks.
    The buffer is bounded: past 64 KiB not yet written, `send()` waits.
  - **A client that has gone:** `send()` raises `ClientDisconnected`, an
    `OSError`, as ASGI spec 2.4 says, and the bridge doesn't log it, or
    what the application makes of it (Starlette's `ClientDisconnect`). The
    scope says `spec_version` "2.5", so Starlette relies on this rather
    than listening for `http.disconnect`.
  - **Returning early:** an application that returns before its last body
    message has failed. Before `http.response.start`, that's a 500; after
    it, the connection is abandoned (the server says so on stderr).
- **Field bytes** (capability `asgi.header_bytes`):
  - **Request headers** reach the scope as received, obs-text (Latin-1
    bytes) included, as uvicorn's do; other control bytes and DEL are a 400
    (on HTTP/2, a reset stream).
  - **Response values** go out as given, obs-text included. A name that
    isn't a token, or a value with a control byte other than tab (CR and
    LF among them), DEL, or a space or tab at either end, makes `send()`
    raise `ValueError`, so the response is a 500; the same goes for
    `websocket.accept`'s fields.
  - The rules are checked in Mojo: they're `Response.header`'s and the
    parser's (`tests/compat/header-values.json`).
- **Framing fields:** Transfer-Encoding and Connection are mojo-http's,
  and the application's are dropped. Content-Length is checked instead. A whole body of another length is a
  500 (with a message on stderr); a streamed one that falls short is
  abandoned, and one that runs past it is refused. A HEAD response carries the
  application's Content-Length without a body (RFC 9110, 8.6); 204, 304
  and 1xx responses get none.
- **Failures:** an exception before `http.response.start` gets a 500. An
  exception after it abandons the connection, so a truncated response is
  never sent as a whole one.
- **WebSockets** (ASGI's WebSocket protocol, over HTTP/1.1, TLS and
  HTTP/2's extended CONNECT, RFC 8441; the scope's `http_version` says
  which):
  - **The scope:** `scheme` "ws" or "wss", `subprotocols` as the client
    offered them, and the HTTP scope's path, headers, client and `state`.
  - **The accept** can choose one of those subprotocols (another raises
    `ValueError`, as does a sec-websocket-protocol field), and add fields
    to the 101 (over HTTP/2, the 200), cookies say.
  - **Instead of accepting:** a close is a 403, as ASGI says. An exception,
    or returning without either, is a 500, as in uvicorn.
  - **Messages:** text or bytes, a client's fragments joined, pings
    answered. A message is at most 16 MiB either way (`--ws-max-size`,
    uvicorn's default): past it a received one closes the connection
    with 1009, and sending one raises `ValueError`. One that starts arriving must be
    whole within 30 s (`ws_message_timeout_ms`), or the connection closes
    with 1008; between messages a WebSocket may idle.
  - **`send()`** returns once a message is in the send buffer, waiting
    past 64 KiB not yet written, as for HTTP.
  - **The end:** `websocket.disconnect` carries the client's close code
    and reason (spec 2.5), 1006 if the connection dropped without one, or
    the server's code when it closed first: 1001 while draining, 1002,
    1007, 1008 or 1009 for what the client sent. After the client's close,
    and after the application's own, `send()` raises
    `ClientDisconnected`. So does a `send()` kept and called after the
    application has returned (a broadcaster's list of connections): the
    WebSocket is over, and its message goes nowhere. A `receive()` kept
    that long says `websocket.disconnect`.
  - **The application's close** takes a code and a reason (an invalid code
    or a reason past 123 bytes raises `ValueError`). Returning closes with
    1000, an exception with 1011; the server then waits up to two seconds
    for the client's close.
  - **Compression:** with `--ws-per-message-deflate`
    (`ServerConfig.ws_deflate`), a client's permessage-deflate offer is
    taken. The server decodes and codes the messages, so the application
    sees the same messages either way.
  - **Not offered:** the denial-response extension
    (`websocket.http.response`), so a refusal is always a bare 403.
- **Lifespan** runs as in uvicorn's "auto" mode: an application that fails
  before completing startup is taken not to support it. Every event loop
  runs its own (with several loops, on a free-threaded CPython), and its
  `state` reaches the scope of every request on that loop, so what a
  startup makes is used on the loop that made it. A loop takes requests
  only once every loop has started; an application that sends
  `lifespan.startup.failed` on any of them stops the server, with an
  error, after the loops that did start have shut down. The lifespan
  scope says `spec_version` "2.0".
- **Paths:** `path` is the target's path with its percent-escapes decoded
  once, as UTF-8. `raw_path` keeps the bytes as sent. Targets are ASCII,
  anything else percent-encoded: a raw UTF-8 path or query is a 400 (or a
  malformed-request reset over HTTP/2), as in uvicorn
  ([Protocols](PROTOCOLS.md)).
- **Headers** are the request's, names lowercased. Over HTTP/2, the Host
  made from `:authority` comes first, and a cookie split over several
  fields arrives joined with "; " where the first one was (RFC 9113,
  8.2.3), as servers built on python-h2 (Hypercorn, Daphne) deliver it.
  The cases are `tests/compat/h2-cookie-cases.json`.
- **The scope's** `client` is the TCP peer, `(host, port)`, or the client
  a trusted proxy names, `(host, 0)` ([below](#https-http2-proxies-and-the-access-log)).
  `scheme` is "http" or "https", and `http_version` "1.0", "1.1" or "2".
  `root_path` is `--root-path`'s, and starts `path` and `raw_path` too.
- **Stopping:** on SIGTERM or SIGINT the server drains, for 10 seconds at
  most (`--timeout-graceful-shutdown`, or `shutdown_grace_ms` in a
  settings file). The event loop keeps answering until the last connection closes,
  then the lifespan shutdown runs. A second signal stops at once.

## HTTPS, HTTP/2, proxies and the access log

These are the server's own, for any mojo-http application. The launcher
passes them on; `serve_asgi` takes them as arguments.
- **HTTPS:** `--ssl-certfile` and `--ssl-keyfile` (`certfile`, `keyfile`)
  take a PEM certificate chain and its unencrypted key, ECDSA P-256 or RSA.
  The server speaks TLS 1.3 only, with mojo-http's own implementation
  ([PROTOCOLS.md](PROTOCOLS.md#tls-13-rfc-8446-server-side)), and `asgi_server` links AWS-LC's libcrypto for it
  (`pixi run build-examples` does).
- **HTTP/2:** offered first in TLS's ALPN, and accepted in cleartext from a
  client that starts with the HTTP/2 preface (prior knowledge, as
  `curl --http2-prior-knowledge` does). `--no-http2` (`config.h2 = False`)
  turns both off.
- **`--root-path /api`:** for an application behind a proxy that forwards
  `/api/...` as `/...`. The application sees `path` `/api/...`, and
  `root_path` `/api`, as in uvicorn, so the URLs it generates include it.
- **Proxy headers.** On by default, as in uvicorn: when the TCP peer is in
  `--forwarded-allow-ips` (default `$FORWARDED_ALLOW_IPS`, else 127.0.0.1;
  addresses, networks such as `10.0.0.0/8` or `fd00::/8`, or `*` for
  every peer):
  - **`X-Forwarded-For`:** the client is its rightmost address that isn't
    a trusted proxy (each proxy appends the address it got the request
    from), or the leftmost if all are; port 0. A malformed address
    anywhere in it discards the whole header.
  - **`X-Forwarded-Proto`:** `http` or `https` sets the scheme, if there's
    one such field.

  The worker resolves both before the request reaches Python
  (`mojo_http/http/proxy.mojo`, `ProxyHeaders`). `--no-proxy-headers`
  ignores them.
- **The access log** (`--access-log`) is mojo-http's `AccessLog`: a line
  per request on standard output, written when the server is done with
  it. The client comes first, as the scope has it:

  ```
  127.0.0.1:57659 GET /scope/x?q=1 HTTP/1.1 200 331B 0.258ms
  203.0.113.7 GET /scope HTTP/2 200 338B 0.178ms
  ```

  The duration runs from when the request's head was parsed. Each line is
  written at once, a system call per request: on one core, FastAPI's CPU
  per request goes from about 60 us to 61-64. The client and the proxy
  check cost nothing measurable ([bench/README.md](../bench/README.md#server-options-what-they-cost-2026-11-01)).

## Performance

On AWS (4-vCPU Graviton server, separate client; FastAPI's two benchmark
endpoints, [bench/README.md](../bench/README.md#the-asgi-bridge-against-uvicorn-and-granian-2026-10-31)):

| 64 connections | uvicorn | Granian | mojo-http bridge |
|---|---|---|---|
| 1 worker, GET / POST | 13.6k / 13.6k | 15.6k / 10.2k | 15.4k / 15.8k |
| 4 workers, GET / POST | 51.2k / 50.9k | 38.6k / 26.7k | 42.8k / 43.1k (4 processes) |

Those runs used the bridge's worker threads. Each bridge process handed
every request between its HTTP thread and its Python thread, which costs
more than it saves once every core is busy.

Inline mode removes that handoff. On one Graviton core, with the client on
the other three (the dev box, three rounds, all alike):

| One core, FastAPI GET | req/s | CPU per request | p99 |
|---|---|---|---|
| uvicorn | 12.1k | 82.7 us | 5.4 ms |
| Granian | 11.9k | 84.3 us | 8.3 ms |
| bridge, worker thread | 10.7k | 93.2 us | 8.2 ms |
| **bridge, inline** | **16.3k** | **61.2 us** | **4.0 ms** |

And on AWS with every core busy (four workers or processes, 64
connections), inline bridge processes lead:

| 4 cores, 64 connections | GET | POST | p99 GET / POST |
|---|---|---|---|
| uvicorn | 51.8k | 50.3k | 2.6 / 5.5 ms |
| Granian | 38.7k | 26.1k | 3.6 / 5.0 ms |
| **bridge, inline, 4 processes** | **55.4k** | **56.1k** | **1.9 / 1.6 ms** |

**WebSockets,** on one core, an echo through FastAPI, 64 connections
(messages a second; [bench/README.md](../bench/README.md#websockets-in-the-bridge-against-uvicorn-and-granian-2026-11-01)):

| One core, FastAPI echo | 32 B text | 16 KiB binary |
|---|---|---|
| uvicorn, `--ws websockets-sansio` | 49-52k | 37-38k |
| uvicorn, `--ws websockets` | 34k | 25-26k |
| Granian | 29-30k | 26-28k |
| **bridge, inline** | **81k** | **47-48k** |

**One process with spare cores:** a worker thread (`inline=0`) lets HTTP
use a second core, and inline still matches it on one: at 64 connections,
16.0k GET against 15.6k on AWS, at 62 us of CPU per request against 72
([bench/README.md](../bench/README.md#one-process-inlines-cheaper-turns-and-its-p99-2026-11-01)).

## Limits

- **With the GIL, one thread runs the application.** However many workers
  serve HTTP, FastAPI's own code is then the ceiling: on one core the
  bridge serves about what uvicorn serves. Free-threaded CPython lifts
  this, though FastAPI doesn't scale linearly across threads (it shares
  objects between them; about 1.8 times on two threads in a local test).
  One process per core, `processes=N`, sidesteps that.
- **Several event loops in one process:** each runs the lifespan, so an
  application's startup runs once per loop. One that must run once per
  process (a migration, say) needs `loops=1`, or processes.
- **WebSockets** come over HTTP/1.1 and HTTP/2
  ([above](#what-the-application-sees)); the bridge doesn't serve HTTP/3.
  Compression is off unless `--ws-per-message-deflate` is given.
