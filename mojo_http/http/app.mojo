"""The application interface: what the server calls, and when.

An application implements `App`: for each request, once its head has
arrived (method, target, fields; no body yet), the server asks it for an
`Endpoint`, which is one of two kinds of handler:

- **synchronous** (`Handler`, `Endpoint.call(h)`): the server first reads
  the whole body (up to `max_body`; 413 beyond), then calls `h(req, res)`
  on the worker and sends the response it built. The fastest kind.
- **asynchronous** (`AsyncHandler`, `Endpoint.task[h]()`): started at once,
  on the connection's worker: awaited by the connection's own task
  (HTTP/1.1), or as a task of its own (an HTTP/2 or HTTP/3 stream, a
  WebSocket). It may await anything
  (sleeps, channels, sockets), read the body as it arrives
  (`__await req.read()`, or all of it with `__await req.read_body()`), and
  send the response body in pieces (`__await res.send(...)`; the first
  send sends the head). When it returns 0 the response is finished: what
  it set with `res.text`/`res.write` is sent with a Content-Length if it
  never called `send`. A nonzero return aborts: a 500 if nothing was sent
  yet, else the connection (HTTP/1.1) or the stream (HTTP/2) is reset.

    __async def upload(req: Request, res: Response) -> Int:
        var total = 0
        while True:
            var n = __await req.read()
            if n <= 0:
                break
            total += n          # req.chunk_bytes() holds these n bytes
        res.text(String(total))
        return 0

A plain synchronous handler is an application too (`serve(hello, ...)`);
`Async[h]()` makes every request go to one async handler; `Router`
(`mojo_http/http/router.mojo`) picks handlers by method and path and is
written against this interface only.

The application is bound at compile time (`serve(app^, ...)` is generic in
its type). Each worker serves its own copy (see `App`).

Views of the request head (method, target, fields, parameters) and
`body_bytes()` stay valid until the request is over. A chunk
(`chunk_bytes()`) is replaced by the next `read` or `read_body`. Handles
kept past the request fail safely (`docs/APP-CONTRACT.md`, section 6).
"""


from mojo_http.runtime import spawn
from mojo_http.runtime.executor import RawTask, exec_at

from .server import Handler, Request, Response


comptime AsyncHandler = __async def(Request, Response) thin -> Int
"""An asynchronous handler (see the module docs). Returns 0, or nonzero to
abort the response."""



def _no_handler(req: Request, res: Response):
    pass


__async def _no_async_handler(req: Request, res: Response) -> Int:
    return 0


struct Endpoint(ImplicitlyCopyable, TrivialRegisterPassable):
    """What runs a request: a synchronous handler, or an async one (see
    the module docs)."""

    var _call: Handler
    var _run: AsyncHandler
    """The async handler (one word: an `Endpoint` is in every connection's
    record, laid out by use, and tests/http/test_server.mojo holds its
    offsets)."""
    var _is_task: Bool
    var _shared: Bool
    """Also has a synchronous handler for a complete request on a
    transport that can queue a whole shared block without waiting."""

    def __init__(out self, _call: Handler, _run: AsyncHandler, _is_task: Bool, _shared: Bool = False):
        self._call = _call
        self._run = _run
        self._is_task = _is_task
        self._shared = _shared

    @staticmethod
    def call(h: Handler) -> Endpoint:
        """Read the whole body, then call `h`."""
        return Endpoint(h, _no_async_handler, False)

    @staticmethod
    def task[h: AsyncHandler]() -> Endpoint:
        """Start `h` as soon as the head has arrived: awaited by the
        connection's own task (HTTP/1.1), or as a task of its own."""
        return Endpoint(_no_handler, h, True)

    @staticmethod
    def _shared_task[h: AsyncHandler](ready: Handler) -> Endpoint:
        """Like task, with a second way to send an immutable body. Remains
        a task to any middleware wrapping the handler."""
        return Endpoint(ready, h, True, True)

    def _spawn(self, req: Request, res: Response) -> RawTask:
        """Start the async handler as a task of its own (an HTTP/2 or
        HTTP/3 stream's, a WebSocket's), on the request's worker, found
        from its connection rather than by the thread's lookup
        (`spawn`'s)."""
        var ex = req._executor()
        if ex == 0:
            return spawn(self._run(req, res)).into_raw()
        return exec_at(ex)[].spawn(self._run(req, res)).into_raw()

    @always_inline
    def is_task(self) -> Bool:
        return self._is_task


