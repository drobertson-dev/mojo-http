"""The FastAPI-shaped layer: endpoints as structs whose fields are their
inputs, filled and validated from the request by compile-time reflection,
with the response encoded as JSON and an OpenAPI document served at
`/openapi.json` (Swagger UI at `/docs`).

    @fieldwise_init
    struct Item(Copyable):
        var name: String
        var price: Float64
        var tags: List[String]
        var description: Optional[String]

    struct ReadItem(Route):
        comptime Out = Item
        var item_id: Path[Int]
        var q: Query[Optional[String]]

        def handle(self) raises -> Item:
            if self.item_id.value != 1:
                raise HTTPException(404, "Item not found")
            return Item("pen", 1.5, List[String](), self.q.value.copy())

    struct CreateItem(Route):
        comptime Out = Item
        comptime status = 201
        var item: Body[Item]

        def handle(self) raises -> Item:
            return self.item.value.copy()

    def main() raises:
        var api = Api(title="Items")
        api.get[ReadItem]("/items/{item_id}")
        api.post[CreateItem]("/items", tags="items")
        serve(api^, "0.0.0.0", 8000)

The field types say where each input comes from: `Path[T]` (the path
parameter of the field's name), `Query[T]` (the last value of the query
parameter of that name; all of them for a `List`), `Header[T]` (the field
of that name with `_` as `-`, any case), `Body[T]` (the JSON body),
`Depends[T]` (a dependency's value: `T.resolve(req)` for a `Dependency`;
for `Inputs` and `Resolver`, whose fields are inputs too, the struct or
its `resolve()`) and `State[T]` (the application's state). A field of type `Request` or
`Response` gets the request or the response itself. Values are `String`,
`Int`, `Float64`, `Bool`, `Optional` and, for bodies, `List` and models
(`json.mojo`). An `Optional` input may be absent; any other is required.

Every input is checked before `handle` runs. If any is missing or doesn't
parse, the response is FastAPI's 422, listing each error with its location
(`["query", "limit"]`, `["body", "tags", 0]`). `raise HTTPException(status,
detail)` sends `{"detail": ...}` with that status; any other error a 500.
What `handle` returns is sent as JSON with the route's `status` (200
unless the route sets it); 204 and 304 send no body.

Endpoints are synchronous and run on the request's worker, after the whole
body has arrived (`max_body`). Each worker serves its own copy of the
`Api`, state included: like an application under several uvicorn workers,
a per-worker store isn't shared between workers.
"""

from std.collections.string.string_span import get_static_string
from std.ffi import _Global
from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort, remove
from std.tempfile import NamedTemporaryFile
from std.sys import stderr

from mojo_http.http import App, Context, Endpoint, ERR_TOO_LARGE, Handler, Request, Response, ResponseInfo, Router
from mojo_http.http.server import (
    app_work_begin,
    app_work_end,
    app_work_track,
    app_work_untrack,
    cleanup_context,
    close_cleanup_context,
    request_ends_after_write,
    worker_drain_deadline,
)
from mojo_http.runtime.executor import JoinHandle, current_executor, spawn, spawn_raising
from mojo_http.runtime.ops import cancel_requested
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT

from .json import (
    K_LIST,
    K_MODEL,
    K_NONE,
    K_OPTIONAL,
    K_BOOL,
    K_FLOAT,
    K_INT,
    K_STRING,
    K_CHOICE,
    K_DATE,
    K_DATETIME,
    K_INT_CHOICE,
    K_UUID,
    JsonReader,
    bound_error,
    chars,
    choice_error,
    int_choice_error,
    invalid_error,
    INT_OK,
    INT_SIZE,
    float_text,
    int_text,
    is_integer_text,
    decode,
    detail_json,
    drop,
    encode,
    error_json,
    kind,
    length_error,
    pattern_error,
    parse_bool,
    parse_float,
    parse_int,
    put,
    quote,
    span,
    zero,
)
from .rules import (
    HIGH,
    LOW,
    NO_DEFAULT,
    Checked,
    Choice,
    Enum,
    Field,
    IntChoice,
    IntEnum,
    IntOneOf,
    Map,
    OneOf,
    is_choice,
    is_int_choice,
    matches,
    pattern_refusal,
    NO_PATTERN,
)
from .types import (
    Date,
    DateTime,
    Invalid,
    UUID,
    date_from_text,
    datetime_from_text,
    uuid_from_text,
)
from .schema import (
    HTTP_VALIDATION_ERROR,
    constraint_keys,
    default_json,
    inject,
    with_default,
    VALIDATION_ERROR,
    Schemas,
    schema,
    snake,
    oauth2_redirect_page,
    swagger_page,
    title,
    with_title,
    words,
)

comptime _PATH = 1
comptime _QUERY = 2
comptime _HEADER = 3
comptime _BODY = 4
comptime _DEPENDS = 5
comptime _STATE = 6
comptime _COOKIE = 7
comptime _FORM = 8
comptime _FILE = 9

comptime _LOW = LOW
comptime _HIGH = HIGH


# ---------------------------------------------------------------- inputs


trait Input:
    """A route field filled from the request; `Value` is what the handler
    gets, `source` where it comes from."""

    comptime Value: Copyable & Deinitable
    comptime source: Int
    comptime embedded: Bool = False
    """A `Body` that is a member of the body even when alone
    (`embed=True`)."""


@fieldwise_init
struct Path[
    T: Copyable & Deinitable, *, ge: Int = _LOW, gt: Int = _LOW, le: Int = _HIGH, lt: Int = _HIGH,
    min_length: Int = -1, max_length: Int = -1, pattern: StaticString = NO_PATTERN,
](Checked, Copyable, Input):
    """The path parameter named like the field: `/items/{item_id}`."""

    comptime Value = Self.T
    comptime source = _PATH
    comptime fallback = NO_DEFAULT
    comptime at_least = Self.ge
    comptime above = Self.gt
    comptime at_most = Self.le
    comptime below = Self.lt
    comptime shortest = Self.min_length
    comptime longest = Self.max_length
    comptime matching = Self.pattern
    var value: Self.T


@fieldwise_init
struct Query[
    T: Copyable & Deinitable, *, default: StaticString = NO_DEFAULT, ge: Int = _LOW, gt: Int = _LOW,
    le: Int = _HIGH, lt: Int = _HIGH, min_length: Int = -1, max_length: Int = -1, pattern: StaticString = NO_PATTERN,
](Checked, Copyable, Input):
    """The query parameter named like the field (its last value, or all of
    them for a `List`)."""

    comptime Value = Self.T
    comptime source = _QUERY
    comptime fallback = Self.default
    comptime at_least = Self.ge
    comptime above = Self.gt
    comptime at_most = Self.le
    comptime below = Self.lt
    comptime shortest = Self.min_length
    comptime longest = Self.max_length
    comptime matching = Self.pattern
    var value: Self.T


@fieldwise_init
struct Header[
    T: Copyable & Deinitable, *, default: StaticString = NO_DEFAULT, ge: Int = _LOW, gt: Int = _LOW,
    le: Int = _HIGH, lt: Int = _HIGH, min_length: Int = -1, max_length: Int = -1, pattern: StaticString = NO_PATTERN,
](Checked, Copyable, Input):
    """The request field named like the field, with `-` for `_`
    (`user_agent` reads User-Agent). Its bytes are read as Latin-1, as
    Starlette reads them."""

    comptime Value = Self.T
    comptime source = _HEADER
    comptime fallback = Self.default
    comptime at_least = Self.ge
    comptime above = Self.gt
    comptime at_most = Self.le
    comptime below = Self.lt
    comptime shortest = Self.min_length
    comptime longest = Self.max_length
    comptime matching = Self.pattern
    var value: Self.T


@fieldwise_init
struct Cookie[
    T: Copyable & Deinitable, *, default: StaticString = NO_DEFAULT, ge: Int = _LOW, gt: Int = _LOW,
    le: Int = _HIGH, lt: Int = _HIGH, min_length: Int = -1, max_length: Int = -1, pattern: StaticString = NO_PATTERN,
](Checked, Copyable, Input):
    """The cookie named like the field, from the Cookie field as Starlette
    reads it (the last of a repeated name; a quoted value unquoted)."""

    comptime Value = Self.T
    comptime source = _COOKIE
    comptime fallback = Self.default
    comptime at_least = Self.ge
    comptime above = Self.gt
    comptime at_most = Self.le
    comptime below = Self.lt
    comptime shortest = Self.min_length
    comptime longest = Self.max_length
    comptime matching = Self.pattern
    var value: Self.T


@fieldwise_init
struct Form[
    T: Copyable & Deinitable, *, default: StaticString = NO_DEFAULT, ge: Int = _LOW, gt: Int = _LOW,
    le: Int = _HIGH, lt: Int = _HIGH, min_length: Int = -1, max_length: Int = -1, pattern: StaticString = NO_PATTERN,
    format: StaticString = "",
](Checked, Copyable, Input):
    """The form field named like the field, from an
    application/x-www-form-urlencoded or multipart/form-data body (its text
    parts). An empty value counts as absent, as in FastAPI. A route's form
    fields are its body: not with a `Body` input."""

    comptime Value = Self.T
    comptime source = _FORM
    comptime fallback = Self.default
    comptime at_least = Self.ge
    comptime above = Self.gt
    comptime at_most = Self.le
    comptime below = Self.lt
    comptime shortest = Self.min_length
    comptime longest = Self.max_length
    comptime matching = Self.pattern
    comptime schema_format = Self.format
    var value: Self.T


struct UploadFile(Copyable):
    """A file from a multipart form (FastAPI's `UploadFile`). Up to 1 MiB
    it is in memory (`content`); past that, as in Starlette, it was spooled
    to a temporary file as it arrived (`path`), which is removed when the
    request is over: `read()` either way."""

    var filename: String
    var content_type: Optional[String]
    """The part's Content-Type, or None if it had none."""
    var size: Int
    var content: List[UInt8]
    """The bytes, if it is in memory; empty if it was spooled."""
    var path: String
    """The temporary file it was spooled to, or empty."""

    def __init__(out self, filename: String, content_type: Optional[String], size: Int, var content: List[UInt8], path: String = ""):
        self.filename = filename
        self.content_type = content_type
        self.size = size
        self.content = content^
        self.path = path

    def in_memory(self) -> Bool:
        return self.path.byte_length() == 0

    def read(self) raises -> List[UInt8]:
        """Its bytes: from memory, or from its temporary file."""
        if self.in_memory():
            return self.content.copy()
        with open(self.path, "r") as f:
            return f.read_bytes()


@fieldwise_init
struct File[T: Copyable & Deinitable](Checked, Copyable, Input):
    """A multipart form's file part named like the field (FastAPI's
    `File()`): `T` is an `UploadFile`, a `List` of them (every part of that
    name), an `Optional` one, or the bytes themselves, `List[UInt8]` (a text
    part's too), or an `Optional` of them. A part with an empty filename and
    no content is absent, as a browser sends it when no file is chosen. A
    route's files and form fields are its body."""

    comptime Value = Self.T
    comptime source = _FILE
    comptime fallback = NO_DEFAULT
    comptime at_least = _LOW
    comptime above = _LOW
    comptime at_most = _HIGH
    comptime below = _HIGH
    comptime shortest = -1
    comptime longest = -1
    var value: Self.T


@fieldwise_init
struct Body[T: Copyable & Deinitable, *, embed: Bool = False](Copyable, Input):
    """The request body, as JSON (FastAPI's `Body`), in a route or in a
    dependency. When a route's tree has several (or one with `embed=True`),
    the body is an object with one member per body input, named like its
    field (FastAPI's embedding)."""

    comptime Value = Self.T
    comptime source = _BODY
    comptime embedded = Self.embed
    var value: Self.T


trait _DependencyValue(Copyable, Deinitable):
    comptime Out: Copyable & Deinitable = Self
    """What a `Depends` of it holds: the dependency itself, or a
    `Resolver`'s result."""


trait Dependency(_DependencyValue):
    """A value computed from the request before the handler runs (FastAPI's
    `Depends`): a user from a token, a connection from a pool. It may raise
    an `HTTPException` (401, say), which stops the request."""

    @staticmethod
    def resolve(req: Request) raises -> Self:
        ...


trait AsyncDependency(_DependencyValue):
    """A dependency whose `resolve` waits (FastAPI's `async def`
    dependency): `@staticmethod __async def resolve(req: Request) raises ->
    Self`, as mojo-native-http's. The route's dependencies, of either kind,
    resolve in the order of its fields, after the body has arrived; a client
    that leaves cancels one at its next wait.

    On Mojo 1.2 each runs as a task of its own, joined, as
    `AsyncRoute.handle` does; a `Route` with one is served as an async
    route."""

    @staticmethod
    __async def resolve(req: Request) raises -> Self:
        ...


trait Inputs(_DependencyValue):
    """A dependency whose fields are inputs, as a route's are (FastAPI's
    class dependency, `Depends()`): `Path`, `Query`, `Header`, `Cookie`,
    `Form`, `File`, other `Depends`, `State`, the `Request` or the
    `Response`. A `Depends` of it holds the struct itself, filled."""

    pass


trait Resolver(_DependencyValue):
    """A dependency whose fields are inputs, as an `Inputs`' are, and whose
    value is `resolve`'s (FastAPI's dependency function): `comptime Out =
    User`, `def resolve(self) raises -> User`. It runs once its inputs are
    valid; it may raise an `HTTPException`."""

    def resolve(self) raises -> Self.Out:
        ...


trait AsyncResolver(_DependencyValue):
    """A `Resolver` whose `resolve` waits: `__async def resolve(self) raises
    -> Self.Out`, as mojo-native-http's. On Mojo 1.2 it runs as a task of
    its own, joined, as `AsyncDependency.resolve` does, and keeps to the
    async envelope; a route with one, at any depth, is served as an async
    route."""

    __async def resolve(self) raises -> Self.Out:
        ...


trait SecurityScheme(_DependencyValue):
    """An authentication scheme (FastAPI's `fastapi.security` classes; see
    `mojo_http.api.security`): its value read from the request, as a
    `Dependency`'s is, and its entry in the document's `securitySchemes`
    (named `security_name`). `security_required` is FastAPI's `auto_error`:
    a missing credential is a 401, not `None`."""

    comptime security_name: StaticString
    comptime security_required: Bool

    @staticmethod
    def authenticate(req: Request) raises -> Self.Out:
        ...

    @staticmethod
    def scheme_json() -> String:
        ...


@fieldwise_init
struct Ending(Copyable):
    """How the request ended, for a dependency's cleanup (FastAPI's code after
    `yield`): a snapshot for the hook being called, rebuilt when a cleanup's
    error replaces the response (handoffs 59-61)."""

    var failed: Bool
    """The handler, a dependency or a cleanup raised, the request failed
    validation, or it was cancelled."""
    var cancelled: Bool
    """The client left, the stream was reset, or the server cancelled it."""
    var status: Int
    """An HTTPException's status, or 422 for validation; else 0 (success,
    another error, cancellation)."""
    var message: String
    """The HTTPException's detail, or a diagnostic; "" on success."""
    var committed: Bool
    """The response's head has gone out (its status can't change)."""

    @staticmethod
    def success() -> Self:
        return Self(False, False, 0, String(), False)


struct CleanupContext(ImplicitlyCopyable, TrivialRegisterPassable):
    """What an `AsyncCleanup` may wait on: `context()` is a `Context` for
    sleeping and for outbound calls (`client.request(cleanup.context(),
    request)`), live for this hook's call only. A request-scope cleanup's
    waits end at its phase's deadline (`deadline_ns()`, the Api's
    `cleanup_timeout_ms` from the phase's start; 0 for none) or when a
    shutdown's grace period ends, cancelled; a function-scope one's are the
    request's own. A copy, and every Context taken from it, goes stale when
    the hook returns."""

    var _context: Context

    def __init__(out self, context: Context):
        self._context = context

    def cancelled(self) -> Bool:
        return self._context.cancelled()

    def deadline_ns(self) -> Int:
        """The phase deadline (monotonic ns), or 0 for none: metadata, not an
        outbound deadline (outbound through `context()` is capped by it)."""
        return self._context.deadline_ns()

    def context(self) -> Context:
        return self._context


trait Cleanup(_DependencyValue):
    """A dependency with cleanup (FastAPI's dependency with `yield`): after
    the request, `cleanup` gets the value it resolved to and how the request
    ended. A request-scope one (the default) runs once the response has gone
    out; `Depends[T, scope="function"]`, once the handler is done, before the
    response does. A failing request runs both before its error response,
    as FastAPI does. Cleanups run in reverse order of resolution, each once
    per request, and only for dependencies that resolved. Raising while
    nothing is committed replaces the response (an HTTPException's, else a
    500); later, the error is reported. Returning keeps the ending: an error
    can't be swallowed."""

    def cleanup(self, value: Self.Out, ending: Ending) raises:
        ...


trait AsyncCleanup(_DependencyValue):
    """A `Cleanup` whose `cleanup` waits (on its `CleanupContext`: a
    connection returned over the network, say). On Mojo 1.2 it runs as a
    task of its own, joined; a request-scope one runs in a task the server
    supervises (after the response, or before a failing request's), even
    when the client has left. The
    value is taken by `ref`, in the conformance too (`ref value: Int`): with
    a plain borrowed one, Mojo 1.2 can't build a generic call when the value
    is register-passable (probes/crashers/c13)."""

    __async def cleanup(self, ref value: Self.Out, ending: Ending, context: CleanupContext) raises:
        ...


trait _Depending(Input):
    comptime Dep: _DependencyValue
    comptime scoped: Bool
    """Whether it asks for scopes (a `Security` with some)."""
    comptime lifetime: StaticString
    """Its cleanup's scope: "request" (after the response; before a failing
    request's) or "function" (after the handler)."""

    @staticmethod
    def own_scopes() -> List[String]:
        ...


struct Depends[T: _DependencyValue, V: Copyable & Deinitable = T.Out, *, scope: StaticString = "request"](Copyable, _Depending):
    """A dependency's value: `T.resolve(req)` for a `Dependency`, `T` itself
    filled for `Inputs`, `T.resolve()` for a `Resolver`. Each dependency
    runs at most once per request; every `Depends` of it gets a copy of its
    value. (`V` is `T.Out`: a field typed `T.Out` directly doesn't build on
    Mojo 1.2.) `scope="function"` runs T's cleanup (`Cleanup`) once the
    handler is done, before the response goes out; the same dependency at
    both scopes resolves once for each."""

    comptime Value = Self.V
    comptime Dep = Self.T
    comptime source = _DEPENDS
    comptime scoped = False
    comptime lifetime = Self.scope
    var value: Self.V

    def __init__(out self, var value: Self.V):
        self.value = value^

    @staticmethod
    def own_scopes() -> List[String]:
        return List[String]()


struct Security[T: _DependencyValue, *scopes: StaticString, V: Copyable & Deinitable = T.Out](Copyable, _Depending):
    """FastAPI's `Security(dep, scopes=[...])`: a `Depends` that asks for
    OAuth2 scopes, `Security[CurrentUser, "items"]`. The scopes reach a
    `SecurityScopes` field below it, and the document's `security` for the
    schemes below it. A dependency that uses scopes runs once per request
    per set of scopes."""

    comptime Value = Self.V
    comptime Dep = Self.T
    comptime source = _DEPENDS
    comptime scoped = len(Self.scopes) > 0
    comptime lifetime = "request"
    var value: Self.V

    def __init__(out self, var value: Self.V):
        self.value = value^

    @staticmethod
    def own_scopes() -> List[String]:
        var out = List[String]()
        comptime for i in range(len(Self.scopes)):
            out.append(String(Self.scopes[i]))
        return out^


@fieldwise_init
struct SecurityScopes(Copyable):
    """A dependency's field that gets the scopes asked for above it
    (FastAPI's `SecurityScopes`): `scopes`, in order, each once, and
    `scope_str`, them joined by spaces."""

    var scopes: List[String]
    var scope_str: String


struct State[T: Copyable & Deinitable](ImplicitlyCopyable, Input):
    """The worker's copy of the application state (`Api[S](state)`):
    `self.db[]`. `T` must be the `Api`'s state type."""

    comptime Value = Self.T
    comptime source = _STATE
    var _addr: Int

    def __init__(out self, *, unsafe_address: Int):
        self._addr = unsafe_address

    def __getitem__(self) -> ref [MutAnyOrigin] Self.T:
        return Pointer[Self.T, MutAnyOrigin](unsafe_from_address=self._addr)[]


struct NoState(Copyable, Defaultable):
    """The state of an `Api` that has none."""

    def __init__(out self):
        pass


# ---------------------------------------------------------------- routes


trait _RouteMetadata(Deinitable, Movable):
    comptime Out: Movable & Deinitable
    comptime status: Int = 200
    comptime anonymous: Bool = False
    """Whether the route takes callers without credentials too: its
    optional schemes (`auto_error=False`) are then alternatives to none,
    `{}` in the document's `security`. A route with a required scheme, or
    with none at all, can't say so."""


trait Route(_RouteMetadata):
    """An endpoint: its fields are its inputs (see the module docs),
    `handle` its body, `Out` what it returns (sent as JSON), `status` the
    response status."""

    def handle(self) raises -> Self.Out:
        ...


trait AsyncRoute(_RouteMetadata):
    """An endpoint whose `handle` waits: `__async def handle(self) raises ->
    Self.Out`, as mojo-native-http's. It may await the runtime's awaitables
    (a sleep, a channel, a connection, `req.context().sleep_ms`) and raise
    HTTPException as `Route.handle` does. The request's body has arrived
    before it runs. A client that leaves cancels it at its next wait.

    On Mojo 1.2 only a task's root coroutine may raise, so `handle` runs as
    a task of its own, joined (`join_linked`, which passes the request's
    cancellation on); its code keeps to the async envelope
    (docs/ASYNC-ENVELOPE.md: `while`, not `for`, around an await)."""

    __async def handle(self) raises -> Self.Out:
        ...


comptime _MARK = "\x00mojo_http.api.HTTPException "


struct HTTPException(Writable):
    """`raise HTTPException(404, "Item not found")`: a response of that
    status with `{"detail": "Item not found"}`, and the fields in `headers`
    (`headers=[("WWW-Authenticate", "Bearer")]`)."""

    var status_code: Int
    var detail: String
    var headers: List[Tuple[String, String]]

    def __init__(out self, status_code: Int, detail: String, *, var headers: List[Tuple[String, String]] = []):
        self.status_code = status_code
        self.detail = detail
        self.headers = headers^

    def write_to(self, mut w: Some[Writer]):
        # The error's text carries it: the status, the count of fields, each
        # name and value after its length, then the detail.
        w.write(_MARK, self.status_code, " ", len(self.headers), " ")
        for h in self.headers:
            w.write(h[0].byte_length(), ":", h[0], h[1].byte_length(), ":", h[1])
        w.write(self.detail)


def _send_json(res: Response, body: StringSpan):
    res.header("Content-Type", "application/json")
    res.text(body)


