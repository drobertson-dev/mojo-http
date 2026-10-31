# The ASGI bridge

`mojo_http.asgi` serves a Python ASGI application with mojo-http:
- **Frameworks:** FastAPI, Starlette, or Django with its ASGI handler.
- **HTTP** runs in mojo-http's workers: HTTP/1.1, HTTP/2, timeouts,
  limits, graceful shutdown.
- **The application** runs in CPython, unchanged.

```sh
pixi run build-examples
MOJO_PYTHON_LIBRARY=/path/to/libpython3.14.so PYTHONPATH=/path/to/site-packages \
    ./build/asgi_server main:app 8000 4          # APP PORT WORKERS [APP_DIR]
```

Or from Mojo: `serve_asgi("main:app", "0.0.0.0", 8000, workers=4)`.

`pixi run asgi-check` serves FastAPI itself through the bridge. All 42
answers of [the API checks](API.md#compatibility-with-fastapi) are FastAPI's
exactly, the OpenAPI document included. It also runs a raw ASGI
application through 23 checks of what the bridge gives and takes.

## Which Python

Mojo's Python interoperability is CPython itself: a Mojo program loads
`libpython` when it starts and calls CPython's C API. So the bridge runs
whatever CPython it finds:
- **`MOJO_PYTHON_LIBRARY`** names a `libpython` exactly; set it in
  production.
- **Otherwise** Mojo finds a `python3` on `PATH` and uses its library.
- **The application's packages** (FastAPI and so on) must be installed for
  that same version. `PYTHONPATH` can point at them.

`scripts/asgi-check.sh` shows a complete setup with the Pixi environment's
CPython 3.14.

## How it works

Worker threads never touch a Python object, and Python never touches a
connection. The two sides meet in plain memory:
1. **A worker** reads a request's whole body and copies the request into a
   record. It queues the record, and waits for the record's `Notice`
   (`mojo_http/runtime/notice.mojo`). The first record into an empty queue
   writes a byte to a pipe the event loop watches.
2. **The main thread** runs the application on an asyncio event loop
   (uvloop if it is installed). The loop takes the queued records, builds
   each ASGI scope, and runs the application on it.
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
  reaches every request's scope.
- **The scope's** `client` is None, `scheme` is "http", and `root_path` is
  empty. `http_version` is "1.0", "1.1" or "2".
- **Stopping:** on SIGTERM or SIGINT the server drains, for 10 seconds at
  most. The event loop keeps answering until the last connection closes,
  then the lifespan shutdown runs. A second signal stops at once.

## Limits

- **One interpreter, so one GIL.** The application runs on one thread
  however many workers serve HTTP. FastAPI's own code (about 70 us per
  request) is then the ceiling: on one core the bridge serves about what
  uvicorn serves. `uvicorn --workers N` runs N interpreters; the bridge's
  answer will be one process per core sharing the port, or free-threaded
  CPython, neither of which is done yet.
- **No streaming:** request bodies arrive whole and responses are
  buffered, so server-sent events and long downloads don't stream.
- **No WebSocket scopes** yet.
- **`scheme` and `client`:** not filled in yet.
