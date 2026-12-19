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
from std.atomic import Atomic
from std.memory import ArcPointer, dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort, remove
from std.sys import stderr

from mojo_http.platform.fs import close_file, pread
from mojo_http.platform.socket import EINTR, errno

from mojo_http.http import (
    App,
    Context,
    Endpoint,
    ERR_TOO_LARGE,
    Handler,
    Middleware,
    MiddlewareStack,
    Request,
    Response,
    ResponseInfo,
    Router,
)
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
    K_TIME,
    K_TIMEDELTA,
    K_UUID,
    JsonReader,
    Unfiltered,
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
    send_json,
    send_json_as,
    error_json,
    kind,
    length_error,
    list_length_error,
    model_gap,
    pattern_error,
    parse_bool,
    parse_float,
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
    Time,
    TimeDelta,
    UUID,
    date_from_text,
    datetime_from_text,
    time_from_text,
    timedelta_from_text,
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
from .multipart import (
    ERR_FORM,
    _close_spool,
    _content,
    _file_error,
    _form_code,
    _open_spool,
    _receive,
    _spool_at,
    _upload,
)
from .openapi import (
    _SecurityDoc,
    _form_fields,
    _has_inputs,
    _joined_tags,
    _operation,
    _parameters,
    _security,
)
from .cleanup import (
    AsyncCleanup,
    Ending,
    _Free,
    _async_cleanup,
    _cleanups,
    _early_async,
    _early_phase_done,
    _early_phase_start,
    _early_request_hooks,
    _ending_of,
    _function_hook_done,
    _function_phase,
    _hand_over,
    _spool_to_record,
    _has_cleanup,
    _hook_async,
    _keep_node,
    _keep_node_d,
    _lifetimes_ok,
    _next_hook,
    _note,
    _register,
    _register_d,
    _responded,
    _run_function_hook,
    _start_function_hook,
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


comptime _FILE_CLOSED = 1 << 62


struct _SpoolFile(Movable):
    """A request's temporary file, which holds every part of its form that
    is on disk, one after another: the descriptor it was made with, and its
    name. The spool that made it and every `UploadFile` given out for a
    part of it share this one owner (an `ArcPointer`), and none of them has the
    descriptor's number to use by itself: a read goes through `enter` and
    `leave`, on whichever thread, and `close` (the request is over) closes
    the descriptor and removes the name, once, after the reads in progress.
    A read after that is refused. The number goes to the next file the
    process opens, which is why nothing may keep it."""

    var fd: Int
    var path: String
    var state: Atomic[Int]
    """The reads in progress, with `_FILE_CLOSED` once it is closed: no read
    starts then, and the descriptor goes when the last one has left."""

    def __init__(out self, fd: Int, var path: String):
        self.fd = fd
        self.path = path^
        self.state = Atomic[Int](0)

    def __deinit__(deinit self):
        # Never closed (a spool dropped whole): the descriptor and the name
        # go with the last holder.
        if self.state.load() & _FILE_CLOSED == 0:
            _spool_file_gone(self.fd, self.path)

    def enter(mut self) -> Bool:
        """A read may start (then `leave`); False once the file is closed."""
        var seen = self.state.load()
        while seen & _FILE_CLOSED == 0:
            if self.state.compare_exchange(seen, seen + 1):
                return True
        return False

    def leave(mut self):
        if self.state.fetch_sub(1) == _FILE_CLOSED + 1:
            self._gone()  # closed meanwhile, and this was the last read

    def close(mut self):
        """No read starts from here on; the descriptor is closed and the
        name removed now, or by the last read in progress."""
        var seen = self.state.load()
        while seen & _FILE_CLOSED == 0:
            if self.state.compare_exchange(seen, seen | _FILE_CLOSED):
                if seen == 0:
                    self._gone()
                return

    def closed(self) -> Bool:
        return self.state.load() & _FILE_CLOSED != 0

    def _gone(mut self):
        _spool_file_gone(self.fd, self.path)
        self.fd = -1

    def read(mut self, offset: Int, size: Int) raises -> List[UInt8]:
        """The `size` bytes at `offset` (fewer if the file is shorter)."""
        if not self.enter():
            raise Error("an upload's temporary file is closed: its request is over")
        var out = List[UInt8](length=size, fill=0)
        var got = 0
        var failed = False
        while got < size:
            var n = pread(self.fd, Int(out.unsafe_ptr()) + got, size - got, offset + got)
            if n > 0:
                got += n
            elif n == 0:
                break
            elif errno() != EINTR:
                failed = True
                break
        self.leave()
        if failed:
            raise Error("reading an upload's temporary file failed")
        out.shrink(got)
        return out^


def _spool_file_gone(fd: Int, path: String):
    if fd >= 0:
        close_file(fd)
    if path.byte_length() > 0:
        try:
            remove(path)
        except:
            pass


struct UploadFile(Copyable):
    """A file from a multipart form (FastAPI's `UploadFile`). Up to 1 MiB
    it is in memory (`content`); past that, as in Starlette, it was spooled
    to disk as it arrived: to the request's temporary file (`path`), where
    it is the `size` bytes at `offset`, the form's other parts on disk
    before and after it. The file is closed and removed when the request
    is over: `read()` either way. The request is over once
    its response has gone out and its dependencies' cleanups have run, as
    FastAPI closes a request's files; an `UploadFile` kept longer (a copy
    in the application's state, say) raises from `read()` then, as a closed
    file does there."""

    var filename: String
    var content_type: Optional[String]
    """The part's Content-Type, or None if it had none."""
    var size: Int
    var content: List[UInt8]
    """The bytes, if it is in memory; empty if it was spooled."""
    var path: String
    """The temporary file it was spooled to, or empty. One file holds all
    of a request's parts on disk: this one starts at `offset`."""
    var offset: Int
    """Where its bytes start in the temporary file."""
    var file: Optional[ArcPointer[_SpoolFile]]
    """The temporary file as the server made it, shared with the request
    that received it, or None: `read()` reads through this while the
    request lasts, so what it gives is what was uploaded whatever is at
    `path` by then, and nothing once the request has closed it."""

    def __init__(
        out self,
        filename: String,
        content_type: Optional[String],
        size: Int,
        var content: List[UInt8],
        path: String = "",
        file: Optional[ArcPointer[_SpoolFile]] = None,
        offset: Int = 0,
    ):
        self.filename = filename
        self.content_type = content_type
        self.size = size
        self.content = content^
        self.path = path
        self.file = file
        self.offset = offset

    def in_memory(self) -> Bool:
        return self.path.byte_length() == 0

    def closed(self) -> Bool:
        """Its request is over, and its temporary file closed (one in memory
        never is)."""
        if self.file:
            return self.file.value()[].closed()
        return False

    def read(self) raises -> List[UInt8]:
        """Its bytes: from memory, or from its temporary file (the file the
        server wrote, through the descriptor it kept, while the request
        lasts and an error after; by name only for an `UploadFile` made
        without one, which is then the whole of the file at `path`)."""
        if self.in_memory():
            return self.content.copy()
        if not self.file:
            with open(self.path, "r") as f:
                return f.read_bytes()
        return self.file.value()[].read(self.offset, self.size)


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
    Self`. The route's dependencies, of either kind, resolve in the order
    of its fields, after the body has arrived; a client that leaves cancels
    one at its next wait.

    Each is awaited in the request's own task, as `AsyncRoute.handle` is;
    a `Route` with one is served as an async route."""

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
    -> Self.Out`. It is awaited in the request's own task, as
    `AsyncDependency.resolve` is; a route with one, at any depth, is served
    as an async route."""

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
    comptime ResponseModel: AnyType = Unfiltered
    """FastAPI's `response_model`, when it is narrower than `Out`: the
    response, and the document's schema, are this type's fields, each
    taken from `Out`'s field of the same name (a model inside narrowed the
    same way, in a List or an Optional too). What `Out` has beyond them
    isn't sent. A field `Out` lacks stops the program when the route is
    added."""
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
    Self.Out`. It may await the runtime's awaitables (a sleep, a channel, a
    connection, `req.context().sleep_ms`) and raise HTTPException as
    `Route.handle` does. The request's body has arrived before it runs. A
    client that leaves cancels it at its next wait.

    It is awaited in the request's own task: no task of its own, and the
    request's cancellation is its own."""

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