def _send_error(res: Response, message: String, route: StringSpan):
    """An exception from a dependency, a handler or a cleanup."""
    var status = 0
    var detail = String()
    var fields = List[String]()
    if _exception_parts(message, status, detail, fields):
        res.status(status)
        for k in range(len(fields) // 2):
            res.header(fields[2 * k], fields[2 * k + 1])
        _send_json(res, String('{"detail":', quote(detail), "}"))
        return
    print("mojo_http.api: ", route, " raised: ", message, sep="", file=stderr)
    res.status(500)
    res.header("Content-Type", "text/plain; charset=utf-8")
    res.text("Internal Server Error")


def _serve[R: Route](req: Request, res: Response):
    """What a route's requests run: its dependencies, then R built from the
    request, then the error or the 422, or `handle` and its result as
    JSON."""
    var reg = _overrides_of(req)
    var rec = _route_rec(req)
    var embed = _ApiRoutePtr(unsafe_from_address=rec)[].embed if rec != 0 else _embedded_for[R](reg)
    var deps = _Deps(0, reg, embed, _extras_of(req))
    var addr = _resolve[R](req, res, deps)
    if addr > 0:
        _ = _handle_now[R](req, res, addr)
    _function_phase(req, res)


def _resolve[R: _RouteMetadata](req: Request, res: Response, mut deps: _Deps) -> Int:
    """A synchronous route's dependencies, then `_conclude`. `deps` is an
    argument, so its initialization is done before the helpers use it
    through its address (a local's stores could be dropped: the envelope's
    rule 8)."""
    var ctx = Int(Pointer(to=deps))
    var rec = _route_rec(req)
    if (_ApiRoutePtr(unsafe_from_address=rec)[].bodied if rec != 0 else _json_bodied[R](deps.overrides)):
        _check_json_body(req, ctx)
    _walk_extras(req, res, ctx)
    _walk[R](req, res, ctx)
    return _conclude[R](req, res, ctx)


__async def _serve_async[R: _RouteMetadata](req: Request, res: Response) -> Int:
    """What an AsyncRoute's requests run, and a Route's with an async
    dependency (at any depth) or a Form or File input: the body (a
    multipart one streamed, its files spooled); the dependencies, an async
    one's `resolve` run as a task of its own, joined; R built from the
    request; the error or the 422; then `handle` (an AsyncRoute's as a task
    too) and its result as JSON. The frame holds Ints only; a single return
    (the envelope's rule 6)."""
    var spool = _open_spool[R](req)
    var code = __await _receive(req, spool)
    var ctx = _prepare_async(req, res, code, spool, _plan_embed[R](req), _plan_bodied[R](req))
    if ctx != 0:
        # Its app and router dependencies first, each in a task of its own.
        var k = _next_extra(ctx)
        while k >= 0:
            var h = _spawn_extra(req, res, ctx, k)
            _ = __await h^.join_linked()
            k = _next_extra(ctx)
        _ = __await _walk_async[R](req, res, ctx)
    var addr = _conclude_async[R](req, res, ctx, code)
    var result = min(addr, 0)
    if addr > 0:
        comptime if conforms_to(R, AsyncRoute):
            var h = spawn_raising(Pointer[R, ImmUntrackedOrigin](unsafe_from_address=addr)[].handle())
            try:
                var out = __await h^.join_linked()
                result = _finish_async[R](req, res, addr, out^)
            except e:
                result = _fail_async[R](req, res, addr, String(e))
        else:
            result = _handle_now[R](req, res, addr)
    # Function-scope cleanups, the async ones awaited (a route with one is
    # always served here); a failing request's request-scope ones, before
    # its error response; then the record handed over.
    var rec = _cleanups(req, False)
    if rec != 0:
        var i = _next_hook(rec, True)
        while i >= 0:
            if _hook_async(rec, i):
                var h = _start_function_hook(res, rec, i)
                _ = __await h^.join_linked()
                _function_hook_done(req, res, rec, i)
            else:
                _run_function_hook(req, res, rec, i)
            i = _next_hook(rec, True)
        if _early_async(rec):
            var p = _early_phase_start(rec)
            _ = __await p^.join()
            if _early_phase_done(req, res, rec):
                result = 1  # abandoned: nothing is sent
        else:
            _early_request_hooks(req, res, rec)
        _hand_over(rec)
    _close_spool(spool)
    return result


# ------------------------------------------------------------ dependencies


struct _Deps(Movable):
    """A request's dependencies as they resolve: each one's value, by its
    key (its type, and for one that uses scopes, the scopes asked for), and
    the request's errors so far, in FastAPI's order."""

    var names: List[StaticString]
    var scope_keys: List[String]
    """With `names`, each one's key: its scopes, sorted, or ""."""
    var values: List[Int]
    """Each one's value's address; 0 once freed, or if it never resolved."""
    var ok: List[Bool]
    """Whether each one resolved (False: its inputs, or a dependency's,
    failed)."""
    var checked: List[StaticString]
    var checked_ok: List[Bool]
    """The types whose own inputs were read, and whether they were valid:
    read once per request, whatever the scopes."""
    var scopes: List[String]
    """The scopes asked for above the dependency being walked, space-
    separated: a stack, the walk's current one last."""
    var errors: List[String]
    var spool: Int
    """The streamed form's `_Spool`, or 0."""
    var failed: Bool
    """A dependency raised, or the client left: `message` is the error."""
    var message: String
    var retained: List[Bool]
    """With `values`: kept for a cleanup (which frees it), not freed with the
    rest."""
    var overrides: Int
    """The Api's overrides (a `List[_Override]`'s address), or 0."""
    var embed: Bool
    """The route's body is embedded: each body input reads its member."""
    var extras: Int
    """The route's app and router dependencies (a `List[_Extra]`'s
    address), or 0."""
    var extra_at: Int
    """The next of them to resolve (`_next_extra`)."""
    var halted: Bool
    """The JSON body is malformed (checked before any dependency, as FastAPI
    parses it first): nothing more resolves, and its error is the 422's."""
    var body_bad: Bool
    """The embedded body was malformed, and has been reported."""
    var t_names: List[StaticString]
    var t_keys: List[String]
    var t_function: List[Bool]
    """The dependencies being resolved by name, key and lifetime: a stack.
    A replacement's value is stored under its original's."""

    def __init__(out self, spool: Int, overrides: Int, embed: Bool = False, extras: Int = 0):
        self.names = List[StaticString]()
        self.scope_keys = List[String]()
        self.values = List[Int]()
        self.retained = List[Bool]()
        self.ok = List[Bool]()
        self.checked = List[StaticString]()
        self.checked_ok = List[Bool]()
        self.scopes = [String()]
        self.errors = List[String]()
        self.spool = spool
        self.failed = False
        self.message = String()
        self.overrides = overrides
        self.embed = embed
        self.body_bad = False
        self.halted = False
        self.extras = extras
        self.extra_at = 0
        self.t_names = List[StaticString]()
        self.t_keys = List[String]()
        self.t_function = List[Bool]()

    def find(self, name: StaticString, scope_key: StringSpan) -> Int:
        for k in range(len(self.names)):
            if self.names[k] == name and self.scope_keys[k] == scope_key:
                return k
        return -1

    def add(mut self, name: StaticString, var scope_key: String, addr: Int):
        self.names.append(name)
        self.scope_keys.append(scope_key^)
        self.values.append(addr)
        self.retained.append(False)
        self.ok.append(addr != 0)


def _deps(ctx: Int) -> Pointer[_Deps, MutUntrackedOrigin]:
    return Pointer[_Deps, MutUntrackedOrigin](unsafe_from_address=ctx)


def _with_inputs[D: AnyType]() -> Bool:
    """Whether D's fields are inputs: `Inputs`, `Resolver`, `AsyncResolver`."""
    return conforms_to(D, Inputs) or conforms_to(D, Resolver) or conforms_to(D, AsyncResolver)


def _has_scopes_field[D: AnyType]() -> Bool:
    comptime types = reflect[D].field_types()
    comptime for i in range(reflect[D].field_count()):
        comptime if reflect[types[i]].name() == reflect[SecurityScopes].name():
            return True
    return False


def _uses_scopes[FT: _Depending]() -> Bool:
    """Whether the dependency's value can depend on the scopes asked for
    (FastAPI's `_uses_scopes`): it asks for some, is a security scheme, has
    a `SecurityScopes` field, or has a dependency that uses them."""
    comptime D = FT.Dep
    comptime if FT.scoped or conforms_to(D, SecurityScheme):
        return True
    comptime if _with_inputs[D]():
        comptime if _has_scopes_field[D]():
            return True
        comptime types = reflect[D].field_types()
        comptime for i in range(reflect[D].field_count()):
            comptime if conforms_to(types[i], _Depending):
                comptime if _uses_scopes[types[i]]():
                    return True
    return False


def _split_scopes(scopes: StringSpan) -> List[String]:
    var out = List[String]()
    var text = String(scopes)
    if text.byte_length() > 0:
        for p in text.split(" "):
            out.append(String(p))
    return out^


def _merge_scopes(above: StringSpan, var own: List[String]) -> String:
    """The scopes above, then the dependency's own that aren't among them."""
    var have = _split_scopes(above)
    var out = String(above)
    for s in own:
        if s not in have:
            if out.byte_length() > 0:
                out += " "
            out += s
            have.append(s.copy())
    return out^


def _child_scopes[FT: _Depending](ctx: Int) -> String:
    """The scopes the dependency of field FT sees: those above, and its
    own."""
    ref above = _deps(ctx)[].scopes[len(_deps(ctx)[].scopes) - 1]
    comptime if FT.scoped:
        return _merge_scopes(above, FT.own_scopes())
    return above.copy()


def _scope_key[FT: _Depending](ctx: Int, scopes: StringSpan) -> String:
    """The scopes' part of the dependency's key: sorted, if it uses them;
    and a function-scope cleanup's lifetime (a separate resolution). With
    overrides, the effective graph's: a replacement's, under its original's
    name (handoff 60)."""
    var reg = _deps(ctx)[].overrides
    if reg != 0:
        var function_cleanup = FT.lifetime == "function" and _eff_cleans_node[FT](reg)
        var out = _sorted_scopes(scopes) if _eff_uses_scopes_node[FT](reg) else String()
        if function_cleanup:
            out += "\x00function"
        return out^
    return _scope_key_static[FT](scopes)


def _scope_key_static[FT: _Depending](scopes: StringSpan) -> String:
    """`_scope_key` of the declared graph (the document's)."""
    comptime if _has_cleanup[FT.Dep]() and FT.lifetime == "function":
        return String(_scope_key_of[FT](scopes), "\x00function")
    return _scope_key_of[FT](scopes)


def _scope_key_of[FT: _Depending](scopes: StringSpan) -> String:
    comptime if _uses_scopes[FT]():
        return _sorted_scopes(scopes)
    return String()


def _sorted_scopes(scopes: StringSpan) -> String:
    if scopes.byte_length() == 0:
        return String()
    var parts = _split_scopes(scopes)
    sort(parts)
    var out = String()
    for p in parts:
        if out.byte_length() > 0:
            out += " "
        out += p
    return out^


def _find[FT: _Depending](ctx: Int) -> Int:
    """The cache entry of field FT's dependency, seen from the current walk,
    or -1."""
    return _deps(ctx)[].find(reflect[FT.Dep].name(), _scope_key[FT](ctx, _child_scopes[FT](ctx)))


def _async_node[D: AnyType]() -> Bool:
    """Whether resolving D waits: it is async, or has an async dependency in
    its tree."""
    comptime if conforms_to(D, AsyncDependency) or conforms_to(D, AsyncResolver):
        return True
    comptime if _with_inputs[D]():
        return _async_tree[D]()
    return False


def _async_tree[T: AnyType]() -> Bool:
    """Whether a dependency of T's, at any depth, waits."""
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime if conforms_to(types[i], _Depending):
            comptime if _async_node[types[i].Dep]():
                return True
    return False


def _enter[FT: _Depending](req: Request, ctx: Int) -> Bool:
    """Starts field FT's dependency: its scopes pushed (`_leave` pops
    them). Whether it is to run: nothing has failed, the client is still
    there, and it hasn't run in this request (with these scopes)."""
    var c = _deps(ctx)
    var scopes = _child_scopes[FT](ctx)
    var key = _scope_key[FT](ctx, scopes)
    c[].scopes.append(scopes^)
    if c[].failed or c[].halted:
        return False
    if req.context().cancelled():
        c[].failed = True
        return False
    return c[].find(reflect[FT.Dep].name(), key) < 0


def _leave(ctx: Int):
    _ = _deps(ctx)[].scopes.pop()


def _store[FT: _Depending](ctx: Int, var value: FT.Value):
    """The value of the dependency being walked (its scopes on top)."""
    var p = unsafe_alloc[FT.Value](1)
    p.unsafe_write(value^)
    _deps(ctx)[].add(reflect[FT.Dep].name(), _scope_key[FT](ctx, _deps(ctx)[].scopes[len(_deps(ctx)[].scopes) - 1]), Int(p))


def _push_target[FT: _Depending](ctx: Int) -> Int:
    """The dependency being walked (its scopes on top) as a target: where
    the value resolved for it goes. Its index on the stack."""
    var c = _deps(ctx)
    c[].t_names.append(reflect[FT.Dep].name())
    c[].t_keys.append(_scope_key[FT](ctx, c[].scopes[len(c[].scopes) - 1]))
    c[].t_function.append(FT.lifetime == "function")
    return len(c[].t_names) - 1


def _pop_target(ctx: Int):
    var c = _deps(ctx)
    _ = c[].t_names.pop()
    _ = c[].t_keys.pop()
    _ = c[].t_function.pop()


def _store_at[V: Copyable & Deinitable](ctx: Int, t: Int, var value: V):
    var p = unsafe_alloc[V](1)
    p.unsafe_write(value^)
    var c = _deps(ctx)
    c[].add(c[].t_names[t], c[].t_keys[t].copy(), Int(p))


def _store_failed_at(ctx: Int, t: Int):
    var c = _deps(ctx)
    c[].add(c[].t_names[t], c[].t_keys[t].copy(), 0)


def _function_at(ctx: Int, t: Int) -> Bool:
    return _deps(ctx)[].t_function[t]


def _fail(ctx: Int, message: String):
    var c = _deps(ctx)
    c[].failed = True
    c[].message = message


def _destroy[T: AnyType](addr: Int):
    """Destroy the T at `addr` and free its memory."""
    var p = Pointer[T, MutUntrackedOrigin](unsafe_from_address=addr)
    comptime if conforms_to(T, Deinitable):
        p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[T].single()))


def _walk[T: AnyType](req: Request, res: Response, ctx: Int):
    """T's dependencies, depth-first in field order, none of them waiting."""
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime if conforms_to(types[i], _Depending):
            _node[types[i]](req, res, ctx)


@no_inline
def _node[FT: _Depending](req: Request, res: Response, ctx: Int):
    """A dependency that doesn't wait, unless it has run already: a
    `Dependency`'s `resolve(req)`, a scheme's `authenticate(req)`; or for
    one with inputs, its own dependencies, then its fields, then (if
    they're all valid) its value."""
    comptime D = FT.Dep
    if _enter[FT](req, ctx):
        var o = _override_of[FT](ctx)
        if o >= 0:
            # Its replacement, resolved without waiting (`_mode` sends one
            # that waits to `_walk_async`).
            var t = _push_target[FT](ctx)
            _ov(_deps(ctx)[].overrides, o).resolve(req, res, ctx, t)
            _pop_target(ctx)
        else:
            comptime if conforms_to(D, Dependency):
                try:
                    _store[FT](ctx, rebind_var[FT.Value](D.resolve(req)))
                    _register[FT](req, ctx, 0)
                except e:
                    _fail(ctx, String(e))
            elif conforms_to(D, SecurityScheme):
                try:
                    _store[FT](ctx, rebind_var[FT.Value](D.authenticate(req)))
                except e:
                    _fail(ctx, String(e))
            elif conforms_to(D, Inputs) or conforms_to(D, Resolver):
                _walk[D](req, res, ctx)
                _ = _fill_node[FT](req, res, ctx)
            else:
                comptime assert False, "mojo_http.api: an async dependency, walked synchronously"
    _leave(ctx)


@no_inline
def _fill_node[FT: _Depending](req: Request, res: Response, ctx: Int) -> Int:
    var t = _push_target[FT](ctx)
    var slot = _fill_node_d[FT.Dep](req, res, ctx, t)
    _pop_target(ctx)
    return slot


@no_inline
def _fill_node_d[D: _DependencyValue](req: Request, res: Response, ctx: Int, t: Int) -> Int:
    """A dependency with inputs, its own dependencies done: its fields, then
    its value (an `Inputs`' the struct, a `Resolver`'s `resolve()`). For an
    `AsyncResolver`, the filled struct's address, for `_walk_async` to
    resolve; else 0. If an input (or a dependency of its) failed, it
    doesn't resolve, and every later use of it fails too. Its own inputs
    are checked once per request: if they failed under other scopes, it
    fails again here without repeating their errors. Its value goes to
    target `t` (a replacement's, its original's place)."""
    var c = _deps(ctx)
    if c[].failed or c[].halted:
        return 0
    var seen = -1
    for k in range(len(c[].checked)):
        if c[].checked[k] == reflect[D].name():
            seen = k
    if seen >= 0 and not c[].checked_ok[seen]:
        _store_failed_at(ctx, t)
        return 0
    var before = len(c[].errors)
    var slot = unsafe_alloc[D](1)
    var complete: Bool
    try:
        complete = _fill[D](req, res, ctx, Int(slot))
    except e:
        slot.unsafe_free()
        _fail(ctx, String(e))
        return 0
    if seen < 0:
        c[].checked.append(reflect[D].name())
        c[].checked_ok.append(len(c[].errors) == before)
    if not complete or len(c[].errors) > before:
        _drop_filled[D](Int(slot), reflect[D].field_count(), ctx)
        slot.unsafe_free()
        _store_failed_at(ctx, t)
        return 0
    comptime if conforms_to(D, Inputs):
        _store_at[D.Out](ctx, t, rebind_var[D.Out](slot.unsafe_take_pointee()))
        slot.unsafe_free()
        _register_d[D](req, ctx, 0, _function_at(ctx, t))
    elif conforms_to(D, Resolver):
        var resolved = False
        try:
            _store_at[D.Out](ctx, t, rebind_var[D.Out](Pointer[D, ImmUntrackedOrigin](unsafe_from_address=Int(slot))[].resolve()))
            resolved = True
        except e:
            _fail(ctx, String(e))
        comptime if _has_cleanup[D]():
            if resolved:
                _register_d[D](req, ctx, Int(slot), _function_at(ctx, t))  # the filled struct: the cleanup's `self`
                return 0
        _destroy[D](Int(slot))
    else:
        return Int(slot)
    return 0


@always_inline
__async def _walk_async[T: AnyType](req: Request, res: Response, ctx: Int) -> Int:
    """T's dependencies, depth-first in field order, the ones that wait
    awaited. An async one's `resolve` runs as a task of its own, joined
    (Mojo 1.2 can't await a raising function); one with an async dependency
    in its tree is walked here, and the rest by `_node`. The frame holds
    Ints only (the scopes are on the `_Deps`' stack: no String is kept
    across a wait)."""
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, _Depending):
            comptime D = FT.Dep
            var mode = _mode[FT](ctx)
            if mode == 1:
                # Overridden: its replacement, in a task of its own (Mojo
                # 1.2 can't call an async function through a pointer).
                if _enter[FT](req, ctx):
                    var t = _push_target[FT](ctx)
                    var h = _ov(_deps(ctx)[].overrides, _override_of[FT](ctx)).spawn(req, res, ctx, t)
                    _ = __await h^.join_linked()
                    _pop_target(ctx)
                _leave(ctx)
            else:
                comptime if conforms_to(D, AsyncDependency):
                    if _enter[FT](req, ctx):
                        var d = spawn_raising(D.resolve(req))
                        try:
                            var value = __await d^.join_linked()
                            _store[FT](ctx, rebind_var[FT.Value](value^))
                            _register[FT](req, ctx, 0)
                        except e:
                            _fail(ctx, String(e))
                    _leave(ctx)
                elif _with_inputs[D]():
                    comptime if _async_node[D]():
                        _ = __await _walk_node_async[FT](req, res, ctx)
                    else:
                        if mode == 2:
                            _ = __await _walk_node_async[FT](req, res, ctx)  # an override in its tree waits
                        else:
                            _node[FT](req, res, ctx)
                else:
                    _node[FT](req, res, ctx)
    return 0


@always_inline
__async def _walk_node_async[FT: _Depending](req: Request, res: Response, ctx: Int) -> Int:
    """A dependency with inputs whose tree waits: its own dependencies
    awaited (`_walk_async`), then its fields, then its value (an
    `AsyncResolver`'s `resolve` in a task of its own, joined)."""
    comptime D = FT.Dep
    if _enter[FT](req, ctx):
        _ = __await _walk_async[D](req, res, ctx)
        var slot = _fill_node[FT](req, res, ctx)
        comptime if conforms_to(D, AsyncResolver):
            if slot != 0:
                var d = spawn_raising(Pointer[D, ImmUntrackedOrigin](unsafe_from_address=slot)[].resolve())
                try:
                    var value = __await d^.join_linked()
                    _store[FT](ctx, rebind_var[FT.Value](value^))
                    _keep_node[FT](req, ctx, slot)
                except e:
                    _fail(ctx, String(e))
                    _destroy[D](slot)
    _leave(ctx)
    return 0


def _filled[FT: _Depending](ctx: Int) -> Bool:
    """Whether a `Depends` field got its value (its dependency resolved)."""
    var k = _find[FT](ctx)
    return k >= 0 and _deps(ctx)[].ok[k]


def _drop_filled[T: AnyType](base: Int, upto: Int, ctx: Int):
    """Destroy the first `upto` fields of the T at `base`, but for a
    `Depends` whose dependency didn't resolve (never filled)."""
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        if i < upto:
            comptime if conforms_to(types[i], _Depending):
                if _filled[types[i]](ctx):
                    drop[types[i]](base + reflect[T].field_offset[index=i]())
            else:
                drop[types[i]](base + reflect[T].field_offset[index=i]())


def _free_deps[T: AnyType](ctx: Int):
    """The values of the dependencies in T's tree: they're copied to their
    fields by now."""
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, _Depending):
            var c = _deps(ctx)
            var k = _find[FT](ctx)
            if k >= 0 and c[].values[k] != 0:
                if not c[].retained[k]:
                    _destroy[FT.Value](c[].values[k])
                c[].values[k] = 0
            var o = _override_of[FT](ctx)
            if o >= 0:
                c[].scopes.append(_child_scopes[FT](ctx))
                _ov(c[].overrides, o).free_tree(ctx)  # its replacement's tree
                _leave(ctx)
            else:
                comptime if _with_inputs[FT.Dep]():
                    c[].scopes.append(_child_scopes[FT](ctx))
                    _free_deps[FT.Dep](ctx)
                    _leave(ctx)


# ----------------------------------------------------------------- cleanup
#
# A dependency with cleanup (`Cleanup`, `AsyncCleanup`) that resolves keeps
# its value, and a resolver its filled struct, in the request's `_Cleanups`
# record (found by the request's "*cleanups" parameter), in order. The
# record holds the worker (`app_work_begin`) from its first hook on.
# - Function scope: once the handler is done (and its response built),
#   before the response is committed, in reverse order (`_function_phase`
#   for synchronous routes; `_serve_async`'s loop, which awaits the async
#   ones, for the others).
# - Request scope: once the handler has handed the record over AND the
#   server has called `on_response` (whichever comes second starts it),
#   in reverse order: inline when every hook is synchronous, else in a task
#   the server supervises (`_request_phase`), each async hook with a fresh
#   `cleanup_context`, all of them under one phase deadline.

comptime _CleanupRun = def(Int, Int, Int) thin -> String
"""A synchronous cleanup: (its `self`, its value, the `Ending`) -> its
error, or ""."""
comptime _CleanupSpawn = def(Int, Int, Int, Context, Int) thin -> JoinHandle[Int]
"""An async cleanup, spawned as a task of its own: (its `self`, its value,
the `Ending`, its context, where its error goes)."""
comptime _Free = def(Int) thin -> None


def _has_cleanup[D: AnyType]() -> Bool:
    return conforms_to(D, Cleanup) or conforms_to(D, AsyncCleanup)


