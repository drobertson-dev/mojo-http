"""Middleware: what runs around every request of an application.

A middleware is a struct. It implements `Middleware`, which has three
hooks, each with a default that does nothing:

- `before(req, res) -> Bool` runs before the request's handler, in the
  order the middleware were added. Returning False means it has answered
  the request itself (what it put in `res` is the response): the
  middleware after it, and the handler, do not run.
- `on_head(req, res)` runs once just before the response's head is sent,
  whether the response is buffered or sent in pieces: the place for the
  fields and cookies a middleware adds. In the reverse order, so the first
  one added has the last word.
- `after(req, info)` runs when the server is done with the request (see
  `App.on_response`), in the reverse order: for logs and counters.

A middleware that has to wait implements `AsyncMiddleware` as well:
`call(req, res, next)` takes the place of `before`, and awaits
`next.run()` where the rest (the middleware after it, then the handler)
is to run. It returns what `next.run()` returned (0, or nonzero to abort
the response), or its own answer without running the rest.

    struct RequestId(Middleware):
        def before(mut self, req: Request, res: Response) -> Bool:
            res.header("X-Request-Id", next_id())
            return True

    struct Timed(AsyncMiddleware):
        __async def call(mut self, req: Request, res: Response, next: Next) -> Int:
            var began = req.context().now_ns()
            var code = __await next.run()
            record(req.context().now_ns() - began)
            return code

    var app = WithMiddleware(router^)       # any application
    app.add(RequestId())
    app.add(Timed())
    serve(app^, "127.0.0.1", 8080)

`mojo_http.api`'s `Api.add_middleware` is the same stack (`MiddlewareStack`).

What to know:

- **Each worker has its own copy** of every middleware (as of the
  application: `App`), made before it accepts, with `start(worker)` called
  on it there. What a middleware keeps in itself is that worker's alone and
  needs no lock; what all workers share it holds by reference (an
  `ArcPointer`, atomics), and guards.
- **`on_head` and `after` are for the middleware the request got to.** One
  whose `before` returned False has answered, and knows it: its own
  `on_head` and `after` are not called, nor those of the middleware after
  it; those before it are.
- **Middleware that only uses the three hooks costs no waiting.** A
  synchronous handler stays one: the server reads the body and calls it,
  as without middleware. An `AsyncMiddleware` makes every request it wraps
  an async one (the body is read before a synchronous handler runs, as the
  server would have); no task is made for it.
- **A synchronous handler that sends its body with `res.stream[producer]()`
  does so under any of them.** Under an `AsyncMiddleware` the producer
  runs in the request's own task, after the head: `next.run()` returns
  when the body has been sent.
- **`before` and `call` may raise.** What is raised becomes the response,
  and the rest does not run: under a plain application a 500; under
  `mojo_http.api`'s `Api` what a route's error would be (an
  `HTTPException`'s status, detail and fields; a 500 for anything else).
  A middleware that raises has answered, as one whose `before` returned
  False has. Raised by `call` after `next.run()`, it replaces the response
  the rest made, unless the head is out: then the response is cut short.
  `on_head` and `after` do not raise: by then the response is decided.
- **Not for WebSocket handshakes' heads** (`on_head` is not called for a
  101 or an extended CONNECT's 200), and not for requests the server
  refuses before the application is asked (a malformed head, a body over
  `max_body` for a synchronous handler).
"""

from std.sys import stderr
from std.memory import alloc, dealloc, Layout, ThinAllocation

from .app import App, AsyncHandler, Endpoint, ResponseInfo
from .handles import produce_registered
from .server import ERR_TOO_LARGE, Handler, Request, Response
from mojo_http.runtime.io import ERR_TIMED_OUT


comptime _NOTE = "*middleware"
"""The request's note of a stack it goes through (`Request._note`): the
stack's address and the request's record in it."""


@fieldwise_init
struct Next(ImplicitlyCopyable, TrivialRegisterPassable):
    """The rest of a request's way, given to `AsyncMiddleware.call`."""

    var _stack: Int
    var _record: Int
    var _from: Int
    var _req: Request
    var _res: Response

    __async def run(self) -> Int:
        """Run the middleware after this one and the handler: what the
        handler returned (0: its response is finished; nonzero: abort), or
        0 if a middleware answered. Once."""
        return __await _run_from(self._stack, self._record, self._from, self._req, self._res)


