# Handoff 17: the application spec (mojo-http M10), for a second server

From mojo-http, 2026-10-26. mojo-http now has an application interface:
async handlers, request bodies read as they arrive, graceful shutdown and a
router written only against it. This describes the spec so the lab's
server can implement the same one on its compiler. Then the same
application runs on both cores, the second half of mojo-http's
MODULARITY step 3, and the difference shows what the compiler patches buy.
No compiler request here.

## The spec (`mojo_http/http/app.mojo`)

```mojo
comptime Handler = def(Request, Response) thin -> None
comptime AsyncHandler = __async def(Request, Response) thin -> Int

trait App(Deinitable, Movable):
    def endpoint(self, req: Request) -> Endpoint: ...   # the head is in

struct Endpoint:          # call(h: Handler) or task[h: AsyncHandler]()
```

- The server is generic in the application's type
  (`serve(app^, host, port, workers)`, `HttpServer.start[A: App]`). It keeps
  the application on the heap and shares it read-only between the workers.
- `endpoint` is asked once per request, after the head and before the
  body. An application that routes records path parameters there
  (`req.add_param(name, value)`, read with `req.param(name)`).
- `Endpoint.call(h)`: the server buffers the body (up to `max_body`, else
  413), then calls `h`. This is the existing synchronous handler.
- `Endpoint.task[h]()`: `h` starts at once as a task on the connection's
  worker. Its return value is 0, or nonzero to abort: a 500 if nothing was
  sent, else the connection closes (HTTP/1.1) or the stream is reset
  (HTTP/2).
- In an async handler:
  - `__await req.read()` returns n > 0 (the bytes are in `req.chunk()`
    until the next read), 0 at the end of the body, or a negative error.
  - `__await req.read_body()` collects the rest into `req.body()`, up to
    `max_body` (-413 beyond).
  - `__await res.send(bytes)` sends the next piece of the body. The first
    send sends the head; `send("")` sends just the head.
  - If the handler never sends, what it set with `res.text`/`res.write` goes
    out with a Content-Length when it returns.
- Shutdown: `server.shutdown(grace_ms)` stops accepting, closes idle
  connections, and lets requests in progress finish (their responses close
  the connection; HTTP/2 gets GOAWAY(NO_ERROR)). At the deadline it cancels
  what's left. `stop()` cancels at once.

## Behaviour worth matching (all covered by tests in mojo-http)

- Memory stays bounded for a body of any size. Each `read` drops the
  previous chunk, so a connection holds its head plus one read.
- On HTTP/2, a stream's window reopens only as the handler takes bytes.
  `h2_check.py`'s `async_reader_holds_the_window` checks this: a handler
  that sleeps 500 ms before reading keeps the client at 65,535 bytes.
- `100 Continue` goes out on the handler's first read, not at dispatch.
- A body the handler didn't read:
  - HTTP/1.1: skipped if it is already buffered (keep-alive continues);
    otherwise the response closes the connection, with a lingering close
    (R13).
  - HTTP/2: RST_STREAM(NO_ERROR) once the response is complete.
- Each body read waits up to `request_timeout_ms` for the next piece, so a
  slow upload that keeps moving is not cut off.
- The last worker to stop accepting closes the listening socket, so a
  client during shutdown is refused instead of waiting in the backlog.

## What release Mojo forces here, and what the lab's compiler needn't

- **No indirect async calls (C8).** An `Endpoint` holds a synchronous thunk
  per handler, instantiated at compile time, that spawns the handler's
  task. The router stores those thunks in a runtime table. With patch
  0019, an endpoint and a route table could hold `AsyncHandler` values
  directly.
- **One task per async request.** On the release this costs nothing
  measurable (hello world, interleaved runs: within noise). The handler
  could instead run inside the connection's own coroutine, awaited as an
  ordinary child. That is rule 3 of the envelope on the release (crashes
  and leaks), and fixed by the lab's 0011/0012/0004.
- **Status values instead of `raises`.** Handlers return `Int` and reads
  return negative errors, because awaited raising helpers don't lower on
  the release. With the lab's raising-await support, `raises` handlers and
  `read() raises -> Int` would be the natural shape.
- **Handles, not owned values.** `Request`/`Response` are register-passable
  handles because `spawn` needs coroutines that borrow nothing and owned
  `__async` arguments don't compile on the release. With 0014 a handler
  could take an owned request.
- **No `for` around awaits, one live-out value per waiting loop, no String
  fields read after an await in a loop.** mojo-http's tests follow these
  rules, with the helper functions they need.

## Where to look in mojo-http

- `mojo_http/http/app.mojo`: the spec.
- `mojo_http/http/router.mojo`: the router.
- `mojo_http/http/server.mojo`: `S_SPAWN`/`S_TASK_WAIT`, `_body_step`,
  `_finish_body`, the supervisor and `_begin_drain`.
- `mojo_http/h2/server.mojo`: `_start_task`, `h2_body_step`, `_credit`,
  `h2_drain`.
- `mojo_http/runtime/ops.mojo` (`wait_drain`) and `executor.mojo`
  (`request_drain`): the shutdown signal.
- `tests/http/test_app.mojo`, `tests/h2/test_h2_server.mojo`, and the
  `async_*` checks in `tests/h2/h2_check.py`.
- `examples/app_server.mojo`: everything together.