@fieldwise_init
struct _Hook(Copyable, Movable):
    var function_scope: Bool
    var is_async: Bool
    var node: Int
    """The cleanup's `self`: a resolver's filled struct, or the value."""
    var value: Int
    var run: _CleanupRun
    var spawn: _CleanupSpawn
    var free_node: _Free
    var free_value: _Free
    var done: Bool


struct _Cleanups(Movable):
    var hooks: List[_Hook]
    var ending: Ending
    var worker: Int
    """The worker, held while the record lives (`app_work_begin`), or 0."""
    var timeout_ms: Int
    """The request phase's bound (the Api's `cleanup_timeout_ms`; 0: none)."""
    var handed_over: Bool
    """The handler is done (its function phase too)."""
    var responded: Bool
    """The server has called `on_response`."""
    var deadline: Int
    """The request phase's deadline (monotonic ns), once it starts; 0: none."""
    var context: Context
    """The running async hook's cleanup context."""
    var request: Context
    """The request's own: a function-scope async hook's."""
    var error: String
    """The running async hook's error, or "" (written by its task)."""
    var early: Bool
    """The request phase runs before the response: the request is failing,
    and its error response, not yet sent, may be replaced (FastAPI's
    order)."""
    var replacement: String
    """An early request phase's last cleanup error, to replace the response
    with, or ""."""
    var abort: Bool
    """An early phase's cleanup raised after the phase's deadline: no
    response replaces the error; the attempt is abandoned (board Q6)."""

    def __init__(out self, timeout_ms: Int, request: Context):
        self.hooks = List[_Hook]()
        self.ending = Ending.success()
        self.worker = 0
        self.timeout_ms = timeout_ms
        self.handed_over = False
        self.responded = False
        self.deadline = 0
        self.context = request
        self.request = request
        self.error = String()
        self.early = False
        self.replacement = String()
        self.abort = False


comptime _CleanupsPtr = Pointer[_Cleanups, MutUntrackedOrigin]


def _record(addr: Int) -> _CleanupsPtr:
    return _CleanupsPtr(unsafe_from_address=addr)


def _cleanups(req: Request, create: Bool) -> Int:
    """The request's record, or 0 (made, when `create`)."""
    var p = req.param("*cleanups")
    if p.byte_length() == 1:
        return Int(p.unsafe_ptr())
    if not create:
        return 0
    var t = req.param("*cleanup_ms")
    var timeout = Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=Int(t.unsafe_ptr()))[] if t.byte_length() == 1 else 10000
    var mem = unsafe_alloc[_Cleanups](1)
    mem.unsafe_write(_Cleanups(timeout, req.context()))
    var addr = Int(mem)
    _record(addr)[].worker = app_work_begin(req)
    # The request phase runs once the response is written, not as soon as
    # a pipelined successor's is coalesced with it.
    request_ends_after_write(req)
    req.add_param("*cleanups", span(addr, 1))
    return addr


def _no_free(addr: Int):
    pass


def _run_cleanup[D: _DependencyValue](node: Int, value: Int, ending: Int) -> String:
    comptime if conforms_to(D, Cleanup):
        try:
            Pointer[D, ImmUntrackedOrigin](unsafe_from_address=node)[].cleanup(
                Pointer[D.Out, ImmUntrackedOrigin](unsafe_from_address=value)[],
                Pointer[Ending, ImmUntrackedOrigin](unsafe_from_address=ending)[],
            )
        except e:
            return String(e)
    return String()


def _spawn_cleanup[D: _DependencyValue](node: Int, value: Int, ending: Int, context: Context, error: Int) -> JoinHandle[Int]:
    return spawn(_cleanup_task[D](node, value, ending, context, error))


__async def _cleanup_task[D: _DependencyValue](node: Int, value: Int, ending: Int, context: Context, error: Int) -> Int:
    """An async cleanup: its `cleanup` as a task of its own (Mojo 1.2 can't
    await a raising function), joined linked (a cancellation of this task
    reaches it); its error, if any, to `error`."""
    comptime if conforms_to(D, AsyncCleanup):
        var t = spawn_raising(
            Pointer[D, ImmUntrackedOrigin](unsafe_from_address=node)[].cleanup(
                Pointer[D.Out, ImmUntrackedOrigin](unsafe_from_address=value)[],
                Pointer[Ending, ImmUntrackedOrigin](unsafe_from_address=ending)[],
                CleanupContext(context),
            )
        )
        try:
            __await t^.join_linked()
        except e:
            _put_error(error, String(e))
    return 0


@no_inline
def _put_error(addr: Int, var message: String):
    Pointer[String, MutUntrackedOrigin](unsafe_from_address=addr)[] = message^


@no_inline
def _register[FT: _Depending](req: Request, ctx: Int, node: Int):
    _register_d[FT.Dep](req, ctx, node, FT.lifetime == "function")


def _register_d[D: _DependencyValue](req: Request, ctx: Int, node: Int, function_scope: Bool):
    """The dependency just stored resolved: if it has a cleanup, keep its
    value (and `node`, a resolver's filled struct, when not 0) for it."""
    comptime if _has_cleanup[D]():
        comptime assert not (conforms_to(D, Cleanup) and conforms_to(D, AsyncCleanup)), "mojo_http.api: a dependency has one kind of cleanup, Cleanup or AsyncCleanup"
        var c = _deps(ctx)
        var k = len(c[].values) - 1
        c[].retained[k] = True
        var value = c[].values[k]
        var rec = _cleanups(req, True)
        var free_node: _Free = _no_free
        if node != 0:
            free_node = _destroy[D]
        _record(rec)[].hooks.append(
            _Hook(
                function_scope,
                conforms_to(D, AsyncCleanup),
                node if node != 0 else value,
                value,
                _run_cleanup[D],
                _spawn_cleanup[D],
                free_node,
                _destroy[D.Out],
                False,
            )
        )


@no_inline
def _keep_node[FT: _Depending](req: Request, ctx: Int, slot: Int):
    _keep_node_d[FT.Dep](req, ctx, slot, FT.lifetime == "function")


@no_inline
def _keep_node_d[D: _DependencyValue](req: Request, ctx: Int, slot: Int, function_scope: Bool):
    """An async resolver resolved: its filled struct is its cleanup's `self`
    if it has one, else freed."""
    comptime if _has_cleanup[D]():
        _register_d[D](req, ctx, slot, function_scope)
    else:
        _destroy[D](slot)


def _exception_parts(message: String, mut status: Int, mut detail: String, mut fields: List[String]) -> Bool:
    """An HTTPException's status, fields and detail from its error text."""
    if not message.startswith(_MARK):
        return False
    var rest = String(message[byte = _MARK.byte_length() :])
    var sp = rest.find(" ")
    var code = parse_int(rest[byte = 0 : max(sp, 0)])
    var sp2 = rest.find(" ", sp + 1) if sp > 0 else -1
    var count = parse_int(rest[byte = sp + 1 : max(sp2, sp + 1)]) if sp2 > 0 else Optional[Int](None)
    if not code or not count or code.value() < 200 or code.value() > 999:
        return False
    var at = sp2 + 1
    fields.clear()
    for _ in range(2 * count.value()):
        var colon = rest.find(":", at)
        var n = parse_int(rest[byte = at : max(colon, at)]) if colon > at else Optional[Int](None)
        if not n or colon + 1 + n.value() > rest.byte_length():
            return False
        fields.append(String(rest[byte = colon + 1 : colon + 1 + n.value()]))
        at = colon + 1 + n.value()
    status = code.value()
    detail = String(rest[byte = at :])
    return True


def _described(message: String) -> String:
    """An error as a report shows it: an HTTPException's status and detail,
    or the error's text."""
    var status = 0
    var detail = String()
    var fields = List[String]()
    if _exception_parts(message, status, detail, fields):
        return String("HTTPException(", status, ", ", quote(detail), ")")
    return message


def _ending_of(message: String, cancelled: Bool, committed: Bool) -> Ending:
    """The ending an error makes: an HTTPException's status and detail, or
    status 0 and the error's text."""
    if cancelled:
        return Ending(True, True, 0, String("cancelled"), committed)
    var status = 0
    var detail = String()
    var fields = List[String]()
    if _exception_parts(message, status, detail, fields):
        return Ending(True, False, status, detail^, committed)
    return Ending(True, False, 0, message, committed)


def _note(req: Request, var ending: Ending):
    """The request's outcome so far, for its cleanups (if it has any)."""
    var rec = _cleanups(req, False)
    if rec != 0:
        _record(rec)[].ending = ending^


def _next_hook(rec: Int, function_scope: Bool) -> Int:
    """The next cleanup to run (the latest registered still to run), or -1."""
    var r = _record(rec)
    var i = len(r[].hooks) - 1
    while i >= 0:
        if not r[].hooks[i].done and r[].hooks[i].function_scope == function_scope:
            return i
        i -= 1
    return -1


def _hook_async(rec: Int, i: Int) -> Bool:
    return _record(rec)[].hooks[i].is_async


def _hook_done(rec: Int, i: Int):
    """A cleanup ran: its value (and node) go."""
    var r = _record(rec)
    ref h = r[].hooks[i]
    h.done = True
    if h.node != h.value:
        h.free_node(h.node)
    h.free_value(h.value)


def _cleanup_failed_early(req: Request, res: Response, rec: Int, error: String):
    """A function-scope cleanup raised: while nothing is committed (and the
    request isn't cancelled), its error replaces the response; the ending
    changes either way."""
    var r = _record(rec)
    var committed = res.committed()
    var cancelled = req.context().cancelled()
    if not committed and not cancelled:
        res.reset()
        _send_error(res, error, "a dependency's cleanup")
    else:
        print("mojo_http.api: a dependency's cleanup raised: ", _described(error), sep="", file=stderr)
    r[].ending = _ending_of(error, cancelled, committed)


def _cleanup_failed_late(rec: Int, error: String):
    """A request-scope cleanup raised. Before a failing request's response
    (an early phase), its error is the one to send; after the response,
    it's reported. The later cleanups see it in their ending either way."""
    var r = _record(rec)
    if r[].early:
        if _phase_over(rec):
            # Past the phase's deadline (or a shutdown's grace): nothing may
            # replace the pending response; the attempt is abandoned.
            print("mojo_http.api: a dependency's cleanup raised after its phase's deadline: ", _described(error), sep="", file=stderr)
            r[].abort = True
        else:
            r[].replacement = error.copy()
        r[].ending = _ending_of(error, False, False)
        return
    print("mojo_http.api: a dependency's cleanup raised after the response: ", _described(error), sep="", file=stderr)
    r[].ending = _ending_of(error, False, r[].ending.committed)


@no_inline
def _run_function_hook(req: Request, res: Response, rec: Int, i: Int):
    """A synchronous cleanup before the response: a function-scope one, or
    a failing request's request-scope one."""
    var r = _record(rec)
    r[].ending.committed = res.committed()
    ref h = r[].hooks[i]
    var error = h.run(h.node, h.value, Int(Pointer(to=r[].ending)))
    _hook_done(rec, i)
    if error.byte_length() > 0:
        _cleanup_failed_early(req, res, rec, error)


@no_inline
def _start_function_hook(res: Response, rec: Int, i: Int) -> JoinHandle[Int]:
    """A function-scope async cleanup, spawned: its context is the
    request's own (cancelled with it)."""
    var r = _record(rec)
    r[].ending.committed = res.committed()
    r[].error = String()
    ref h = r[].hooks[i]
    return h.spawn(h.node, h.value, Int(Pointer(to=r[].ending)), r[].request, Int(Pointer(to=r[].error)))


@no_inline
def _function_hook_done(req: Request, res: Response, rec: Int, i: Int):
    _hook_done(rec, i)
    var error = _record(rec)[].error.copy()
    if error.byte_length() > 0:
        _cleanup_failed_early(req, res, rec, error)


@no_inline
def _function_phase(req: Request, res: Response):
    """A synchronous route's function-scope cleanups, then, if the request
    is failing, its request-scope ones (it has no async one: a route with
    one is served async), then the record handed over."""
    var rec = _cleanups(req, False)
    if rec == 0:
        return
    var i = _next_hook(rec, True)
    while i >= 0:
        _run_function_hook(req, res, rec, i)
        i = _next_hook(rec, True)
    _early_request_hooks(req, res, rec)
    _hand_over(rec)


def _failing(rec: Int) -> Bool:
    """The request failed (not cancelled): an error response is ready, not
    sent. Its request-scope cleanups then run before it, and may replace
    it: FastAPI's order, where an error passes through every dependency's
    exit before its handler answers (handoff 62)."""
    var r = _record(rec)
    return r[].ending.failed and not r[].ending.cancelled


def _early_async(rec: Int) -> Bool:
    """A failing request has an async request-scope cleanup still to run."""
    if not _failing(rec):
        return False
    var r = _record(rec)
    for k in range(len(r[].hooks)):
        if not r[].hooks[k].done and not r[].hooks[k].function_scope and r[].hooks[k].is_async:
            return True
    return False


@no_inline
def _early_request_hooks(req: Request, res: Response, rec: Int):
    """A failing request's synchronous request-scope cleanups, before its
    response (none of them async: `_early_async` said so)."""
    if not _failing(rec):
        return
    var i = _next_hook(rec, False)
    while i >= 0:
        _run_function_hook(req, res, rec, i)
        i = _next_hook(rec, False)


@no_inline
def _early_phase_start(rec: Int) -> JoinHandle[Int]:
    """A failing request's request-scope cleanups, async ones among them, as
    the request phase's supervised task, run before the response: joined
    unlinked, so the client leaving doesn't cancel them (their contexts are
    their own, as after the response)."""
    _record(rec)[].early = True
    return spawn(_request_phase(rec))


def _phase_over(rec: Int) -> Bool:
    """The request phase's deadline has passed, or its task was cancelled
    (a shutdown's grace period ended)."""
    var r = _record(rec)
    return (r[].deadline != 0 and current_executor()[].now() >= r[].deadline) or cancel_requested()


@no_inline
def _early_phase_done(req: Request, res: Response, rec: Int) -> Bool:
    """The early phase is over: its last error, if any, replaces the
    response; or, if one raised past the phase's deadline, the response is
    abandoned (True)."""
    var r = _record(rec)
    r[].early = False
    if r[].abort:
        res.abort()
        return True
    if r[].replacement.byte_length() > 0:
        var error = r[].replacement.copy()
        r[].replacement = String()
        _cleanup_failed_early(req, res, rec, error)
    return False


@no_inline
def _hand_over(rec: Int):
    """The handler is done: the request phase starts if the server is done
    with the request too, else at `on_response`."""
    var r = _record(rec)
    r[].handed_over = True
    if r[].responded:
        _start_request_phase(rec)


@no_inline
def _responded(rec: Int, info: ResponseInfo):
    """The server is done with the request (`Api.on_response`)."""
    var r = _record(rec)
    r[].responded = True
    r[].ending.committed = info.status != 0
    if not info.complete and not r[].ending.failed:
        # The response didn't get out whole: the client left, or the
        # connection failed or was cancelled.
        r[].ending = Ending(True, True, 0, String("cancelled"), info.status != 0)
    if r[].handed_over:
        _start_request_phase(rec)


@no_inline
def _start_request_phase(rec: Int):
    """Request-scope cleanups: inline when none waits, else in a supervised
    task."""
    var r = _record(rec)
    var any_async = False
    for k in range(len(r[].hooks)):
        if not r[].hooks[k].done and not r[].hooks[k].function_scope and r[].hooks[k].is_async:
            any_async = True
    if not any_async or r[].worker == 0:
        var i = _next_hook(rec, False)
        while i >= 0:
            if _hook_async(rec, i):
                # No worker to supervise it: never expected (a record is made
                # while its request is live), so reported, not run.
                _cleanup_failed_late(rec, String("an async cleanup had no worker to run on"))
                _hook_done(rec, i)
            else:
                _run_request_hook(rec, i)
            i = _next_hook(rec, False)
        _free_cleanups(rec)
        return
    spawn(_request_phase(rec)).detach()


@no_inline
def _run_request_hook(rec: Int, i: Int):
    var r = _record(rec)
    ref h = r[].hooks[i]
    var error = h.run(h.node, h.value, Int(Pointer(to=r[].ending)))
    _hook_done(rec, i)
    if error.byte_length() > 0:
        _cleanup_failed_late(rec, error)


@no_inline
def _phase_begin(rec: Int):
    """The request phase's task starts: supervised, its deadline fixed now
    (shortened by a shutdown's grace deadline)."""
    var r = _record(rec)
    var live = app_work_track(r[].worker)
    var now = current_executor()[].now()
    r[].deadline = now + r[].timeout_ms * 1_000_000 if r[].timeout_ms > 0 else 0
    var grace = worker_drain_deadline(r[].worker)
    if grace > 0 and (r[].deadline == 0 or grace < r[].deadline):
        r[].deadline = grace
    if not live:
        r[].deadline = 1  # the grace period has ended: every wait is cancelled


@no_inline
def _start_request_hook(rec: Int, i: Int) -> JoinHandle[Int]:
    """A request-scope async cleanup, spawned with a fresh cleanup context
    under the phase deadline (expired already once the phase is cancelled)."""
    var r = _record(rec)
    var deadline = r[].deadline
    if cancel_requested():
        deadline = 1
    r[].context = cleanup_context(r[].worker, deadline)
    r[].error = String()
    ref h = r[].hooks[i]
    return h.spawn(h.node, h.value, Int(Pointer(to=r[].ending)), r[].context, Int(Pointer(to=r[].error)))


@no_inline
def _request_hook_done(rec: Int, i: Int):
    var r = _record(rec)
    close_cleanup_context(r[].worker, r[].context)
    _hook_done(rec, i)
    var error = r[].error.copy()
    if error.byte_length() > 0:
        _cleanup_failed_late(rec, error)


__async def _request_phase(rec: Int) -> Int:
    """The request-scope cleanups, in reverse order, the async ones awaited
    (a cancellation of this task reaches theirs). Ints only across waits."""
    _phase_begin(rec)
    var i = _next_hook(rec, False)
    while i >= 0:
        if _hook_async(rec, i):
            var h = _start_request_hook(rec, i)
            _ = __await h^.join_linked()
            _request_hook_done(rec, i)
        else:
            _run_request_hook(rec, i)
        i = _next_hook(rec, False)
    _phase_end(rec)
    return 0


@no_inline
def _phase_end(rec: Int):
    """After the response, the record goes. Before it (an early phase), the
    request still has it: only this task's supervision ends."""
    var r = _record(rec)
    if r[].early:
        app_work_untrack(r[].worker)
    else:
        _free_cleanups(rec)


@no_inline
def _free_cleanups(rec: Int):
    """Every cleanup has run: the record goes, and its hold on the worker
    (which may free the worker's context: nothing of it is used after)."""
    var r = _record(rec)
    for k in range(len(r[].hooks)):
        if not r[].hooks[k].done:
            _hook_done(rec, k)
    var worker = r[].worker
    _destroy[_Cleanups](rec)
    if worker != 0:
        app_work_end(worker)


def _async_cleanup[T: AnyType]() -> Bool:
    """Whether an async cleanup is in T's dependency tree. Its route is then
    served async: a function-scope one is awaited before the response, and
    so is a request-scope one when the request fails."""
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime if conforms_to(types[i], _Depending):
            comptime FT = types[i]
            comptime if conforms_to(FT.Dep, AsyncCleanup):
                return True
            comptime if _with_inputs[FT.Dep]():
                comptime if _async_cleanup[FT.Dep]():
                    return True
    return False


def _lifetimes_ok[T: AnyType, under_request: Bool]() -> Bool:
    """No request-scope cleanup depends (through any dependency) on a
    function-scope one: its value would be cleaned up first (handoff 59;
    FastAPI checks direct uses only)."""
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime if conforms_to(types[i], _Depending):
            comptime FT = types[i]
            comptime cleans = _has_cleanup[FT.Dep]()
            comptime if under_request and cleans and FT.lifetime == "function":
                return False
            comptime if _with_inputs[FT.Dep]():
                comptime if not _lifetimes_ok[FT.Dep, under_request or (cleans and FT.lifetime == "request")]():
                    return False
    return True



# ------------------------------------------------------ app and router dependencies
#
# `Api.depends[U]()`, `ApiRouter.depends[U]()` and `Api.include[*Us]`
# (FastAPI's `dependencies=` on the app, a router and an inclusion): uses of
# dependencies (`Depends[T]`, `Security[T, ...]`, the types a route's
# field would declare) whose values are discarded, resolved before a
# route's own, app's first. Each is an `_Extra`, made when it is
# registered: its functions over `_One[U]`, a one-field struct the walks
# take as they take a route, and its document entries. A route keeps the
# list it was added with (the rule of the board's N2: what was registered
# before it), and a request reaches it through its `_Deps` (`extras`).


struct _One[U: _Depending & Copyable & Deinitable]:
    """One dependency use, to be walked as a route's fields are."""

    var d: Self.U


comptime _ExtraWalk = def(Request, Response, Int) thin -> None
comptime _ExtraSpawn = def(Request, Response, Int) thin -> JoinHandle[Int]
comptime _ExtraMaker = def(mut Schemas) thin -> _Extra


struct _Extra(Copyable):
    var name: StaticString
    var walk: _ExtraWalk
    """Resolved without waiting (`_walk`)."""
    var spawn: _ExtraSpawn
    """Resolved in a task of its own (`_walk_async`)."""
    var free: _Free
    var waits: _OvQuery
    """With the overrides, whether it makes a route wait (or has an async
    cleanup, or a form)."""
    var check: _RouteCheck
    var declared_async: Bool
    var has_inputs: Bool
    var param_sources: List[Int]
    var param_keys: List[String]
    var param_jsons: List[String]
    var sec_names: List[String]
    var sec_scopes: List[List[String]]
    var sec_required: List[Bool]
    var sec_entries: List[String]
    var body_embed: Bool
    """A body input of its tree is declared `embed=True`."""
    var body_doc_names: List[String]
    var body_doc_schemas: List[String]
    var body_doc_required: List[Bool]
    var form_files: Bool
    var form_doc_names: List[String]
    var form_doc_schemas: List[String]
    var form_doc_required: List[Bool]
    var has_form: Bool
    var bodies: _OvBodies
    """With the overrides: its tree's body names and embedding."""
    var forms: _OvQuery
    """With the overrides: whether its tree has a form."""

    def __init__(
        out self,
        name: StaticString,
        walk: _ExtraWalk,
        spawn: _ExtraSpawn,
        free: _Free,
        waits: _OvQuery,
        check: _RouteCheck,
        declared_async: Bool,
        has_inputs: Bool,
    ):
        self.name = name
        self.walk = walk
        self.spawn = spawn
        self.free = free
        self.waits = waits
        self.check = check
        self.declared_async = declared_async
        self.has_inputs = has_inputs
        self.param_sources = List[Int]()
        self.param_keys = List[String]()
        self.param_jsons = List[String]()
        self.sec_names = List[String]()
        self.sec_scopes = List[List[String]]()
        self.sec_required = List[Bool]()
        self.sec_entries = List[String]()
        self.body_embed = False
        self.body_doc_names = List[String]()
        self.body_doc_schemas = List[String]()
        self.body_doc_required = List[Bool]()
        self.form_files = False
        self.form_doc_names = List[String]()
        self.form_doc_schemas = List[String]()
        self.form_doc_required = List[Bool]()
        self.has_form = False
        self.bodies = _no_bodies
        self.forms = _no_forms