trait Middleware(Copyable, Deinitable, Movable):
    """See the module docs. Every method has a default."""

    def start(mut self, worker: Int):
        """On the worker, before it accepts: this copy is that worker's."""
        pass

    def before(mut self, req: Request, res: Response) raises -> Bool:
        """Before the handler. False: this middleware has answered. What
        it raises is the answer too (see the module docs)."""
        return True

    def on_head(mut self, req: Request, res: Response):
        """Just before the response's head is sent: fields and cookies."""
        pass

    def after(mut self, req: Request, info: ResponseInfo):
        """When the server is done with the request."""
        pass


trait AsyncMiddleware(Middleware):
    """A middleware that waits: `call` takes the place of `before`."""

    __async def call(mut self, req: Request, res: Response, next: Next) raises -> Int:
        ...


comptime ErrorResponder = def(Request, Response, String) thin -> None
"""What makes a response of an error a middleware raised (its text):
`MiddlewareStack.on_error`."""


def _plain_error(req: Request, res: Response, message: String):
    """A plain application's answer to a middleware that raised: the
    server's own 500, and the error on standard error."""
    print("mojo_http: a middleware raised: ", message, sep="", file=stderr)
    res.status(500)
    res.header("Content-Type", "text/plain")
    res.text("500 Internal Server Error\n")


comptime _Start = def(Int, Int) thin -> None
comptime _Before = def(Int, Request, Response, ErrorResponder) thin -> Bool
comptime _Call = __async def(Int, Request, Response, Next, ErrorResponder) thin -> Int
comptime _Head = def(Int, Request, Response) thin -> None
comptime _After = def(Int, Request, ResponseInfo) thin -> None
comptime _Clone = def(Int) thin -> Int
comptime _Drop = def(Int) thin -> None


def _mw_start[M: Middleware](state: Int, worker: Int):
    Pointer[M, MutUntrackedOrigin](unsafe_from_address=state)[].start(worker)


def _mw_before[M: Middleware](state: Int, req: Request, res: Response, fail: ErrorResponder) -> Bool:
    try:
        return Pointer[M, MutUntrackedOrigin](unsafe_from_address=state)[].before(req, res)
    except e:
        fail(req, res, String(e))
        return False


__async def _mw_call[M: Middleware](state: Int, req: Request, res: Response, next: Next, fail: ErrorResponder) -> Int:
    comptime if conforms_to(M, AsyncMiddleware):
        try:
            return __await Pointer[M, MutUntrackedOrigin](unsafe_from_address=state)[].call(req, res, next)
        except e:
            if res.committed():
                return 1  # the head is out: the response is cut short
            res.reset()  # what the rest made of it, if it ran
            fail(req, res, String(e))
            return 0
    else:
        return 0


def _mw_head[M: Middleware](state: Int, req: Request, res: Response):
    Pointer[M, MutUntrackedOrigin](unsafe_from_address=state)[].on_head(req, res)


def _mw_after[M: Middleware](state: Int, req: Request, info: ResponseInfo):
    Pointer[M, MutUntrackedOrigin](unsafe_from_address=state)[].after(req, info)


def _mw_clone[M: Middleware](state: Int) -> Int:
    var mem = alloc(Layout[M].single())
    mem.unsafe_ptr().unsafe_write(Pointer[M, MutUntrackedOrigin](unsafe_from_address=state)[].copy())
    return Int(mem^.unsafe_leak())


def _mw_drop[M: Middleware](state: Int):
    var p = Pointer[M, MutUntrackedOrigin](unsafe_from_address=state)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[M].single()))


@fieldwise_init
struct _Layer(Copyable):
    """One middleware of a stack: this worker's copy of it, in memory of
    its own, and how to call it."""

    var state: Int
    var waits: Bool
    var start: _Start
    var before: _Before
    var call: _Call
    var on_head: _Head
    var after: _After
    var clone: _Clone
    var drop: _Drop


@fieldwise_init
struct _Pending(Copyable):
    """A request on its way through a stack."""

    var inner: Endpoint
    """What the application under the stack gave for it."""
    var depth: Int
    """How many layers it got to: theirs are its `on_head` and `after`."""
    var started: Bool
    """Its wrapping handler has taken it (stacks may be nested)."""