def _middleware_error(req: Request, res: Response, message: String):
    """What a middleware of the application raised, answered as a route's
    error is (`MiddlewareStack.on_error`)."""
    _send_error(res, message, "a middleware")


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
    one's `resolve` awaited here; R built from the request; the error or
    the 422; then `handle` (an AsyncRoute's awaited here too) and its
    result as JSON. The frame holds Ints only."""
    var spool = _open_spool[R](req)
    var code = __await _receive(req, spool)
    code = _form_code[R](req, code, spool)
    var ctx = _prepare_async(req, res, code, spool, _plan_embed[R](req), _plan_bodied[R](req))
    if ctx != 0:
        # Its app and router dependencies first, each awaited through the
        # table (the index lives on the `_Deps`).
        var k = _next_extra(ctx)
        while k >= 0:
            var extra = _extra_run(ctx, k)
            _ = __await extra(req, res, ctx)
            k = _next_extra(ctx)
        _ = __await _walk_async[R](req, res, ctx)
    var addr = _conclude_async[R](req, res, ctx, code)
    var result = min(addr, 0)
    if addr > 0:
        comptime if conforms_to(R, AsyncRoute):
            try:
                var out = __await Pointer[R, ImmUntrackedOrigin](unsafe_from_address=addr)[].handle()
                result = _finish_async[R](req, res, addr, out^)
            except e:
                result = _fail_async[R](req, res, addr, String(e))
        else:
            result = _handle_now[R](req, res, addr)
    # Function-scope cleanups, the async ones awaited (a route with one is
    # always served here); a failing request's request-scope ones, before
    # its error response; then the record handed over, and the form's
    # temporary file with it: a request-scope cleanup may read an upload
    # its dependency was given, so it is closed after the last of them
    # (FastAPI closes a request's files after its dependencies' exits).
    var rec = _cleanups(req, False)
    if rec != 0:
        var i = _next_hook(rec, True)
        while i >= 0:
            if _hook_async(rec, i):
                var h = _start_function_hook(res, rec, i)
                _ = __await h.wait(h.node, h.value, h.ending, h.context, h.error)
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
        spool = _spool_to_record(rec, spool)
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
    name."""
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
    awaited: an async one's `resolve` here, in the request's own task; one
    with an async dependency in its tree is walked here, and the rest by
    `_node`. The frame holds
    Ints only (the scopes are on the `_Deps`' stack: no String is kept
    across a wait)."""
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, _Depending):
            comptime D = FT.Dep
            var mode = _mode[FT](ctx)
            if mode == 1:
                # Overridden: its replacement, awaited through the table.
                if _enter[FT](req, ctx):
                    var t = _push_target[FT](ctx)
                    var replacement = _ov(_deps(ctx)[].overrides, _override_of[FT](ctx)).run
                    _ = __await replacement(req, res, ctx, t)
                    _pop_target(ctx)
                _leave(ctx)
            else:
                comptime if conforms_to(D, AsyncDependency):
                    if _enter[FT](req, ctx):
                        try:
                            var value = __await D.resolve(req)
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
    `AsyncResolver`'s `resolve`, awaited)."""
    comptime D = FT.Dep
    if _enter[FT](req, ctx):
        _ = __await _walk_async[D](req, res, ctx)
        var slot = _fill_node[FT](req, res, ctx)
        comptime if conforms_to(D, AsyncResolver):
            if slot != 0:
                try:
                    var value = __await Pointer[D, ImmUntrackedOrigin](unsafe_from_address=slot)[].resolve()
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


def _marker_number(b: Span[UInt8, _], mut at: Int, stop: Int) -> Int:
    """The number `HTTPException.write_to` wrote at `at`, digits and then
    the byte `stop`, with `at` moved past that byte; -1 if there is none."""
    var v = 0
    var i = at
    while i < len(b) and i - at < 18 and Int(b[i]) >= 0x30 and Int(b[i]) <= 0x39:
        v = v * 10 + Int(b[i]) - 0x30
        i += 1
    if i == at or i >= len(b) or Int(b[i]) != stop:
        return -1
    at = i + 1
    return v


def _exception_parts(message: String, mut status: Int, mut detail: String, mut fields: List[String]) -> Bool:
    """An HTTPException's status, fields and detail from its error text."""
    if not message.startswith(_MARK):
        return False
    # Read as bytes: the lengths are in bytes, and text that only starts
    # like an HTTPException's may have any bytes after that. (As text, a
    # length that ended inside a character made the slice abort the
    # process, as a negative one had.)
    var b = message.as_bytes()
    var at = _MARK.byte_length()
    var code = _marker_number(b, at, 0x20)
    var count = _marker_number(b, at, 0x20) if code >= 0 else -1
    # A count or a length that `write_to` could not have written is not an
    # HTTPException's text (a huge count was a loop of that many turns).
    if code < 200 or code > 999 or count < 0 or count > len(b):
        return False
    fields.clear()
    for _ in range(2 * count):
        var n = _marker_number(b, at, 0x3A)
        # (Compared without adding to it, so that no length wraps.) A name
        # or a value is whole characters, as the String written was.
        if n < 0 or n > len(b) - at or not _whole_utf8(b[at : at + n]):
            fields.clear()
            return False
        fields.append(String(unsafe_from_utf8=b[at : at + n]))
        at += n
    status = code
    detail = String(unsafe_from_utf8=b[at:])
    return True


def _whole_utf8(b: Span[UInt8, _]) -> Bool:
    try:
        _ = StringSpan(from_utf8=b)
        return True
    except:
        return False


struct _One[U: _Depending & Copyable & Deinitable]:
    """One dependency use, to be walked as a route's fields are."""

    var d: Self.U


comptime _ExtraWalk = def(Request, Response, Int) thin -> None
comptime _ExtraRun = __async def(Request, Response, Int) thin -> Int
comptime _ExtraMaker = def(mut Schemas) thin -> _Extra


struct _Extra(Copyable):
    var name: StaticString
    var walk: _ExtraWalk
    """Resolved without waiting (`_walk`)."""
    var run: _ExtraRun
    """Resolved by a route that waits, awaited (`_walk_async`)."""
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
        run: _ExtraRun,
        free: _Free,
        waits: _OvQuery,
        check: _RouteCheck,
        declared_async: Bool,
        has_inputs: Bool,
    ):
        self.name = name
        self.walk = walk
        self.run = run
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
        _extra_task[U],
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
    served async, which awaits it: `_extra_task`)."""
    comptime if _async_tree[_One[U]]():
        _fail(ctx, String("mojo_http.api: ", reflect[U.Dep].base_name(), " waits, but was resolved without waiting"))
    else:
        _walk[_One[U]](req, res, ctx)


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
def _extra_run(ctx: Int, k: Int) -> _ExtraRun:
    """The app or router dependency `k`, to await."""
    return _ExtrasPtr(unsafe_from_address=_deps(ctx)[].extras)[][k].run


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
# `Api.override[T, U]()`, FastAPI's `app.dependency_overrides[t] = u`:
# every use of T resolves U instead, looked up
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
comptime _OvRun = __async def(Request, Response, Int, Int) thin -> Int
"""The replacement, resolved by a route that waits, awaited."""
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
    var run: _OvRun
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
        run: _OvRun,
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
        self.run = run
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


__async def _ov_task[U: _DependencyValue](req: Request, res: Response, ctx: Int, t: Int) -> Int:
    """`_walk_async`'s field, for U, into target `t`: awaited by the walk,
    through the overrides' table."""
    comptime if conforms_to(U, AsyncDependency):
        try:
            var value = __await U.resolve(req)
            _store_at[U.Out](ctx, t, rebind_var[U.Out](value^))
            _register_d[U](req, ctx, 0, _function_at(ctx, t))
        except e:
            _fail(ctx, String(e))
    elif _with_inputs[U]():
        _ = __await _walk_async[U](req, res, ctx)
        var slot = _fill_node_d[U](req, res, ctx, t)
        comptime if conforms_to(U, AsyncResolver):
            if slot != 0:
                try:
                    var value = __await Pointer[U, ImmUntrackedOrigin](unsafe_from_address=slot)[].resolve()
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
            var problem: String
            if spool != 0:
                problem = _spool_at(spool)[].problem.copy()
            else:
                var b = req.body_bytes()  # an urlencoded form (`_form_code`)
                problem = _urlencoded_problem(Int(b.unsafe_ptr()), len(b))
            _send_json(res, String('{"detail":', quote(problem), "}"))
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
    elif reflect[R.ResponseModel].name() != reflect[Unfiltered].name():
        send_json_as[R.ResponseModel, R.Out](res, out)
    else:
        send_json(res, out)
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
        return String(StringSpan(from_utf8=raw.as_bytes()))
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
        var eq = c.find("=").or_else(-1)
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