def _extra_of[U: _Depending & Copyable & Deinitable](mut s: Schemas) -> _Extra:
    """The registered use U, as an `_Extra`, its document entries taken now
    (its schemas join `s`)."""
    comptime T = _One[U]
    var e = _Extra(
        reflect[U.Dep].base_name(),
        _extra_walk[U],
        _extra_spawn[U],
        _free_deps[T],
        _eff_needs_async[T],
        _eff_check_tree[T],
        _async_tree[T]() or _async_cleanup[T](),
        _has_inputs[T](),
    )
    for source in [_PATH, _QUERY, _HEADER, _COOKIE]:
        var keys = List[String]()
        var jsons = List[String]()
        _parameters[T](source, s, keys, jsons)
        for k in range(len(keys)):
            e.param_sources.append(source)
            e.param_keys.append(keys[k].copy())
            e.param_jsons.append(jsons[k].copy())
    var doc = _SecurityDoc()
    _security[T](doc, String())
    e.sec_names = doc.names.copy()
    e.sec_scopes = doc.scopes.copy()
    e.sec_required = doc.required.copy()
    e.sec_entries = doc.entries.copy()
    _body_schemas[T](s, e.body_doc_names, e.body_doc_schemas, e.body_doc_required, e.body_embed)
    _form_fields[T](s, e.form_doc_names, e.form_doc_schemas, e.form_doc_required, e.form_files)
    e.has_form = _has_form[T]()
    e.bodies = _extra_bodies[U]
    e.forms = _eff_has_form_tree[T]
    return e^


def _extra_bodies[U: _Depending & Copyable & Deinitable](reg: Int, names: Int, embed: Int):
    _eff_body_names[_One[U]](reg, Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=names)[], Pointer[Bool, MutUntrackedOrigin](unsafe_from_address=embed)[])


def _no_bodies(reg: Int, names: Int, embed: Int):
    pass


def _no_forms(reg: Int) -> Bool:
    return False


def _extra_walk[U: _Depending & Copyable & Deinitable](req: Request, res: Response, ctx: Int):
    """`_walk`, for one that doesn't wait (a route with one that does is
    served async, which spawns it)."""
    comptime if _async_tree[_One[U]]():
        _fail(ctx, String("mojo_http.api: ", reflect[U.Dep].base_name(), " waits, but was resolved without waiting"))
    else:
        _walk[_One[U]](req, res, ctx)


def _extra_spawn[U: _Depending & Copyable & Deinitable](req: Request, res: Response, ctx: Int) -> JoinHandle[Int]:
    return spawn(_extra_task[U](req, res, ctx))


__async def _extra_task[U: _Depending & Copyable & Deinitable](req: Request, res: Response, ctx: Int) -> Int:
    _ = __await _walk_async[_One[U]](req, res, ctx)
    return 0


comptime _ExtrasPtr = Pointer[List[_Extra], MutUntrackedOrigin]


def _extras_of(req: Request) -> Int:
    """The route's app and router dependencies (a `List[_Extra]`'s
    address), or 0."""
    var rec = _route_rec(req)
    if rec == 0:
        return 0
    var r = _ApiRoutePtr(unsafe_from_address=rec)
    return Int(Pointer(to=r[].extras)) if len(r[].extras) > 0 else 0


@no_inline
def _walk_extras(req: Request, res: Response, ctx: Int):
    """A synchronous route's app and router dependencies, in order."""
    var e = _deps(ctx)[].extras
    if e == 0:
        return
    var l = _ExtrasPtr(unsafe_from_address=e)
    for k in range(len(l[])):
        l[][k].walk(req, res, ctx)


@no_inline
def _next_extra(ctx: Int) -> Int:
    """The next app or router dependency for `_serve_async` to resolve, or
    -1 (the index lives on the `_Deps`: no counter is carried across a
    wait)."""
    var c = _deps(ctx)
    if c[].extras == 0:
        return -1
    var l = _ExtrasPtr(unsafe_from_address=c[].extras)
    if c[].extra_at >= len(l[]):
        return -1
    c[].extra_at += 1
    return c[].extra_at - 1


@no_inline
def _spawn_extra(req: Request, res: Response, ctx: Int, k: Int) -> JoinHandle[Int]:
    return _ExtrasPtr(unsafe_from_address=_deps(ctx)[].extras)[][k].spawn(req, res, ctx)


@no_inline
def _free_extras(ctx: Int):
    var e = _deps(ctx)[].extras
    if e == 0:
        return
    var l = _ExtrasPtr(unsafe_from_address=e)
    for k in range(len(l[])):
        l[][k].free(ctx)


def _free_route_deps[R: AnyType](ctx: Int):
    """A route's dependencies' values: its app and router dependencies',
    then its own."""
    _free_extras(ctx)
    _free_deps[R](ctx)


# --------------------------------------------------------------- overrides
#
# `Api.override[T, U]()`, FastAPI's `app.dependency_overrides[t] = u` (the
# rules of handoffs 59-60): every use of T resolves U instead, looked up
# once per use (U's own dependencies are looked up in turn, but U isn't
# replaced again), and cached under T's name with the effective graph's
# key. U's functions are made when it is registered, as `_Override`s on the
# Api; a request reaches them through its `_Deps` (`overrides`). When the
# Api starts serving, the effective graph is checked (cycles, lifetimes,
# path inputs) and a route that now waits is served async. The document
# describes the declared graph.

comptime _OvResolve = def(Request, Response, Int, Int) thin -> None
"""The replacement, resolved without waiting: (req, res, the `_Deps`, the
target its value goes to)."""
comptime _OvSpawn = def(Request, Response, Int, Int) thin -> JoinHandle[Int]
"""The replacement, resolved in a task of its own."""
comptime _OvQuery = def(Int) thin -> Bool
"""Something of the replacement's effective tree: (the overrides) -> it."""
comptime _OvFree = def(Int) thin -> None
"""The values of the replacement's own dependencies: (the `_Deps`)."""
comptime _OvBodies = def(Int, Int, Int) thin -> None
"""The replacement's tree's body inputs: (the overrides, a `List[String]`
of names, a `Bool`, whether one is declared embedded), added to."""
comptime _OvCheck = def(Int, Int, Bool, StringSpan) thin -> String
"""The replacement's effective tree checked: (the overrides, the stack of
replacements being expanded, under a request-scope cleanup, the route's
path) -> a problem, or ""."""


struct _Override(Copyable):
    var original: StaticString
    var replacement: StaticString
    var resolve: _OvResolve
    var spawn: _OvSpawn
    var waits: _OvQuery
    var async_cleanup: _OvQuery
    var uses_scopes: _OvQuery
    var has_cleanup: Bool
    var free_tree: _OvFree
    var check: _OvCheck
    var bodies: _OvBodies
    var has_form: _OvQuery

    def __init__(
        out self,
        original: StaticString,
        replacement: StaticString,
        resolve: _OvResolve,
        spawn: _OvSpawn,
        waits: _OvQuery,
        async_cleanup: _OvQuery,
        uses_scopes: _OvQuery,
        has_cleanup: Bool,
        free_tree: _OvFree,
        check: _OvCheck,
        bodies: _OvBodies,
        has_form: _OvQuery,
    ):
        self.original = original
        self.replacement = replacement
        self.resolve = resolve
        self.spawn = spawn
        self.waits = waits
        self.async_cleanup = async_cleanup
        self.uses_scopes = uses_scopes
        self.has_cleanup = has_cleanup
        self.free_tree = free_tree
        self.check = check
        self.bodies = bodies
        self.has_form = has_form


comptime _OverridesPtr = Pointer[List[_Override], MutUntrackedOrigin]


def _overrides_of(req: Request) -> Int:
    """The Api's overrides, from the request (`Api.endpoint`), or 0."""
    var p = req.param("*overrides")
    if p.byte_length() == 1:
        return Int(p.unsafe_ptr())
    return 0


def _override_index(reg: Int, name: StaticString) -> Int:
    var l = _OverridesPtr(unsafe_from_address=reg)
    for k in range(len(l[])):
        if l[][k].original == name:
            return k
    return -1


def _ov(reg: Int, k: Int) -> _Override:
    return _OverridesPtr(unsafe_from_address=reg)[][k].copy()


def _override_of[FT: _Depending](ctx: Int) -> Int:
    """The override of field FT's dependency, or -1."""
    var reg = _deps(ctx)[].overrides
    if reg == 0:
        return -1
    return _override_index(reg, reflect[FT.Dep].name())


def _mode[FT: _Depending](ctx: Int) -> Int:
    """How `_walk_async` takes field FT: 1, overridden; 2, as declared, but
    an override in its tree waits; 0, as declared."""
    var reg = _deps(ctx)[].overrides
    if reg == 0:
        return 0
    if _override_index(reg, reflect[FT.Dep].name()) >= 0:
        return 1
    comptime if _with_inputs[FT.Dep]():
        if _eff_waits_tree[FT.Dep](reg):
            return 2
    return 0


# The effective graph's properties: the declared graph's, but where an
# override applies, its replacement's.


def _eff_waits_node[FT: _Depending](reg: Int) -> Bool:
    var o = _override_index(reg, reflect[FT.Dep].name())
    if o >= 0:
        return _ov(reg, o).waits(reg)
    return _eff_waits_d[FT.Dep](reg)


def _eff_waits_d[D: AnyType](reg: Int) -> Bool:
    """Whether resolving D waits."""
    comptime if conforms_to(D, AsyncDependency) or conforms_to(D, AsyncResolver):
        return True
    comptime if _with_inputs[D]():
        return _eff_waits_tree[D](reg)
    return False


def _eff_waits_tree[T: AnyType](reg: Int) -> Bool:
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime if conforms_to(types[i], _Depending):
            if _eff_waits_node[types[i]](reg):
                return True
    return False


def _eff_async_cleanup_node[FT: _Depending](reg: Int) -> Bool:
    var o = _override_index(reg, reflect[FT.Dep].name())
    if o >= 0:
        return _ov(reg, o).async_cleanup(reg)
    return _eff_async_cleanup_d[FT.Dep](reg)


def _eff_async_cleanup_d[D: AnyType](reg: Int) -> Bool:
    """Whether an async cleanup is in D's tree, D's own included."""
    comptime if conforms_to(D, AsyncCleanup):
        return True
    comptime if _with_inputs[D]():
        return _eff_async_cleanup_tree[D](reg)
    return False


def _eff_async_cleanup_tree[T: AnyType](reg: Int) -> Bool:
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime if conforms_to(types[i], _Depending):
            if _eff_async_cleanup_node[types[i]](reg):
                return True
    return False


def _eff_uses_scopes_node[FT: _Depending](reg: Int) -> Bool:
    """`_uses_scopes`, of the effective graph."""
    comptime if FT.scoped:
        return True
    var o = _override_index(reg, reflect[FT.Dep].name())
    if o >= 0:
        return _ov(reg, o).uses_scopes(reg)
    return _eff_uses_scopes_d[FT.Dep](reg)


def _eff_uses_scopes_d[D: AnyType](reg: Int) -> Bool:
    comptime if conforms_to(D, SecurityScheme):
        return True
    comptime if _with_inputs[D]():
        comptime if _has_scopes_field[D]():
            return True
        comptime types = reflect[D].field_types()
        comptime for i in range(reflect[D].field_count()):
            comptime if conforms_to(types[i], _Depending):
                if _eff_uses_scopes_node[types[i]](reg):
                    return True
    return False


def _eff_cleans_node[FT: _Depending](reg: Int) -> Bool:
    var o = _override_index(reg, reflect[FT.Dep].name())
    if o >= 0:
        return _ov(reg, o).has_cleanup
    return _has_cleanup[FT.Dep]()


def _eff_needs_async[R: AnyType](reg: Int) -> Bool:
    """Whether route R, with the overrides, must be served async: its
    dependencies wait, one has an async cleanup, or there is a form (its
    body is streamed)."""
    return _eff_waits_tree[R](reg) or _eff_async_cleanup_tree[R](reg) or _eff_has_form_tree[R](reg)


def _eff_body_names[T: AnyType](reg: Int, mut names: List[String], mut embed: Bool, own: Bool = True, deps: Bool = True):
    """`_body_names`, of the effective graph: an overridden dependency's
    replacement's bodies instead of its own."""
    comptime fields = reflect[T].field_names()
    comptime types = reflect[T].field_types()
    if own:
        comptime for i in range(reflect[T].field_count()):
            comptime if conforms_to(types[i], Input):
                comptime if types[i].source == _BODY:
                    var name = materialize[fields[i]]()
                    if name not in names:
                        names.append(name)
                    comptime if types[i].embedded:
                        embed = True
    if not deps:
        return
    comptime for i in range(reflect[T].field_count()):
        comptime if conforms_to(types[i], _Depending):
            var o = _override_index(reg, reflect[types[i].Dep].name())
            if o >= 0:
                # The heap holds them for the call (envelope rule 8).
                var n = unsafe_alloc[List[String]](1)
                n.unsafe_write(names.copy())
                var e = unsafe_alloc[Bool](1)
                e.unsafe_write(embed)
                _ov(reg, o).bodies(reg, Int(n), Int(e))
                names = n[].copy()
                embed = e[]
                _destroy[List[String]](Int(n))
                _destroy[Bool](Int(e))
            else:
                comptime if _with_inputs[types[i].Dep]():
                    _eff_body_names[types[i].Dep](reg, names, embed)


def _eff_embedded[R: AnyType](reg: Int) -> Bool:
    """Whether route R's body is embedded, with the overrides."""
    var names = List[String]()
    var embed = False
    _eff_body_names[R](reg, names, embed)
    return embed or len(names) > 1


def _embedded_for[R: AnyType](reg: Int) -> Bool:
    return _embedded[R]() if reg == 0 else _eff_embedded[R](reg)


def _eff_has_form_tree[T: AnyType](reg: Int) -> Bool:
    """`_has_form`, of the effective graph."""
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime if conforms_to(types[i], Input):
            comptime if types[i].source == _FILE or types[i].source == _FORM:
                return True
        comptime if conforms_to(types[i], _Depending):
            var o = _override_index(reg, reflect[types[i].Dep].name())
            if o >= 0:
                if _ov(reg, o).has_form(reg):
                    return True
            else:
                comptime if _with_inputs[types[i].Dep]():
                    if _eff_has_form_tree[types[i].Dep](reg):
                        return True
    return False


def _eff_has_body_tree[T: AnyType](reg: Int) -> Bool:
    var names = List[String]()
    var embed = False
    _eff_body_names[T](reg, names, embed)
    return len(names) > 0


def _eff_route_check[R: AnyType](reg: Int, stack: Int, under_request: Bool, path: StringSpan) -> String:
    """`_eff_check_tree` for a route, and, as `add` checks the declared
    graph, no Form or File inputs beside a JSON Body."""
    var err = _eff_check_tree[R](reg, stack, under_request, path)
    if err.byte_length() > 0:
        return err^
    if _eff_has_form_tree[R](reg) and _eff_has_body_tree[R](reg):
        return String("has both Form or File and Body inputs: its form is its body")
    return String()


def _eff_check_tree[T: AnyType](reg: Int, stack: Int, under_request: Bool, path: StringSpan) -> String:
    """T's effective tree: no override cycle (a replacement whose tree
    leads back to it), no request-scope cleanup over a function-scope one,
    no path input missing from the route's path."""
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, _Depending):
            var err = String()
            var o = _override_index(reg, reflect[FT.Dep].name())
            if o >= 0:
                var ov = _ov(reg, o)
                if under_request and ov.has_cleanup and FT.lifetime == "function":
                    return String(ov.replacement, " (overriding ", ov.original, ") has a function-scope cleanup under a request-scope one (cleaned up first)")
                var st = Pointer[List[StaticString], MutUntrackedOrigin](unsafe_from_address=stack)
                for k in range(len(st[])):
                    if st[][k] == ov.replacement:
                        return String("the override of ", ov.original, " leads back to its replacement ", ov.replacement, ": a cycle")
                st[].append(ov.replacement)
                err = ov.check(reg, stack, under_request or (ov.has_cleanup and FT.lifetime == "request"), path)
                _ = st[].pop()
            else:
                comptime cleans = _has_cleanup[FT.Dep]()
                if under_request and cleans and FT.lifetime == "function":
                    return String(reflect[FT.Dep].base_name(), " has a function-scope cleanup under a request-scope one (cleaned up first)")
                comptime if _with_inputs[FT.Dep]():
                    err = _path_inputs_in[FT.Dep](path)
                    if err.byte_length() == 0:
                        err = _eff_check_tree[FT.Dep](reg, stack, under_request or (cleans and FT.lifetime == "request"), path)
            if err.byte_length() > 0:
                return err^
    return String()


def _effective_problem(check: _RouteCheck, reg: Int, path: StringSpan) -> String:
    """A route's effective graph checked (`_eff_check_tree`), with the stack
    of replacements on the heap (the checks append to it through its
    address: a local's could be dropped, envelope rule 8)."""
    var stack = unsafe_alloc[List[StaticString]](1)
    stack.unsafe_write(List[StaticString]())
    var err = check(reg, Int(stack), False, path)
    _destroy[List[StaticString]](Int(stack))
    return err^


def _path_inputs_in[D: AnyType](path: StringSpan) -> String:
    """D's own path inputs that `path` lacks, as a problem, or ""."""
    comptime names = reflect[D].field_names()
    comptime types = reflect[D].field_types()
    comptime for i in range(reflect[D].field_count()):
        comptime if conforms_to(types[i], Input):
            comptime if types[i].source == _PATH:
                var name = materialize[names[i]]()
                if String("{", name, "}") not in path and String("{", name, ":") not in path:
                    return String(reflect[D].base_name(), ".", name, " is a path input, but ", path, " has no {", name, "}")
    return String()


# A replacement's functions (`_Override`), made by `Api.override[T, U]`.


def _ov_resolve[U: _DependencyValue](req: Request, res: Response, ctx: Int, t: Int):
    """`_node`, for U, into target `t`."""
    comptime if conforms_to(U, Dependency):
        try:
            _store_at[U.Out](ctx, t, rebind_var[U.Out](U.resolve(req)))
            _register_d[U](req, ctx, 0, _function_at(ctx, t))
        except e:
            _fail(ctx, String(e))
    elif conforms_to(U, SecurityScheme):
        try:
            _store_at[U.Out](ctx, t, rebind_var[U.Out](U.authenticate(req)))
        except e:
            _fail(ctx, String(e))
    elif conforms_to(U, Inputs) or conforms_to(U, Resolver):
        _walk[U](req, res, ctx)
        _ = _fill_node_d[U](req, res, ctx, t)
    else:
        _fail(ctx, String("mojo_http.api: ", reflect[U].base_name(), " waits, but was resolved without waiting"))


def _ov_spawn[U: _DependencyValue](req: Request, res: Response, ctx: Int, t: Int) -> JoinHandle[Int]:
    return spawn(_ov_task[U](req, res, ctx, t))


__async def _ov_task[U: _DependencyValue](req: Request, res: Response, ctx: Int, t: Int) -> Int:
    """`_walk_async`'s field, for U, into target `t`: a task the walk joins.
    Ints only across waits."""
    comptime if conforms_to(U, AsyncDependency):
        var d = spawn_raising(U.resolve(req))
        try:
            var value = __await d^.join_linked()
            _store_at[U.Out](ctx, t, rebind_var[U.Out](value^))
            _register_d[U](req, ctx, 0, _function_at(ctx, t))
        except e:
            _fail(ctx, String(e))
    elif _with_inputs[U]():
        _ = __await _walk_async[U](req, res, ctx)
        var slot = _fill_node_d[U](req, res, ctx, t)
        comptime if conforms_to(U, AsyncResolver):
            if slot != 0:
                var d = spawn_raising(Pointer[U, ImmUntrackedOrigin](unsafe_from_address=slot)[].resolve())
                try:
                    var value = __await d^.join_linked()
                    _store_at[U.Out](ctx, t, rebind_var[U.Out](value^))
                    _keep_node_d[U](req, ctx, slot, _function_at(ctx, t))
                except e:
                    _fail(ctx, String(e))
                    _destroy[U](slot)
    else:
        _ov_resolve[U](req, res, ctx, t)
    return 0


def _ov_waits[U: _DependencyValue](reg: Int) -> Bool:
    return _eff_waits_d[U](reg)


def _ov_async_cleanup[U: _DependencyValue](reg: Int) -> Bool:
    return _eff_async_cleanup_d[U](reg)


def _ov_uses_scopes[U: _DependencyValue](reg: Int) -> Bool:
    return _eff_uses_scopes_d[U](reg)


def _ov_free[U: _DependencyValue](ctx: Int):
    comptime if _with_inputs[U]():
        _free_deps[U](ctx)


def _ov_bodies[U: _DependencyValue](reg: Int, names: Int, embed: Int):
    comptime if _with_inputs[U]():
        _eff_body_names[U](reg, Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=names)[], Pointer[Bool, MutUntrackedOrigin](unsafe_from_address=embed)[])


def _ov_has_form[U: _DependencyValue](reg: Int) -> Bool:
    comptime if _with_inputs[U]():
        return _eff_has_form_tree[U](reg)
    return False


def _ov_check[U: _DependencyValue](reg: Int, stack: Int, under_request: Bool, path: StringSpan) -> String:
    comptime if _with_inputs[U]():
        var err = _path_inputs_in[U](path)
        if err.byte_length() > 0:
            return err^
        return _eff_check_tree[U](reg, stack, under_request, path)
    return String()


@no_inline
def _prepare_async(req: Request, res: Response, code: Int, spool: Int, embed: Bool, bodied: Bool) -> Int:
    """Before the dependencies: the body's outcome (`code`; 413, 408 or 400
    for one that failed, FastAPI's 400 for a form past its limits). The
    address of a `_Deps`, or 0 when the request is answered already, or the
    client left."""
    if code != 0:
        if code == ERR_FORM:
            res.status(400)
            _send_json(res, String('{"detail":', quote(_spool_at(spool)[].problem), "}"))
        elif code != ERR_CANCELLED and code != ERR_CLOSED:
            res.status(413 if code == ERR_TOO_LARGE else (408 if code == ERR_TIMED_OUT else 400))
        return 0
    var ctx = unsafe_alloc[_Deps](1)
    ctx.unsafe_write(_Deps(spool, _overrides_of(req), embed, _extras_of(req)))
    if bodied:
        _check_json_body(req, Int(ctx))
    return Int(ctx)


@no_inline
def _conclude[R: _RouteMetadata](req: Request, res: Response, ctx: Int) -> Int:
    """After the dependencies: R built from the request, its address for
    `handle`; or once the request is answered (a dependency's error, or the
    422), 0; or ERR_CANCELLED when the client left."""
    var c = _deps(ctx)
    if c[].halted and not req.context().cancelled():
        _free_route_deps[R](ctx)
        res.status(422)
        var detail = detail_json(c[].errors)
        _note(req, Ending(True, False, 422, detail.copy(), False))
        _send_json(res, detail)
        return 0
    if c[].failed or req.context().cancelled():
        _free_route_deps[R](ctx)
        if req.context().cancelled():
            _note(req, Ending(True, True, 0, String("cancelled"), False))
            return ERR_CANCELLED
        _note(req, _ending_of(c[].message, False, False))
        _send_error(res, c[].message, reflect[R].base_name())
        return 0
    var slot = unsafe_alloc[R](1)
    var complete: Bool
    try:
        complete = _fill[R](req, res, ctx, Int(slot))
    except e:
        _free_route_deps[R](ctx)
        slot.unsafe_free()
        _note(req, _ending_of(String(e), False, False))
        _send_error(res, String(e), reflect[R].base_name())
        return 0
    if not complete or len(c[].errors) > 0:
        _drop_filled[R](Int(slot), reflect[R].field_count(), ctx)
        _free_route_deps[R](ctx)
        slot.unsafe_free()
        res.status(422)
        var detail = detail_json(c[].errors)
        _note(req, Ending(True, False, 422, detail.copy(), False))
        _send_json(res, detail)
        return 0
    _free_route_deps[R](ctx)
    res.status(R.status)
    return Int(slot)