comptime _StackPtr = Pointer[MiddlewareStack, MutUntrackedOrigin]


struct MiddlewareStack(Copyable, Movable):
    """The middleware of one application, in order (see the module docs):
    what `WithMiddleware` and `mojo_http.api`'s `Api` keep. A copy has its
    own copy of each middleware."""

    var _layers: List[_Layer]
    var _waits: Bool
    """One of them is an `AsyncMiddleware`."""
    var _pending: List[_Pending]
    var _free: List[Int]
    """Records of `_pending` to use again."""
    var _fail: ErrorResponder
    """The response for what a middleware raises."""

    def __init__(out self):
        self._layers = List[_Layer]()
        self._waits = False
        self._pending = List[_Pending]()
        self._free = List[Int]()
        self._fail = _plain_error

    def __init__(out self, *, copy: Self):
        self._layers = List[_Layer](capacity=len(copy._layers))
        for layer in copy._layers:
            var own = layer.copy()
            own.state = layer.clone(layer.state)
            self._layers.append(own^)
        self._waits = copy._waits
        self._pending = List[_Pending]()
        self._free = List[Int]()
        self._fail = copy._fail

    def __deinit__(deinit self):
        for layer in self._layers:
            layer.drop(layer.state)

    def add[M: Middleware](mut self, var middleware: M):
        """Add `middleware` after those already there (inside them)."""
        var mem = alloc(Layout[M].single())
        mem.unsafe_ptr().unsafe_write(middleware^)
        var waits = False
        comptime if conforms_to(M, AsyncMiddleware):
            waits = True
        self._waits = self._waits or waits
        self._layers.append(
            _Layer(
                Int(mem^.unsafe_leak()),
                waits,
                _mw_start[M],
                _mw_before[M],
                _mw_call[M],
                _mw_head[M],
                _mw_after[M],
                _mw_clone[M],
                _mw_drop[M],
            )
        )

    def on_error(mut self, respond: ErrorResponder):
        """How an error raised by a middleware's `before` or `call` becomes
        a response (by default the server's 500): for an application whose
        handlers' errors have a form of their own (`mojo_http.api`)."""
        self._fail = respond

    @always_inline
    def is_empty(self) -> Bool:
        return len(self._layers) == 0

    def start(mut self, worker: Int):
        """On the worker, before it accepts: each middleware's `start`."""
        for layer in self._layers:
            layer.start(layer.state, worker)

    def wrap(mut self, req: Request, inner: Endpoint) -> Endpoint:
        """The endpoint that runs the stack around `inner` for `req` (from
        an application's `endpoint`; `inner` itself if the stack is empty)."""
        if len(self._layers) == 0:
            return inner
        var k: Int
        if len(self._free) > 0:
            k = self._free.pop()
            self._pending[k] = _Pending(inner, 0, False)
        else:
            k = len(self._pending)
            self._pending.append(_Pending(inner, 0, False))
        req._note(_NOTE, Int(Pointer(to=self)), k)
        if self._waits or inner.is_task():
            return Endpoint.task[_run_waiting]()
        return Endpoint.call(_run_buffered)

    def _record_of(self, req: Request) -> Int:
        """This stack's record for `req`, or -1."""
        var stack = 0
        var k = 0
        var skip = 0
        while req._noted(_NOTE, skip, stack, k):
            if stack == Int(Pointer(to=self)):
                return k
            skip += 1
        return -1

    def on_head(mut self, req: Request, res: Response):
        """From the application's `on_head`: that of each middleware the
        request got to, the last of them first."""
        var k = self._record_of(req)
        if k < 0:
            return
        var d = self._pending[k].depth
        while d > 0:
            d -= 1
            self._layers[d].on_head(self._layers[d].state, req, res)

    def after(mut self, req: Request, info: ResponseInfo):
        """From the application's `on_response`: `after` of each middleware
        the request got to, the last of them first; then its record goes."""
        var k = self._record_of(req)
        if k < 0:
            return
        var d = self._pending[k].depth
        while d > 0:
            d -= 1
            self._layers[d].after(self._layers[d].state, req, info)
        self._pending[k].depth = 0
        self._free.append(k)