comptime _FORM_MAX_FIELDS = 1000
comptime _FORM_MAX_FIELD_SIZE = 1024 * 1024


def _urlencoded_problem(p: Int, n: Int) -> String:
    """Why Starlette's form parser refuses the urlencoded body of `n` bytes
    at `p` (FastAPI's 400), in its words; empty if it doesn't. It refuses a
    field whose name and value come to more than 1 MiB as sent, and more
    than 1000 fields, whichever it meets first (an empty field, between two
    `&`, is none)."""
    var b = span(p, n).as_bytes()
    var fields = 0
    var i = 0
    while i < n:
        var j = i
        var eq = False
        while j < n:
            var c = b[j]
            if c == 0x26:
                break
            if c == 0x3D:
                eq = True
            j += 1
        if j > i:
            if j - i - Int(eq) > _FORM_MAX_FIELD_SIZE:
                return String("Field exceeded maximum size of ", _FORM_MAX_FIELD_SIZE // 1024, "KB.")
            fields += 1
            if fields > _FORM_MAX_FIELDS:
                return String("Too many fields. Maximum number of fields is ", _FORM_MAX_FIELDS, ".")
        i = j + 1
    return String()


def _media_type(content_type: StringSpan) -> String:
    """A Content-Type's media type as python-multipart's
    `parse_options_header` reads it for Starlette: before any `;`, in
    lowercase, without white space around it. Starlette reads a form only
    when it is exactly `application/x-www-form-urlencoded` or
    `multipart/form-data`."""
    var semi = content_type.find(";").or_else(-1)
    var head = content_type[byte=:semi] if semi >= 0 else content_type
    return String(head.strip()).lower()


def _form_bytes(content_type: String, p: Int, n: Int) -> _FormData:
    """The urlencoded form in the `n` body bytes at `p`, of that
    Content-Type; none otherwise."""
    var out = _FormData()
    if _media_type(content_type) == "application/x-www-form-urlencoded":
        out.fields = _Query(span(p, n))
        for k in range(len(out.fields.keys)):
            out.parts.append(_Part(out.fields.keys[k].copy(), False, out.fields.values[k].copy(), String(), None, 0, 0))
        return out^
    return out^  # a multipart body is streamed into a `_Spool`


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
        if _index(name, 0x2A, 0, len(name)) >= 0 or StringSpan(unsafe_from_utf8=name) != key:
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
            var part = List[UInt8](Span(v)[last:])
            v = part^
        found = v^
    return found^


# ------------------------------------------------------ inputs from a request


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
        comptime E = V.IteratorType[ImmAnyOrigin].Element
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
        comptime E = V.IteratorType[ImmAnyOrigin].Element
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
        comptime E = V.IteratorType[ImmAnyOrigin].Element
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
    elif K == K_TIME:
        var t = Time(0, 0)
        var why = Invalid()
        if not time_from_text(raw, t, why):
            errors.append(invalid_error(why, _loc(where, name, index), quote(raw)))
        put(addr, t)
    elif K == K_TIMEDELTA:
        var td = TimeDelta()
        var why = Invalid()
        if not timedelta_from_text(raw, td, why):
            errors.append(invalid_error(why, _loc(where, name, index), quote(raw)))
        put(addr, td)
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
        comptime E = T.IteratorType[ImmAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            var slot = unsafe_alloc[E](1)
            _from_text[E](raw, errors, where, name, index, Int(slot))
            put(addr, Optional[E](slot.unsafe_take_pointee()))
            slot.unsafe_free()
    elif K == K_LIST and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            var slot = unsafe_alloc[E](1)
            _from_text[E](raw, errors, where, name, 0, Int(slot))
            var lst = List[E]()
            lst.append(slot.unsafe_take_pointee())
            slot.unsafe_free()
            put(addr, lst^)
    else:
        comptime assert False, "mojo_http.api: a path, query or header input is a String, Int, Float64, Bool, Date, DateTime, Time, TimeDelta, UUID, an Enum or OneOf, or an Optional or List of one"


def _is_list[V: AnyType]() -> Bool:
    """Whether a query input takes every value of its name: a List, or an
    Optional of one."""
    comptime K = kind[V]()
    comptime if K == K_LIST:
        return True
    elif K == K_OPTIONAL and conforms_to(V, Iterable):
        return kind[V.IteratorType[ImmAnyOrigin].Element]() == K_LIST
    else:
        return False


def _list_bounds[FT: Checked](q: _Query, name: StringSpan, mut errors: List[String], before: Int):
    """A query list's `min_length` and `max_length`, in items (an absent
    Optional one has none to count). Past the most, that is the error,
    whatever its items' (those since `before`); short of the least only
    when every item was read (Pydantic's order)."""
    var count = 0
    var input = String("[")
    for k in range(len(q.keys)):
        if q.keys[k] == name:
            if count > 0:
                input += ","
            input += quote(q.values[k])
            count += 1
    input += "]"
    if count == 0:
        return
    comptime if FT.longest >= 0:
        if count > FT.longest:
            while len(errors) > before:
                _ = errors.pop()
            errors.append(list_length_error(False, FT.longest, count, _loc("query", name, -1), input))
            return
    comptime if FT.shortest >= 0:
        if count < FT.shortest and len(errors) == before:
            errors.append(list_length_error(True, FT.shortest, count, _loc("query", name, -1), input))


def _from_query[T: AnyType](q: _Query, name: StringSpan, mut errors: List[String], addr: Int):
    comptime K = kind[T]()
    var count = 0
    var last = -1
    for k in range(len(q.keys)):
        if q.keys[k] == name:
            count += 1
            last = k
    comptime if K == K_LIST and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmAnyOrigin].Element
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
        comptime E = T.IteratorType[ImmAnyOrigin].Element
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
        _ = StringSpan(from_utf8=b)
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
        _ = StringSpan(from_utf8=b)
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
        _ = StringSpan(from_utf8=b)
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
                comptime if _is_list[V]():
                    # Every value of the name (an Optional list too, None
                    # when there is none), then the list's own bounds.
                    var before = len(at_query)
                    _from_query[V](query.value(), name, at_query, va)
                    comptime if FT.shortest >= 0 or FT.longest >= 0:
                        _list_bounds[FT](query.value(), name, at_query, before)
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
            var colon = inner.find(":").or_else(-1)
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
    """The most bytes a multipart body may have on this Api's routes with
    Form or File inputs, or 0 for the server's (`ServerConfig.max_upload`,
    256 MiB, which a settings file can change). Past it, 413. Such a body
    is streamed, so the server's `max_body` doesn't bound it; how much of
    it is in memory is `ServerConfig.max_upload_memory`."""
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
    var _middleware: MiddlewareStack
    """What `add_middleware` was given, in order."""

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
        self.max_upload = 0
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
        self._middleware = MiddlewareStack()
        self._middleware.on_error(_middleware_error)

    # -------------------------------------------------- middleware

    def add_middleware[M: Middleware](mut self, var middleware: M):
        """Run `middleware` around every request (mojo_http.http.middleware:
        `before`, `on_head` and `after`, or an `AsyncMiddleware`'s `call`),
        the document's and the docs page's included, and a path no route
        has. In the order added: the first added is the outermost, so it
        runs first on the way in and has the last word on the head. (In
        Starlette the last one added is the outermost.) Each worker has
        its own copy. What its `before` or `call` raises is answered as a
        route's error is: an `HTTPException` with its status, detail and
        fields, anything else with a 500."""
        self._middleware.add(middleware^)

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
        comptime if reflect[R.ResponseModel].name() != reflect[Unfiltered].name():
            var gap = String()
            model_gap[R.ResponseModel, R.Out](gap)
            if gap.byte_length() > 0:
                abort(String("mojo_http.api: ", reflect[R].base_name(), "'s ResponseModel has a field ", gap, " that its Out has none of that name for"))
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
        self._middleware.start(worker)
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
            _ov_task[U],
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
        if not self._middleware.is_empty():
            self._middleware.after(req, info)

    def head_hook(self) -> Bool:
        return not self._middleware.is_empty()

    def on_head(mut self, req: Request, res: Response):
        self._middleware.on_head(req, res)

    def endpoint(mut self, req: Request) -> Endpoint:
        var inner = self._endpoint(req)
        if self._middleware.is_empty():
            return inner
        return self._middleware.wrap(req, inner)

    def _endpoint(mut self, req: Request) -> Endpoint:
        """What serves `req`, before any middleware."""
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