@no_inline
def _conclude_async[R: _RouteMetadata](req: Request, res: Response, ctx: Int, code: Int) -> Int:
    """`_conclude`, then the `_Deps` freed."""
    if ctx == 0:
        return code if code == ERR_CANCELLED or code == ERR_CLOSED else 0
    var addr = _conclude[R](req, res, ctx)
    _destroy[_Deps](ctx)
    return addr


@no_inline
def _handle_now[R: _RouteMetadata](req: Request, res: Response, addr: Int) -> Int:
    """A Route's `handle`, after its async dependencies."""
    comptime if conforms_to(R, Route):
        try:
            var out = Pointer[R, ImmUntrackedOrigin](unsafe_from_address=addr)[].handle()
            return _finish_async[R](req, res, addr, out^)
        except e:
            return _fail_async[R](req, res, addr, String(e))
    else:
        return 0
@no_inline
def _free_route[R: _RouteMetadata](addr: Int):
    var p = Pointer[R, MutUntrackedOrigin](unsafe_from_address=addr)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[R].single()))


@no_inline
def _finish_async[R: _RouteMetadata](req: Request, res: Response, addr: Int, var out: R.Out) -> Int:
    """An async handler's result, as JSON (nothing once the client left)."""
    _free_route[R](addr)
    if req.context().cancelled():
        _ = out^
        _note(req, Ending(True, True, 0, String("cancelled"), False))
        return ERR_CANCELLED
    comptime if R.status == 204 or R.status == 304:
        _ = out^
    else:
        var body = String(capacity_bytes=256)
        encode(out, body)
        _send_json(res, body)
    return 0


@no_inline
def _fail_async[R: _RouteMetadata](req: Request, res: Response, addr: Int, message: String) -> Int:
    """An async handler raised: its HTTPException, or a 500."""
    _free_route[R](addr)
    if req.context().cancelled():
        _note(req, Ending(True, True, 0, String("cancelled"), False))
        return ERR_CANCELLED
    _note(req, _ending_of(message, False, False))
    _send_error(res, message, reflect[R].base_name())
    return 0


# ------------------------------------------------------- filling a route


def _text(raw: StringSpan) -> String:
    """Request bytes as a String; invalid UTF-8 becomes U+FFFD, as Python's
    decoding with errors="replace" does."""
    var p = Int(raw.unsafe_ptr())
    var n = raw.byte_length()
    var ok = True
    for b in raw.as_bytes():
        if b >= 0x80:
            ok = False
            break
    if ok:
        return String(raw)
    try:
        return String(StringSlice(from_utf8=raw.as_bytes()))
    except:
        pass
    var out = String()
    var i = 0
    while i < n:
        var c = Int(raw.as_bytes()[i])
        var need = 0
        var lo = 0x80
        var hi = 0xBF
        if c < 0x80:
            out += chr(c)
            i += 1
            continue
        elif c >= 0xC2 and c <= 0xDF:
            need = 1
        elif c >= 0xE0 and c <= 0xEF:
            need = 2
            lo = 0xA0 if c == 0xE0 else 0x80
            hi = 0x9F if c == 0xED else 0xBF
        elif c >= 0xF0 and c <= 0xF4:
            need = 3
            lo = 0x90 if c == 0xF0 else 0x80
            hi = 0x8F if c == 0xF4 else 0xBF
        # The continuation bytes that fit, in order: all of them make a
        # character; else the lead and those few are one U+FFFD (the
        # "maximal subpart", as Python and WHATWG replace).
        var fit = 0
        while fit < need and i + 1 + fit < n:
            var d = Int(raw.as_bytes()[i + 1 + fit])
            var a = lo if fit == 0 else 0x80
            var z = hi if fit == 0 else 0xBF
            if d < a or d > z:
                break
            fit += 1
        if need > 0 and fit == need:
            out += span(p + i, need + 1)
        else:
            out += "�"
        i += 1 + fit
    return out^


def _hexval(c: Int) -> Int:
    if c >= 0x30 and c <= 0x39:
        return c - 0x30
    if c >= 0x61 and c <= 0x66:
        return c - 0x61 + 10
    if c >= 0x41 and c <= 0x46:
        return c - 0x41 + 10
    return -1


def unquote(s: StringSpan, plus: Bool) -> String:
    """Percent-decode (and `+` as a space, for a query); a malformed escape
    stays as it is."""
    var b = s.as_bytes()
    var n = len(b)
    var plain = True
    for i in range(n):
        if b[i] == 0x25 or (plus and b[i] == 0x2B):
            plain = False
            break
    if plain:
        return _text(s)
    var out = List[UInt8](capacity=n)
    var i = 0
    while i < n:
        var c = Int(b[i])
        if c == 0x25 and i + 2 < n:
            var h = _hexval(Int(b[i + 1]))
            var l = _hexval(Int(b[i + 2]))
            if h >= 0 and l >= 0:
                out.append(UInt8(h * 16 + l))
                i += 3
                continue
        out.append(UInt8(0x20) if plus and c == 0x2B else UInt8(c))
        i += 1
    var decoded = _text(span(Int(out.unsafe_ptr()), len(out)))
    _ = len(out)  # `out` must outlive the view of it
    return decoded^


struct _Query(Movable):
    """The query string's parameters, decoded."""

    var keys: List[String]
    var values: List[String]

    def __init__(out self, q: StringSpan):
        self.keys = List[String]()
        self.values = List[String]()
        var b = q.as_bytes()
        var p = Int(q.unsafe_ptr())
        var n = len(b)
        var i = 0
        while i <= n:
            var j = i
            while j < n and b[j] != 0x26:
                j += 1
            if j > i:
                var eq = i
                while eq < j and b[eq] != 0x3D:
                    eq += 1
                self.keys.append(unquote(span(p + i, eq - i), True))
                if eq < j:
                    self.values.append(unquote(span(p + eq + 1, j - eq - 1), True))
                else:
                    self.values.append(String())
            i = j + 1


def _latin1(b: Span[UInt8, _]) -> String:
    """Bytes as Latin-1 text, as Starlette decodes a request field."""
    var ascii = True
    for x in b:
        if x >= 0x80:
            ascii = False
            break
    if ascii:
        return String(span(Int(b.unsafe_ptr()), len(b)))
    var out = String()
    for x in b:
        out += chr(Int(x))
    return out^


def _unquote_cookie(v: String) -> String:
    """Python's `http.cookies._unquote`: a value in double quotes loses them,
    with `\\x` for x and `\\ooo` (octal) for that byte."""
    var b = v.as_bytes()
    var n = len(b)
    if n < 2 or b[0] != 0x22 or b[n - 1] != 0x22:
        return v
    var out = String()
    var i = 1
    while i < n - 1:
        if b[i] == 0x5C and i + 1 < n - 1:
            if i + 3 < n - 1 and b[i + 1] >= 0x30 and b[i + 1] <= 0x33 and b[i + 2] >= 0x30 and b[i + 2] <= 0x37 and b[i + 3] >= 0x30 and b[i + 3] <= 0x37:
                out += chr((Int(b[i + 1]) - 0x30) * 64 + (Int(b[i + 2]) - 0x30) * 8 + Int(b[i + 3]) - 0x30)
                i += 4
                continue
            i += 1  # the escaped character itself
        var start = i
        i += 1
        while i < n - 1 and (Int(b[i]) & 0xC0) == 0x80:
            i += 1  # the rest of a UTF-8 character
        out += span(Int(b.unsafe_ptr()) + start, i - start)
    return out^


def _cookies(req: Request) -> _Query:
    """The request's cookies, as Starlette's `cookie_parser` reads its (first)
    Cookie field: `;`-separated, a part without `=` a value with no name."""
    var out = _Query("")
    if not req.has_header("cookie"):
        return out^
    var text = _latin1(req.header_bytes("cookie"))
    for chunk in text.split(";"):
        var c = String(chunk)
        var eq = c.find("=")
        var key = String(c[byte=:eq].strip()) if eq >= 0 else String()
        var val = String(c[byte = eq + 1 :].strip()) if eq >= 0 else String(c.strip())
        if key.byte_length() > 0 or val.byte_length() > 0:
            out.keys.append(key^)
            out.values.append(_unquote_cookie(val))
    return out^


@fieldwise_init
struct _Part(Copyable):
    """One part of a form, in order: a text field (`text`), or a file of
    `n` bytes, the spool's `_Stored` number `start`."""

    var name: String
    var file: Bool
    var text: String
    var filename: String
    var content_type: Optional[String]
    var start: Int
    var n: Int


struct _FormData(Movable):
    """A request's form: its text fields (for `Form`), and every part in
    order (for `File`). An urlencoded body has text parts only; a body that
    is neither has none."""

    var fields: _Query
    var parts: List[_Part]
    var spool: Int
    """A streamed form's `_Spool` (a file part's `start` is then the index
    of its `_Stored`), or 0: the parts are in the request body."""

    def __init__(out self):
        self.fields = _Query("")
        self.parts = List[_Part]()
        self.spool = 0


def _form(req: Request, spool: Int = 0) -> _FormData:
    """The request's form: an urlencoded body, or a multipart one, from the
    body or as `spool` streamed it."""
    if spool != 0:
        ref sp = _spool_at(spool)[]
        var out = _FormData()
        out.spool = spool
        out.parts = sp.parts.copy()
        for k in range(len(sp.parts)):
            if not sp.parts[k].file:
                out.fields.keys.append(sp.parts[k].name.copy())
                out.fields.values.append(sp.parts[k].text.copy())
        return out^
    var b = req.body_bytes()
    return _form_bytes(String(req.header("content-type")), Int(b.unsafe_ptr()), len(b))


def _form_bytes(content_type: String, p: Int, n: Int) -> _FormData:
    """The urlencoded form in the `n` body bytes at `p`, of that
    Content-Type; none otherwise."""
    var ct = content_type.lower()
    var out = _FormData()
    if ct.startswith("application/x-www-form-urlencoded"):
        out.fields = _Query(span(p, n))
        for k in range(len(out.fields.keys)):
            out.parts.append(_Part(out.fields.keys[k].copy(), False, out.fields.values[k].copy(), String(), None, 0, 0))
        return out^
    return out^  # a multipart body is streamed into a `_Spool`


# ----------------------------------------------------------- multipart forms
#
# A route with Form or File inputs reads a multipart body as it arrives
# (`read`), into a `_Spool`, by the grammar of python-multipart (Starlette's
# parser), so that a body FastAPI refuses (400, "Invalid multipart data.")
# is refused here too:
# - the body starts with the delimiter (after a CR or LF, the parser skips
#   to the first `-`), and the delimiter line ends with CRLF; `--` instead
#   ends the form, and what follows is ignored;
# - a part's headers are a token, a colon, spaces, a value and CRLF each, at
#   most 8 of at most 4224 bytes; a blank line ends them;
# - a part's data runs to CRLF and the delimiter, then CRLF (the next part)
#   or `--` (the end); anything else after the delimiter is data;
# - a body that ends early drops its unfinished part.
# Starlette's rules on top: each part has a Content-Disposition `name` (400
# if not), and one with a `filename` is a file. Text parts are kept in
# memory, up to 1 MiB; file parts too, up to _SPOOL_SIZE, then in a
# temporary file, as Starlette's SpooledTemporaryFile. At most 1000 files
# and 1000 fields; the body is bounded by `Api.max_upload`.

comptime _SPOOL_SIZE = 1024 * 1024
comptime _MAX_PART = 1024 * 1024
comptime _MAX_FILES = 1000
comptime _MAX_FIELDS = 1000
comptime _MAX_HEADERS = 8
comptime _MAX_HEADER_SIZE = 4096 + 128
comptime ERR_FORM = -4000
"""`_Spool`: a form FastAPI refuses (answered 400, in Starlette's words)."""
comptime _INVALID = "Invalid multipart data."

comptime _S_START = 0  # nothing yet
comptime _S_SKIP = 1  # after a leading CR or LF: to the first "-"
comptime _S_FIRST = 2  # the first delimiter
comptime _S_HEAD = 3
comptime _S_BODY = 4
comptime _S_DONE = 5


struct _Stored(Movable):
    """A file part's content: `data` in memory, or the file at `path`."""

    var size: Int
    var data: List[UInt8]
    var path: String

    def __init__(out self):
        self.size = 0
        self.data = List[UInt8]()
        self.path = String()


struct _Spool(Movable):
    """A multipart body, parsed as it arrives."""

    var delim: List[UInt8]
    """`--` and the boundary."""
    var state: Int
    var buf: List[UInt8]
    """Bytes kept for the next chunk: a line or a delimiter not yet whole."""
    var parts: List[_Part]
    var files: List[_Stored]
    var head_names: List[String]
    """The current part's headers, lowercase, and their values."""
    var head_values: List[List[UInt8]]
    var name: String
    var file: Bool
    var filename: String
    var content_type: Optional[String]
    var text: List[UInt8]
    var current: _Stored
    var total: Int
    var limit: Int
    var file_count: Int
    var fields: Int
    var error: Int
    var problem: String
    """Starlette's words for why the form is refused (FastAPI's 400)."""

    def __init__(out self, boundary: Span[UInt8, _], limit: Int):
        self.delim = List[UInt8]("--".as_bytes())
        for b in boundary:
            self.delim.append(b)
        self.state = _S_START
        self.buf = List[UInt8]()
        self.parts = List[_Part]()
        self.files = List[_Stored]()
        self.head_names = List[String]()
        self.head_values = List[List[UInt8]]()
        self.name = String()
        self.file = False
        self.filename = String()
        self.content_type = None
        self.text = List[UInt8]()
        self.current = _Stored()
        self.total = 0
        self.limit = limit
        self.file_count = 0
        self.fields = 0
        self.error = 0
        self.problem = String()

    def fail(mut self, problem: StringSpan):
        if self.error == 0:
            self.error = ERR_FORM
            self.problem = String(problem)


def _spool_at(addr: Int) -> Pointer[_Spool, MutUntrackedOrigin]:
    return Pointer[_Spool, MutUntrackedOrigin](unsafe_from_address=addr)


def _find_in(b: List[UInt8], at: Int, needle: Span[UInt8, _], crlf: Bool) -> Int:
    """Where `needle` (after a CRLF, if `crlf`) starts in `b`, from `at`;
    -1 if not."""
    var m = len(needle) + (2 if crlf else 0)
    var n = len(b)
    var i = at
    while i + m <= n:
        var k = 0
        if crlf:
            if b[i] != 0x0D or b[i + 1] != 0x0A:
                i += 1
                continue
            k = 2
        var same = True
        for j in range(len(needle)):
            if b[i + k + j] != needle[j]:
                same = False
                break
        if same:
            return i
        i += 1
    return -1


# ------------------------------------------- header parameters (Starlette's)


def _space(c: UInt8) -> Bool:
    return c == 0x20 or (c >= 0x09 and c <= 0x0D) or (c >= 0x1C and c <= 0x1F)


def _strip(b: Span[UInt8, _], left: Bool, right: Bool) -> List[UInt8]:
    var i = 0
    var j = len(b)
    while left and i < j and _space(b[i]):
        i += 1
    while right and j > i and _space(b[j - 1]):
        j -= 1
    return List[UInt8](b[i:j])


def _index(b: Span[UInt8, _], c: UInt8, start: Int, end: Int) -> Int:
    var i = start
    while i < end:
        if b[i] == c:
            return i
        i += 1
    return -1


def _quotes(b: Span[UInt8, _], start: Int, end: Int) -> Int:
    """Python's `s.count('"', start, end) - s.count('\\"', start, end)`, with
    its slice rules (a negative index counts from the end)."""
    var n = len(b)
    var lo = start + n if start < 0 else start
    var hi = end + n if end < 0 else end
    lo = max(0, min(lo, n))
    hi = max(0, min(hi, n))
    var count = 0
    for i in range(lo, hi):
        if b[i] == 0x22:
            count += 1
        if b[i] == 0x5C and i + 1 < hi and b[i + 1] == 0x22:
            count -= 1
    return count


def _segments(value: Span[UInt8, _]) -> List[List[UInt8]]:
    """A header value split at `;` but not inside quotes, `key=value` keys
    lowercased (python-multipart's `_parseparam`, vendored from the email
    package, including its scan for the closing quote)."""
    var s = List[UInt8](";".as_bytes())
    for c in value:
        s.append(c)
    var n = len(s)
    var out = List[List[UInt8]]()
    var start = 0
    while start < n and s[start] == 0x3B:
        start += 1
        var end = _index(s, 0x3B, start, n)
        var ind = start
        var diff = 0
        while end > 0:
            diff += _quotes(s, ind, end)
            if diff % 2 == 0:
                break
            var next = _index(s, 0x3B, end + 1, n) if end + 1 <= n else -1
            end = ind
            ind = next
        if end < 0:
            end = n
        var eq = _index(s, 0x3D, start, end)
        var f: List[UInt8]
        if eq == -1:
            f = List[UInt8](Span(s)[start:end])
        else:
            f = _strip(Span(s)[start:eq], False, True)
            for k in range(len(f)):
                if f[k] >= 0x41 and f[k] <= 0x5A:
                    f[k] += 32
            f.append(0x3D)
            for c in _strip(Span(s)[eq + 1 : end], True, False):
                f.append(c)
        out.append(_strip(Span(f), True, True))
        start = end
    return out^


def _option(value: Span[UInt8, _], key: StringSpan) -> Optional[List[UInt8]]:
    """A parameter of a header value (`name="..."`), as python-multipart's
    `parse_options_header` reads it: quotes removed and `\\` escapes undone,
    `key*=` forms ignored, the last of a repeated key; a filename sent as a
    Windows path cut to its last part. None if absent."""
    var found = Optional[List[UInt8]](None)
    if _index(value, 0x3B, 0, len(value)) < 0:
        return found^
    var segs = _segments(value)
    for k in range(1, len(segs)):
        ref seg = segs[k]
        var eq = _index(seg, 0x3D, 0, len(seg))
        var name = Span(seg)[0 : eq if eq >= 0 else len(seg)]
        if _index(name, 0x2A, 0, len(name)) >= 0 or StringSlice(unsafe_from_utf8=name) != key:
            continue
        var v = List[UInt8](Span(seg)[eq + 1 :]) if eq >= 0 else List[UInt8]()
        if len(v) >= 2 and v[0] == 0x22 and v[len(v) - 1] == 0x22:
            var inner = List[UInt8]()
            var i = 1
            while i < len(v) - 1:  # "\\\\" -> "\\", then '\\"' -> '"'
                if v[i] == 0x5C and i + 1 < len(v) - 1 and v[i + 1] == 0x5C:
                    inner.append(0x5C)
                    i += 2
                    continue
                inner.append(v[i])
                i += 1
            v = List[UInt8]()
            i = 0
            while i < len(inner):
                if inner[i] == 0x5C and i + 1 < len(inner) and inner[i + 1] == 0x22:
                    v.append(0x22)
                    i += 2
                    continue
                v.append(inner[i])
                i += 1
        if key == "filename" and ((len(v) >= 3 and v[1] == 0x3A and v[2] == 0x5C) or (len(v) >= 2 and v[0] == 0x5C and v[1] == 0x5C)):
            var last = 0
            for i in range(len(v)):
                if v[i] == 0x5C:
                    last = i + 1
            v = List[UInt8](Span(v)[last:])
        found = v^
    return found^


# ------------------------------------------------------------- the parser


@no_inline
def _open_spool[R: AnyType](req: Request) -> Int:
    """A `_Spool` for the request's body, if R has Form or File inputs and
    the body is multipart; else 0 (the body is collected, as for any
    route). Without a boundary, the spool refuses it. With overrides, the
    forms of the effective graph."""
    var forms = _has_form[R]()
    var rec = _route_rec(req)
    if rec != 0:
        forms = _ApiRoutePtr(unsafe_from_address=rec)[].forms
    elif not forms:
        var reg = _overrides_of(req)
        forms = reg != 0 and _eff_has_form_tree[R](reg)
    if forms:
        var ct = req.header_bytes("content-type")
        var lower = String(StringSlice(unsafe_from_utf8=ct)).lower() if _utf8(ct) else String()
        if not lower.startswith("multipart/form-data"):
            return 0
        var boundary = _option(ct, "boundary")
        var limit = Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=Int(req.param("*upload").unsafe_ptr()))[]
        var p = unsafe_alloc[_Spool](1)
        p.unsafe_write(_Spool(Span(boundary.value()) if boundary else Span[UInt8, ImmUntrackedOrigin](), limit))
        if not boundary:
            p[].fail("Missing boundary in multipart.")
        return Int(p)
    return 0


def _utf8(b: Span[UInt8, _]) -> Bool:
    try:
        _ = StringSlice(from_utf8=b)
        return True
    except:
        return False


def _has_form[R: AnyType]() -> Bool:
    """Whether R, or a dependency in its tree, has a Form or File input."""
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime if conforms_to(types[i], Input):
            comptime if types[i].source == _FILE or types[i].source == _FORM:
                return True
        comptime if conforms_to(types[i], _Depending):
            comptime if _with_inputs[types[i].Dep]():
                comptime if _has_form[types[i].Dep]():
                    return True
    return False


