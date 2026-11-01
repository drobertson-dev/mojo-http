# The ASGI bridge

`mojo_http.asgi` serves a Python ASGI application with mojo-http:
- **Frameworks:** FastAPI, Starlette, or Django with its ASGI handler.
- **HTTP** runs in mojo-http's workers: HTTP/1.1, HTTP/2, timeouts,
  limits, graceful shutdown.
- **The application** runs in CPython, unchanged.

From the application's own Python environment, as uvicorn is run:

```sh
pixi run build-examples                       # once, in the mojo-http checkout
pip install -e /path/to/mojo-http/python      # once, into the application's environment
mojo-http main:app --port 8000 --workers 4    # instead of: uvicorn main:app --port 8000 --workers 4
```

The application, its packages and its environment stay as they are
([the launcher](#the-launcher)). Or from Mojo:
`serve_asgi("main:app", "0.0.0.0", 8000, workers=4)`.

## The launcher

`python/` is a small Python package, `mojo-http-asgi`, with the
`mojo-http` command (standard library only). It takes uvicorn's common
options:
- **`APP`**, `--host` (default 127.0.0.1), `--port` (8000), `--app-dir`.
- **`--workers N`:** N processes, each with its own interpreter and
  application, as in uvicorn.
- **`--worker-mode thread`:** N event loops on threads of one
  free-threaded interpreter instead ([below](#free-threaded-cpython)). It
  implies `--require-free-threaded`.
- **`--require-free-threaded`:** refuse to serve unless the GIL is off
  ([the GIL check](#the-gil-check)).
- **`--server PATH`:** the `asgi_server` program. The default is
  `$MOJO_HTTP_ASGI_SERVER`, else `build/asgi_server` in the checkout the
  launcher was installed from (editable).

Options it doesn't have (`--reload`, `--root-path`, ...) are refused.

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

The launcher and [the GIL check](#the-gil-check) follow the design of
mojo-native-http's ASGI runner (its `launcher.py` and `check_python`, from
`bf585c2`); the code here is this project's own.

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
    taken twice. A server that exits on its own isn't restarted: the
    supervisor stops the others and exits with an error, within 100 ms.
    The same happens when the servers can't start, say because the
    application doesn't import.
  - **State:** this is uvicorn's `--workers`, with the same consequence:
    each process has its own application state.
- **Free-threaded CPython:** one event loop per worker in one process
  (below).

`pixi run asgi-check` serves FastAPI itself through the bridge. All 42
answers of [the API checks](API.md#compatibility-with-fastapi) are FastAPI's
exactly, the OpenAPI document included. It also runs a raw ASGI
application through 23 checks of what the bridge gives and takes. It then
runs both again through the launcher, from a venv, along with failures that
must stop the server: an application that doesn't import, a failed
lifespan startup, and the GIL checks.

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
python3.14t -m venv .venv && .venv/bin/pip install -e /path/to/mojo-http/python fastapi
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
1. **A worker** reads a request's whole body and copies the request into a
   record. It queues the record, and waits for the record's `Notice`
   (`mojo_http/runtime/notice.mojo`). The first record into an empty queue
   writes a byte to a pipe the event loop watches.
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

## What the application sees

ASGI 3.0, the HTTP and lifespan protocols:
- **`http.request`** delivers the whole body in one message, up to
  `max_body`; a larger body gets a 413 without reaching the application.
- **`receive`** after the body waits until the server stops, then returns
  `http.disconnect`.
- **The response is buffered:** it is sent when the last body message
  (`more_body` false) arrives, with a Content-Length.
- **Server-owned fields:** Content-Length, Transfer-Encoding and Connection
  are mojo-http's. The application's are dropped, like any field with
  unsafe bytes.
- **Failures:** an exception before `http.response.start` gets a 500. An
  exception after it abandons the connection, so a truncated response is
  never sent as a whole one.
- **Lifespan** runs as in uvicorn's "auto" mode: an application that fails
  before completing startup is taken not to support it. Its `state`
  reaches every request's scope. An application that sends
  `lifespan.startup.failed` stops the server, with an error.
- **The scope's** `client` is None, `scheme` is "http", and `root_path` is
  empty. `http_version` is "1.0", "1.1" or "2".
- **Stopping:** on SIGTERM or SIGINT the server drains, for 10 seconds at
  most. The event loop keeps answering until the last connection closes,
  then the lifespan shutdown runs. A second signal stops at once.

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
- **Several event loops in one process:** the lifespan runs on the main
  loop. A resource it creates that is bound to that loop (an asyncio
  connection pool, say) can't be used from requests on the other loops.
  Pass `loops=1` for such an application, or create those resources per
  loop.
- **No streaming:** request bodies arrive whole and responses are
  buffered, so server-sent events and long downloads don't stream.
- **No WebSocket scopes** yet.
- **`scheme` and `client`:** not filled in yet.