@no_inline
def _claim(req: Request, mut stack: Int, mut record: Int) -> Bool:
    """The stack and record a wrapping handler is to run for `req`: of the
    request's notes, the last one made that no handler has taken (an outer
    stack's is made after an inner one's, and its handler runs first)."""
    var skip = 0
    while req._noted(_NOTE, skip, stack, record):
        var s = _StackPtr(unsafe_from_address=stack)
        if record < len(s[]._pending) and not s[]._pending[record].started:
            s[]._pending[record].started = True
            return True
        skip += 1
    return False


def _run_buffered(req: Request, res: Response):
    """The handler of a request whose middleware and endpoint all run
    without waiting: each `before`, then the endpoint."""
    var stack = 0
    var record = 0
    if not _claim(req, stack, record):
        return
    var s = _StackPtr(unsafe_from_address=stack)
    var n = len(s[]._layers)
    var k = 0
    while k < n:
        if not s[]._layers[k].before(s[]._layers[k].state, req, res, s[]._fail):
            s[]._pending[record].depth = k
            return
        k += 1
    s[]._pending[record].depth = n
    var inner = s[]._pending[record].inner
    inner._call(req, res)


__async def _run_waiting(req: Request, res: Response) -> Int:
    """The handler of a request with an `AsyncMiddleware` in its stack, or
    an async endpoint under it."""
    var stack = 0
    var record = 0
    if not _claim(req, stack, record):
        return 0
    return __await _run_from(stack, record, 0, req, res)


@no_inline
def _refuse_body(res: Response, code: Int) -> Int:
    """A synchronous endpoint's body could not be read whole: the answer
    the server gives for it. What the handler returns."""
    if code == ERR_TOO_LARGE or code == ERR_TIMED_OUT:
        res.status(413 if code == ERR_TOO_LARGE else 408)
        res.header("Content-Type", "text/plain")
        res.text("413 Content Too Large\n" if code == ERR_TOO_LARGE else "408 Request Timeout\n")
        res.close_connection()
        return 0
    return 1  # the client is gone, or sent what isn't a body: nothing to say


__async def _run_from(stack: Int, record: Int, k: Int, req: Request, res: Response) -> Int:
    """Layer `k` and what follows it, then the endpoint. (The stack's
    records are looked up by index each time: the list may grow at a
    wait, when another request arrives.)"""
    var s = _StackPtr(unsafe_from_address=stack)
    var n = len(s[]._layers)
    var at = k
    while at < n:
        if s[]._layers[at].waits:
            s[]._pending[record].depth = at + 1
            var call = s[]._layers[at].call
            var state = s[]._layers[at].state
            return __await call(state, req, res, Next(stack, record, at + 1, req, res), s[]._fail)
        if not s[]._layers[at].before(s[]._layers[at].state, req, res, s[]._fail):
            s[]._pending[record].depth = at
            return 0
        at += 1
    s[]._pending[record].depth = n
    var inner = s[]._pending[record].inner
    if inner.is_task():
        return __await inner._run(req, res)
    # A synchronous endpoint expects its body whole: read as the server
    # would have before calling it.
    var code = __await req.read_body()
    if code != 0:
        return _refuse_body(res, code)
    inner._call(req, res)
    if res._produces():
        # It asked for its body to be produced (`Response.stream`): the
        # head goes out, and the producer is awaited here.
        return __await produce_registered(res)
    return 0


struct WithMiddleware[A: App](App):
    """An application with middleware around it (see the module docs):
    `add` them in the order they are to run."""

    var app: Self.A
    var stack: MiddlewareStack

    def __init__(out self, var app: Self.A):
        self.app = app^
        self.stack = MiddlewareStack()

    def add[M: Middleware](mut self, var middleware: M):
        self.stack.add(middleware^)

    def start(mut self, worker: Int):
        self.stack.start(worker)
        self.app.start(worker)

    def stop(mut self):
        self.app.stop()

    def endpoint(mut self, req: Request) -> Endpoint:
        return self.stack.wrap(req, self.app.endpoint(req))

    def head_hook(self) -> Bool:
        return not self.stack.is_empty() or self.app.head_hook()

    def on_head(mut self, req: Request, res: Response):
        self.app.on_head(req, res)
        self.stack.on_head(req, res)

    def on_response(mut self, req: Request, info: ResponseInfo):
        self.app.on_response(req, info)
        self.stack.after(req, info)