def _sink(mut sp: _Spool, b: List[UInt8], start: Int, end: Int) raises:
    """Bytes of the current part."""
    var n = end - start
    if n <= 0:
        return
    if not sp.file:
        if len(sp.text) + n > _MAX_PART:
            sp.fail(String("Part exceeded maximum size of ", _MAX_PART // 1024, "KB."))
            return
        for k in range(start, end):
            sp.text.append(b[k])
        return
    sp.current.size += n
    if sp.current.path.byte_length() == 0 and len(sp.current.data) + n <= _SPOOL_SIZE:
        for k in range(start, end):
            sp.current.data.append(b[k])
        return
    if sp.current.path.byte_length() == 0:
        # Past the spool size: to a temporary file, with what it held.
        with NamedTemporaryFile(delete=False, prefix="mojo-http-upload-") as t:
            sp.current.path = t.name.copy()
        with open(sp.current.path, "a") as f:
            f.write_bytes(Span(sp.current.data))
        sp.current.data = List[UInt8]()
    with open(sp.current.path, "a") as f:
        f.write_bytes(Span(b)[start:end])


def _new_part(mut sp: _Spool):
    sp.head_names = List[String]()
    sp.head_values = List[List[UInt8]]()


def _begin_part(mut sp: _Spool):
    """Its headers are in: Starlette's checks, then its data."""
    var disposition = List[UInt8]()
    var content_type = Optional[String](None)
    for k in range(len(sp.head_names)):
        if sp.head_names[k] == "content-disposition":
            disposition = sp.head_values[k].copy()  # (the last one)
        elif sp.head_names[k] == "content-type" and not content_type:
            content_type = _text(StringSlice(unsafe_from_utf8=Span(sp.head_values[k])))  # (the first)
    var name = _option(disposition, "name")
    if not name:
        sp.fail('The Content-Disposition header field "name" must be provided.')
        return
    sp.name = _text(StringSlice(unsafe_from_utf8=Span(name.value())))
    var filename = _option(disposition, "filename")
    sp.file = Bool(filename)
    if sp.file:
        sp.file_count += 1
        if sp.file_count > _MAX_FILES:
            sp.fail(String("Too many files. Maximum number of files is ", _MAX_FILES, "."))
            return
        sp.filename = _text(StringSlice(unsafe_from_utf8=Span(filename.value())))
    else:
        sp.fields += 1
        if sp.fields > _MAX_FIELDS:
            sp.fail(String("Too many fields. Maximum number of fields is ", _MAX_FIELDS, "."))
            return
        sp.filename = String()
    sp.content_type = content_type^
    sp.text = List[UInt8]()
    sp.current = _Stored()


def _end_part(mut sp: _Spool):
    """The current part is complete (its delimiter arrived)."""
    if sp.file:
        sp.parts.append(_Part(sp.name.copy(), True, String(), sp.filename.copy(), sp.content_type.copy(), len(sp.files), sp.current.size))
        var done = _Stored()
        swap(done, sp.current)
        sp.files.append(done^)
    else:
        sp.parts.append(_Part(sp.name.copy(), False, _text(StringSlice(unsafe_from_utf8=Span(sp.text))), String(), None, 0, 0))


def _drop_stored(mut st: _Stored):
    if st.path.byte_length() > 0:
        try:
            remove(st.path)
        except:
            pass
    st = _Stored()


def _token(c: UInt8) -> Bool:
    """RFC 7230's tchar."""
    if (c >= 0x30 and c <= 0x39) or (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A):
        return True
    return c == 0x21 or (c >= 0x23 and c <= 0x27) or c == 0x2A or c == 0x2B or c == 0x2D or c == 0x2E or c == 0x5E or c == 0x5F or c == 0x60 or c == 0x7C or c == 0x7E


def _header_line(mut sp: _Spool, b: List[UInt8], i: Int) -> Int:
    """A header line at `i`: where the next one starts, or -1 to wait for
    more bytes (or an error)."""
    if len(sp.head_names) + 1 > _MAX_HEADERS:
        sp.fail(_INVALID)
        return -1
    var j = i
    while j < len(b) and b[j] != 0x3A:
        if not _token(b[j]):
            sp.fail(_INVALID)
            return -1
        j += 1
    if j == len(b):
        if j - i > _MAX_HEADER_SIZE:
            sp.fail(_INVALID)
        return -1
    if j == i:
        sp.fail(_INVALID)  # a 0-length header name
        return -1
    var size = j - i + 1
    var v = j + 1
    while v < len(b) and b[v] == 0x20:
        size += 1
        v += 1
    if size > _MAX_HEADER_SIZE:
        sp.fail(_INVALID)
        return -1
    if v == len(b):
        return -1
    var cr = _index(b, 0x0D, v, len(b))
    var last = cr if cr >= 0 else len(b)
    if size + (last - v) > _MAX_HEADER_SIZE:
        sp.fail(_INVALID)
        return -1
    if cr < 0 or cr + 1 >= len(b):
        return -1
    if b[cr + 1] != 0x0A:
        sp.fail(_INVALID)
        return -1
    var name = String(StringSlice(unsafe_from_utf8=Span(b)[i:j])).lower()
    sp.head_names.append(name^)
    sp.head_values.append(List[UInt8](Span(b)[v:cr]))
    return cr + 2


def _feed(mut sp: _Spool, chunk: Span[UInt8, _]) raises:
    """The next bytes of the body."""
    for c in chunk:
        sp.buf.append(c)
    var b = sp.buf^
    sp.buf = List[UInt8]()
    var i = 0
    var dl = len(sp.delim)
    while sp.error == 0:
        if sp.state == _S_START:
            if i >= len(b):
                break
            sp.state = _S_SKIP if b[i] == 0x0D or b[i] == 0x0A else _S_FIRST
        elif sp.state == _S_SKIP:
            var dash = _index(b, 0x2D, i, len(b))
            if dash < 0:
                i = len(b)
                break
            i = dash
            sp.state = _S_FIRST
        elif sp.state == _S_FIRST:
            var have = len(b) - i
            for k in range(min(have, dl)):
                if b[i + k] != sp.delim[k]:
                    sp.fail(_INVALID)
                    break
            if sp.error != 0:
                break
            if have <= dl:
                break
            var c1 = b[i + dl]
            if c1 != 0x0D and c1 != 0x2D:
                sp.fail(_INVALID)
                break
            if have < dl + 2:
                break
            var c2 = b[i + dl + 1]
            if c1 == 0x0D and c2 == 0x0A:
                i += dl + 2
                _new_part(sp)
                sp.state = _S_HEAD
            elif c1 == 0x2D and c2 == 0x2D:
                sp.state = _S_DONE
            else:
                sp.fail(_INVALID)
        elif sp.state == _S_HEAD:
            if i >= len(b):
                break
            if b[i] == 0x0D:
                if len(b) - i < 2:
                    break
                if b[i + 1] != 0x0A:
                    sp.fail(_INVALID)
                    break
                i += 2
                _begin_part(sp)
                sp.state = _S_BODY
                continue
            var next = _header_line(sp, b, i)
            if next < 0:
                break
            i = next
        elif sp.state == _S_BODY:
            var at = i
            var stop = -1
            var wait = False
            var last = False
            while True:
                var j = _find_in(b, at, Span(sp.delim), True)
                if j < 0:
                    break
                var after = j + 2 + dl
                if after + 2 > len(b):
                    stop = j
                    wait = True
                    break
                if b[after] == 0x0D and b[after + 1] == 0x0A:
                    stop = j
                    break
                if b[after] == 0x2D and b[after + 1] == 0x2D:
                    stop = j
                    last = True
                    break
                at = j + 1  # not a delimiter: data
            if stop < 0:
                # Keep what could be the start of a delimiter.
                var keep = max(i, len(b) - (dl + 2) + 1)
                _sink(sp, b, i, keep)
                i = keep
                break
            _sink(sp, b, i, stop)
            i = stop
            if sp.error != 0 or wait:
                break
            _end_part(sp)
            if last:
                sp.state = _S_DONE
            else:
                i = stop + 2 + dl + 2
                _new_part(sp)
                sp.state = _S_HEAD
        else:
            i = len(b)
            break
    if sp.error == 0:
        for k in range(i, len(b)):
            sp.buf.append(b[k])


def _spool_end(mut sp: _Spool):
    """The body is over: an unfinished part is dropped, as python-multipart
    leaves it."""
    if sp.state == _S_BODY:
        _drop_stored(sp.current)
    sp.buf = List[UInt8]()


@no_inline
def _spool_step(spool: Int, req: Request, n: Int) -> Int:
    """After a read of `n`: 1 to read on, else the body's outcome (0, or
    ERR_TOO_LARGE past `Api.max_upload`, ERR_FORM past a part's limits, or
    the read's error). Without a spool, `n` is `read_body`'s outcome."""
    if spool == 0:
        return n
    if n < 0:
        return n
    ref sp = _spool_at(spool)[]
    if sp.error != 0:
        return sp.error  # (no boundary)
    if n == 0:
        _spool_end(sp)
        return sp.error
    sp.total += n
    if sp.total > sp.limit:
        return ERR_TOO_LARGE
    try:
        _feed(sp, req.chunk_bytes())
    except e:
        print("mojo_http.api: spooling an upload: ", e, sep="", file=stderr)
        sp.fail("There was an error parsing the body")
        return ERR_FORM
    return 1 if sp.error == 0 else sp.error


@no_inline
def _close_spool(spool: Int):
    """The request is over: the spool's temporary files are removed."""
    if spool == 0:
        return
    var p = _spool_at(spool)
    for k in range(len(p[].files)):
        _drop_stored(p[].files[k])
    _drop_stored(p[].current)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_Spool].single()))


@always_inline
__async def _receive(req: Request, spool: Int) -> Int:
    """The body: collected, or streamed into `spool`. One wait loop whose
    exits are inside it (the envelope's rules 6 and 7)."""
    while True:
        var n = __await (req.read() if spool != 0 else req.read_body())
        var step = _spool_step(spool, req, n)
        if step != 1:
            return step


def _upload(req: Request, form: _FormData, part: _Part) -> UploadFile:
    """A file part (only a multipart body, streamed, has them)."""
    ref f = _spool_at(form.spool)[].files[part.start]
    return UploadFile(part.filename.copy(), part.content_type.copy(), f.size, f.data.copy(), f.path)


def _content(req: Request, form: _FormData, part: _Part) raises -> List[UInt8]:
    """A part's bytes: a file's content, or a text field's UTF-8."""
    if not part.file:
        return List[UInt8](part.text.as_bytes())
    return _upload(req, form, part).read()


def _file_error(name: StringSpan, index: Int, part: _Part) -> String:
    """A text part where a file was expected. FastAPI's message names a
    Python class ("received: <class 'str'>") and its ctx is an empty
    exception: neither means anything here, so they aren't copied."""
    return error_json("value_error", _loc("body", name, index), "Value error, Expected UploadFile, received text", quote(part.text))


def _from_files[V: AnyType](req: Request, form: _FormData, name: StringSpan, mut errors: List[String], addr: Int) raises:
    """A File input: its parts named `name`, empty file inputs left out (a
    browser's "no file chosen"), and empty text values too."""
    var mine = List[_Part]()
    for k in range(len(form.parts)):
        ref part = form.parts[k]
        if part.name != name:
            continue
        if part.file and part.filename.byte_length() == 0 and part.n == 0:
            continue
        if not part.file and part.text.byte_length() == 0:
            continue
        mine.append(part.copy())
    comptime K = kind[V]()
    comptime if reflect[V].name() == reflect[UploadFile].name():
        if len(mine) == 0:
            _missing[V](errors, "body", name, addr)  # (initializes it)
            return
        ref last = mine[len(mine) - 1]
        if not last.file:
            errors.append(_file_error(name, -1, last))
            put(addr, UploadFile(String(), None, 0, List[UInt8]()))
            return
        put(addr, _upload(req, form, last))
    elif reflect[V].name() == reflect[List[UInt8]].name():
        if len(mine) == 0:
            _missing[V](errors, "body", name, addr)
            return
        try:
            put(addr, _content(req, form, mine[len(mine) - 1]))
        except e:
            # A spooled file that can't be read back: the server's fault.
            put(addr, List[UInt8]())
            raise e^
    elif K == K_LIST and conforms_to(V, Iterable):
        comptime E = V.IteratorType[ImmutAnyOrigin].Element
        comptime assert reflect[E].name() == reflect[UploadFile].name(), "mojo_http.api: a File input is an UploadFile, a List of them, an Optional one, or bytes (List[UInt8]), or an Optional of those"
        if len(mine) == 0:
            _missing[V](errors, "body", name, addr)
            return
        var files = List[UploadFile]()
        for k in range(len(mine)):
            if mine[k].file:
                files.append(_upload(req, form, mine[k]))
            else:
                errors.append(_file_error(name, k, mine[k]))
        put(addr, files^)
    elif K == K_OPTIONAL and conforms_to(V, Iterable):
        comptime E = V.IteratorType[ImmutAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            if len(mine) == 0:
                put(addr, Optional[E](None))
                return
            var slot = unsafe_alloc[E](1)
            _from_files[E](req, form, name, errors, Int(slot))
            put(addr, Optional[E](slot.unsafe_take_pointee()))
            slot.unsafe_free()
    else:
        comptime assert False, "mojo_http.api: a File input is an UploadFile, a List of them, an Optional one, or bytes (List[UInt8]), or an Optional of those"


def _last(fields: _Query, name: StringSpan) -> Optional[String]:
    """The last value of `name` in `fields`, or None."""
    var k = len(fields.keys) - 1
    while k >= 0:
        if fields.keys[k] == name:
            return fields.values[k].copy()
        k -= 1
    return None


def _constrain[FT: Checked, V: AnyType](text: StringSpan, where: StaticString, name: StringSpan, mut errors: List[String]):
    """FT's constraints on the V just read from `text` without an error."""
    comptime K = kind[V]()
    comptime if K == K_OPTIONAL and conforms_to(V, Iterable):
        comptime E = V.IteratorType[ImmutAnyOrigin].Element
        _constrain[FT, E](text, where, name, errors)
    elif K == K_INT or K == K_FLOAT:
        var loc = _loc(where, name, -1)
        comptime float = K == K_FLOAT
        var iv = 0
        _ = int_text(text, iv)
        var v = float_text(text).or_else(0.0) if float else Float64(iv)
        var input = quote(text)
        comptime if FT.above != _LOW:
            if (v <= Float64(FT.above)) if float else (iv <= FT.above):
                errors.append(bound_error("greater_than", "greater than", "gt", FT.above, float, loc, input))
                return
        comptime if FT.at_least != _LOW:
            if (v < Float64(FT.at_least)) if float else (iv < FT.at_least):
                errors.append(bound_error("greater_than_equal", "greater than or equal to", "ge", FT.at_least, float, loc, input))
                return
        comptime if FT.below != _HIGH:
            if (v >= Float64(FT.below)) if float else (iv >= FT.below):
                errors.append(bound_error("less_than", "less than", "lt", FT.below, float, loc, input))
                return
        comptime if FT.at_most != _HIGH:
            if (v > Float64(FT.at_most)) if float else (iv > FT.at_most):
                errors.append(bound_error("less_than_equal", "less than or equal to", "le", FT.at_most, float, loc, input))
                return
    elif K == K_STRING:
        var n = chars(text)
        comptime if FT.shortest >= 0:
            if n < FT.shortest:
                errors.append(length_error(True, FT.shortest, _loc(where, name, -1), quote(text)))
                return
        comptime if FT.longest >= 0:
            if n > FT.longest:
                errors.append(length_error(False, FT.longest, _loc(where, name, -1), quote(text)))
                return
        comptime if FT.matching != NO_PATTERN:
            if not matches[FT.matching](text):
                errors.append(pattern_error(FT.matching, _loc(where, name, -1), quote(text)))


def _input[FT: Checked, V: AnyType](text: Optional[String], where: StaticString, name: StringSpan, mut errors: List[String], addr: Int):
    """An input from its text (None: absent): the default, None or a missing
    error when absent; else read as a V, then checked against FT."""
    if not text:
        comptime if FT.fallback != NO_DEFAULT:
            var ignored = List[String]()  # checked when the route was added
            _from_text[V](FT.fallback, ignored, where, name, -1, addr)
        else:
            _missing[V](errors, where, name, addr)
        return
    var t = text.value().copy()
    var before = len(errors)
    _from_text[V](t, errors, where, name, -1, addr)
    if len(errors) == before:
        _constrain[FT, V](t, where, name, errors)


def _plain(s: StringSpan, plus: Bool) -> Bool:
    """ASCII with nothing to decode: usable as it is."""
    for b in s.as_bytes():
        if b >= 0x80 or b == 0x25 or (plus and b == 0x2B):
            return False
    return True


def _loc(where: StaticString, name: StringSpan, index: Int) -> String:
    """An error's location: `"query","tags",2`."""
    var out = quote(where)
    if name.byte_length() > 0:
        out += ","
        out += quote(name)
    if index >= 0:
        out += ","
        out += String(index)
    return out^


def _missing[T: AnyType](mut errors: List[String], where: StaticString, name: StringSpan, addr: Int):
    """An absent input: None if optional, else an error."""
    comptime if kind[T]() != K_OPTIONAL:
        errors.append(error_json("missing", _loc(where, name, -1), "Field required", "null"))
    zero[T](addr)


def _from_text[T: AnyType](raw: StringSpan, mut errors: List[String], where: StaticString, name: StringSpan, index: Int, addr: Int):
    """A path parameter, query parameter or field value (decoded), as a T."""
    comptime K = kind[T]()
    comptime if K == K_STRING:
        put(addr, String(raw))
    elif K == K_INT:
        var v = 0
        var how = int_text(raw, v)
        if how == INT_SIZE:
            errors.append(error_json("int_parsing_size", _loc(where, name, index), "Unable to parse input string as an integer, exceeded maximum size", quote(raw)))
        elif how != INT_OK:
            errors.append(error_json("int_parsing", _loc(where, name, index), "Input should be a valid integer, unable to parse string as an integer", quote(raw)))
        put(addr, v)
    elif K == K_FLOAT:
        var v = float_text(raw)
        if not v:
            errors.append(error_json("float_parsing", _loc(where, name, index), "Input should be a valid number, unable to parse string as a number", quote(raw)))
        put(addr, v.or_else(0))
    elif K == K_BOOL:
        var v = parse_bool(raw)
        if not v:
            errors.append(error_json("bool_parsing", _loc(where, name, index), "Input should be a valid boolean, unable to interpret input", quote(raw)))
        put(addr, v.or_else(False))
    elif K == K_CHOICE and conforms_to(T, Choice):
        if not is_choice[T](raw):
            errors.append(choice_error[T](_loc(where, name, index), quote(raw)))
        put(addr, T(String(raw)))
    elif K == K_DATE:
        var d = Date(1970, 1, 1)
        var why = Invalid()
        if not date_from_text(raw, d, why):
            errors.append(invalid_error(why, _loc(where, name, index), quote(raw)))
        put(addr, d)
    elif K == K_DATETIME:
        var dt = DateTime(1970, 1, 1)
        var why = Invalid()
        if not datetime_from_text(raw, dt, why):
            errors.append(invalid_error(why, _loc(where, name, index), quote(raw)))
        put(addr, dt)
    elif K == K_UUID:
        var u = UUID(0, 0)
        var why = Invalid()
        if not uuid_from_text(raw, u, why):
            errors.append(invalid_error(why, _loc(where, name, index), quote(raw)))
        put(addr, u)
    elif K == K_INT_CHOICE and conforms_to(T, IntChoice):
        # An integer's text ("2", "02", "2.0"), then one of the values.
        var n = 0
        var how = int_text(raw, n)
        var v = Optional[Int](n) if how == INT_OK else Optional[Int](None)
        if how == INT_SIZE and T.choice_name.byte_length() > 0:
            # An IntEnum's value past 64 bits: Pydantic's int_parsing_size (an
            # integer Literal compares the text, so its error is its own).
            errors.append(error_json("int_parsing_size", _loc(where, name, index), "Unable to parse input string as an integer, exceeded maximum size", quote(raw)))
        elif not v or not is_int_choice[T](v.value()):
            errors.append(int_choice_error[T](_loc(where, name, index), quote(raw)))
        put(addr, T(v.or_else(0)))
    elif K == K_OPTIONAL and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmutAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            var slot = unsafe_alloc[E](1)
            _from_text[E](raw, errors, where, name, index, Int(slot))
            put(addr, Optional[E](slot.unsafe_take_pointee()))
            slot.unsafe_free()
    elif K == K_LIST and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmutAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            var slot = unsafe_alloc[E](1)
            _from_text[E](raw, errors, where, name, 0, Int(slot))
            var lst = List[E]()
            lst.append(slot.unsafe_take_pointee())
            slot.unsafe_free()
            put(addr, lst^)
    else:
        comptime assert False, "mojo_http.api: a path, query or header input is a String, Int, Float64, Bool, Date, DateTime, UUID, an Enum or OneOf, or an Optional or List of one"


def _from_query[T: AnyType](q: _Query, name: StringSpan, mut errors: List[String], addr: Int):
    comptime K = kind[T]()
    var count = 0
    var last = -1
    for k in range(len(q.keys)):
        if q.keys[k] == name:
            count += 1
            last = k
    comptime if K == K_LIST and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmutAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            if count == 0:
                _missing[T](errors, "query", name, addr)
                return
            var lst = List[E](capacity=count)
            var slot = unsafe_alloc[E](1)
            var idx = 0
            for k in range(len(q.keys)):
                if q.keys[k] == name:
                    _from_text[E](q.values[k], errors, "query", name, idx, Int(slot))
                    lst.append(slot.unsafe_take_pointee())
                    idx += 1
            slot.unsafe_free()
            put(addr, lst^)
    elif K == K_OPTIONAL and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmutAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            if count == 0:
                put(addr, Optional[E](None))
                return
            var slot = unsafe_alloc[E](1)
            _from_query[E](q, name, errors, Int(slot))
            put(addr, Optional[E](slot.unsafe_take_pointee()))
            slot.unsafe_free()
    else:
        if count == 0:
            _missing[T](errors, "query", name, addr)
        else:
            _from_text[T](q.values[last], errors, "query", name, -1, addr)


def _from_body[T: AnyType](req: Request, mut errors: List[String], addr: Int):
    _body_bytes[T](req.body_bytes(), errors, addr)


def _body_bytes[T: AnyType](whole: Span[UInt8, _], mut errors: List[String], addr: Int):
    """A JSON body's T, its errors located under "body". A UTF-8 byte order
    mark first is skipped, as Python's json does (RFC 8259 lets a parser)."""
    var b = whole
    if len(b) >= 3 and b[0] == 0xEF and b[1] == 0xBB and b[2] == 0xBF:
        b = whole[3:]
    if len(whole) == 0:
        _missing[T](errors, "body", "", addr)
        return
    try:
        _ = StringSlice(from_utf8=b)
    except:
        var r = JsonReader("", "body")
        r.fail("Invalid UTF-8")
        errors.append(r.invalid())
        zero[T](addr)
        return
    var r = JsonReader(span(Int(b.unsafe_ptr()), len(b)), "body")
    decode[T](r, addr)
    r.finish()
    if r.fatal:
        errors.append(r.invalid())
    else:
        for k in range(len(r.errors)):
            errors.append(r.errors[k].copy())


struct _BodyPlan(Movable):
    var embed: Bool
    """The body is an object with a member per body input."""

    def __init__(out self, embed: Bool):
        self.embed = embed


def _body_plan[R: AnyType]() -> _BodyPlan:
    var names = List[String]()
    var embed = False
    _body_names[R](names, embed)
    return _BodyPlan(embed or len(names) > 1)


def _body_names[T: AnyType](mut names: List[String], mut embed: Bool, own: Bool = True, deps: Bool = True):
    """T's body inputs, then its dependencies', depth-first, each name once
    (FastAPI's order: the route's own first). `own` and `deps` choose the
    parts (a route's app and router dependencies go between them)."""
    comptime fields = reflect[T].field_names()
    comptime types = reflect[T].field_types()
    if own:
        comptime for i in range(reflect[T].field_count()):
            comptime if conforms_to(types[i], Input):
                comptime if types[i].source == _BODY:
                    var name = materialize[fields[i]]()
                    if name not in names:
                        names.append(name)
                    comptime if types[i].embedded:
                        embed = True
    if deps:
        comptime for i in range(reflect[T].field_count()):
            comptime if conforms_to(types[i], _Depending):
                comptime if _with_inputs[types[i].Dep]():
                    _body_names[types[i].Dep](names, embed)


def _embedded[R: AnyType]() -> Bool:
    """Whether route R's body is embedded: worked out once per process."""
    comptime G = _Global[get_static_string["mojo_http.api.body:", reflect[R].name()](), _body_plan[R]]
    try:
        return G.get_or_create_ptr()[].embed
    except:
        return False


def _plan_embed[R: AnyType](req: Request) -> Bool:
    var rec = _route_rec(req)
    if rec != 0:
        return _ApiRoutePtr(unsafe_from_address=rec)[].embed
    return _embedded_for[R](_overrides_of(req))


def _plan_bodied[R: AnyType](req: Request) -> Bool:
    var rec = _route_rec(req)
    if rec != 0:
        return _ApiRoutePtr(unsafe_from_address=rec)[].bodied
    return _json_bodied[R](_overrides_of(req))


def _json_bodied[R: AnyType](reg: Int) -> Bool:
    """Whether route R's tree, with the overrides, has a JSON body input."""
    comptime if _has_body[R]():
        return True
    return reg != 0 and _eff_has_body_tree[R](reg)


@no_inline
def _check_json_body(req: Request, ctx: Int):
    """A JSON body's syntax, before any dependency resolves, as FastAPI
    parses the body first: malformed (or not UTF-8), its one error is the
    422's, and nothing else is read (`halted`). An empty body is left to
    its inputs (missing, or None)."""
    var whole = req.body_bytes()
    var b = whole
    if len(b) >= 3 and b[0] == 0xEF and b[1] == 0xBB and b[2] == 0xBF:
        b = whole[3:]
    if len(whole) == 0:
        return
    var c = _deps(ctx)
    try:
        _ = StringSlice(from_utf8=b)
    except:
        var r = JsonReader("", "body")
        r.fail("Invalid UTF-8")
        c[].errors.append(r.invalid())
        c[].halted = True
        c[].body_bad = True
        return
    var r = JsonReader(span(Int(b.unsafe_ptr()), len(b)), "body")
    r.skip()
    r.finish()
    if r.fatal:
        c[].errors.append(r.invalid())
        c[].halted = True
        c[].body_bad = True


def _from_member[T: AnyType](req: Request, name: StringSpan, ctx: Int, mut errors: List[String], addr: Int):
    """An embedded body's member `name`, as a T, its errors under "body" and
    the name. A body that isn't an object, or lacks the member, has it
    missing; malformed JSON is reported once per request, by its first body
    input. A repeated key: the last one, as Python's json reads it."""
    var whole = req.body_bytes()
    var b = whole
    if len(b) >= 3 and b[0] == 0xEF and b[1] == 0xBB and b[2] == 0xBF:
        b = whole[3:]
    var c = _deps(ctx)
    if c[].body_bad:
        zero[T](addr)
        return
    try:
        _ = StringSlice(from_utf8=b)
    except:
        var r = JsonReader("", "body")
        r.fail("Invalid UTF-8")
        errors.append(r.invalid())
        c[].body_bad = True
        zero[T](addr)
        return
    var text = span(Int(b.unsafe_ptr()), len(b))
    var at = -1
    if len(b) > 0:
        var r = JsonReader(text, "body")
        at = r.member_at(name)
        if r.fatal:
            errors.append(r.invalid())
            c[].body_bad = True
            zero[T](addr)
            return
    if at < 0:
        _missing[T](errors, "body", name, addr)
        return
    var m = JsonReader(text, "body")
    m.push_key(Int(name.unsafe_ptr()), name.byte_length())
    m.i = at
    decode[T](m, addr)
    for k in range(len(m.errors)):
        errors.append(m.errors[k].copy())


def _json_body[R: AnyType](op_id: StringSpan, mut s: Schemas, extras: List[_Extra]) -> String:
    """The requestBody of a route with JSON body inputs: its own, its app
    and router dependencies', its dependencies' (empty if none has one).
    The one input's schema, or, when embedded, FastAPI's
    `Body_<operation id>` component."""
    var names = List[String]()
    var schemas = List[String]()
    var needed = List[Bool]()
    var embed = False
    _body_schemas[R](s, names, schemas, needed, embed, deps=False)
    for e in extras:
        embed = embed or e.body_embed
        for k in range(len(e.body_doc_names)):
            if e.body_doc_names[k] not in names:
                names.append(e.body_doc_names[k].copy())
                schemas.append(e.body_doc_schemas[k].copy())
                needed.append(e.body_doc_required[k])
    _body_schemas[R](s, names, schemas, needed, embed, own=False)
    if len(names) == 0:
        return String()
    if not embed and len(names) == 1:
        # Alone, titled after its input, as FastAPI does (a model's
        # reference isn't).
        var sch = with_title(schemas[0].copy(), title(names[0]), field=False)
        return String(',"requestBody":{"content":{"application/json":{"schema":', sch, "}}", ',"required":true' if needed[0] else "", "}")
    var props = String()
    var required = String()
    for k in range(len(names)):
        props += String("," if k > 0 else "", quote(names[k]), ":", with_title(schemas[k].copy(), title(names[k])))
        if needed[k]:
            required += String("," if required.byte_length() > 0 else "", quote(names[k]))
    var name = String("Body_", op_id)
    var body = String('{"properties":{', props, '},"type":"object"')
    if required.byte_length() > 0:
        body += String(',"required":[', required, "]")
    body += String(',"title":', quote(name), "}")
    s.add(name, name.copy(), body^)
    # FastAPI writes `required` only when it's true.
    return String(
        ',"requestBody":{"content":{"application/json":{"schema":{"$ref":"#/components/schemas/', name,
        '"}}}', ',"required":true' if required.byte_length() > 0 else "", "}",
    )


def _body_schemas[T: AnyType](
    mut s: Schemas, mut names: List[String], mut schemas: List[String], mut needed: List[Bool], mut embed: Bool,
    own: Bool = True, deps: Bool = True,
):
    """`_body_names`' walk, with each input's schema (untitled) and whether
    it's required (not optional)."""
    comptime fields = reflect[T].field_names()
    comptime types = reflect[T].field_types()
    if own:
        comptime for i in range(reflect[T].field_count()):
            comptime if conforms_to(types[i], Input):
                comptime if types[i].source == _BODY:
                    var name = materialize[fields[i]]()
                    comptime if types[i].embedded:
                        embed = True
                    if name not in names:
                        names.append(name.copy())
                        schemas.append(schema[types[i].Value](s))
                        needed.append(kind[types[i].Value]() != K_OPTIONAL)
    if deps:
        comptime for i in range(reflect[T].field_count()):
            comptime if conforms_to(types[i], _Depending):
                comptime if _with_inputs[types[i].Dep]():
                    _body_schemas[types[i].Dep](s, names, schemas, needed, embed)


def _has_body[T: AnyType]() -> Bool:
    """Whether T, or a dependency in its tree, has a JSON Body input."""
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime if conforms_to(types[i], Input):
            comptime if types[i].source == _BODY:
                return True
        comptime if conforms_to(types[i], _Depending):
            comptime if _with_inputs[types[i].Dep]():
                comptime if _has_body[types[i].Dep]():
                    return True
    return False


def header_name(field: StringSpan) -> String:
    return String(field).replace("_", "-")


def _fill[T: AnyType](req: Request, res: Response, ctx: Int, base: Int) raises -> Bool:
    """Initialize the T at `base` (a route, or a dependency with inputs)
    from the request: each input read and checked, its errors added to the
    request's in FastAPI's order (path, query, header, cookie, then the
    body's, each in field order); each `Depends` a copy of its dependency's
    value. False if a dependency didn't resolve: its field is left
    uninitialized (`_drop_filled`). If a file can't be read, the fields done
    so far are destroyed and the error propagates."""
    comptime names = reflect[T].field_names()
    comptime types = reflect[T].field_types()
    var spool = _deps(ctx)[].spool
    var query = Optional[_Query](None)
    var cookies = Optional[_Query](None)
    var form = Optional[_FormData](None)
    var at_path = List[String]()
    var at_query = List[String]()
    var at_header = List[String]()
    var at_cookie = List[String]()
    var at_body = List[String]()
    var complete = True
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        var a = base + reflect[T].field_offset[index=i]()
        comptime if conforms_to(FT, Input):
            comptime V = FT.Value
            var va = a + reflect[FT].field_offset[index=0]()
            var name = materialize[names[i]]()
            comptime if FT.source == _PATH and conforms_to(FT, Checked):
                var raw = req.param(name)
                var text = String(raw) if _plain(raw, False) else unquote(raw, False)
                _input[FT, V](text, "path", name, at_path, va)
            elif FT.source == _QUERY and conforms_to(FT, Checked):
                if not query:
                    query = _Query(req.query())
                comptime if kind[V]() == K_LIST:
                    _from_query[V](query.value(), name, at_query, va)
                else:
                    _input[FT, V](_last(query.value(), name), "query", name, at_query, va)
            elif FT.source == _HEADER and conforms_to(FT, Checked):
                var h = header_name(name)
                var text = Optional[String](_latin1(req.header_bytes(h))) if req.has_header(h) else Optional[String](None)
                _input[FT, V](text, "header", h, at_header, va)
            elif FT.source == _COOKIE and conforms_to(FT, Checked):
                if not cookies:
                    cookies = _cookies(req)
                _input[FT, V](_last(cookies.value(), name), "cookie", name, at_cookie, va)
            elif FT.source == _FORM and conforms_to(FT, Checked):
                comptime assert kind[V]() != K_LIST, "mojo_http.api: a Form input is a String, Int, Float64, Bool, or an Optional of one"
                if not form:
                    form = _form(req, spool)
                var text = _last(form.value().fields, name)
                if text and text.value().byte_length() == 0:
                    text = None  # an empty form field is absent, as in FastAPI
                _input[FT, V](text, "body", name, at_body, va)
            elif FT.source == _FILE:
                if not form:
                    form = _form(req, spool)
                try:
                    _from_files[V](req, form.value(), name, at_body, va)
                except e:
                    _drop_filled[T](base, i + 1, ctx)
                    raise e^
            elif FT.source == _BODY:
                if _deps(ctx)[].embed:
                    _from_member[V](req, name, ctx, at_body, va)
                else:
                    _from_body[V](req, at_body, va)
            elif FT.source == _DEPENDS and conforms_to(FT, _Depending):
                var c = _deps(ctx)
                var k = _find[FT](ctx)
                if k >= 0 and c[].ok[k]:
                    put(va, Pointer[V, ImmUntrackedOrigin](unsafe_from_address=c[].values[k])[].copy())
                else:
                    complete = False
            elif FT.source == _STATE:
                put(va, Int(req.param("*state").unsafe_ptr()))
        elif reflect[FT].name() == reflect[Request].name():
            put(a, req)
        elif reflect[FT].name() == reflect[Response].name():
            put(a, res)
        elif reflect[FT].name() == reflect[SecurityScopes].name():
            ref top = _deps(ctx)[].scopes[len(_deps(ctx)[].scopes) - 1]
            put(a, SecurityScopes(_split_scopes(top), top.copy()))
        else:
            comptime assert False, "mojo_http.api: a route's or a dependency's fields are inputs (Path, Query, Header, Cookie, Form, File, Body, Depends, Security, State), or the Request, Response or SecurityScopes"
    ref errors = _deps(ctx)[].errors
    for e in at_path:
        errors.append(e.copy())
    for e in at_query:
        errors.append(e.copy())
    for e in at_header:
        errors.append(e.copy())
    for e in at_cookie:
        errors.append(e.copy())
    for e in at_body:
        errors.append(e.copy())
    return complete


# ------------------------------------------------------- the application


def _not_found(req: Request, res: Response):
    res.status(404)
    _send_json(res, '{"detail":"Not Found"}')


def _method_not_allowed(req: Request, res: Response):
    res.status(405)
    res.header("Allow", req.param("*allow"))
    _send_json(res, '{"detail":"Method Not Allowed"}')


def _serve_document(req: Request, res: Response):
    _send_json(res, req.param("*document"))


def _serve_page(req: Request, res: Response):
    res.header("Content-Type", "text/html; charset=utf-8")
    res.text(req.param("*page"))


def router_pattern(path: StringSpan) -> String:
    """A FastAPI path as a `Router` pattern: `{id}` -> `:id`, `{rest:path}`
    -> `*rest` (other converters, `{id:int}`, are left to the input's type)."""
    var out = String()
    var b = path.as_bytes()
    var i = 0
    while i < len(b):
        if b[i] == 0x7B:
            var j = i + 1
            while j < len(b) and b[j] != 0x7D:
                j += 1
            var inner = String(path[byte = i + 1 : j])
            var colon = inner.find(":")
            if colon >= 0:
                var conv = inner[byte = colon + 1 :]
                out += "*" if conv == "path" else ":"
                out += inner[byte = 0:colon]
            else:
                out += ":"
                out += inner
            i = j + 1
        else:
            out += chr(Int(b[i]))
            i += 1
    return out^


def document_path(path: StringSpan) -> String:
    """A FastAPI path as the document lists it: converters removed."""
    var out = String()
    var b = path.as_bytes()
    var skip = False
    for i in range(len(b)):
        if b[i] == 0x3A and not skip:
            var k = i
            while k > 0 and b[k] != 0x7B and b[k] != 0x7D:
                k -= 1
            if b[k] == 0x7B:
                skip = True
                continue
        if b[i] == 0x7D:
            skip = False
        if not skip:
            out += chr(Int(b[i]))
    return out^


def _has_inputs[R: AnyType]() -> Bool:
    """Whether R, or a dependency in its tree, has inputs that can fail
    validation (FastAPI documents a 422 response then)."""
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input):
            comptime if FT.source != _DEPENDS and FT.source != _STATE:
                return True
        comptime if conforms_to(FT, _Depending):
            comptime if _with_inputs[FT.Dep]():
                if _has_inputs[FT.Dep]():
                    return True
    return False