trait App(Copyable, Deinitable, Movable):
    """An application: picks the endpoint for each request (see the module
    docs). Each worker serves its own copy, made on that worker before it
    accepts and destroyed there after its last connection, so an instance
    is only ever used by one thread and may keep worker-local state. Data
    meant to be shared between the workers instead must be immutable, and
    outlive the server (the application's own responsibility)."""

    def endpoint(mut self, req: Request) -> Endpoint:
        """`req` has the head only: method, target, fields. An application
        that routes by path may record path parameters with
        `req.add_param`."""
        ...

    def start(mut self, worker: Int):
        """On the worker, before it accepts (per-worker setup)."""
        pass

    def stop(mut self):
        """On the worker, after its last connection is done."""
        pass

    def on_response(mut self, req: Request, info: ResponseInfo):
        """On the worker, exactly once per request when the server is done
        with it: the response was written (see `ResponseInfo`), or the
        request was aborted. Synchronous and non-raising; `req`'s views stay valid
        until it returns. For access logs and metrics; worker-local, so
        counters need no locks (contract v1.1)."""
        pass

    def head_hook(self) -> Bool:
        """Whether `on_head` is to be called: asked once, on the worker,
        after `start`. Most applications have nothing to do there."""
        return False

    def on_head(mut self, req: Request, res: Response):
        """On the worker, once for the response of each request this
        application was asked about (`endpoint`), just before its head is
        made: the last moment `res.header` has an effect, the same for a
        buffered response and one sent in pieces. For fields only (the
        status and the body's framing are settled by then); synchronous
        and non-raising. Not called for a WebSocket's handshake, nor for a
        request the server refused before asking (`mojo_http.http.middleware`
        is built on it)."""
        pass


struct FnApp(App):
    """A synchronous handler as an application."""

    var handler: Handler

    def __init__(out self, handler: Handler):
        self.handler = handler

    def endpoint(mut self, req: Request) -> Endpoint:
        return Endpoint.call(self.handler)


struct Async[h: AsyncHandler](App):
    """Every request goes to one async handler: `serve(Async[h](), ...)`."""

    def __init__(out self):
        pass

    def endpoint(mut self, req: Request) -> Endpoint:
        return Endpoint.task[Self.h]()


@fieldwise_init
struct ResponseInfo(ImplicitlyCopyable, TrivialRegisterPassable):
    """What became of a request (see `App.on_response`), as far as the server
    knows when the hook runs: once the response is written to the
    transport (HTTP/2: once the connection has written its last frame), or
    has failed. A pipelined HTTP/1.1 response coalesced with the next one
    ends when it's handed to the connection, before their write, unless the
    request asked otherwise (`request_ends_after_write`). Written isn't
    received: a later disconnect can't show here."""

    var status: Int
    """The status of the response head produced, or 0 if none was (the
    client left or the request was cancelled before one)."""
    var body_bytes: Int
    """Body bytes accepted by the connection, not counting framing; not a
    confirmation that the client received them."""
    var duration_ns: Int
    """From the request's head being parsed to now, on the worker's clock,
    which is read once per scheduling tick: a request answered within one
    tick shows 0, longer ones are accurate to the tick. (Two clock reads
    per request would cost about 4% on HTTP/2 hello world.)"""
    var complete: Bool
    """The response was fully produced and framed, with no known request
    failure when the hook ran. False if the client left or the connection
    failed or was cancelled before that, the handler failed after the head
    went out, or fewer bytes than a declared length were sent."""


comptime Resolver = def(Int, Request) thin -> Endpoint
"""The server's view of an application: its address and this thunk."""


def _resolve[A: App](app: Int, req: Request) -> Endpoint:
    return Pointer[A, MutUntrackedOrigin](unsafe_from_address=app)[].endpoint(req)


comptime ResponseHook = def(Int, Request, ResponseInfo) thin -> None


def _on_response[A: App](app: Int, req: Request, info: ResponseInfo):
    Pointer[A, MutUntrackedOrigin](unsafe_from_address=app)[].on_response(req, info)


comptime HeadHook = def(Int, Request, Response) thin -> None
"""The server's view of an application's `on_head`."""


def _on_head[A: App](app: Int, req: Request, res: Response):
    Pointer[A, MutUntrackedOrigin](unsafe_from_address=app)[].on_head(req, res)


def _wants_head[A: App](app: Int) -> Bool:
    return Pointer[A, MutUntrackedOrigin](unsafe_from_address=app)[].head_hook()


def _no_head_hook(app: Int, req: Request, res: Response):
    pass


def _no_wants_head(app: Int) -> Bool:
    return False