def _required[FT: Input]() -> Bool:
    """Whether an input must be given: not an Optional, and no default."""
    comptime if conforms_to(FT, Checked):
        comptime if FT.fallback != NO_DEFAULT:
            return False
    return kind[FT.Value]() != K_OPTIONAL


def _parameters[R: AnyType](source: Int, mut s: Schemas, mut keys: List[String], mut jsons: List[String], own: Bool = True, deps: Bool = True):
    """The document's parameters of one source (path, query, header or
    cookie): R's own, then its dependencies', depth-first, each once
    (FastAPI's order); `keys` (`where:name`) are those seen so far, and
    `jsons` the parameter objects, in order. `own` and `deps` choose the
    parts (a route's app and router dependencies go between them)."""
    comptime names = reflect[R].field_names()
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input) and conforms_to(FT, Checked):
            comptime if FT.source == _PATH or FT.source == _QUERY or FT.source == _HEADER or FT.source == _COOKIE:
                if own and FT.source == source:
                    var name = materialize[names[i]]()
                    var shown = header_name(name) if source == _HEADER else String(name)
                    var where = "path" if source == _PATH else (
                        "query" if source == _QUERY else ("header" if source == _HEADER else "cookie")
                    )
                    var key = String(where, ":", shown)
                    if key not in keys:
                        keys.append(key^)
                        var required = source == _PATH or _required[FT]()
                        var sch = inject(schema[FT.Value](s), constraint_keys[FT, FT.Value]())
                        sch = with_default(sch, default_json[FT, FT.Value]())
                        jsons.append(String(
                            '{"name":', quote(shown), ',"in":"', where, '","required":',
                            "true" if required else "false",
                            ',"schema":', with_title(sch, title(shown)), "}",
                        ))
    if deps:
        comptime for i in range(reflect[R].field_count()):
            comptime FT = types[i]
            comptime if conforms_to(FT, _Depending):
                comptime if _with_inputs[FT.Dep]():
                    _parameters[FT.Dep](source, s, keys, jsons)


comptime _BINARY = '{"type":"string","contentMediaType":"application/octet-stream"}'


def _file_schema[V: AnyType]() -> String:
    """A File input's schema: binary, a list of it, or an optional one."""
    comptime K = kind[V]()
    comptime if K == K_OPTIONAL and conforms_to(V, Iterable):
        return String('{"anyOf":[', _file_schema[V.IteratorType[ImmutAnyOrigin].Element](), ',{"type":"null"}]}')
    elif K == K_LIST and conforms_to(V, Iterable) and reflect[V].name() != reflect[List[UInt8]].name():
        return String('{"items":', _BINARY, ',"type":"array"}')
    return _BINARY


def _form_body[R: AnyType](op_id: StringSpan, mut s: Schemas, extras: List[_Extra]) -> String:
    """The requestBody of a route with Form or File inputs: its own, its
    app and router dependencies', its dependencies' (empty if none has
    any). FastAPI's `Body_<operation id>` component, urlencoded, or
    multipart when there are files."""
    var names = List[String]()
    var schemas = List[String]()
    var needed = List[Bool]()
    var files = False
    _form_fields[R](s, names, schemas, needed, files, deps=False)
    for e in extras:
        files = files or e.form_files
        for k in range(len(e.form_doc_names)):
            if e.form_doc_names[k] not in names:
                names.append(e.form_doc_names[k].copy())
                schemas.append(e.form_doc_schemas[k].copy())
                needed.append(e.form_doc_required[k])
    _form_fields[R](s, names, schemas, needed, files, own=False)
    if len(names) == 0:
        return String()
    var props = String()
    var required = String()
    for k in range(len(names)):
        props += String("," if k > 0 else "", quote(names[k]), ":", schemas[k])
        if needed[k]:
            required += String("," if required.byte_length() > 0 else "", quote(names[k]))
    var name = String("Body_", op_id)
    var body = String('{"properties":{', props, '},"type":"object"')
    if required.byte_length() > 0:
        body += String(',"required":[', required, "]")
    body += String(',"title":', quote(name), "}")
    s.add(name, name.copy(), body^)
    return String(
        ',"requestBody":{"content":{"', "multipart/form-data" if files else "application/x-www-form-urlencoded",
        '":{"schema":{"$ref":"#/components/schemas/', name, '"}}}',
        ',"required":true' if required.byte_length() > 0 else "", "}",
    )


def _form_fields[R: AnyType](
    mut s: Schemas, mut seen: List[String], mut schemas: List[String], mut needed: List[Bool], mut files: Bool,
    own: Bool = True, deps: Bool = True,
):
    """The form fields of R, then of its dependencies, depth-first, each
    name once: names (`seen`), schemas (titled), and whether required."""
    comptime names = reflect[R].field_names()
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input) and conforms_to(FT, Checked):
            comptime if FT.source == _FORM or FT.source == _FILE:
                var name = materialize[names[i]]()
                if own and name not in seen:
                    seen.append(name)
                    var sch: String
                    comptime if FT.source == _FILE:
                        sch = with_title(_file_schema[FT.Value](), title(name))
                        files = True
                    else:
                        sch = inject(schema[FT.Value](s), constraint_keys[FT, FT.Value]())
                        sch = with_default(sch, default_json[FT, FT.Value]())
                        comptime if FT.schema_format.byte_length() > 0:
                            var open = String(sch[byte = 0 : sch.byte_length() - 1])
                            sch = String(open, ',"format":', quote(FT.schema_format), "}")
                        sch = with_title(sch, title(name))
                    schemas.append(sch^)
                    needed.append(_required[FT]())
    if deps:
        comptime for i in range(reflect[R].field_count()):
            comptime FT = types[i]
            comptime if conforms_to(FT, _Depending):
                comptime if _with_inputs[FT.Dep]():
                    _form_fields[FT.Dep](s, seen, schemas, needed, files)


struct _SecurityDoc(Movable):
    """A route's security schemes, for the document: each scheme's name,
    its scopes (merged, in order), whether it is required, and its
    `securitySchemes` entry."""

    var names: List[String]
    var scopes: List[List[String]]
    var required: List[Bool]
    var entries: List[String]
    var visited: List[String]

    def __init__(out self):
        self.names = List[String]()
        self.scopes = List[List[String]]()
        self.required = List[Bool]()
        self.entries = List[String]()
        self.visited = List[String]()

    def add(mut self, name: String, var scopes: List[String], required: Bool, var entry: String):
        for k in range(len(self.names)):
            if self.names[k] == name:
                for sc in scopes:
                    if sc not in self.scopes[k]:
                        self.scopes[k].append(sc.copy())
                return
        self.names.append(name)
        self.scopes.append(scopes^)
        self.required.append(required)
        self.entries.append(entry^)

    def count(self, required: Bool) -> Int:
        var n = 0
        for r in self.required:
            if r == required:
                n += 1
        return n

    def _requirement(self, k: Int) -> String:
        var out = String(quote(self.names[k]), ":[")
        for j in range(len(self.scopes[k])):
            if j > 0:
                out += ","
            out += quote(self.scopes[k][j])
        return out + "]"

    def json(self, anonymous: Bool) -> String:
        """The operation's `security`: the required schemes ANDed in one
        requirement; each optional one an alternative, beside the required
        ones; `{}` too for a route that takes anonymous callers. Empty
        without schemes."""
        var all = String()
        for k in range(len(self.names)):
            if self.required[k]:
                all += String("," if all.byte_length() > 0 else "", self._requirement(k))
        var out = String()
        if all.byte_length() > 0:
            out = String("{", all, "}")
        for k in range(len(self.names)):
            if not self.required[k]:
                var one = String("{", all, "," if all.byte_length() > 0 else "", self._requirement(k), "}")
                out += String("," if out.byte_length() > 0 else "", one)
        if anonymous and out.byte_length() > 0:
            out += ",{}"
        return out^


def _security[T: AnyType](mut doc: _SecurityDoc, scopes: String):
    """The security schemes in T's tree, depth-first, each dependency (with
    its scopes) once: FastAPI's order."""
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, _Depending):
            comptime D = FT.Dep
            var child = _merge_scopes(scopes, FT.own_scopes()) if FT.scoped else scopes.copy()
            var key = String(reflect[D].name(), "|", _scope_key_static[FT](child))
            if key not in doc.visited:
                doc.visited.append(key^)
                comptime if conforms_to(D, SecurityScheme):
                    doc.add(String(D.security_name), _split_scopes(child), D.security_required, D.scheme_json())
                comptime if _with_inputs[D]():
                    _security[D](doc, child)


def _operation[R: _RouteMetadata](
    method: StringSpan, path: StringSpan, summary: StringSpan, tags: StringSpan, security: StringSpan, mut s: Schemas, extras: List[_Extra]
) -> String:
    """The document's operation object for route R, with its app and router
    dependencies (`extras`)."""
    var name = String(reflect[R].base_name())
    var out = String("{")
    if tags.byte_length() > 0:
        out += '"tags":['
        var parts = String(tags).split(",")
        for k in range(len(parts)):
            if k > 0:
                out += ","
            out += quote(String(parts[k].strip()))
        out += "],"
    out += String('"summary":', quote(String(summary) if summary.byte_length() > 0 else words(name)))
    var op_id = snake(name)
    for b in path.as_bytes():
        var c = Int(b)
        var word = (c >= 0x30 and c <= 0x39) or (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A) or c == 0x5F
        op_id += chr(c) if word else "_"
    op_id += "_"
    op_id += String(method).lower()
    out += String(',"operationId":', quote(op_id))
    if security.byte_length() > 0:
        out += String(',"security":[', security, "]")
    var keys = List[String]()
    var jsons = List[String]()
    for source in [_PATH, _QUERY, _HEADER, _COOKIE]:
        # The route's own, its app and router dependencies' (in their
        # order), then its own dependencies': FastAPI's.
        _parameters[R](source, s, keys, jsons, deps=False)
        for e in extras:
            for j in range(len(e.param_keys)):
                if e.param_sources[j] == source and e.param_keys[j] not in keys:
                    keys.append(e.param_keys[j].copy())
                    jsons.append(e.param_jsons[j].copy())
        _parameters[R](source, s, keys, jsons, own=False)
    if len(jsons) > 0:
        var params = String()
        for k in range(len(jsons)):
            params += String("," if k > 0 else "", jsons[k])
        out += String(',"parameters":[', params, "]")
    out += _form_body[R](op_id, s, extras)
    out += _json_body[R](op_id, s, extras)
    out += String(',"responses":{"', R.status, '":{"description":"Successful Response"')
    comptime if R.status != 204 and R.status != 304:
        comptime if kind[R.Out]() == K_NONE:
            out += ',"content":{"application/json":{"schema":{}}}'
        else:
            # FastAPI titles a response schema that isn't a model's.
            var response = with_title(schema[R.Out](s), title(String("Response_", op_id)))
            out += String(',"content":{"application/json":{"schema":', response, "}}")
    out += "}"
    var inputs = _has_inputs[R]()
    for e in extras:
        inputs = inputs or e.has_inputs
    if inputs:
        out += ',"422":{"description":"Validation Error","content":{"application/json":{"schema":{"$ref":"#/components/schemas/HTTPValidationError"}}}}'
    out += "}}"
    return out^


def _joined_tags(a: StringSpan, b: StringSpan) -> String:
    """Two comma-separated tag lists, `a`'s first."""
    if a.byte_length() == 0:
        return String(b)
    if b.byte_length() == 0:
        return String(a)
    return String(a, ",", b)


struct _Pending[S: Copyable & Deinitable](Copyable):
    """A route an `ApiRouter` holds until it's included: how to add it, and
    how many of the router's dependencies were registered before it."""

    var method: String
    var path: String
    var summary: String
    var tags: String
    var extras: Int
    var register: def(mut Api[Self.S], String, String, String, String, List[_Extra]) thin -> None

    def __init__(
        out self,
        var method: String,
        var path: String,
        var summary: String,
        var tags: String,
        extras: Int,
        register: def(mut Api[Self.S], String, String, String, String, List[_Extra]) thin -> None,
    ):
        self.method = method^
        self.path = path^
        self.summary = summary^
        self.tags = tags^
        self.extras = extras
        self.register = register


def _register_route[S: Copyable & Deinitable, R: _RouteMetadata](
    mut api: Api[S], method: String, path: String, summary: String, tags: String, extras: List[_Extra]
):
    api._add[R](method, path, summary, tags, extras)


struct ApiRouter[S: Copyable & Deinitable = NoState](Movable):
    """FastAPI's `APIRouter`: routes under a prefix, with tags and
    dependencies, added to an `Api` by `include` (`Api[S]`'s state type).

        var items = ApiRouter(prefix="/items", tags="items")
        items.depends[Depends[VerifyKey]]()
        items.get[ListItems]("/")
        api.include(items^, prefix="/v1")"""

    var prefix: String
    var tags: String
    var _makers: List[_ExtraMaker]
    var _pending: List[_Pending[Self.S]]

    def __init__(out self, *, prefix: StringSpan = "", tags: StringSpan = ""):
        self.prefix = String(prefix)
        self.tags = String(tags)
        self._makers = List[_ExtraMaker]()
        self._pending = List[_Pending[Self.S]]()

    def depends[U: _Depending & Copyable & Deinitable](mut self):
        """FastAPI's `APIRouter(dependencies=[...])`: U runs, its value
        discarded, before each route added to this router after this (after
        the app's and the inclusion's)."""
        comptime if not _lifetimes_ok[_One[U], False]():
            abort(String("mojo_http.api: ", reflect[U.Dep].base_name(), " has a request-scope cleanup that depends on a function-scope one (cleaned up first)"))
        self._makers.append(_extra_of[U])

    def add[R: _RouteMetadata](mut self, method: StringSpan, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        self._pending.append(
            _Pending[Self.S](String(method), String(path), String(summary), String(tags), len(self._makers), _register_route[Self.S, R])
        )

    def get[R: _RouteMetadata](mut self, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        self.add[R]("GET", path, summary=summary, tags=tags)

    def post[R: _RouteMetadata](mut self, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        self.add[R]("POST", path, summary=summary, tags=tags)

    def put[R: _RouteMetadata](mut self, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        self.add[R]("PUT", path, summary=summary, tags=tags)

    def patch[R: _RouteMetadata](mut self, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        self.add[R]("PATCH", path, summary=summary, tags=tags)

    def delete[R: _RouteMetadata](mut self, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        self.add[R]("DELETE", path, summary=summary, tags=tags)


comptime _RouteCheck = def(Int, Int, Bool, StringSpan) thin -> String
comptime _RoutePlan = def(Int, Int) thin -> None
"""A route's plan worked out: (the overrides or 0, its `_ApiRoute`)."""


def _route_plan[R: AnyType](reg: Int, rec: Int):
    """Route R's body and form plan, with its app and router dependencies
    between its own inputs and its dependencies' (FastAPI's order), and
    with the overrides (`reg`, or 0 for none), into its `_ApiRoute`."""
    var r = Pointer[_ApiRoute, MutUntrackedOrigin](unsafe_from_address=rec)
    var names = List[String]()
    var embed = False
    _body_names[R](names, embed, deps=False)
    var forms = False
    for e in r[].extras:
        if reg == 0:
            embed = embed or e.body_embed
            for n in e.body_doc_names:
                if n not in names:
                    names.append(n.copy())
            forms = forms or e.has_form
        else:
            # The heap holds them for the call (envelope rule 8).
            var nb = unsafe_alloc[List[String]](1)
            nb.unsafe_write(names.copy())
            var eb = unsafe_alloc[Bool](1)
            eb.unsafe_write(embed)
            e.bodies(reg, Int(nb), Int(eb))
            names = nb[].copy()
            embed = eb[]
            _destroy[List[String]](Int(nb))
            _destroy[Bool](Int(eb))
            forms = forms or e.forms(reg)
    if reg == 0:
        _body_names[R](names, embed, own=False)
        forms = forms or _has_form[R]()
    else:
        _eff_body_names[R](reg, names, embed, own=False)
        forms = forms or _eff_has_form_tree[R](reg)
    r[].embed = embed or len(names) > 1
    r[].bodied = len(names) > 0
    r[].forms = forms


def _route_rec(req: Request) -> Int:
    """The request's route's `_ApiRoute` (`Api.endpoint`, when it has app
    or router dependencies, or there are overrides), or 0."""
    var p = req.param("*route")
    if p.byte_length() == 1:
        return Int(p.unsafe_ptr())
    return 0


comptime _ApiRoutePtr = Pointer[_ApiRoute, MutUntrackedOrigin]


struct _ApiRoute(Copyable):
    """A route, as `Api.start` sees it for the overrides: its router index,
    whether it's served async, what serves it async (a synchronous one's
    alternative), and its effective graph's check and need to wait."""

    var index: Int
    var name: StaticString
    var path: String
    var served_async: Bool
    var alt: Endpoint
    var check: _RouteCheck
    var needs_async: _OvQuery
    var extras: List[_Extra]
    """Its app and router dependencies."""
    var plan: _RoutePlan
    var embed: Bool
    """Its plan, with its app and router dependencies (and, from `start`,
    the overrides): the body embedded, a JSON body, a form."""
    var bodied: Bool
    var forms: Bool

    def __init__(
        out self,
        index: Int,
        name: StaticString,
        var path: String,
        served_async: Bool,
        alt: Endpoint,
        check: _RouteCheck,
        needs_async: _OvQuery,
        var extras: List[_Extra],
        plan: _RoutePlan,
    ):
        self.index = index
        self.name = name
        self.path = path^
        self.served_async = served_async
        self.alt = alt
        self.check = check
        self.needs_async = needs_async
        self.extras = extras^
        self.plan = plan
        self.embed = False
        self.bodied = False
        self.forms = False


struct Api[S: Copyable & Deinitable = NoState](App):
    """A FastAPI-shaped application (see the module docs). `S` is the
    application state that `State[S]` inputs see; each worker has its own
    copy."""

    var router: Router
    """Routes are added here; plain handlers may be added too (Router
    patterns, `:id`), and are left out of the document."""
    var state: Self.S
    var title: String
    var version: String
    var openapi_url: String
    """Where the document is served; "" for nowhere (and no `/docs`)."""
    var docs_url: String
    """Where Swagger UI is served; "" for nowhere."""
    var swagger_ui_oauth2_redirect_url: String
    """Where Swagger UI's OAuth2 authorizations come back to, served with
    `/docs` (FastAPI's name and default); "" for nowhere."""
    var max_upload: Int
    """The most bytes a multipart body may have on a route with File
    inputs, which is streamed (not bounded by the server's `max_body`):
    1 GiB. Past it, 413."""
    var cleanup_timeout_ms: Int
    """How long a request's request-scope cleanups may wait, together, from
    the start of their phase (`CleanupContext`): 10 s. 0: no bound (a
    shutdown's grace period still ends them)."""
    var _ops: List[String]
    """Three strings per route: document path, method, operation."""
    var _overrides: List[_Override]
    var _routes: List[_ApiRoute]
    """What `start` needs of each route, for the overrides."""
    var _route_at: List[Int]
    """By router index: the route's place in `_routes`, or -1."""
    var _extras: List[_Extra]
    """The app's dependencies (`depends`), for the routes added after."""
    var _scheme_names: List[String]
    var _scheme_entries: List[String]
    """The routes' security schemes: `securitySchemes`."""
    var _schemas: Schemas
    var _validation: Bool
    var _document: String
    var _page: String
    var _redirect_page: String

    def __init__(out self, *, title: String = "Mojo API", version: String = "0.1.0") where conforms_to(Self.S, Defaultable):
        self = Self(Self.S(), title=title, version=version)

    def __init__(out self, var state: Self.S, *, title: String = "Mojo API", version: String = "0.1.0"):
        self.router = Router()
        self.router.fallback(_not_found)
        self.router.method_not_allowed(_method_not_allowed)
        self.state = state^
        self.title = title
        self.version = version
        self.openapi_url = "/openapi.json"
        self.docs_url = "/docs"
        self.swagger_ui_oauth2_redirect_url = "/docs/oauth2-redirect"
        self.max_upload = 1 << 30
        self.cleanup_timeout_ms = 10000
        self._ops = List[String]()
        self._overrides = List[_Override]()
        self._routes = List[_ApiRoute]()
        self._route_at = List[Int]()
        self._extras = List[_Extra]()
        self._scheme_names = List[String]()
        self._scheme_entries = List[String]()
        self._schemas = Schemas()
        self._validation = False
        self._document = String()
        self._page = String()
        self._redirect_page = String()

    # ------------------------------------------------------ routes

    def add[R: _RouteMetadata](mut self, method: StringSpan, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        """Route `method` requests for `path` (FastAPI's syntax:
        `/items/{item_id}`, `/files/{rest:path}`) to R. `tags` is a
        comma-separated list, for the document. The app's dependencies
        registered so far (`depends`) run before R's."""
        var extras = self._extras.copy()
        self._add[R](method, path, summary, tags, extras)

    def _add[R: _RouteMetadata](mut self, method: StringSpan, path: StringSpan, summary: StringSpan, tags: StringSpan, extras: List[_Extra]):
        """`add`, with the app and router dependencies to run first."""
        var bodies = 0
        var forms = 0
        self._check[R, True](path, bodies, forms)
        if bodies > 0 and forms > 0:
            abort(String("mojo_http.api: ", reflect[R].base_name(), " has both Form or File and Body inputs: its form is its body"))
        comptime if not _lifetimes_ok[R, False]():
            abort(String("mojo_http.api: ", reflect[R].base_name(), " has a request-scope cleanup that depends on a function-scope one (cleaned up first)"))
        var extras_wait = False
        for e in extras:
            extras_wait = extras_wait or e.declared_async or e.has_form
            for k in range(len(e.param_keys)):
                if e.param_sources[k] == _PATH:
                    var name = String(e.param_keys[k][byte = 5:])
                    if String("{", name, "}") not in path and String("{", name, ":") not in path:
                        abort(String("mojo_http.api: ", e.name, " (a dependency of ", reflect[R].base_name(), ") has a path input ", name, ", but ", path, " has no {", name, "}"))
        var index = self.router.route_count()
        comptime if conforms_to(R, AsyncRoute) or _async_tree[R]() or _has_form[R]() or _async_cleanup[R]():
            self.router.route[_serve_async[R]](method, router_pattern(path))
            self._routes.append(_ApiRoute(index, reflect[R].base_name(), String(path), True, Endpoint.task[_serve_async[R]](), _eff_route_check[R], _eff_needs_async[R], extras.copy(), _route_plan[R]))
        else:
            comptime assert conforms_to(R, Route), "mojo_http.api: a route implements Route or AsyncRoute"
            if extras_wait:
                # An app or router dependency waits: served async.
                self.router.route[_serve_async[R]](method, router_pattern(path))
            else:
                self.router.route(method, router_pattern(path), _serve[R])
            # Served async instead if an override in it waits (`start`).
            self._routes.append(_ApiRoute(index, reflect[R].base_name(), String(path), extras_wait, Endpoint.task[_serve_async[R]](), _eff_route_check[R], _eff_needs_async[R], extras.copy(), _route_plan[R]))
        while len(self._route_at) <= index:
            self._route_at.append(-1)
        self._route_at[index] = len(self._routes) - 1
        ref added = self._routes[len(self._routes) - 1]
        added.plan(0, Int(Pointer(to=added)))
        if added.forms and added.bodied:
            abort(String("mojo_http.api: ", reflect[R].base_name(), ", with its app and router dependencies, has both Form or File and Body inputs: its form is its body"))
        var doc = _SecurityDoc()
        for e in extras:
            for k in range(len(e.sec_names)):
                doc.add(e.sec_names[k].copy(), e.sec_scopes[k].copy(), e.sec_required[k], e.sec_entries[k].copy())
        _security[R](doc, String())
        comptime if R.anonymous:
            if doc.count(True) > 0:
                abort(String("mojo_http.api: ", reflect[R].base_name(), " takes anonymous callers, but has a required security scheme"))
            if len(doc.names) == 0:
                abort(String("mojo_http.api: ", reflect[R].base_name(), " takes anonymous callers, but has no security scheme"))
        for k in range(len(doc.names)):
            if doc.names[k] not in self._scheme_names:
                self._scheme_names.append(doc.names[k].copy())
                self._scheme_entries.append(doc.entries[k].copy())
        self._ops.append(document_path(path))
        self._ops.append(String(method).lower())
        self._ops.append(_operation[R](method, document_path(path), summary, tags, doc.json(R.anonymous), self._schemas, extras))
        var inputs = _has_inputs[R]()
        for e in extras:
            inputs = inputs or e.has_inputs
        if inputs:
            self._validation = True

    # --------------------------------------------- app and router dependencies

    def depends[U: _Depending & Copyable & Deinitable](mut self):
        """FastAPI's `FastAPI(dependencies=[...])`: U (`Depends[T]`, or
        `Security[T, "scope"]`, as a route's field would declare it) is
        resolved, and its value discarded, before each route added after
        this, and each router included after this. Several run in the order
        given. Its cleanup, scope and caching are a field's."""
        comptime if not _lifetimes_ok[_One[U], False]():
            abort(String("mojo_http.api: ", reflect[U.Dep].base_name(), " has a request-scope cleanup that depends on a function-scope one (cleaned up first)"))
        self._extras.append(_extra_of[U](self._schemas))

    def include[*Uses: _Depending & Copyable & Deinitable](mut self, var router: ApiRouter[Self.S], prefix: StringSpan = "", tags: StringSpan = ""):
        """FastAPI's `app.include_router`: the router's routes, under
        `prefix`, with `tags` before theirs. Each runs the app's
        dependencies registered so far, then `Uses` (this inclusion's),
        then the router's registered before it was added."""
        var mine = self._extras.copy()
        comptime for i in range(len(Uses)):
            comptime if not _lifetimes_ok[_One[Uses[i]], False]():
                abort(String("mojo_http.api: ", reflect[Uses[i].Dep].base_name(), " has a request-scope cleanup that depends on a function-scope one (cleaned up first)"))
            mine.append(_extra_of[Uses[i]](self._schemas))
        var its = List[_Extra]()
        for k in range(len(router._makers)):
            its.append(router._makers[k](self._schemas))
        for k in range(len(router._pending)):
            ref p = router._pending[k]
            var extras = mine.copy()
            for j in range(p.extras):
                extras.append(its[j].copy())
            var all_tags = _joined_tags(_joined_tags(String(tags), router.tags), p.tags)
            p.register(self, p.method, String(prefix, router.prefix, p.path), p.summary, all_tags, extras)

    def _check[T: AnyType, route: Bool](self, path: StringSpan, mut bodies: Int, mut forms: Int, paths: Bool = True):
        """T's inputs, then its dependencies': each default a valid value,
        a State of the Api's type, each path input in `path`; counts the
        Body and the form inputs. A dependency has no Body (not yet)."""
        comptime names = reflect[T].field_names()
        comptime types = reflect[T].field_types()
        comptime for i in range(reflect[T].field_count()):
            comptime FT = types[i]
            comptime if conforms_to(FT, Input) and conforms_to(FT, Checked):
                comptime if FT.source == _FORM or FT.source == _FILE:
                    forms += 1
                comptime if FT.matching != NO_PATTERN:
                    var why = pattern_refusal[FT.matching]()
                    if why.byte_length() > 0:
                        abort(String("mojo_http.api: ", reflect[T].base_name(), ".", materialize[names[i]](), "'s pattern \"", FT.matching, "\" is refused, as Pydantic refuses it: ", why))
                comptime if FT.fallback != NO_DEFAULT:
                    # The default is read when the input is absent: it must
                    # be a valid value of the input's type.
                    var errors = List[String]()
                    var slot = unsafe_alloc[FT.Value](1)
                    _from_text[FT.Value](FT.fallback, errors, "query", "", -1, Int(slot))
                    drop[FT.Value](Int(slot))
                    slot.unsafe_free()
                    if len(errors) > 0:
                        abort(String("mojo_http.api: ", reflect[T].base_name(), ".", materialize[names[i]](), "'s default \"", FT.fallback, "\" isn't a valid value of its type"))
            comptime if conforms_to(FT, Input):
                comptime if FT.source == _STATE:
                    comptime assert reflect[FT.Value].name() == reflect[Self.S].name(), "mojo_http.api: a State input must have the Api's state type"
                comptime if FT.source == _BODY:
                    bodies += 1
                comptime if FT.source == _PATH:
                    var name = materialize[names[i]]()
                    if paths and String("{", name, "}") not in path and String("{", name, ":") not in path:
                        abort(String("mojo_http.api: ", reflect[T].base_name(), ".", name, " is a path input, but ", path, " has no {", name, "}"))
            comptime if conforms_to(FT, _Depending):
                comptime if _with_inputs[FT.Dep]():
                    self._check[FT.Dep, False](path, bodies, forms, paths)

    def get[R: _RouteMetadata](mut self, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        self.add[R]("GET", path, summary=summary, tags=tags)

    def post[R: _RouteMetadata](mut self, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        self.add[R]("POST", path, summary=summary, tags=tags)

    def put[R: _RouteMetadata](mut self, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        self.add[R]("PUT", path, summary=summary, tags=tags)

    def patch[R: _RouteMetadata](mut self, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        self.add[R]("PATCH", path, summary=summary, tags=tags)

    def delete[R: _RouteMetadata](mut self, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        self.add[R]("DELETE", path, summary=summary, tags=tags)

    # ---------------------------------------------------- document

    def openapi(self) -> String:
        """The OpenAPI 3.1 document of the routes added so far."""
        var s = self._schemas.copy()
        if self._validation:
            s.add("HTTPValidationError", "HTTPValidationError", HTTP_VALIDATION_ERROR)
            s.add("ValidationError", "ValidationError", VALIDATION_ERROR)
        var out = String('{"openapi":"3.1.0","info":{"title":', quote(self.title), ',"version":', quote(self.version), '},"paths":{')
        var done = List[Bool](length=len(self._ops) // 3, fill=False)
        var first = True
        for k in range(len(self._ops) // 3):
            if done[k]:
                continue
            if not first:
                out += ","
            first = False
            out += quote(self._ops[3 * k])
            out += ":{"
            # Every method of this path, in the order they were added.
            for m in range(k, len(self._ops) // 3):
                if not done[m] and self._ops[3 * m] == self._ops[3 * k]:
                    if m > k:
                        out += ","
                    out += String('"', self._ops[3 * m + 1], '":', self._ops[3 * m + 2])
                    done[m] = True
            out += "}"
        out += "}"
        var components = String()
        if s.count() > 0:
            components = String('"schemas":', s.json())
        if len(self._scheme_names) > 0:
            var schemes = String()
            for k in range(len(self._scheme_names)):
                schemes += String("," if k > 0 else "", quote(self._scheme_names[k]), ":", self._scheme_entries[k])
            components += String("," if components.byte_length() > 0 else "", '"securitySchemes":{', schemes, "}")
        if components.byte_length() > 0:
            out += String(',"components":{', components, "}")
        out += "}"
        return out^

    # --------------------------------------------------------- App

    def start(mut self, worker: Int):
        self._document = self.openapi()
        self._page = swagger_page(self.title, self.openapi_url, self.swagger_ui_oauth2_redirect_url)
        self._redirect_page = oauth2_redirect_page()
        if len(self._overrides) > 0:
            var err = self._override_problem()
            if err.byte_length() > 0:
                abort(String("mojo_http.api: ", err))
            var reg = Int(Pointer(to=self._overrides))
            for k in range(len(self._routes)):
                ref r = self._routes[k]
                r.plan(reg, Int(Pointer(to=r)))
                if r.forms and r.bodied:
                    abort(String("mojo_http.api: ", r.name, " (", r.path, "), with its overrides, has both Form or File and Body inputs: its form is its body"))
                var waits = r.needs_async(reg) or r.forms
                for e in r.extras:
                    waits = waits or e.waits(reg)
                if not r.served_async and waits:
                    self.router.set_endpoint(r.index, r.alt)

    def _override_problem(self) -> String:
        """The first problem of a route's graph with the overrides (`start`
        stops on it), or ""."""
        var reg = Int(Pointer(to=self._overrides))
        for k in range(len(self._routes)):
            ref r = self._routes[k]
            var err = _effective_problem(r.check, reg, r.path)
            for e in r.extras:
                if err.byte_length() == 0:
                    err = _effective_problem(e.check, reg, r.path)
            if err.byte_length() > 0:
                return String(r.name, " (", r.path, "), with its overrides: ", err)
        return String()

    # ------------------------------------------------------ overrides

    def override[T: _DependencyValue, U: _DependencyValue](mut self):
        """FastAPI's `app.dependency_overrides[t] = u`: every use of T (a
        `Depends`, a `Security`, inside another dependency or another
        replacement) resolves U instead, once per request, cached as T is.
        U is any dependency kind with T's value type (`Out`); its inputs are
        read and checked as usual, and its cleanup, if it has one, runs.
        The document still describes T. Set before serving: when the Api
        starts, the graph with the overrides is checked (no override leads
        back to itself, no request-scope cleanup over a function-scope one),
        and a route whose dependencies now wait is served async."""
        comptime assert reflect[T.Out].name() == reflect[U.Out].name(), "mojo_http.api: an override's value type (Out) must be its original's"
        var bodies = 0
        var forms = 0
        self._check[U, False]("", bodies, forms, paths=False)
        var entry = _Override(
            reflect[T].name(),
            reflect[U].name(),
            _ov_resolve[U],
            _ov_spawn[U],
            _ov_waits[U],
            _ov_async_cleanup[U],
            _ov_uses_scopes[U],
            _has_cleanup[U](),
            _ov_free[U],
            _ov_check[U],
            _ov_bodies[U],
            _ov_has_form[U],
        )
        for k in range(len(self._overrides)):
            if self._overrides[k].original == reflect[T].name():
                self._overrides[k] = entry^
                return
        self._overrides.append(entry^)

    def clear_overrides(mut self):
        """FastAPI's `app.dependency_overrides.clear()`: every dependency is
        its own again (before serving)."""
        self._overrides.clear()

    def on_response(mut self, req: Request, info: ResponseInfo):
        """The server is done with a request: its request-scope cleanups
        start (if its handler is done too)."""
        var rec = _cleanups(req, False)
        if rec != 0:
            _responded(rec, info)

    def endpoint(mut self, req: Request) -> Endpoint:
        comptime if reflect[Self.S].name() != reflect[NoState].name():
            req.add_param("*state", span(Int(Pointer(to=self.state)), 0))
        req.add_param("*upload", span(Int(Pointer(to=self.max_upload)), 0))
        req.add_param("*cleanup_ms", span(Int(Pointer(to=self.cleanup_timeout_ms)), 1))
        if len(self._overrides) > 0:
            req.add_param("*overrides", span(Int(Pointer(to=self._overrides)), 1))
        if self.openapi_url.byte_length() > 0:
            var p = req.path()
            if p == self.openapi_url:
                req.add_param("*document", self._document)
                return Endpoint.call(_serve_document)
            if self.docs_url.byte_length() > 0 and p == self.docs_url:
                req.add_param("*page", self._page)
                return Endpoint.call(_serve_page)
            if self.docs_url.byte_length() > 0 and self.swagger_ui_oauth2_redirect_url.byte_length() > 0 and p == self.swagger_ui_oauth2_redirect_url:
                req.add_param("*page", self._redirect_page)
                return Endpoint.call(_serve_page)
        var ep = self.router.endpoint(req)
        var k = self.router.last_match
        if k >= 0 and k < len(self._route_at) and self._route_at[k] >= 0:
            ref r = self._routes[self._route_at[k]]
            if len(r.extras) > 0 or len(self._overrides) > 0:
                req.add_param("*route", span(Int(Pointer(to=r)), 1))
        return ep
