# Adapted from mojo-http 602712239059a22ec33e6c88c985617f13047948 (mojo_http/api/api.mojo).
# Input and Field additions from mojo-http 5b955c8d4228e6ace001458de6dfb45508b38d9c.
# Choice additions adapted from mojo-http efc4a99.
# Date/DateTime/UUID additions adapted from mojo-http 0b423d2.
# Dependency contracts, exception encoding and schema traversal from bf10a82/b659e87; native ownership and direct awaits are independent.
# Security/scopes and literal input constraints adapted from mojo-http 2f8b440.
# Apache-2.0 WITH LLVM-exception; see licenses/mojo-http.txt.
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
`Depends[T]` (`T.resolve(req)`, sync or async, for authentication and the like) and
`State[T]` (the application's state). A field of type `Request` or
`Response` gets the request or the response itself. Values are `String`,
`Int`, `Float64`, `Bool`, `Optional` and, for bodies, `List` and models
(`json.mojo`). An `Optional` input may be absent; any other is required.

Every input is checked before `handle` runs. If any is missing or doesn't
parse, the response is FastAPI's 422, listing each error with its location
(`["query", "limit"]`, `["body", "tags", 0]`). `raise HTTPException(status,
detail)` sends `{"detail": ...}` with that status; any other error a 500.
What `handle` returns is sent as JSON with the route's `status` (200
unless the route sets it); 204 and 304 send no body.

`Route` handlers are synchronous; `AsyncRoute` handlers may await native work.
Both run on the request's worker after input preparation. Multipart Form/File
inputs stream under `max_upload`; other bodies use `max_body`.
Each worker serves its own copy of the
`Api`, state included: like an application under several uvicorn workers,
a per-worker store isn't shared between workers.
"""

from std.ffi import _Global
from std.memory.alloc import unsafe_alloc
from std.os import abort
from std.sys import stderr
from std.time import perf_counter_ns
from fs.spool import SpoolService, SpoolSession, CREATE, APPEND, READ
from platform.files import read_path
from runtime.executor import TaskContext
from runtime.storage import ErasedOwned
from http_app.cleanup import (
    Ending,
    CleanupContext,
    _CleanupCall,
    finish_request,
)
from http_app.context_state import _CallRef

from http_app import App, Endpoint, Request, Response, Router
from http_app.core import (
    Ref,
    Context,
    ERR_CLOSED,
    ERR_CANCELLED,
    ERR_TIMED_OUT,
    ERR_TOO_LARGE,
)

from .storage import Fields, ValueCache, CleanupFunction
from .output import send_json

from .json import (
    K_LIST,
    K_MODEL,
    K_NONE,
    K_OPTIONAL,
    K_BOOL,
    K_FLOAT,
    K_INT,
    K_STRING,
    K_DATE,
    K_DATETIME,
    K_UUID,
    invalid_error,
    K_CHOICE,
    K_INT_CHOICE,
    int_choice_error,
    JsonReader,
    bound_error,
    chars,
    choice_error,
    length_error,
    pattern_error,
    decode,
    detail_json,
    drop,
    error_json,
    kind,
    parse_bool,
    INT_OK,
    INT_SIZE,
    int_text,
    float_text,
    parse_float,
    parse_int,
    put,
    quote,
    span,
    zero,
)
from .rules import (
    Choice,
    IntChoice,
    is_int_choice,
    is_choice,
    Checked,
    pattern_refusal,
    NO_PATTERN,
    matches,
    NO_DEFAULT,
    LOW as _LOW,
    HIGH as _HIGH,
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
    VALIDATION_ERROR,
    Schemas,
    constraint_keys,
    default_json,
    inject,
    with_default,
    schema,
    snake,
    swagger_page,
    oauth2_redirect_page,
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

# ---------------------------------------------------------------- inputs


trait Input(Copyable, Deinitable):
    """A route field filled from the request; `Value` is what the handler
    gets, `source` where it comes from."""

    comptime Value: Copyable & Deinitable
    comptime embedded: Bool = False
    comptime source: Int


@fieldwise_init
struct Path[
    T: Copyable & Deinitable,
    *,
    ge: Int = _LOW,
    gt: Int = _LOW,
    le: Int = _HIGH,
    lt: Int = _HIGH,
    min_length: Int = -1,
    max_length: Int = -1,
    pattern: StaticString = NO_PATTERN,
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
    T: Copyable & Deinitable,
    *,
    default: StaticString = NO_DEFAULT,
    ge: Int = _LOW,
    gt: Int = _LOW,
    le: Int = _HIGH,
    lt: Int = _HIGH,
    min_length: Int = -1,
    max_length: Int = -1,
    pattern: StaticString = NO_PATTERN,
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
    T: Copyable & Deinitable,
    *,
    default: StaticString = NO_DEFAULT,
    ge: Int = _LOW,
    gt: Int = _LOW,
    le: Int = _HIGH,
    lt: Int = _HIGH,
    min_length: Int = -1,
    max_length: Int = -1,
    pattern: StaticString = NO_PATTERN,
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
    T: Copyable & Deinitable,
    *,
    default: StaticString = NO_DEFAULT,
    ge: Int = _LOW,
    gt: Int = _LOW,
    le: Int = _HIGH,
    lt: Int = _HIGH,
    min_length: Int = -1,
    max_length: Int = -1,
    pattern: StaticString = NO_PATTERN,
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
    T: Copyable & Deinitable,
    *,
    default: StaticString = NO_DEFAULT,
    ge: Int = _LOW,
    gt: Int = _LOW,
    le: Int = _HIGH,
    lt: Int = _HIGH,
    min_length: Int = -1,
    max_length: Int = -1,
    pattern: StaticString = NO_PATTERN,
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


trait _CleanupResource:
    def _bind_cleanup(mut self, call: CleanupContext, request: Int):
        ...


struct UploadFile(Copyable, _CleanupResource):
    """Multipart file: owned memory or a request-scoped temporary file.

    Copies share a spool identity. Disk paths expire when dispatch finishes;
    read_async uses native offload, whereas read is explicitly blocking.
    """

    var filename: String
    var content_type: Optional[String]
    var size: Int
    var content: List[UInt8]
    var path: String
    var _session: Optional[SpoolSession[Int]]
    var _index: Int
    var _call: Optional[_CallRef]
    var _request: Optional[Ref]

    def __init__(
        out self,
        var filename: String,
        var content_type: Optional[String],
        size: Int,
        var content: List[UInt8],
        var path: String = String(),
    ):
        self.filename = filename^
        self.content_type = content_type^
        self.size = size
        self.content = content^
        self.path = path^
        self._session = None
        self._index = -1
        self._call = None
        self._request = None

    def _bind_cleanup(mut self, call: CleanupContext, request: Int):
        if (
            not self._call
            and self._request
            and Int(self._request.value().p) == request
        ):
            self._call = call._call

    def in_memory(self) -> Bool:
        return self.path.byte_length() == 0

    def read(self) raises -> List[UInt8]:
        """Blocking compatibility convenience. Prefer read_async in handlers."""
        if self._call and not self._call.value().p[].active:
            raise Error("upload used outside its cleanup call")
        if self.in_memory():
            return self.content.copy()
        if (
            not self._call
            and self._request
            and not self._request.value().live()
        ):
            raise Error("upload used outside its request")
        if self._session and not self._session.value().live():
            raise Error("upload used outside its request")
        return read_path(self.path)

    __async def read_async(
        self, context: Context, offset: Int = 0, count: Int = -1
    ) raises -> List[UInt8]:
        """Read at an explicit offset; count=-1 reads the remaining bytes."""
        if self._call and not self._call.value().p[].active:
            raise Error("upload used outside its cleanup call")
        if context.cancelled() or offset < 0 or count < -1:
            raise Error("upload read cancelled or invalid")
        if context._call:
            raise Error(
                "cleanup Context supports only sleep and outbound calls"
            )
        var available = len(self.content) if self.in_memory() else self.size
        var n = max(0, available - offset)
        if count >= 0:
            n = min(n, count)
        if self.in_memory():
            return List[UInt8](
                Span(self.content)[
                    min(offset, len(self.content)) : min(
                        offset, len(self.content)
                    )
                    + n
                ]
            )
        if not self._session:
            raise Error("async upload reads require a managed request file")
        var result = __await self._session.value().run(
            context._native(),
            READ,
            self._index,
            offset=offset,
            count=n,
        )
        var bytes = List[UInt8]()
        swap(bytes, result.data)
        return bytes^


struct _UploadManager(Copyable):
    # Each worker's App copy starts with a fresh service. Session references
    # remain worker-local; only the service's job storage crosses threads.
    var service: Optional[SpoolService[Int]]
    var limit: Int
    var directory: String
    var capacity: Int

    def __init__(out self):
        self.service = None
        self.limit = 1024 * 1024 * 1024
        self.directory = "/tmp"
        self.capacity = 16

    def __init__(out self, *, copy: Self):
        self.service = None
        self.limit = copy.limit
        self.directory = copy.directory.copy()
        self.capacity = copy.capacity

    def stop(mut self):
        if self.service:
            self.service.value().stop()
            var error = self.service.value().cleanup_error()
            if error:
                print(
                    "http_app.api upload cleanup OS error: ", error, file=stderr
                )
            self.service = None

    def __deinit__(deinit self):
        self.stop()

    def open(mut self, context: TaskContext[Int]) raises -> SpoolSession[Int]:
        if not self.service:
            self.service = SpoolService(context, self.directory, self.capacity)
        try:
            return self.service.value().open()
        except e:
            if String(e) == "spool capacity exhausted":
                raise HTTPException(503, "Upload storage is busy")
            raise e^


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
    """A JSON body input, embedded by name when requested or shared with others.
    """

    comptime embedded = Self.embed

    comptime Value = Self.T
    comptime source = _BODY
    var value: Self.T


trait _DependencyValue(Copyable, Deinitable):
    comptime Out: Copyable & Deinitable = Self


trait Cleanup(_DependencyValue):
    """Release one successful cached resolution, borrowing its node and value.
    """

    def cleanup(self, value: Self.Out, ending: Ending) raises:
        ...


trait AsyncCleanup(_DependencyValue):
    """Cooperative release using services valid only during this hook."""

    __async def cleanup(
        self, ref value: Self.Out, ending: Ending, context: CleanupContext
    ) raises:
        ...


trait Dependency(_DependencyValue):
    """A value computed from the request before the handler runs (FastAPI's
    `Depends`): a user from a token, a connection from a pool. It may raise
    an `HTTPException` (401, say), which stops the request."""

    @staticmethod
    def resolve(req: Request) raises -> Self:
        ...


trait AsyncDependency(_DependencyValue):
    """A request-scoped value resolved cooperatively on the owning worker."""

    @staticmethod
    __async def resolve(req: Request) raises -> Self:
        ...


trait Inputs(_DependencyValue):
    """A dependency whose fields are request inputs; its value is itself."""

    pass


trait Resolver(_DependencyValue):
    """Input-bearing dependency resolved once per request/cache key."""

    def resolve(self) raises -> Self.Out:
        ...


trait AsyncResolver(_DependencyValue):
    """Input-bearing dependency awaited directly on the owning worker."""

    __async def resolve(self) raises -> Self.Out:
        ...


trait SecurityScheme(_DependencyValue):
    """An authentication scheme (FastAPI's `fastapi.security` classes; see
    `http_app.api.security`): its value read from the request, as a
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
    comptime lifetime: StaticString
    """Whether it asks for scopes (a `Security` with some)."""

    @staticmethod
    def own_scopes() -> List[String]:
        ...


struct Depends[T: _DependencyValue, *, scope: StaticString = "request"](
    Copyable, _Depending
):
    """A dependency's value: `T.resolve(req)` for a `Dependency`, `T` itself
    filled for `Inputs`, `T.resolve()` for a `Resolver`. Each dependency
    runs at most once per request; every `Depends` of it gets a copy of its
    value."""

    comptime Value = Self.T.Out
    comptime Dep = Self.T
    comptime source = _DEPENDS
    comptime scoped = False
    comptime lifetime = Self.scope
    var value: Self.T.Out

    def __init__(out self, var value: Self.T.Out):
        self.value = value^

    @staticmethod
    def own_scopes() -> List[String]:
        return List[String]()


struct Security[T: _DependencyValue, *scopes: StaticString](
    Copyable, _Depending
):
    """FastAPI's `Security(dep, scopes=[...])`: a `Depends` that asks for
    OAuth2 scopes, `Security[CurrentUser, "items"]`. The scopes reach a
    `SecurityScopes` field below it, and the document's `security` for the
    schemes below it. A dependency that uses scopes runs once per request
    per set of scopes."""

    comptime Value = Self.T.Out
    comptime Dep = Self.T
    comptime source = _DEPENDS
    comptime scoped = len(Self.scopes) > 0
    comptime lifetime = "request"
    var value: Self.T.Out

    def __init__(out self, var value: Self.T.Out):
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


struct State[T: Copyable & Deinitable](
    ImplicitlyCopyable, Input, _CleanupResource
):
    """The worker's copy of the application state (`Api[S](state)`):
    `self.db[]`. `T` must be the `Api`'s state type."""

    comptime Value = Self.T
    comptime source = _STATE
    var _ref: Ref
    var _addr: Int
    var _call: Optional[_CallRef]

    def __init__(out self, req: Request):
        self._ref = req._ref
        self._addr = req._ref.p[].application_state
        self._call = None

    def _bind_cleanup(mut self, call: CleanupContext, request: Int):
        if not self._call and Int(self._ref.p) == request:
            self._call = call._call

    def is_live(self) -> Bool:
        if self._call:
            return self._call.value().p[].active and self._addr != 0
        return self._ref.live() and self._addr != 0

    def __getitem__(self) -> ref[MutAnyOrigin] Self.T:
        # Local[Api] is address-stable and retained by the worker root through
        # every dispatch. Invalidation precedes App destruction. Retaining Ref
        # prevents reuse of this control while an escaped State still exists.
        # The returned borrow expires with this request and stays on its worker.
        if not self.is_live():
            abort("application state used outside its active request")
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


trait Route(_RouteMetadata):
    """An endpoint: its fields are its inputs (see the module docs),
    `handle` its body, `Out` what it returns (sent as JSON), `status` the
    response status."""

    def handle(self) raises -> Self.Out:
        ...


trait AsyncRoute(_RouteMetadata):
    """Typed JSON route with an async handler and the same input/schema rules.
    """

    __async def handle(self) raises -> Self.Out:
        ...


comptime _MARK = "\x00http_app.api.HTTPException "


struct HTTPException(Writable):
    """`raise HTTPException(404, "Item not found")`: a response of that
    status with `{"detail": "Item not found"}`, and the fields in `headers`
    (`headers=[("WWW-Authenticate", "Bearer")]`)."""

    var status_code: Int
    var detail: String
    var headers: List[Tuple[String, String]]

    def __init__(
        out self,
        status_code: Int,
        detail: String,
        *,
        var headers: List[Tuple[String, String]] = [],
    ):
        self.status_code = status_code
        self.detail = detail
        self.headers = headers^

    def write_to(self, mut w: Some[Writer]):
        # The error's text carries it: the status, the count of fields, each
        # name and value after its length, then the detail.
        w.write(_MARK, self.status_code, " ", len(self.headers), " ")
        for h in self.headers:
            w.write(
                h[0].byte_length(), ":", h[0], h[1].byte_length(), ":", h[1]
            )
        w.write(self.detail)


def _send_json(res: Response, body: StringSpan):
    res.header("Content-Type", "application/json")
    res.text(body)


def _http_exception(message: String) -> Optional[HTTPException]:
    if message.startswith(_MARK):
        var rest = String(message[byte = _MARK.byte_length() :])
        var sp = rest.find(" ")
        var code = parse_int(rest[byte = 0 : max(sp, 0)])
        var sp2 = rest.find(" ", sp + 1) if sp > 0 else -1
        var count = parse_int(
            rest[byte = sp + 1 : max(sp2, sp + 1)]
        ) if sp2 > 0 else Optional[Int](None)
        if (
            code
            and count
            and code.value() >= 200
            and code.value() <= 999
            and count.value() >= 0
            and count.value() <= 128
        ):
            var at = sp2 + 1
            var fields = List[String]()
            for _ in range(2 * count.value()):
                var colon = rest.find(":", at)
                var n = parse_int(
                    rest[byte = at : max(colon, at)]
                ) if colon > at else Optional[Int](None)
                if (
                    not n
                    or n.value() < 0
                    or n.value() > rest.byte_length() - colon - 1
                ):
                    break
                fields.append(
                    String(rest[byte = colon + 1 : colon + 1 + n.value()])
                )
                at = colon + 1 + n.value()
            if len(fields) == 2 * count.value():
                var headers = List[Tuple[String, String]]()
                for k in range(count.value()):
                    headers.append(
                        (fields[2 * k].copy(), fields[2 * k + 1].copy())
                    )
                return HTTPException(
                    code.value(), String(rest[byte=at:]), headers=headers^
                )
    return None


def _error_ending(message: String, committed: Bool) -> Ending:
    var http = _http_exception(message)
    if http:
        return Ending(
            True,
            False,
            http.value().status_code,
            http.value().detail,
            committed,
        )
    return Ending(True, False, 0, message, committed)


def _send_error(res: Response, message: String, route: StringSpan):
    """An exception from a dependency, handler or uncommitted cleanup."""
    var http = _http_exception(message)
    if http:
        res.status(http.value().status_code)
        for h in http.value().headers:
            res.header(h[0], h[1])
        _send_json(res, String('{"detail":', quote(http.value().detail), "}"))
        return
    print("http_app.api: ", route, " raised: ", message, sep="", file=stderr)
    res.status(500)
    res.header("Content-Type", "text/plain; charset=utf-8")
    res.text("Internal Server Error")


def _serve[R: Route](req: Request, res: Response):
    """What a route's requests run: build R from the request, then 422, or
    `handle` and its result as JSON."""
    var deps = _prepare_dependencies[R](req)
    var form = Optional[_FormData](None)
    if deps.body_present:
        if not _prepare_json(req, deps.errors):
            res.status(422)
            _send_json(res, detail_json(deps.errors))
            return
    var fields = Fields[R]()
    var complete: Bool
    try:
        _attached(req, res, deps, form)
        _walk[R](req, res, deps, form)
        complete = _fill[R](req, res, deps, form, fields)
    except e:
        _send_error(res, String(e), reflect[R].base_name())
        return
    if not complete or len(deps.errors) > 0:
        res.status(422)
        _send_json(res, detail_json(deps.errors))
        return
    var r = fields.take()
    # The route owns copies now. Release cached values before calling it.
    _ = deps^
    res.status(R.status)
    try:
        var out = r.handle()
        comptime if R.status == 204 or R.status == 304:
            _ = out^
        else:
            send_json(res, out)
    except e:
        _send_error(res, String(e), reflect[R].base_name())


__async def _serve_async[R: _RouteMetadata](req: Request, res: Response) -> Int:
    var form = Optional[_FormData](None)
    var deps = _prepare_dependencies[R](req)
    var ending = Ending(False, False, 0, String(), False)
    if deps.needs_cleanup:
        req._ref.p[].await_response_flush = True
    var code = __await _serve_async_body[R](req, res, form, deps, ending)
    if deps.needs_cleanup:
        _refresh_ending(ending, req._ref, code)
        code = __await _cleanup_phase(
            deps,
            req._ref,
            req._ref.p[].context.value(),
            1,
            0,
            ending,
            True,
            code,
        )
        var before_error = (
            ending.failed
            and not ending.cancelled
            and not req._ref.p[].committed
            and not req.context().cancelled()
        )
        req._ref.p[].finalizer = ErasedOwned(
            _RequestCleanup(deps^, form^, ending^, before_error)
        )
        req._ref.p[].finalize = _finalize_api
        if before_error:
            # Exception handling is outside both cleanup phases. Release can
            # replace the still-uncommitted error, on its separately owned task.
            # The dispatch frame continues to own the App and response control.
            code = __await finish_request(req._ref, code, False)
            if req.context().cancelled():
                return ERR_CANCELLED
        return code
    if form and form.value().session:
        try:
            __await form.value().session.value().close(
                req._ref.p[].context.value()
            )
        except e:
            print("http_app.api upload cleanup: ", e, file=stderr)
            if not req.context().cancelled():
                _send_error(res, String(e), "upload cleanup")
    return code


__async def _serve_async_body[
    R: _RouteMetadata
](
    req: Request,
    res: Response,
    mut form: Optional[_FormData],
    mut deps: _Dependencies,
    mut ending: Ending,
) -> Int:
    # Multipart Form/File inputs stream under max_upload; other bodies use
    # the ordinary max_body collection limit.
    # The request/worker App remains retained by dispatch through this await.
    var code: Int
    if deps.has_forms:
        var ct = String(req.header("content-type"))
        var semi = ct.find(";")
        var media = (
            String(ct[byte=0:semi] if semi >= 0 else ct[byte=:]).strip().lower()
        )
        if media == "multipart/form-data":
            form = _FormData()
            try:
                code = __await _read_multipart(req, form.value())
            except e:
                ending = _error_ending(String(e), req._ref.p[].committed)
                if req.context().cancelled():
                    return ERR_CANCELLED
                _send_error(res, String(e), "multipart upload")
                return 0
        else:
            code = __await req.read_body()
    else:
        code = __await req.read_body()
    if code:
        if code == ERR_CANCELLED or code == ERR_CLOSED:
            return code
        var status = (
            413 if code
            == ERR_TOO_LARGE else 408 if code
            == ERR_TIMED_OUT else 400
        )
        ending = Ending(
            True,
            False,
            status,
            String("request body failed: ", code),
            req._ref.p[].committed,
        )
        res.status(status)
        return 0
    if deps.body_present:
        if not _prepare_json(req, deps.errors):
            ending = Ending(
                True,
                False,
                422,
                detail_json(deps.errors),
                req._ref.p[].committed,
            )
            res.status(422)
            _send_json(res, ending.message)
            return 0
    var fields = Fields[R]()
    var complete: Bool
    try:
        __await _attached_async(req, res, deps, form)
        __await _walk_async[R](req, res, deps, form)
        complete = __await _fill_async[R](req, res, deps, form, fields)
    except e:
        ending = _error_ending(String(e), req._ref.p[].committed)
        if req.context().cancelled():
            return ERR_CANCELLED
        _send_error(res, String(e), reflect[R].base_name())
        return 0
    if req.context().cancelled():
        return ERR_CANCELLED
    if not complete or len(deps.errors):
        ending = Ending(
            True, False, 422, detail_json(deps.errors), req._ref.p[].committed
        )
        res.status(422)
        _send_json(res, ending.message)
        return 0
    var r = fields.take()
    if not deps.needs_cleanup:
        deps.values.entries.clear()
        deps.query = None
        deps.cookies = None
    # Route fields now own their values; release parser copies before the
    # handler runs, retaining only the session needed for final cleanup.
    if form:
        form.value().files.clear()
        form.value().parts.clear()
        form.value().fields = _Query("")
    if req.context().cancelled():
        return ERR_CANCELLED
    res.status(R.status)
    try:
        var out: R.Out
        comptime if conforms_to(R, AsyncRoute):
            out = __await r.handle()
        else:
            comptime assert conforms_to(
                R, Route
            ), "API routes must implement Route or AsyncRoute"
            out = r.handle()
        if not req.context().cancelled():
            comptime if R.status == 204 or R.status == 304:
                _ = out^
            else:
                send_json(res, out)
    except e:
        ending = _error_ending(String(e), req._ref.p[].committed)
        if not req.context().cancelled():
            _send_error(res, String(e), reflect[R].base_name())
    # Handler borrows the constructed route across awaits. Its dependencies
    # and State handles stay owned until the final serialization/error path.
    _ = r^
    if req.context().cancelled():
        return ERR_CANCELLED
    if (
        ending.failed
        and req._ref.p[].committed
        and not _response_complete(req._ref)
    ):
        return ERR_CLOSED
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
        # q remains borrowed throughout this synchronous decode.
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
                    self.values.append(
                        unquote(span(p + eq + 1, j - eq - 1), True)
                    )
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
            if (
                i + 3 < n - 1
                and b[i + 1] >= 0x30
                and b[i + 1] <= 0x33
                and b[i + 2] >= 0x30
                and b[i + 2] <= 0x37
                and b[i + 3] >= 0x30
                and b[i + 3] <= 0x37
            ):
                out += chr(
                    (Int(b[i + 1]) - 0x30) * 64
                    + (Int(b[i + 2]) - 0x30) * 8
                    + Int(b[i + 3])
                    - 0x30
                )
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
        var val = String(c[byte = eq + 1 :].strip()) if eq >= 0 else String(
            c.strip()
        )
        if key.byte_length() > 0 or val.byte_length() > 0:
            out.keys.append(key^)
            out.values.append(_unquote_cookie(val))
    return out^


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
        if (
            _index(name, 0x2A, 0, len(name)) >= 0
            or StringSlice(unsafe_from_utf8=name) != key
        ):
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
                if (
                    inner[i] == 0x5C
                    and i + 1 < len(inner)
                    and inner[i + 1] == 0x22
                ):
                    v.append(0x22)
                    i += 2
                    continue
                v.append(inner[i])
                i += 1
        if key == "filename" and (
            (len(v) >= 3 and v[1] == 0x3A and v[2] == 0x5C)
            or (len(v) >= 2 and v[0] == 0x5C and v[1] == 0x5C)
        ):
            var last = 0
            for i in range(len(v)):
                if v[i] == 0x5C:
                    last = i + 1
            v = List[UInt8](Span(v)[last:])
        found = v^
    return found^


@fieldwise_init
struct _Part(Copyable):
    """One part of a form, in order: a text field (`text`), or a file, its
    content `n` bytes at `start` in the request body."""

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
    var files: List[UploadFile]
    var streamed: Bool
    var session: Optional[SpoolSession[Int]]

    def __init__(out self):
        self.fields = _Query("")
        self.parts = List[_Part]()
        self.files = List[UploadFile]()
        self.streamed = False
        self.session = None

    def __deinit__(deinit self):
        if self.session:
            self.session.value().abandon()


def _form(req: Request) -> _FormData:
    """URL-encoded fields; multipart routes use the shared streaming parser
    before constructing route fields. The retained request owns these bytes.
    """
    var content_type = String(req.header("content-type")).lower()
    var semicolon = content_type.find(";")
    var media = (
        content_type[byte=:semicolon] if semicolon
        >= 0 else content_type[byte = : content_type.byte_length()]
    )
    var ct = String(media.strip())
    var b = req.body_bytes()
    var p = Int(b.unsafe_ptr())
    var n = len(b)
    var out = _FormData()
    if ct == "application/x-www-form-urlencoded":
        out.fields = _Query(span(p, n))
        for k in range(len(out.fields.keys)):
            out.parts.append(
                _Part(
                    out.fields.keys[k].copy(),
                    False,
                    out.fields.values[k].copy(),
                    String(),
                    None,
                    0,
                    0,
                )
            )
        return out^
    return out^


def _upload(req: Request, part: _Part, form: _FormData) -> UploadFile:
    if form.streamed:
        var file = form.files[part.start].copy()
        file._request = req._ref
        return file^
    var b = req.body_bytes()
    var content = List[UInt8](capacity=part.n)
    for k in range(part.n):
        content.append(b[part.start + k])
    var file = UploadFile(
        part.filename.copy(), part.content_type.copy(), part.n, content^
    )
    file._request = req._ref
    return file^


def _content(req: Request, part: _Part) -> List[UInt8]:
    """A part's bytes: a file's content, or a text field's UTF-8."""
    if not part.file:
        return List[UInt8](part.text.as_bytes())
    var b = req.body_bytes()
    var content = List[UInt8](capacity=part.n)
    for k in range(part.n):
        content.append(b[part.start + k])
    return content^


def _file_error(name: StringSpan, index: Int, part: _Part) -> String:
    """A text part where a file was expected. FastAPI's message names a
    Python class ("received: <class 'str'>") and its ctx is an empty
    exception: neither means anything here, so they aren't copied."""
    return error_json(
        "value_error",
        _loc("body", name, index),
        "Value error, Expected UploadFile, received text",
        quote(part.text),
    )


def _from_files[
    V: AnyType
](
    req: Request,
    form: _FormData,
    name: StringSpan,
    mut errors: List[String],
    addr: Int,
):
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
        put(addr, _upload(req, last, form))
    elif reflect[V].name() == reflect[List[UInt8]].name():
        if len(mine) == 0:
            _missing[V](errors, "body", name, addr)
            return
        put(addr, _content(req, mine[len(mine) - 1]))
    elif K == K_LIST and conforms_to(V, Iterable):
        comptime E = V.IteratorType[ImmutAnyOrigin].Element
        comptime assert reflect[E].name() == reflect[UploadFile].name(), (
            "http_app.api: a File input is an UploadFile, a List of them, an"
            " Optional one, or bytes (List[UInt8]), or an Optional of those"
        )
        if len(mine) == 0:
            _missing[V](errors, "body", name, addr)
            return
        var files = List[UploadFile]()
        for k in range(len(mine)):
            if mine[k].file:
                files.append(_upload(req, mine[k], form))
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
        comptime assert False, (
            "http_app.api: a File input is an UploadFile, a List of them, an"
            " Optional one, or bytes (List[UInt8]), or an Optional of those"
        )


__async def _from_files_async[
    V: AnyType
](
    req: Request,
    form: _FormData,
    name: StringSpan,
    mut errors: List[String],
    addr: Int,
) raises:
    comptime if reflect[V].name() == reflect[List[UInt8]].name():
        var last = -1
        for k in range(len(form.parts)):
            ref part = form.parts[k]
            if (
                part.name == name
                and not (
                    part.file
                    and part.filename.byte_length() == 0
                    and part.n == 0
                )
                and not (not part.file and part.text.byte_length() == 0)
            ):
                last = k
        if last < 0:
            _missing[V](errors, "body", name, addr)
        elif form.streamed and form.parts[last].file:
            var bytes = __await form.files[form.parts[last].start].read_async(
                req.context()
            )
            put(addr, bytes^)
        else:
            put(addr, _content(req, form.parts[last]))
    elif kind[V]() == K_OPTIONAL and conforms_to(V, Iterable):
        comptime E = V.IteratorType[ImmutAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            var present = False
            for part in form.parts:
                if (
                    part.name == name
                    and not (
                        part.file
                        and part.filename.byte_length() == 0
                        and part.n == 0
                    )
                    and not (not part.file and part.text.byte_length() == 0)
                ):
                    present = True
            if not present:
                put(addr, Optional[E](None))
                return
            var slot = unsafe_alloc[E](1)
            try:
                __await _from_files_async[E](req, form, name, errors, Int(slot))
            except e:
                slot.unsafe_free()
                raise e^
            put(addr, Optional[E](slot.unsafe_take_pointee()))
            slot.unsafe_free()
    else:
        _from_files[V](req, form, name, errors, addr)


# Multipart grammar adapted from mojo-http 366c2d1 (Handoff 49).
# Native storage uses bounded helper threads and request-owned cleanup.
comptime _SPOOL_SIZE = 1024 * 1024
comptime _MAX_PART = 1024 * 1024
comptime _MAX_HEADERS = 8
comptime _MAX_HEADER_SIZE = 4224
comptime _INVALID = "Invalid multipart data."
comptime _S_START = 0
comptime _S_SKIP = 1
comptime _S_FIRST = 2
comptime _S_HEAD = 3
comptime _S_BODY = 4
comptime _S_DONE = 5
comptime _MAX_PARTS = 1000
comptime _MEMORY_BUDGET = 8 * 1024 * 1024


struct _Spool(Movable):
    var delim: List[UInt8]
    var state: Int
    var head_names: List[String]
    var head_values: List[List[UInt8]]
    var buf: List[UInt8]
    var consumed: Int
    var form: _FormData
    var name: String
    var file: Bool
    var filename: String
    var content_type: Optional[String]
    var data: List[UInt8]
    var size: Int
    var index: Int
    var path: String
    var fields: Int
    var files: Int
    var memory: Int

    def __init__(out self, boundary: StringSpan):
        self.delim = List[UInt8]("--".as_bytes())
        for byte in boundary.as_bytes():
            self.delim.append(byte)
        self.state = _S_START
        self.head_names = List[String]()
        self.head_values = List[List[UInt8]]()
        self.buf = List[UInt8]()
        self.consumed = 0
        self.form = _FormData()
        self.form.streamed = True
        self.name = String()
        self.file = False
        self.filename = String()
        self.content_type = None
        self.data = List[UInt8]()
        self.size = 0
        self.index = -1
        self.path = String()
        self.fields = 0
        self.files = 0
        self.memory = 0


def _find_in(
    b: List[UInt8], at: Int, needle: Span[UInt8, _], crlf: Bool
) -> Int:
    var extra = 2 if crlf else 0
    for i in range(at, len(b) - len(needle) - extra + 1):
        if crlf and (b[i] != 13 or b[i + 1] != 10):
            continue
        var same = True
        for j in range(len(needle)):
            if b[i + extra + j] != needle[j]:
                same = False
                break
        if same:
            return i
    return -1


def _next_delimiter(
    b: List[UInt8],
    at: Int,
    delim: Span[UInt8, _],
    crlf: Bool,
    end: Bool,
    absolute: Int,
    mut wait: Bool,
) -> Int:
    # Require a COMPLETE delimiter line. In particular --boundary--x stays
    # binary content, including when every suffix byte arrives separately.
    var i = at
    wait = False
    while True:
        var j = _find_in(b, i, delim, crlf)
        if j < 0:
            return -1
        if not crlf and not (
            absolute + j == 0 or (j >= 2 and b[j - 2] == 13 and b[j - 1] == 10)
        ):
            i = j + 1
            continue
        var after = j + len(delim) + (2 if crlf else 0)
        if after + 2 > len(b):
            wait = not end
            return j if wait else -1
        if b[after] == 13 and b[after + 1] == 10:
            return j
        if b[after] == 45 and b[after + 1] == 45:
            if after + 2 == len(b) and end:
                return j
            if after + 4 > len(b):
                wait = not end
                return j if wait else -1
            if b[after + 2] == 13 and b[after + 3] == 10:
                return j
        i = j + 1


def _new_part(mut sp: _Spool):
    sp.head_names = List[String]()
    sp.head_values = List[List[UInt8]]()


def _begin_part(mut sp: _Spool) raises:
    """Its headers are in: Starlette's checks, then its data."""
    var disposition = List[UInt8]()
    var content_type = Optional[String](None)
    for k in range(len(sp.head_names)):
        if sp.head_names[k] == "content-disposition":
            disposition = sp.head_values[k].copy()  # (the last one)
        elif sp.head_names[k] == "content-type" and not content_type:
            content_type = _text(
                StringSlice(unsafe_from_utf8=Span(sp.head_values[k]))
            )  # (the first)
    var name = _option(disposition, "name")
    if not name:
        raise HTTPException(
            400, 'The Content-Disposition header field "name" must be provided.'
        )
    sp.name = _text(StringSlice(unsafe_from_utf8=Span(name.value())))
    var filename = _option(disposition, "filename")
    sp.file = Bool(filename)
    if sp.file:
        sp.files += 1
        if sp.files > _MAX_PARTS:
            raise HTTPException(
                400,
                String(
                    "Too many files. Maximum number of files is ",
                    _MAX_PARTS,
                    ".",
                ),
            )
        sp.filename = _text(
            StringSlice(unsafe_from_utf8=Span(filename.value()))
        )
    else:
        sp.fields += 1
        if sp.fields > _MAX_PARTS:
            raise HTTPException(
                400,
                String(
                    "Too many fields. Maximum number of fields is ",
                    _MAX_PARTS,
                    ".",
                ),
            )
        sp.filename = String()
    sp.content_type = content_type^
    sp.data = List[UInt8]()
    sp.size = 0
    sp.index = -1
    sp.path = String()


__async def _sink(
    mut sp: _Spool, b: List[UInt8], start: Int, end: Int, req: Request
) raises:
    var n = end - start
    if n <= 0:
        return
    sp.size += n
    if not sp.file:
        if sp.size > _MAX_PART:
            raise HTTPException(400, "Part exceeded maximum size of 1024KB.")
        for k in range(start, end):
            sp.data.append(b[k])
        return
    if (
        sp.index < 0
        and sp.size <= _SPOOL_SIZE
        and sp.memory + sp.size <= _MEMORY_BUDGET
    ):
        for k in range(start, end):
            sp.data.append(b[k])
        return
    var context = req._ref.p[].context.value()
    if not sp.form.session:
        # Api lives at a stable address through dispatch and is retained by the
        # worker root. No mutable Api/worker borrow crosses this await.
        var manager = Pointer[_UploadManager, MutUntrackedOrigin](
            unsafe_from_address=req._ref.p[].api_uploads
        )
        if not req._ref.p[].api_uploads:
            raise Error("upload manager missing")
        sp.form.session = manager[].open(context)
    if sp.index < 0:
        for k in range(start, end):
            sp.data.append(b[k])
        var bytes = List[UInt8]()
        swap(bytes, sp.data)
        var result = __await sp.form.session.value().run(
            context, CREATE, bytes=bytes^
        )
        sp.index = result.index
        swap(sp.path, result.path)
    else:
        var bytes = List[UInt8](Span(b)[start:end])
        _ = __await sp.form.session.value().run(
            context, APPEND, sp.index, bytes^
        )


def _end_part(mut sp: _Spool):
    if sp.file:
        sp.form.parts.append(
            _Part(
                sp.name.copy(),
                True,
                String(),
                sp.filename.copy(),
                sp.content_type.copy(),
                len(sp.form.files),
                sp.size,
            )
        )
        var bytes = List[UInt8]()
        swap(bytes, sp.data)
        sp.memory += len(bytes)
        var file = UploadFile(
            sp.filename.copy(),
            sp.content_type.copy(),
            sp.size,
            bytes^,
            sp.path.copy(),
        )
        if sp.index >= 0:
            file._session = sp.form.session
            file._index = sp.index
        sp.form.files.append(file^)
    else:
        var text = _text(StringSlice(unsafe_from_utf8=Span(sp.data)))
        sp.form.fields.keys.append(sp.name.copy())
        sp.form.fields.values.append(text.copy())
        sp.form.parts.append(
            _Part(sp.name.copy(), False, text^, String(), None, 0, 0)
        )
        sp.data = List[UInt8]()


def _token(c: UInt8) -> Bool:
    """RFC 7230's tchar."""
    if (
        (c >= 0x30 and c <= 0x39)
        or (c >= 0x41 and c <= 0x5A)
        or (c >= 0x61 and c <= 0x7A)
    ):
        return True
    return (
        c == 0x21
        or (c >= 0x23 and c <= 0x27)
        or c == 0x2A
        or c == 0x2B
        or c == 0x2D
        or c == 0x2E
        or c == 0x5E
        or c == 0x5F
        or c == 0x60
        or c == 0x7C
        or c == 0x7E
    )


def _header_line(mut sp: _Spool, b: List[UInt8], i: Int) raises -> Int:
    """A header line at `i`: where the next one starts, or -1 to wait for
    more bytes (or an error)."""
    if len(sp.head_names) + 1 > _MAX_HEADERS:
        raise HTTPException(400, _INVALID)
    var j = i
    while j < len(b) and b[j] != 0x3A:
        if not _token(b[j]):
            raise HTTPException(400, _INVALID)
        j += 1
    if j == len(b):
        if j - i > _MAX_HEADER_SIZE:
            raise HTTPException(400, _INVALID)
    if j == i:
        raise HTTPException(400, _INVALID)  # a 0-length header name
    var size = j - i + 1
    var v = j + 1
    while v < len(b) and b[v] == 0x20:
        size += 1
        v += 1
    if size > _MAX_HEADER_SIZE:
        raise HTTPException(400, _INVALID)
    if v == len(b):
        return -1
    var cr = _index(b, 0x0D, v, len(b))
    var last = cr if cr >= 0 else len(b)
    if size + (last - v) > _MAX_HEADER_SIZE:
        raise HTTPException(400, _INVALID)
    if cr < 0 or cr + 1 >= len(b):
        return -1
    if b[cr + 1] != 0x0A:
        raise HTTPException(400, _INVALID)
    var name = String(StringSlice(unsafe_from_utf8=Span(b)[i:j])).lower()
    sp.head_names.append(name)
    sp.head_values.append(List[UInt8](Span(b)[v:cr]))
    return cr + 2


__async def _feed(
    mut sp: _Spool, var chunk: List[UInt8], req: Request, end: Bool = False
) raises:
    """The next bytes of the body."""
    for c in chunk:
        sp.buf.append(c)
    var b = List[UInt8]()
    swap(b, sp.buf)
    var i = 0
    var dl = len(sp.delim)
    var wait = False
    while True:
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
                    raise HTTPException(400, _INVALID)
            if have <= dl:
                break
            var c1 = b[i + dl]
            if c1 != 0x0D and c1 != 0x2D:
                raise HTTPException(400, _INVALID)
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
                raise HTTPException(400, _INVALID)
        elif sp.state == _S_HEAD:
            if i >= len(b):
                break
            if b[i] == 0x0D:
                if len(b) - i < 2:
                    break
                if b[i + 1] != 0x0A:
                    raise HTTPException(400, _INVALID)
                i += 2
                _begin_part(sp)
                sp.state = _S_BODY
                continue
            var next = _header_line(sp, b, i)
            if next < 0:
                break
            i = next
        elif sp.state == _S_BODY:
            var stop = _next_delimiter(
                b, i, Span(sp.delim), True, end, sp.consumed, wait
            )
            if stop < 0:
                var keep = max(i, len(b) - (dl + 5))
                __await _sink(sp, b, i, keep, req)
                i = keep
                break
            __await _sink(sp, b, i, stop, req)
            i = stop
            if wait:
                break
            _end_part(sp)
            i = stop + 2 + dl
            if b[i] == 45:
                sp.state = _S_DONE
            else:
                i += 2
                _new_part(sp)
                sp.state = _S_HEAD
        else:
            i = len(b)
            break
    sp.consumed += i
    if not end:
        for k in range(i, len(b)):
            sp.buf.append(b[k])


__async def _read_multipart(req: Request, mut form: _FormData) raises -> Int:
    var boundary = _option(req.header_bytes("content-type"), "boundary")
    if not boundary:
        raise HTTPException(400, "Missing boundary in multipart.")
    if len(boundary.value()) > 200:
        raise HTTPException(400, "Invalid multipart data.")
    var manager = Pointer[_UploadManager, MutUntrackedOrigin](
        unsafe_from_address=req._ref.p[].api_uploads
    )
    var limit = manager[].limit
    var sp = _Spool(StringSlice(unsafe_from_utf8=Span(boundary.value())))
    var total = 0
    var code = 0
    try:
        while True:
            var n = __await req.read()
            if n < 0:
                code = n
                break
            if n > limit - total:
                code = ERR_TOO_LARGE
                break
            total += n
            __await _feed(
                sp,
                List[UInt8](req.chunk_bytes()) if n else List[UInt8](),
                req,
                end=n == 0,
            )
            if n == 0:
                break
    except e:
        swap(form, sp.form)
        raise e^
    # An incomplete part is absent, matching the buffered/native contract.
    # Any partial disk file is still owned by the session for cleanup.
    swap(form, sp.form)
    return code


def _last(fields: _Query, name: StringSpan) -> Optional[String]:
    """The last value of `name` in `fields`, or None."""
    var k = len(fields.keys) - 1
    while k >= 0:
        if fields.keys[k] == name:
            return fields.values[k].copy()
        k -= 1
    return None


def _constrain[
    FT: Checked, V: AnyType
](
    text: StringSpan,
    location: StaticString,
    name: StringSpan,
    mut errors: List[String],
):
    """FT's constraints on the V just read from `text` without an error."""
    comptime K = kind[V]()
    comptime if K == K_OPTIONAL and conforms_to(V, Iterable):
        comptime E = V.IteratorType[ImmutAnyOrigin].Element
        _constrain[FT, E](text, location, name, errors)
    elif K == K_INT or K == K_FLOAT:
        var loc = _loc(location, name, -1)
        comptime float = K == K_FLOAT
        var iv = 0
        _ = int_text(text, iv)
        var v = float_text(text).or_else(0.0) if float else Float64(iv)
        var input = quote(text)
        comptime if FT.at_most != _HIGH:
            if (not (v <= Float64(FT.at_most))) if float else (iv > FT.at_most):
                errors.append(
                    bound_error(
                        "less_than_equal",
                        "less than or equal to",
                        "le",
                        FT.at_most,
                        float,
                        loc,
                        input,
                    )
                )
                return
        comptime if FT.below != _HIGH:
            if (not (v < Float64(FT.below))) if float else (iv >= FT.below):
                errors.append(
                    bound_error(
                        "less_than",
                        "less than",
                        "lt",
                        FT.below,
                        float,
                        loc,
                        input,
                    )
                )
                return
        comptime if FT.at_least != _LOW:
            if (not (v >= Float64(FT.at_least))) if float else (
                iv < FT.at_least
            ):
                errors.append(
                    bound_error(
                        "greater_than_equal",
                        "greater than or equal to",
                        "ge",
                        FT.at_least,
                        float,
                        loc,
                        input,
                    )
                )
                return
        comptime if FT.above != _LOW:
            if (not (v > Float64(FT.above))) if float else (iv <= FT.above):
                errors.append(
                    bound_error(
                        "greater_than",
                        "greater than",
                        "gt",
                        FT.above,
                        float,
                        loc,
                        input,
                    )
                )
                return
    elif K == K_STRING:
        var n = chars(text)
        comptime if FT.shortest >= 0:
            if n < FT.shortest:
                errors.append(
                    length_error(
                        True, FT.shortest, _loc(location, name, -1), quote(text)
                    )
                )
                return
        comptime if FT.longest >= 0:
            if n > FT.longest:
                errors.append(
                    length_error(
                        False, FT.longest, _loc(location, name, -1), quote(text)
                    )
                )
                return
        comptime if FT.matching != NO_PATTERN:
            if not matches[FT.matching](text):
                errors.append(
                    pattern_error(
                        FT.matching, _loc(location, name, -1), quote(text)
                    )
                )


def _input[
    FT: Checked, V: AnyType
](
    text: Optional[String],
    location: StaticString,
    name: StringSpan,
    mut errors: List[String],
    addr: Int,
):
    """An input from its text (None: absent): the default, None or a missing
    error when absent; else read as a V, then checked against FT."""
    if not text:
        comptime if FT.fallback != NO_DEFAULT:
            var ignored = List[String]()  # checked when the route was added
            _from_text[V](FT.fallback, ignored, location, name, -1, addr)
        else:
            _missing[V](errors, location, name, addr)
        return
    var t = text.value().copy()
    var before = len(errors)
    _from_text[V](t, errors, location, name, -1, addr)
    if len(errors) == before:
        _constrain[FT, V](t, location, name, errors)


def _plain(s: StringSpan, plus: Bool) -> Bool:
    """ASCII with nothing to decode: usable as it is."""
    for b in s.as_bytes():
        if b >= 0x80 or b == 0x25 or (plus and b == 0x2B):
            return False
    return True


def _loc(location: StaticString, name: StringSpan, index: Int) -> String:
    """An error's location: `"query","tags",2`."""
    var out = quote(location)
    if name.byte_length() > 0:
        out += ","
        out += quote(name)
    if index >= 0:
        out += ","
        out += String(index)
    return out^


def _missing[
    T: AnyType
](
    mut errors: List[String],
    location: StaticString,
    name: StringSpan,
    addr: Int,
):
    """An absent input: None if optional, else an error."""
    comptime if kind[T]() != K_OPTIONAL:
        errors.append(
            error_json(
                "missing", _loc(location, name, -1), "Field required", "null"
            )
        )
    zero[T](addr)


def _from_text[
    T: AnyType
](
    raw: StringSpan,
    mut errors: List[String],
    location: StaticString,
    name: StringSpan,
    index: Int,
    addr: Int,
):
    """A path parameter, query parameter or field value (decoded), as a T."""
    comptime K = kind[T]()
    comptime if K == K_STRING:
        put(addr, String(raw))
    elif K == K_INT:
        var v = 0
        var how = int_text(raw, v)
        if how == INT_SIZE:
            errors.append(
                error_json(
                    "int_parsing_size",
                    _loc(location, name, index),
                    (
                        "Unable to parse input string as an integer, exceeded"
                        " maximum size"
                    ),
                    quote(raw),
                )
            )
        elif how != INT_OK:
            errors.append(
                error_json(
                    "int_parsing",
                    _loc(location, name, index),
                    (
                        "Input should be a valid integer, unable to parse"
                        " string as an integer"
                    ),
                    quote(raw),
                )
            )
        put(addr, v)
    elif K == K_FLOAT:
        var v = float_text(raw)
        if not v:
            errors.append(
                error_json(
                    "float_parsing",
                    _loc(location, name, index),
                    (
                        "Input should be a valid number, unable to parse string"
                        " as a number"
                    ),
                    quote(raw),
                )
            )
        put(addr, v.or_else(0))
    elif K == K_BOOL:
        var v = parse_bool(raw)
        if not v:
            errors.append(
                error_json(
                    "bool_parsing",
                    _loc(location, name, index),
                    (
                        "Input should be a valid boolean, unable to interpret"
                        " input"
                    ),
                    quote(raw),
                )
            )
        put(addr, v.or_else(False))
    elif K == K_CHOICE and conforms_to(T, Choice):
        if not is_choice[T](raw):
            errors.append(
                choice_error[T](_loc(location, name, index), quote(raw))
            )
        put(addr, T(String(raw)))
    elif K == K_DATE:
        var d = Date(1970, 1, 1)
        var why = Invalid()
        if not date_from_text(raw, d, why):
            errors.append(
                invalid_error(why, _loc(location, name, index), quote(raw))
            )
        put(addr, d)
    elif K == K_DATETIME:
        var dt = DateTime(1970, 1, 1)
        var why = Invalid()
        if not datetime_from_text(raw, dt, why):
            errors.append(
                invalid_error(why, _loc(location, name, index), quote(raw))
            )
        put(addr, dt)
    elif K == K_UUID:
        var u = UUID(0, 0)
        var why = Invalid()
        if not uuid_from_text(raw, u, why):
            errors.append(
                invalid_error(why, _loc(location, name, index), quote(raw))
            )
        put(addr, u)
    elif K == K_INT_CHOICE and conforms_to(T, IntChoice):
        # An integer's text ("2", "02", "2.0"), then one of the values.
        var n = 0
        var how = int_text(raw, n)
        var v = Optional[Int](n) if how == INT_OK else Optional[Int](None)
        if how == INT_SIZE and T.choice_name.byte_length() > 0:
            # An IntEnum's value past 64 bits: Pydantic's int_parsing_size (an
            # integer Literal compares the text, so its error is its own).
            errors.append(
                error_json(
                    "int_parsing_size",
                    _loc(location, name, index),
                    (
                        "Unable to parse input string as an integer, exceeded"
                        " maximum size"
                    ),
                    quote(raw),
                )
            )
        elif not v or not is_int_choice[T](v.value()):
            errors.append(
                int_choice_error[T](_loc(location, name, index), quote(raw))
            )
        put(addr, T(v.or_else(0)))
    elif K == K_OPTIONAL and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmutAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            var slot = unsafe_alloc[E](1)
            _from_text[E](raw, errors, location, name, index, Int(slot))
            put(addr, Optional[E](slot.unsafe_take_pointee()))
            slot.unsafe_free()
    elif K == K_LIST and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmutAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            var slot = unsafe_alloc[E](1)
            _from_text[E](raw, errors, location, name, 0, Int(slot))
            var lst = List[E]()
            lst.append(slot.unsafe_take_pointee())
            slot.unsafe_free()
            put(addr, lst^)
    else:
        comptime assert False, (
            "mojo_http.api: a path, query or header input is a String, Int,"
            " Float64, Bool, Date, DateTime, UUID, an Enum or OneOf, or an"
            " Optional or List of one"
        )


def _from_query[
    T: AnyType
](q: _Query, name: StringSpan, mut errors: List[String], addr: Int):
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
                    _from_text[E](
                        q.values[k], errors, "query", name, idx, Int(slot)
                    )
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


def _body_bytes[
    T: AnyType
](whole: Span[UInt8, _], mut errors: List[String], addr: Int):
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


def _prepare_json(req: Request, mut errors: List[String]) -> Bool:
    """Check JSON syntax once before running any body-dependent resolver.

    Request owns the byte buffer throughout this synchronous scan. Readers
    created later borrow the same bytes and decode each required value.
    """
    var whole = req.body_bytes()
    if len(whole) == 0:
        return True
    var b = whole
    if len(b) >= 3 and b[0] == 0xEF and b[1] == 0xBB and b[2] == 0xBF:
        b = whole[3:]
    try:
        _ = StringSlice(from_utf8=b)
    except:
        var r = JsonReader("", "body")
        r.fail("Invalid UTF-8")
        errors.append(r.invalid())
        return False
    var r = JsonReader(span(Int(b.unsafe_ptr()), len(b)), "body")
    r.skip()
    r.finish()
    if r.fatal:
        errors.append(r.invalid())
        return False
    return True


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


def _body_names[T: AnyType](mut names: List[String], mut embed: Bool):
    """T's body inputs, then its dependencies', depth-first, each name once
    (FastAPI's order: the route's own first)."""
    comptime fields = reflect[T].field_names()
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime if conforms_to(types[i], Input):
            comptime if types[i].source == _BODY:
                var name = materialize[fields[i]]()
                if name not in names:
                    names.append(name)
                comptime if types[i].embedded:
                    embed = True
    comptime for i in range(reflect[T].field_count()):
        comptime if conforms_to(types[i], _Depending):
            comptime if _with_inputs[types[i].Dep]():
                _body_names[types[i].Dep](names, embed)


def _embedded[R: AnyType]() -> Bool:
    """Whether route R's body is embedded: worked out once per process."""
    comptime G = _Global[
        "http_app.api.body:" + reflect[R].name(), _body_plan[R]
    ]
    try:
        return G.get_or_create_ptr()[].embed
    except:
        abort("http_app.api: could not initialize body plan")


def _from_member[
    T: AnyType
](
    req: Request,
    name: StringSpan,
    mut bad: Bool,
    mut errors: List[String],
    addr: Int,
):
    """An embedded body's member `name`, as a T, its errors under "body" and
    the name. A body that isn't an object, or lacks the member, has it
    missing; malformed JSON is reported once per request, by its first body
    input. A repeated key: the last one, as Python's json reads it."""
    var whole = req.body_bytes()
    var b = whole
    if len(b) >= 3 and b[0] == 0xEF and b[1] == 0xBB and b[2] == 0xBF:
        b = whole[3:]
    if bad:
        zero[T](addr)
        return
    try:
        _ = StringSlice(from_utf8=b)
    except:
        var r = JsonReader("", "body")
        r.fail("Invalid UTF-8")
        errors.append(r.invalid())
        bad = True
        zero[T](addr)
        return
    var text = span(Int(b.unsafe_ptr()), len(b))
    var at = -1
    if len(b) > 0:
        var r = JsonReader(text, "body")
        at = r.member_at(name)
        if r.fatal:
            errors.append(r.invalid())
            bad = True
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


def _json_body[
    R: AnyType
](op_id: StringSpan, mut s: Schemas, extras: List[_Extra]) -> String:
    """The requestBody of a route with JSON body inputs, its own or its
    dependencies' (empty if it has none): the one input's schema, or, when
    embedded, FastAPI's `Body_<operation id>` component."""
    var props = String()
    var required = String()
    var single = String()
    var optional = False
    var names = List[String]()
    _own_body_schemas[R](s, props, required, single, optional, names)
    for entry in extras:
        entry.body_schema(s, props, required, single, optional, names)
    _dependency_body_schemas[R](s, props, required, single, optional, names)
    if len(names) == 0:
        return String()
    var all_names = List[String]()
    var embed = False
    _graph_bodies[R](0, all_names, embed)
    for entry in extras:
        entry.bodies(0, all_names, embed)
    if not (embed or len(all_names) > 1):
        # Alone, titled after its input, as FastAPI does (a model's
        # reference isn't).
        var sch = with_title(single, title(names[0]), field=False)
        return String(
            ',"requestBody":{"content":{"application/json":{"schema":',
            sch,
            "}}",
            "" if optional else ',"required":true',
            "}",
        )
    var name = String("Body_", op_id)
    var body = String('{"properties":{', props, '},"type":"object"')
    if required.byte_length() > 0:
        body += String(',"required":[', required, "]")
    body += String(',"title":', quote(name), "}")
    s.add(name, name.copy(), body^)
    # FastAPI writes `required` only when it's true.
    return String(
        ',"requestBody":{"content":{"application/json":{"schema":{"$ref":"#/components/schemas/',
        name,
        '"}}}',
        ',"required":true' if required.byte_length() > 0 else "",
        "}",
    )


def _own_body_schemas[
    T: AnyType
](
    mut s: Schemas,
    mut props: String,
    mut required: String,
    mut single: String,
    mut optional: Bool,
    mut names: List[String],
):
    """`_body_names`' walk, with each input's schema: as a property (and in
    `required` unless optional), and the last one's alone in `single`."""
    comptime fields = reflect[T].field_names()
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime if conforms_to(types[i], Input):
            comptime if types[i].source == _BODY:
                var name = materialize[fields[i]]()
                if name not in names:
                    names.append(name.copy())
                    comptime is_optional = kind[types[i].Value]() == K_OPTIONAL
                    single = schema[types[i].Value](s)
                    optional = is_optional
                    props += String(
                        "," if props.byte_length() > 0 else "",
                        quote(name),
                        ":",
                        with_title(single.copy(), title(name)),
                    )
                    comptime if not is_optional:
                        required += String(
                            "," if required.byte_length() > 0 else "",
                            quote(name),
                        )


def _dependency_body_schemas[
    T: AnyType
](
    mut s: Schemas,
    mut props: String,
    mut required: String,
    mut single: String,
    mut optional: Bool,
    mut names: List[String],
):
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime if conforms_to(types[i], _Depending):
            comptime if _with_inputs[types[i].Dep]():
                _body_schemas[types[i].Dep](
                    s, props, required, single, optional, names
                )


def _body_schemas[
    T: AnyType
](
    mut s: Schemas,
    mut props: String,
    mut required: String,
    mut single: String,
    mut optional: Bool,
    mut names: List[String],
):
    _own_body_schemas[T](s, props, required, single, optional, names)
    _dependency_body_schemas[T](s, props, required, single, optional, names)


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


def _field[
    R: AnyType, i: Int
](
    req: Request,
    res: Response,
    mut query: Optional[_Query],
    mut cookies: Optional[_Query],
    mut form: Optional[_FormData],
    body_embedded: Bool,
    mut body_bad: Bool,
    mut errors: List[String],
    base: Int,
) raises:
    comptime names = reflect[R].field_names()
    comptime types = reflect[R].field_types()
    comptime FT = types[i]
    var a = base + reflect[R].field_offset[index=i]()
    comptime if conforms_to(FT, Input):
        comptime V = FT.Value
        var va = a + reflect[FT].field_offset[index=0]()
        var name = materialize[names[i]]()
        comptime if FT.source == _PATH and conforms_to(FT, Checked):
            var raw = req.param(name)
            var text = String(raw) if _plain(raw, False) else unquote(
                raw, False
            )
            _input[FT, V](text, "path", name, errors, va)
        elif FT.source == _QUERY and conforms_to(FT, Checked):
            if not query:
                query = _Query(req.query())
            comptime if kind[V]() == K_LIST:
                _from_query[V](query.value(), name, errors, va)
            else:
                _input[FT, V](
                    _last(query.value(), name), "query", name, errors, va
                )
        elif FT.source == _HEADER and conforms_to(FT, Checked):
            var h = header_name(name)
            var text = Optional[String](
                _latin1(req.header_bytes(h))
            ) if req.has_header(h) else Optional[String](None)
            _input[FT, V](text, "header", h, errors, va)
        elif FT.source == _COOKIE and conforms_to(FT, Checked):
            if not cookies:
                cookies = _cookies(req)
            _input[FT, V](
                _last(cookies.value(), name), "cookie", name, errors, va
            )
        elif FT.source == _FORM and conforms_to(FT, Checked):
            comptime assert kind[V]() != K_LIST, (
                "http_app.api: a Form input is a String, Int, Float64, Bool, or"
                " an Optional of one"
            )
            if not form:
                form = _form(req)
            var text = _last(form.value().fields, name)
            if text and text.value().byte_length() == 0:
                text = None  # an empty form field is absent, as in FastAPI
            _input[FT, V](text, "body", name, errors, va)
        elif FT.source == _FILE:
            if not form:
                form = _form(req)
            _from_files[V](req, form.value(), name, errors, va)
        elif FT.source == _BODY:
            if body_embedded:
                _from_member[V](req, name, body_bad, errors, va)
            else:
                _from_body[V](req, errors, va)
        elif FT.source == _DEPENDS:
            abort("dependency field was not prepared in the request cache")
        elif FT.source == _STATE:
            put(a, State[V](req))
    elif reflect[FT].name() == reflect[Request].name():
        put(a, req)
    elif reflect[FT].name() == reflect[Response].name():
        put(a, res)
    elif reflect[FT].name() == reflect[SecurityScopes].name():
        abort("security scopes were not prepared")
    else:
        comptime assert False, (
            "http_app.api: a route's fields are inputs (Path, Query, Header,"
            " Cookie, Form, File, Body, Depends, State), or the Request or"
            " Response"
        )


struct _Dependencies(Movable):
    var values: ValueCache
    var errors: List[String]
    var query: Optional[_Query]
    var cookies: Optional[_Query]
    var body_embedded: Bool
    var body_bad: Bool
    var body_present: Bool
    var overrides: Int
    var needs_cleanup: Bool
    var has_forms: Bool

    def __init__(out self, embedded: Bool = False):
        self.values = ValueCache()
        self.errors = List[String]()
        self.query = None
        self.cookies = None
        self.body_embedded = embedded
        self.body_bad = False
        self.body_present = False
        self.overrides = 0
        self.needs_cleanup = False
        self.has_forms = False


def _owns_cleanup[D: AnyType]() -> Bool:
    return conforms_to(D, Cleanup) or conforms_to(D, AsyncCleanup)


def _lifetime[FT: _Depending]() -> Int:
    return 1 if FT.lifetime == "function" else 0


def _has_cleanup[R: AnyType]() -> Bool:
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, _Depending):
            comptime if _owns_cleanup[FT.Dep]():
                return True
            elif _with_inputs[FT.Dep]():
                comptime if _has_cleanup[FT.Dep]():
                    return True
    return False


def _bind_cleanup[T: AnyType](mut value: T, call: CleanupContext, request: Int):
    """Rebind only retained value fields, never shared pointees or App state.

    Copies made before this call keep their request lifetime. Copies made in
    the hook retain this call identity and cannot attach to a later hook.
    Opaque pointers are not traversed. Reflected records, Lists and Optionals
    preserve the same rule for their directly owned fields/elements.
    """
    comptime if conforms_to(T, _CleanupResource):
        value._bind_cleanup(call, request)
    elif T == Request or T == Response or T == Context or T == CleanupContext:
        pass
    elif reflect[T].base_name() == "List" and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmutAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            comptime assert T == List[E], "cleanup container must be List"
            var items = Pointer(to=value).unsafe_bitcast[List[E]]()
            for i in range(len(items[])):
                _bind_cleanup(items[][i], call, request)
    elif reflect[T].base_name() == "Optional" and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmutAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            comptime assert (
                T == Optional[E]
            ), "cleanup container must be Optional"
            var item = Pointer(to=value).unsafe_bitcast[Optional[E]]()
            if item[]:
                _bind_cleanup(item[].value(), call, request)
    elif reflect[T].is_struct():
        comptime base = reflect[T].base_name()
        # An address-owning/shared service is a boundary, not a reflected
        # record. Traversing its internals could revive another request's data.
        comptime if (
            base != "String"
            and base != "Pointer"
            and base != "OwnedPointer"
            and base != "UnsafePointer"
            and base != "SIMD"
            and base != "Dict"
            and not reflect[T].name().startswith("runtime.")
            and not reflect[T].name().startswith("net.")
            and not reflect[T].name().startswith("fs.")
            and not reflect[T].name().startswith("http_client.")
        ):
            comptime for i in range(reflect[T].field_count()):
                _bind_cleanup(reflect[T].field_ref[i](value), call, request)


__async def _invoke_cleanup[
    D: _DependencyValue
](
    node_address: Int,
    value_address: Int,
    ending: Ending,
    context: CleanupContext,
    request: Int,
) raises:
    var node = Pointer[D, MutUntrackedOrigin](unsafe_from_address=node_address)
    var value = Pointer[D.Out, MutUntrackedOrigin](
        unsafe_from_address=value_address
    )
    _bind_cleanup(node[], context, request)
    if node_address != value_address:
        _bind_cleanup(value[], context, request)
    comptime if conforms_to(D, AsyncCleanup):
        __await node[].cleanup(value[], ending, context)
    elif conforms_to(D, Cleanup):
        node[].cleanup(value[], ending)
    else:
        comptime assert False, "cleanup callback requires a cleanup trait"


def _cleanup_function[D: _DependencyValue]() -> Optional[CleanupFunction]:
    comptime if _owns_cleanup[D]():
        return _invoke_cleanup[D]
    return None


def _response_complete(handle: Ref) -> Bool:
    if handle.p[].h1:
        return (
            handle.p[].h1.value().pointer[].finished
            and not handle.p[].h1.value().pointer[].queued_bytes
        )
    if handle.p[].h2:
        var native = handle.p[].h2.value()
        return native.response_flushed()
    if handle.p[].h3:
        var native = handle.p[].h3.value()
        return native.response_flushed()
    return False


def _refresh_ending(
    mut ending: Ending, handle: Ref, code: Int, check_request: Bool = True
):
    if (
        (check_request and handle.p[].context.value().is_cancelled())
        or code == ERR_CANCELLED
        or (
            code == ERR_CLOSED
            and (not ending.failed or handle.p[].io_error == ERR_CLOSED)
        )
    ):
        ending.failed = True
        ending.cancelled = True
        ending.status = 0
        ending.message = "request cancelled"
    elif code and not ending.failed:
        ending.failed = True
        ending.status = 0
        ending.message = String("response I/O failed: ", code)


__async def _cleanup_phase(
    mut deps: _Dependencies,
    handle: Ref,
    task: TaskContext[Int],
    lifetime: Int,
    deadline: Int,
    mut ending: Ending,
    replace_response: Bool,
    var code: Int,
) -> Int:
    # The cache no longer grows here. Entries own both payload allocations;
    # no borrow of the worker, App or entry spans application callbacks.
    for i in range(len(deps.values.entries) - 1, -1, -1):
        if (
            deps.values.entries[i].lifetime != lifetime
            or not deps.values.entries[i].cleanup
            or deps.values.entries[i].cleaned
        ):
            continue
        deps.values.entries[i].cleaned = True
        var callback = deps.values.entries[i].cleanup.value()
        var value = Int(deps.values.entries[i].value.value().pointer)
        var node = Int(
            deps.values.entries[i].node.value().pointer
        ) if deps.values.entries[i].node else value
        # Once the response attempt ends, its outcome is fixed. A client may
        # close a successful connection while release is still waiting. Only
        # this cleanup task/phase can add cancellation after that boundary.
        _refresh_ending(ending, handle, code, replace_response)
        if task.is_cancelled() or (
            deadline != 0 and perf_counter_ns() >= deadline
        ):
            ending = Ending(
                True, True, 0, String("cleanup cancelled"), ending.committed
            )
        if replace_response:
            ending.committed = handle.p[].committed
        var call = _CleanupCall(task, deadline)
        try:
            __await callback(node, value, ending, call.context(), Int(handle.p))
        except e:
            var message = String(e)
            ending = _error_ending(message, ending.committed)
            _refresh_ending(ending, handle, code, replace_response)
            if task.is_cancelled() or (
                deadline != 0 and perf_counter_ns() >= deadline
            ):
                ending = Ending(
                    True, True, 0, String("cleanup cancelled"), ending.committed
                )
            if (
                replace_response
                and not ending.cancelled
                and not ending.committed
            ):
                handle.p[].response.clear()
                handle.p[].response_field_count = 0
                handle.p[].field_bytes = 0
                handle.p[].declared_length = -1
                handle.p[].overflow = False
                _send_error(Response(handle), message, "dependency cleanup")
            else:
                print("http_app.api cleanup: ", message, file=stderr)
                if (
                    replace_response
                    and not _response_complete(handle)
                    and not code
                ):
                    code = ERR_CLOSED
        call.close()
        _ = call^
    return code


struct _RequestCleanup(Movable):
    var deps: _Dependencies
    var form: Optional[_FormData]
    var ending: Ending
    var before_error: Bool

    def __init__(
        out self,
        var deps: _Dependencies,
        var form: Optional[_FormData],
        var ending: Ending,
        before_error: Bool,
    ):
        self.deps = deps^
        self.form = form^
        self.ending = ending^
        self.before_error = before_error


__async def _finalize_api(
    address: Int,
    handle: Ref,
    task: TaskContext[Int],
    code: Int,
    committed: Bool,
    deadline: Int,
) -> Int:
    # Adapter/FinalizerJob owns this payload across the callback and joins
    # before releasing the worker App, native request slot or its spool service.
    var p = Pointer[_RequestCleanup, MutUntrackedOrigin](
        unsafe_from_address=address
    )
    p[].ending.committed = committed
    _refresh_ending(p[].ending, handle, code, False)
    var result = __await _cleanup_phase(
        p[].deps, handle, task, 0, deadline, p[].ending, p[].before_error, code
    )
    if p[].form and p[].form.value().session:
        try:
            __await p[].form.value().session.value().close(
                task, deadline=Optional[Int](deadline) if deadline else None
            )
        except e:
            print("http_app.api upload cleanup: ", e, file=stderr)
    return result


def _with_inputs[T: AnyType]() -> Bool:
    return (
        conforms_to(T, Inputs)
        or conforms_to(T, Resolver)
        or conforms_to(T, AsyncResolver)
    )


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


def _child_scopes[FT: _Depending](above: StringSpan) -> String:
    comptime if FT.scoped:
        return _merge_scopes(above, FT.own_scopes())
    return String(above)


def _scope_key[FT: _Depending](scopes: StringSpan) -> String:
    """The scopes' part of the dependency's key: sorted, if it uses them."""
    comptime if _uses_scopes[FT]():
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
    return String()


def _async_node[D: AnyType]() -> Bool:
    comptime if _owns_cleanup[D]():
        return True
    comptime if conforms_to(D, AsyncDependency) or conforms_to(
        D, AsyncResolver
    ):
        return True
    comptime if _with_inputs[D]():
        return _async_dependencies[D]()
    return False


def _async_dependencies[R: AnyType]() -> Bool:
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime if conforms_to(types[i], _Depending):
            comptime if _async_node[types[i].Dep]():
                return True
    return False


def _has_forms[R: AnyType]() -> Bool:
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime if conforms_to(types[i], Input):
            comptime if types[i].source == _FILE or types[i].source == _FORM:
                return True
        comptime if conforms_to(types[i], _Depending):
            comptime if _with_inputs[types[i].Dep]():
                comptime if _has_forms[types[i].Dep]():
                    return True
    return False


def _error_group[FT: AnyType]() -> Int:
    comptime if conforms_to(FT, Input):
        comptime if FT.source == _PATH:
            return 0
        elif FT.source == _QUERY:
            return 1
        elif FT.source == _HEADER:
            return 2
        elif FT.source == _COOKIE:
            return 3
    return 4


def _cached_input[R: AnyType, FT: AnyType]() -> Bool:
    comptime if _with_inputs[R]() and conforms_to(FT, Input):
        return FT.source != _DEPENDS and FT.source != _STATE
    return False


def _load_field[
    R: Movable & Deinitable, i: Int
](mut deps: _Dependencies, mut fields: Fields[R], scopes: String = "",) -> Int:
    """0 needs parsing; 1 is ready; -1 failed validation/resolution.

    A failed dependency leaves its field uninitialized. Invalid parsed input
    values still own an initialized placeholder, tracked by Fields separately.
    """
    comptime FT = reflect[R].field_types()[i]
    var address = Int(fields.pointer) + reflect[R].field_offset[index=i]()
    comptime if conforms_to(FT, _Depending):
        var k = deps.values.find(
            reflect[FT.Dep].name(),
            _resolved_scope_key[FT](deps.overrides, _child_scopes[FT](scopes)),
            lifetime=_resolved_lifetime[FT](deps.overrides),
        )
        if k >= 0 and deps.values.entries[k].ok:
            put(
                address + reflect[FT].field_offset[index=0](),
                deps.values.copy_value[FT.Value](k),
            )
            fields.initialized[i] = True
            return 1
        return -1
    elif conforms_to(FT, Input) and _cached_input[R, FT]():
        var k = deps.values.find(reflect[R].name(), field=i)
        if k >= 0:
            put(address, deps.values.copy_value[FT](k))
            fields.initialized[i] = True
            return 1 if deps.values.entries[k].ok else -1
    elif reflect[FT].name() == reflect[SecurityScopes].name():
        put(address, SecurityScopes(_split_scopes(scopes), scopes))
        fields.initialized[i] = True
        return 1
    return 0


def _finish_field[
    R: Movable & Deinitable, i: Int
](
    mut deps: _Dependencies,
    mut fields: Fields[R],
    errors: List[String],
    mut groups: Array[List[String], 5],
) -> Bool:
    comptime FT = reflect[R].field_types()[i]
    fields.initialized[i] = True
    var ok = len(errors) == 0
    comptime if conforms_to(FT, Input) and _cached_input[R, FT]():
        var address = Int(fields.pointer) + reflect[R].field_offset[index=i]()
        var value = Pointer[FT, ImmUntrackedOrigin](
            unsafe_from_address=address
        )[].copy()
        deps.values.store(reflect[R].name(), value^, ok, field=i)
    for error in errors:
        groups[_error_group[FT]()].append(error.copy())
    return ok


def _append_errors(mut deps: _Dependencies, groups: Array[List[String], 5]):
    for group in groups:
        for error in group:
            deps.errors.append(error.copy())


def _fill[
    R: Movable & Deinitable
](
    req: Request,
    res: Response,
    mut deps: _Dependencies,
    mut form: Optional[_FormData],
    mut fields: Fields[R],
    scopes: String = "",
) raises -> Bool:
    var complete = True
    var groups = Array[List[String], 5](fill=List[String]())
    comptime for i in range(reflect[R].field_count()):
        var loaded = _load_field[R, i](deps, fields, scopes)
        if loaded == 0:
            var errors = List[String]()
            _field[R, i](
                req,
                res,
                deps.query,
                deps.cookies,
                form,
                deps.body_embedded,
                deps.body_bad,
                errors,
                Int(fields.pointer),
            )
            if not _finish_field[R, i](deps, fields, errors, groups):
                complete = False
        elif loaded < 0:
            complete = False
    _append_errors(deps, groups)
    return complete


__async def _fill_async[
    R: Movable & Deinitable
](
    req: Request,
    res: Response,
    mut deps: _Dependencies,
    mut form: Optional[_FormData],
    mut fields: Fields[R],
    scopes: String = "",
) raises -> Bool:
    var complete = True
    var groups = Array[List[String], 5](fill=List[String]())
    comptime for i in range(reflect[R].field_count()):
        if req.context().cancelled():
            raise Error("request cancelled")
        var loaded = _load_field[R, i](deps, fields, scopes)
        if loaded == 0:
            var errors = List[String]()
            comptime FT = reflect[R].field_types()[i]
            comptime if conforms_to(FT, Input):
                comptime if FT.source == _FILE:
                    if not form:
                        form = _form(req)
                    var address = (
                        Int(fields.pointer)
                        + reflect[R].field_offset[index=i]()
                        + reflect[FT].field_offset[index=0]()
                    )
                    __await _from_files_async[FT.Value](
                        req,
                        form.value(),
                        materialize[reflect[R].field_names()[i]](),
                        errors,
                        address,
                    )
                else:
                    _field[R, i](
                        req,
                        res,
                        deps.query,
                        deps.cookies,
                        form,
                        deps.body_embedded,
                        deps.body_bad,
                        errors,
                        Int(fields.pointer),
                    )
            else:
                _field[R, i](
                    req,
                    res,
                    deps.query,
                    deps.cookies,
                    form,
                    deps.body_embedded,
                    deps.body_bad,
                    errors,
                    Int(fields.pointer),
                )
            if not _finish_field[R, i](deps, fields, errors, groups):
                complete = False
        elif loaded < 0:
            complete = False
    _append_errors(deps, groups)
    return complete


def _resolve[
    FT: _Depending
](
    req: Request,
    res: Response,
    mut deps: _Dependencies,
    mut form: Optional[_FormData],
    scopes: String = "",
) raises:
    var child = _child_scopes[FT](scopes)
    var key = _resolved_scope_key[FT](deps.overrides, child)
    var lifetime = _resolved_lifetime[FT](deps.overrides)
    if deps.values.find(reflect[FT.Dep].name(), key, lifetime=lifetime) >= 0:
        return
    var at = _override_index(deps.overrides, reflect[FT.Dep].name())
    if at >= 0:
        var entry = _override_entry(deps.overrides, at)
        entry.resolve(
            req, res, deps, form, reflect[FT.Dep].name(), child, key, lifetime
        )
    else:
        _resolve_value[FT.Dep](
            req, res, deps, form, reflect[FT.Dep].name(), child, key, lifetime
        )


def _resolve_value[
    D: _DependencyValue
](
    req: Request,
    res: Response,
    mut deps: _Dependencies,
    mut form: Optional[_FormData],
    original: StaticString,
    child: String,
    key: String,
    lifetime: Int,
) raises:
    comptime if conforms_to(D, AsyncDependency) or conforms_to(
        D, AsyncResolver
    ):
        raise Error("async dependency requires async dispatch")
    elif conforms_to(D, Dependency):
        comptime assert (
            reflect[D.Out].name() == reflect[D].name()
        ), "Dependency.Out is the dependency itself"
        deps.values.store(
            original,
            D.resolve(req),
            scope=key,
            lifetime=lifetime,
            cleanup=_cleanup_function[D](),
        )
    elif conforms_to(D, SecurityScheme):
        deps.values.store(
            original,
            D.authenticate(req),
            scope=key,
            lifetime=lifetime,
            cleanup=_cleanup_function[D](),
        )
    elif _with_inputs[D]():
        _walk[D](req, res, deps, form, child)
        var fields = Fields[D]()
        if not _fill[D](req, res, deps, form, fields, child):
            deps.values.fail(original, key, lifetime=lifetime)
            return
        var node = fields.take()
        comptime if conforms_to(D, Inputs):
            comptime assert (
                reflect[D.Out].name() == reflect[D].name()
            ), "Inputs.Out is the filled input struct"
            deps.values.store(
                original,
                node^,
                scope=key,
                lifetime=lifetime,
                cleanup=_cleanup_function[D](),
            )
        elif conforms_to(D, Resolver):
            comptime if _owns_cleanup[D]():
                var owner = ErasedOwned(node^)
                var value = owner.pointer.unsafe_bitcast[D]()[].resolve()
                deps.values.store(
                    original,
                    value^,
                    scope=key,
                    lifetime=lifetime,
                    node=owner^,
                    cleanup=_cleanup_function[D](),
                )
            else:
                deps.values.store(
                    original,
                    node.resolve(),
                    scope=key,
                    lifetime=lifetime,
                )
        else:
            comptime assert False, "async resolver requires async dispatch"
    else:
        comptime assert False, (
            "dependency must implement Inputs, Resolver, AsyncResolver,"
            " Dependency or AsyncDependency"
        )


def _walk[
    R: AnyType
](
    req: Request,
    res: Response,
    mut deps: _Dependencies,
    mut form: Optional[_FormData],
    scopes: String = "",
) raises:
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime if conforms_to(types[i], _Depending):
            _resolve[types[i]](req, res, deps, form, scopes)


__async def _resolve_async[
    FT: _Depending
](
    req: Request,
    res: Response,
    mut deps: _Dependencies,
    mut form: Optional[_FormData],
    scopes: String = "",
) raises:
    if req.context().cancelled():
        raise Error("request cancelled")
    var child = _child_scopes[FT](scopes)
    var key = _resolved_scope_key[FT](deps.overrides, child)
    var lifetime = _resolved_lifetime[FT](deps.overrides)
    if deps.values.find(reflect[FT.Dep].name(), key, lifetime=lifetime) >= 0:
        return
    var at = _override_index(deps.overrides, reflect[FT.Dep].name())
    if at >= 0:
        var entry = _override_entry(deps.overrides, at)
        __await entry.resolve_async(
            req, res, deps, form, reflect[FT.Dep].name(), child, key, lifetime
        )
    else:
        __await _resolve_async_value[FT.Dep](
            req, res, deps, form, reflect[FT.Dep].name(), child, key, lifetime
        )


__async def _resolve_async_value[
    D: _DependencyValue
](
    req: Request,
    res: Response,
    mut deps: _Dependencies,
    mut form: Optional[_FormData],
    original: StaticString,
    child: String,
    key: String,
    lifetime: Int,
) raises:
    comptime if conforms_to(D, AsyncDependency):
        comptime assert (
            reflect[D.Out].name() == reflect[D].name()
        ), "AsyncDependency.Out is the dependency itself"
        var value = __await D.resolve(req)
        deps.values.store(
            original,
            value^,
            scope=key,
            lifetime=lifetime,
            cleanup=_cleanup_function[D](),
        )
    elif conforms_to(D, Dependency):
        comptime assert (
            reflect[D.Out].name() == reflect[D].name()
        ), "Dependency.Out is the dependency itself"
        deps.values.store(
            original,
            D.resolve(req),
            scope=key,
            lifetime=lifetime,
            cleanup=_cleanup_function[D](),
        )
    elif conforms_to(D, SecurityScheme):
        deps.values.store(
            original,
            D.authenticate(req),
            scope=key,
            lifetime=lifetime,
            cleanup=_cleanup_function[D](),
        )
    elif _with_inputs[D]():
        __await _walk_async[D](req, res, deps, form, child)
        var fields = Fields[D]()
        if not __await _fill_async[D](req, res, deps, form, fields, child):
            deps.values.fail(original, key, lifetime=lifetime)
            return
        var node = fields.take()
        comptime if conforms_to(D, Inputs):
            comptime assert (
                reflect[D.Out].name() == reflect[D].name()
            ), "Inputs.Out is the filled input struct"
            deps.values.store(
                original,
                node^,
                scope=key,
                lifetime=lifetime,
                cleanup=_cleanup_function[D](),
            )
        elif conforms_to(D, AsyncResolver):
            comptime if _owns_cleanup[D]():
                var owner = ErasedOwned(node^)
                var value = __await owner.pointer.unsafe_bitcast[
                    D
                ]()[].resolve()
                deps.values.store(
                    original,
                    value^,
                    scope=key,
                    lifetime=lifetime,
                    node=owner^,
                    cleanup=_cleanup_function[D](),
                )
            else:
                var value = __await node.resolve()
                deps.values.store(
                    original,
                    value^,
                    scope=key,
                    lifetime=lifetime,
                )
                _ = node^
        elif conforms_to(D, Resolver):
            comptime if _owns_cleanup[D]():
                var owner = ErasedOwned(node^)
                var value = owner.pointer.unsafe_bitcast[D]()[].resolve()
                deps.values.store(
                    original,
                    value^,
                    scope=key,
                    lifetime=lifetime,
                    node=owner^,
                    cleanup=_cleanup_function[D](),
                )
            else:
                deps.values.store(
                    original,
                    node.resolve(),
                    scope=key,
                    lifetime=lifetime,
                )
        else:
            comptime assert False, "unsupported input-bearing dependency"
    else:
        comptime assert False, "unsupported dependency type"


__async def _walk_async[
    R: AnyType
](
    req: Request,
    res: Response,
    mut deps: _Dependencies,
    mut form: Optional[_FormData],
    scopes: String = "",
) raises:
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime if conforms_to(types[i], _Depending):
            __await _resolve_async[types[i]](req, res, deps, form, scopes)


# ------------------------------------------------------- the application


# Overrides borrow their immutable worker App configuration through dispatch.
# Resolver caches own outputs and retained nodes; no payload pointer is copied
# into this registry, and no extra task is spawned for a replacement.
comptime _OverrideResolve = def(
    Request,
    Response,
    mut _Dependencies,
    mut Optional[_FormData],
    StaticString,
    String,
    String,
    Int,
) thin raises -> None
comptime _OverrideAsync = __async def(
    Request,
    Response,
    mut _Dependencies,
    mut Optional[_FormData],
    StaticString,
    String,
    String,
    Int,
) thin raises -> None
comptime _GraphQuery = def(Int) thin -> Bool
comptime _GraphBodies = def(Int, mut List[String], mut Bool) thin -> None
comptime _GraphCheck = def(
    Int, mut List[StaticString], Bool, StringSpan
) thin -> String


@fieldwise_init
struct _Override(Copyable):
    var original: StaticString
    var replacement: StaticString
    var resolve: _OverrideResolve
    var resolve_async: _OverrideAsync
    var own_cleanup: Bool
    var waits: _GraphQuery
    var cleans: _GraphQuery
    var forms: _GraphQuery
    var scopes: _GraphQuery
    var bodies: _GraphBodies
    var check: _GraphCheck


def _override_index(registry: Int, name: StaticString) -> Int:
    if registry == 0:
        return -1
    ref entries = Pointer[List[_Override], ImmUntrackedOrigin](
        unsafe_from_address=registry
    )[]
    for i in range(len(entries)):
        if entries[i].original == name:
            return i
    return -1


def _override_entry(registry: Int, index: Int) -> _Override:
    return Pointer[List[_Override], ImmUntrackedOrigin](
        unsafe_from_address=registry
    )[][index].copy()


def _resolved_lifetime[FT: _Depending](registry: Int) -> Int:
    var at = _override_index(registry, reflect[FT.Dep].name())
    var own = (
        _owns_cleanup[FT.Dep]() if at
        < 0 else _override_entry(registry, at).own_cleanup
    )
    return _lifetime[FT]() if own else 0


def _resolved_scope_key[
    FT: _Depending
](registry: Int, scopes: StringSpan) -> String:
    if registry == 0:
        return _scope_key[FT](scopes)
    var at = _override_index(registry, reflect[FT.Dep].name())
    var sensitive = FT.scoped
    if not sensitive:
        sensitive = _graph_scopes_node[FT.Dep](
            registry
        ) if at < 0 else _override_entry(registry, at).scopes(registry)
    if not sensitive or scopes.byte_length() == 0:
        return String()
    var parts = _split_scopes(scopes)
    sort(parts)
    var out = String()
    for part in parts:
        if out.byte_length():
            out += " "
        out += part
    return out^


def _graph_scopes_node[D: AnyType](registry: Int) -> Bool:
    comptime if conforms_to(D, SecurityScheme):
        return True
    elif _with_inputs[D]():
        comptime if _has_scopes_field[D]():
            return True
        return _graph_scopes_tree[D](registry)
    return False


def _graph_scopes_tree[T: AnyType](registry: Int) -> Bool:
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, _Depending):
            comptime if FT.scoped:
                return True
            var at = _override_index(registry, reflect[FT.Dep].name())
            if at >= 0:
                if _override_entry(registry, at).scopes(registry):
                    return True
            elif _graph_scopes_node[FT.Dep](registry):
                return True
    return False


def _graph_bodies_node[
    D: AnyType
](registry: Int, mut names: List[String], mut embed: Bool):
    comptime if _with_inputs[D]():
        _graph_bodies[D](registry, names, embed)


def _graph_check_node[
    D: AnyType
](
    registry: Int,
    mut stack: List[StaticString],
    retained: Bool,
    path: StringSpan,
) -> String:
    comptime if _with_inputs[D]():
        return _graph_check[D](registry, stack, retained, path)
    return String()


def _graph_bodies[
    T: AnyType
](registry: Int, mut names: List[String], mut embed: Bool):
    comptime fields = reflect[T].field_names()
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input):
            comptime if FT.source == _BODY:
                var name = materialize[fields[i]]()
                if name not in names:
                    names.append(name)
                embed = embed or FT.embedded
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, _Depending):
            var at = _override_index(registry, reflect[FT.Dep].name())
            if at >= 0:
                _override_entry(registry, at).bodies(registry, names, embed)
            else:
                comptime if _with_inputs[FT.Dep]():
                    _graph_bodies[FT.Dep](registry, names, embed)


def _graph_check[
    T: AnyType
](
    registry: Int,
    mut stack: List[StaticString],
    retained: Bool,
    path: StringSpan,
) -> String:
    comptime fields = reflect[T].field_names()
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input):
            comptime if FT.source == _PATH:
                var name = materialize[fields[i]]()
                if (
                    String("{", name, "}") not in path
                    and String("{", name, ":") not in path
                ):
                    return String(
                        reflect[T].base_name(),
                        ".",
                        name,
                        " is a path input missing from ",
                        path,
                    )
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, _Depending):
            var at = _override_index(registry, reflect[FT.Dep].name())
            var own = (
                _owns_cleanup[FT.Dep]() if at
                < 0 else _override_entry(registry, at).own_cleanup
            )
            var name = (
                reflect[FT.Dep].name() if at
                < 0 else _override_entry(registry, at).replacement
            )
            if retained and own and FT.lifetime == "function":
                return String(
                    (
                        "request cleanup cannot retain a function-scope"
                        " dependency: "
                    ),
                    name,
                )
            for item in stack:
                if item == name:
                    return String("dependency override cycle at ", name)
            stack.append(name)
            var child_retained = retained or (own and FT.lifetime == "request")
            var problem = String()
            if at >= 0:
                problem = _override_entry(registry, at).check(
                    registry, stack, child_retained, path
                )
            else:
                comptime if _with_inputs[FT.Dep]():
                    problem = _graph_check[FT.Dep](
                        registry, stack, child_retained, path
                    )
            _ = stack.pop()
            if problem.byte_length():
                return problem^
    return String()


@fieldwise_init
struct _ApiRoute(Copyable):
    var index: Int
    var name: StaticString
    var path: String
    var original: Endpoint
    var async_endpoint: Endpoint
    var check: _GraphCheck
    var waits: _GraphQuery
    var forms: _GraphQuery
    var bodies: _GraphBodies
    var cleans: _GraphQuery
    var extras: List[_Extra]
    var needs_cleanup: Bool
    var has_forms: Bool
    var body_present: Bool
    var body_embedded: Bool


def _prepare_dependencies[R: AnyType](req: Request) -> _Dependencies:
    var registry = req._ref.p[].api_overrides
    var result = _Dependencies()
    result.overrides = registry
    if req._ref.p[].api_route:
        ref plan = Pointer[_ApiRoute, ImmUntrackedOrigin](
            unsafe_from_address=req._ref.p[].api_route
        )[]
        result.needs_cleanup = plan.needs_cleanup
        result.has_forms = plan.has_forms
        result.body_present = plan.body_present
        result.body_embedded = plan.body_embedded
        return result^
    if registry == 0:
        result.needs_cleanup = _has_cleanup[R]()
        result.has_forms = _has_forms[R]()
        result.body_present = _has_body[R]()
        comptime if _has_body[R]():
            result.body_embedded = _embedded[R]()
    else:
        result.needs_cleanup = _graph_cleans_tree[R](registry)
        result.has_forms = _graph_forms_tree[R](registry)
        var names = List[String]()
        var embed = False
        _graph_bodies[R](registry, names, embed)
        result.body_present = len(names) > 0
        result.body_embedded = embed or len(names) > 1
    return result^


def _graph_waits_node[D: AnyType](registry: Int) -> Bool:
    comptime if _owns_cleanup[D]() or conforms_to(
        D, AsyncDependency
    ) or conforms_to(D, AsyncResolver):
        return True
    comptime if _with_inputs[D]():
        return _graph_waits_tree[D](registry)
    return False


def _graph_waits_tree[T: AnyType](registry: Int) -> Bool:
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, _Depending):
            var at = _override_index(registry, reflect[FT.Dep].name())
            if at >= 0:
                if _override_entry(registry, at).waits(registry):
                    return True
            elif _graph_waits_node[FT.Dep](registry):
                return True
    return False


def _graph_cleans_node[D: AnyType](registry: Int) -> Bool:
    comptime if _owns_cleanup[D]():
        return True
    comptime if _with_inputs[D]():
        return _graph_cleans_tree[D](registry)
    return False


def _graph_cleans_tree[T: AnyType](registry: Int) -> Bool:
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, _Depending):
            var at = _override_index(registry, reflect[FT.Dep].name())
            if at >= 0:
                if _override_entry(registry, at).cleans(registry):
                    return True
            elif _graph_cleans_node[FT.Dep](registry):
                return True
    return False


def _graph_forms_node[D: AnyType](registry: Int) -> Bool:
    comptime if _with_inputs[D]():
        return _graph_forms_tree[D](registry)
    return False


def _graph_forms_tree[T: AnyType](registry: Int) -> Bool:
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input):
            comptime if FT.source == _FORM or FT.source == _FILE:
                return True
        comptime if conforms_to(FT, _Depending):
            var at = _override_index(registry, reflect[FT.Dep].name())
            if at >= 0:
                if _override_entry(registry, at).forms(registry):
                    return True
            elif _graph_forms_node[FT.Dep](registry):
                return True
    return False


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
                out += inner[byte=0:colon]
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


def _own_parameters[
    R: AnyType
](source: Int, mut s: Schemas, mut out: String, mut seen: List[String]):
    """The document's parameters of one source (path, query, header or
    cookie): R's own, then its dependencies', depth-first, each name once
    (FastAPI's order)."""
    comptime names = reflect[R].field_names()
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input) and conforms_to(FT, Checked):
            comptime if FT.source == _PATH or FT.source == _QUERY or FT.source == _HEADER or FT.source == _COOKIE:
                if FT.source == source:
                    var name = materialize[names[i]]()
                    var shown = header_name(
                        name
                    ) if source == _HEADER else String(name)
                    var location = "path" if source == _PATH else (
                        "query" if source
                        == _QUERY else (
                            "header" if source == _HEADER else "cookie"
                        )
                    )
                    var key = String(location, ":", shown)
                    if key not in seen:
                        seen.append(key^)
                        var required = source == _PATH or _required[FT]()
                        var sch = inject(
                            schema[FT.Value](s), constraint_keys[FT, FT.Value]()
                        )
                        sch = with_default(sch, default_json[FT, FT.Value]())
                        if out.byte_length() > 0:
                            out += ","
                        out += String(
                            '{"name":',
                            quote(shown),
                            ',"in":"',
                            location,
                            '","required":',
                            "true" if required else "false",
                            ',"schema":',
                            with_title(sch, title(shown)),
                            "}",
                        )


def _dependency_parameters[
    R: AnyType
](source: Int, mut s: Schemas, mut out: String, mut seen: List[String]):
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, _Depending):
            comptime if _with_inputs[FT.Dep]():
                _parameters[FT.Dep](source, s, out, seen)


comptime _BINARY = (
    '{"type":"string","contentMediaType":"application/octet-stream"}'
)


def _parameters[
    R: AnyType
](source: Int, mut s: Schemas, mut out: String, mut seen: List[String]):
    _own_parameters[R](source, s, out, seen)
    _dependency_parameters[R](source, s, out, seen)


def _file_schema[V: AnyType]() -> String:
    """A File input's schema: binary, a list of it, or an optional one."""
    comptime K = kind[V]()
    comptime if K == K_OPTIONAL and conforms_to(V, Iterable):
        return String(
            '{"anyOf":[',
            _file_schema[V.IteratorType[ImmutAnyOrigin].Element](),
            ',{"type":"null"}]}',
        )
    elif K == K_LIST and conforms_to(V, Iterable) and reflect[
        V
    ].name() != reflect[List[UInt8]].name():
        return String('{"items":', _BINARY, ',"type":"array"}')
    return _BINARY


def _form_body[
    R: AnyType
](op_id: StringSpan, mut s: Schemas, extras: List[_Extra]) -> String:
    """The requestBody of a route with Form or File inputs, its own or its
    dependencies' (empty if it has neither): FastAPI's `Body_<operation id>`
    component, urlencoded, or multipart when there are files."""
    var props = String()
    var required = String()
    var files = False
    var seen = List[String]()
    _own_form_fields[R](s, props, required, files, seen)
    for entry in extras:
        entry.form_schema(s, props, required, files, seen)
    _dependency_form_fields[R](s, props, required, files, seen)
    if props.byte_length() == 0:
        return String()
    var name = String("Body_", op_id)
    var body = String('{"properties":{', props, '},"type":"object"')
    if required.byte_length() > 0:
        body += String(',"required":[', required, "]")
    body += String(',"title":', quote(name), "}")
    s.add(name, name.copy(), body^)
    return String(
        ',"requestBody":{"content":{"',
        "multipart/form-data" if files else "application/x-www-form-urlencoded",
        '":{"schema":{"$ref":"#/components/schemas/',
        name,
        '"}}}',
        ',"required":true' if required.byte_length() > 0 else "",
        "}",
    )


def _own_form_fields[
    R: AnyType
](
    mut s: Schemas,
    mut props: String,
    mut required: String,
    mut files: Bool,
    mut seen: List[String],
):
    """The form fields of R, then of its dependencies, depth-first, each
    name once."""
    comptime names = reflect[R].field_names()
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input) and conforms_to(FT, Checked):
            comptime if FT.source == _FORM or FT.source == _FILE:
                var name = materialize[names[i]]()
                if name not in seen:
                    seen.append(name)
                    var sch: String
                    comptime if FT.source == _FILE:
                        sch = with_title(_file_schema[FT.Value](), title(name))
                        files = True
                    else:
                        sch = inject(
                            schema[FT.Value](s), constraint_keys[FT, FT.Value]()
                        )
                        sch = with_default(sch, default_json[FT, FT.Value]())
                        comptime if FT.schema_format.byte_length() > 0:
                            var base_schema = String(
                                sch[byte = 0 : sch.byte_length() - 1]
                            )
                            sch = String(
                                base_schema,
                                ',"format":',
                                quote(FT.schema_format),
                                "}",
                            )
                        sch = with_title(sch, title(name))
                    props += String(
                        "," if props.byte_length() > 0 else "",
                        quote(name),
                        ":",
                        sch,
                    )
                    if _required[FT]():
                        required += String(
                            "," if required.byte_length() > 0 else "",
                            quote(name),
                        )


def _dependency_form_fields[
    R: AnyType
](
    mut s: Schemas,
    mut props: String,
    mut required: String,
    mut files: Bool,
    mut seen: List[String],
):
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, _Depending):
            comptime if _with_inputs[FT.Dep]():
                _form_fields[FT.Dep](s, props, required, files, seen)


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

    def add(
        mut self,
        name: String,
        var scopes: List[String],
        required: Bool,
        var entry: String,
    ):
        for k in range(len(self.names)):
            if self.names[k] == name:
                if self.entries[k] != entry:
                    abort(
                        "security schemes with the same name must have the same"
                        " definition"
                    )
                self.required[k] = self.required[k] or required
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
                all += String(
                    "," if all.byte_length() > 0 else "", self._requirement(k)
                )
        var out = String()
        if all.byte_length() > 0:
            out = String("{", all, "}")
        for k in range(len(self.names)):
            if not self.required[k]:
                var one = String(
                    "{",
                    all,
                    "," if all.byte_length() > 0 else "",
                    self._requirement(k),
                    "}",
                )
                out += String("," if out.byte_length() > 0 else "", one)
        if anonymous and out.byte_length() > 0:
            out += ",{}"
        return out^


def _form_fields[
    R: AnyType
](
    mut s: Schemas,
    mut props: String,
    mut required: String,
    mut files: Bool,
    mut seen: List[String],
):
    _own_form_fields[R](s, props, required, files, seen)
    _dependency_form_fields[R](s, props, required, files, seen)


def _security[T: AnyType](mut doc: _SecurityDoc, scopes: String):
    """The security schemes in T's tree, depth-first, each dependency (with
    its scopes) once: FastAPI's order."""
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, _Depending):
            comptime D = FT.Dep
            var child = _merge_scopes(
                scopes, FT.own_scopes()
            ) if FT.scoped else scopes.copy()
            var key = String(reflect[D].name(), "|", _scope_key[FT](child))
            if key not in doc.visited:
                doc.visited.append(key^)
                comptime if conforms_to(D, SecurityScheme):
                    doc.add(
                        String(D.security_name),
                        _split_scopes(child),
                        D.security_required,
                        D.scheme_json(),
                    )
                comptime if _with_inputs[D]():
                    _security[D](doc, child)


def _operation[
    R: _RouteMetadata
](
    method: StringSpan,
    path: StringSpan,
    summary: StringSpan,
    tags: StringSpan,
    security: StringSpan,
    mut s: Schemas,
    extras: List[_Extra],
) -> String:
    """The document's operation object for route R."""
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
    out += String(
        '"summary":',
        quote(String(summary) if summary.byte_length() > 0 else words(name)),
    )
    var op_id = snake(name)
    for b in path.as_bytes():
        var c = Int(b)
        var word = (
            (c >= 0x30 and c <= 0x39)
            or (c >= 0x41 and c <= 0x5A)
            or (c >= 0x61 and c <= 0x7A)
            or c == 0x5F
        )
        op_id += chr(c) if word else "_"
    op_id += "_"
    op_id += String(method).lower()
    out += String(',"operationId":', quote(op_id))
    var params = String()
    var seen = List[String]()
    comptime sources = (_PATH, _QUERY, _HEADER, _COOKIE)
    comptime for i in range(4):
        comptime source = sources[i]
        _own_parameters[R](source, s, params, seen)
        for entry in extras:
            entry.parameters(source, s, params, seen)
        _dependency_parameters[R](source, s, params, seen)
    if params.byte_length() > 0:
        out += String(',"parameters":[', params, "]")
    out += _form_body[R](op_id, s, extras)
    out += _json_body[R](op_id, s, extras)
    out += String(
        ',"responses":{"', R.status, '":{"description":"Successful Response"'
    )
    comptime if R.status != 204 and R.status != 304:
        comptime if kind[R.Out]() == K_NONE:
            out += ',"content":{"application/json":{"schema":{}}}'
        else:
            # FastAPI titles a response schema that isn't a model's.
            var response = with_title(
                schema[R.Out](s), title(String("Response_", op_id))
            )
            out += String(
                ',"content":{"application/json":{"schema":', response, "}}"
            )
    out += "}"
    var inputs = _has_inputs[R]()
    for entry in extras:
        inputs = inputs or entry.has_inputs
    if inputs:
        out += (
            ',"422":{"description":"Validation'
            ' Error","content":{"application/json":{"schema":{"$ref":"#/components/schemas/HTTPValidationError"}}}}'
        )
    out += "}"
    if security.byte_length() > 0:
        out += String(',"security":[', security, "]")
    out += "}"
    return out^


def _check_inputs[
    T: AnyType, S: Copyable & Deinitable, route: Bool, retained: Bool = False
](path: StringSpan, mut bodies: Int, mut forms: Int, *, paths: Bool = True):
    """T's inputs, then its dependencies': each default a valid value,
    a State of the Api's type, each path input in `path`; counts the
    JSON body and form inputs across the dependency graph."""
    comptime names = reflect[T].field_names()
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input) and conforms_to(FT, Checked):
            comptime if FT.source == _FORM or FT.source == _FILE:
                forms += 1
            comptime if FT.matching != NO_PATTERN:
                var problem = pattern_refusal[FT.matching]()
                if problem.byte_length():
                    abort(
                        String(
                            "http_app.api: ",
                            reflect[T].base_name(),
                            ".",
                            materialize[names[i]](),
                            " has an invalid pattern: ",
                            problem,
                        )
                    )
            comptime if FT.fallback != NO_DEFAULT:
                # The default is read when the input is absent: it must
                # be a valid value of the input's type.
                var errors = List[String]()
                var slot = unsafe_alloc[FT.Value](1)
                _from_text[FT.Value](
                    FT.fallback, errors, "query", "", -1, Int(slot)
                )
                drop[FT.Value](Int(slot))
                slot.unsafe_free()
                if len(errors) > 0:
                    abort(
                        String(
                            "http_app.api: ",
                            reflect[T].base_name(),
                            ".",
                            materialize[names[i]](),
                            "'s default \"",
                            FT.fallback,
                            "\" isn't a valid value of its type",
                        )
                    )
        comptime if conforms_to(FT, Input):
            comptime if FT.source == _STATE:
                comptime assert (
                    reflect[FT.Value].name() == reflect[S].name()
                ), "http_app.api: a State input must have the Api's state type"
            comptime if FT.source == _BODY:
                bodies += 1
            comptime if FT.source == _PATH:
                var name = materialize[names[i]]()
                if paths and (
                    String("{", name, "}") not in path
                    and String("{", name, ":") not in path
                ):
                    abort(
                        String(
                            "http_app.api: ",
                            reflect[T].base_name(),
                            ".",
                            name,
                            " is a path input, but ",
                            path,
                            " has no {",
                            name,
                            "}",
                        )
                    )
        comptime if conforms_to(FT, _Depending):
            comptime assert (
                FT.lifetime == "request" or FT.lifetime == "function"
            ), "dependency scope must be request or function"
            comptime assert not (
                conforms_to(FT.Dep, Cleanup)
                and conforms_to(FT.Dep, AsyncCleanup)
            ), "a dependency implements only one cleanup kind"
            comptime assert not (
                retained
                and _owns_cleanup[FT.Dep]()
                and FT.lifetime == "function"
            ), "request cleanup cannot retain a function-scope dependency"
            comptime if _owns_cleanup[FT.Dep]():
                comptime assert not conforms_to(FT.Dep, SecurityScheme), (
                    "cleanup belongs to dependency resolvers, not security"
                    " schemes"
                )
            comptime if _with_inputs[FT.Dep]():
                _check_inputs[
                    FT.Dep,
                    S,
                    False,
                    retained
                    or (_owns_cleanup[FT.Dep]() and FT.lifetime == "request"),
                ](path, bodies, forms, paths=paths)


# Attached uses share the request's owned cache and cleanup phases. Metadata
# belongs to the worker App; its address is borrowed only during dispatch.
struct _One[U: _Depending](Copyable):
    var value: Self.U


comptime _ExtraResolve = def(
    Request, Response, mut _Dependencies, mut Optional[_FormData]
) thin raises -> None
comptime _ExtraAsync = __async def(
    Request, Response, mut _Dependencies, mut Optional[_FormData]
) thin raises -> None
comptime _ExtraParameters = def(
    Int, mut Schemas, mut String, mut List[String]
) thin -> None
comptime _ExtraBodySchema = def(
    mut Schemas, mut String, mut String, mut String, mut Bool, mut List[String]
) thin -> None
comptime _ExtraFormSchema = def(
    mut Schemas, mut String, mut String, mut Bool, mut List[String]
) thin -> None
comptime _ExtraSecurity = def(mut _SecurityDoc, String) thin -> None


@fieldwise_init
struct _Extra(Copyable):
    var resolve: _ExtraResolve
    var resolve_async: _ExtraAsync
    var check: _GraphCheck
    var waits: _GraphQuery
    var cleans: _GraphQuery
    var forms: _GraphQuery
    var bodies: _GraphBodies
    var parameters: _ExtraParameters
    var body_schema: _ExtraBodySchema
    var form_schema: _ExtraFormSchema
    var security: _ExtraSecurity
    var has_inputs: Bool


def _extra_resolve[
    U: _Depending
](
    req: Request,
    res: Response,
    mut deps: _Dependencies,
    mut form: Optional[_FormData],
) raises:
    _resolve[U](req, res, deps, form)


__async def _extra_resolve_async[
    U: _Depending
](
    req: Request,
    res: Response,
    mut deps: _Dependencies,
    mut form: Optional[_FormData],
) raises:
    __await _resolve_async[U](req, res, deps, form)


def _extra[U: _Depending, S: Copyable & Deinitable]() -> _Extra:
    var bodies = 0
    var forms = 0
    _check_inputs[_One[U], S, False]("", bodies, forms, paths=False)
    return _Extra(
        _extra_resolve[U],
        _extra_resolve_async[U],
        _graph_check[_One[U]],
        _graph_waits_tree[_One[U]],
        _graph_cleans_tree[_One[U]],
        _graph_forms_tree[_One[U]],
        _graph_bodies[_One[U]],
        _parameters[_One[U]],
        _body_schemas[_One[U]],
        _form_fields[_One[U]],
        _security[_One[U]],
        _has_inputs[_One[U]](),
    )


def _attached(
    req: Request,
    res: Response,
    mut deps: _Dependencies,
    mut form: Optional[_FormData],
) raises:
    if not req._ref.p[].api_route:
        return
    ref record = Pointer[_ApiRoute, ImmUntrackedOrigin](
        unsafe_from_address=req._ref.p[].api_route
    )[]
    for entry in record.extras:
        entry.resolve(req, res, deps, form)


__async def _attached_async(
    req: Request,
    res: Response,
    mut deps: _Dependencies,
    mut form: Optional[_FormData],
) raises:
    if not req._ref.p[].api_route:
        return
    # The worker owns this immutable route record until every request and
    # cleanup child has joined. No pointer to growable request storage escapes.
    ref record = Pointer[_ApiRoute, ImmUntrackedOrigin](
        unsafe_from_address=req._ref.p[].api_route
    )[]
    for i in range(len(record.extras)):
        var entry = record.extras[i].copy()
        __await entry.resolve_async(req, res, deps, form)


def _joined_tags(a: StringSpan, b: StringSpan) -> String:
    if not a.byte_length():
        return String(b)
    if not b.byte_length():
        return String(a)
    return String(a, ",", b)


@fieldwise_init
struct _Pending[S: Copyable & Deinitable](Copyable):
    var method: String
    var path: String
    var summary: String
    var tags: String
    var extras: List[_Extra]
    var register: def(
        mut Api[Self.S], String, String, String, String, List[_Extra]
    ) thin -> None


def _register_route[
    S: Copyable & Deinitable, R: _RouteMetadata
](
    mut api: Api[S],
    method: String,
    path: String,
    summary: String,
    tags: String,
    extras: List[_Extra],
):
    api._add[R](method, path, summary, tags, extras)


struct ApiRouter[S: Copyable & Deinitable = NoState](Movable):
    """Routes included into an Api with the same state type.

    Dependencies are the exact Depends or Security type a field would use.
    Each added route captures the current router dependencies.
    """

    var prefix: String
    var tags: String
    var _extras: List[_Extra]
    var _pending: List[_Pending[Self.S]]

    def __init__(out self, *, prefix: StringSpan = "", tags: StringSpan = ""):
        self.prefix = String(prefix)
        self.tags = String(tags)
        self._extras = List[_Extra]()
        self._pending = List[_Pending[Self.S]]()

    def depends[U: _Depending](mut self):
        self._extras.append(_extra[U, Self.S]())

    def add[
        R: _RouteMetadata
    ](
        mut self,
        method: StringSpan,
        path: StringSpan,
        *,
        summary: StringSpan = "",
        tags: StringSpan = "",
    ):
        self._pending.append(
            _Pending[Self.S](
                String(method),
                String(path),
                String(summary),
                String(tags),
                self._extras.copy(),
                _register_route[Self.S, R],
            )
        )

    def get[
        R: _RouteMetadata
    ](
        mut self,
        path: StringSpan,
        *,
        summary: StringSpan = "",
        tags: StringSpan = "",
    ):
        self.add[R]("GET", path, summary=summary, tags=tags)

    def post[
        R: _RouteMetadata
    ](
        mut self,
        path: StringSpan,
        *,
        summary: StringSpan = "",
        tags: StringSpan = "",
    ):
        self.add[R]("POST", path, summary=summary, tags=tags)

    def put[
        R: _RouteMetadata
    ](
        mut self,
        path: StringSpan,
        *,
        summary: StringSpan = "",
        tags: StringSpan = "",
    ):
        self.add[R]("PUT", path, summary=summary, tags=tags)

    def patch[
        R: _RouteMetadata
    ](
        mut self,
        path: StringSpan,
        *,
        summary: StringSpan = "",
        tags: StringSpan = "",
    ):
        self.add[R]("PATCH", path, summary=summary, tags=tags)

    def delete[
        R: _RouteMetadata
    ](
        mut self,
        path: StringSpan,
        *,
        summary: StringSpan = "",
        tags: StringSpan = "",
    ):
        self.add[R]("DELETE", path, summary=summary, tags=tags)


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
    var swagger_ui_oauth2_redirect_url: String
    """Swagger OAuth redirect path; empty disables the callback page."""
    var docs_url: String
    """Where Swagger UI is served; "" for nowhere."""
    var _ops: List[String]
    """Three strings per route: document path, method, operation."""
    var _scheme_names: List[String]
    var _scheme_entries: List[String]
    var _schemas: Schemas
    var _validation: Bool
    var _document: String
    var _page: String
    var _redirect_page: String
    var max_upload: Int
    var upload_directory: String
    var upload_capacity: Int
    var _uploads: _UploadManager
    var _overrides: List[_Override]
    var _api_routes: List[_ApiRoute]
    var _route_record: List[Int]
    var _extras: List[_Extra]

    def __init__(
        out self, *, title: String = "Mojo API", version: String = "0.1.0"
    ) where conforms_to(Self.S, Defaultable):
        self = Self(Self.S(), title=title, version=version)

    def __init__(
        out self,
        var state: Self.S,
        *,
        title: String = "Mojo API",
        version: String = "0.1.0",
    ):
        self.router = Router()
        self.router.fallback(_not_found)
        self.router.method_not_allowed(_method_not_allowed)
        self.state = state^
        self.title = title
        self.version = version
        self.openapi_url = "/openapi.json"
        self.docs_url = "/docs"
        self.swagger_ui_oauth2_redirect_url = "/docs/oauth2-redirect"
        self._ops = List[String]()
        self._scheme_names = List[String]()
        self._scheme_entries = List[String]()
        self._schemas = Schemas()
        self._validation = False
        self._document = String()
        self._page = String()
        self._redirect_page = String()
        self.max_upload = 1024 * 1024 * 1024
        self.upload_directory = "/tmp"
        self.upload_capacity = 16
        self._uploads = _UploadManager()
        self._overrides = List[_Override]()
        self._api_routes = List[_ApiRoute]()
        self._route_record = List[Int]()
        self._extras = List[_Extra]()

    # ------------------------------------------------------ routes

    def add[
        R: _RouteMetadata
    ](
        mut self,
        method: StringSpan,
        path: StringSpan,
        *,
        summary: StringSpan = "",
        tags: StringSpan = "",
    ):
        var extras = self._extras.copy()
        self._add[R](method, path, summary, tags, extras)

    def _add[
        R: _RouteMetadata
    ](
        mut self,
        method: StringSpan,
        path: StringSpan,
        summary: StringSpan,
        tags: StringSpan,
        extras: List[_Extra],
    ):
        var bodies = 0
        var forms = 0
        self._check[R, True](path, bodies, forms)
        var names = List[String]()
        var embed = False
        _graph_bodies[R](0, names, embed)
        for entry in extras:
            var stack = List[StaticString]()
            var problem = entry.check(0, stack, False, path)
            if problem.byte_length():
                abort(String("http_app.api: ", problem))
            entry.bodies(0, names, embed)
            if entry.forms(0):
                forms += 1
        bodies = len(names)
        if bodies > 0 and forms > 0:
            abort(
                String(
                    "http_app.api: ",
                    reflect[R].base_name(),
                    (
                        " has both Form or File and Body inputs: its form is"
                        " its body"
                    ),
                )
            )
        comptime if conforms_to(R, AsyncRoute) or _async_dependencies[
            R
        ]() or _has_forms[R]():
            self.router.route[_serve_async[R]](method, router_pattern(path))
        else:
            comptime assert conforms_to(
                R, Route
            ), "API routes must implement Route or AsyncRoute"
            self.router.route(method, router_pattern(path), _serve[R])
        self._api_routes.append(
            _ApiRoute(
                len(self.router._routes) - 1,
                reflect[R].name(),
                String(path),
                self.router._routes[len(self.router._routes) - 1].endpoint,
                Endpoint.task[_serve_async[R]](),
                _graph_check[R],
                _graph_waits_tree[R],
                _graph_forms_tree[R],
                _graph_bodies[R],
                _graph_cleans_tree[R],
                extras.copy(),
                False,
                False,
                False,
                False,
            )
        )
        var doc = _SecurityDoc()
        for entry in extras:
            entry.security(doc, String())
        _security[R](doc, String())
        comptime if R.anonymous:
            if doc.count(True) > 0:
                abort(
                    String(
                        "http_app.api: ",
                        reflect[R].base_name(),
                        (
                            " takes anonymous callers, but has a required"
                            " security scheme"
                        ),
                    )
                )
            if len(doc.names) == 0:
                abort(
                    String(
                        "http_app.api: ",
                        reflect[R].base_name(),
                        " takes anonymous callers, but has no security scheme",
                    )
                )
        for k in range(len(doc.names)):
            for j in range(len(self._scheme_names)):
                if (
                    self._scheme_names[j] == doc.names[k]
                    and self._scheme_entries[j] != doc.entries[k]
                ):
                    abort(
                        "security schemes with the same name must have the same"
                        " definition"
                    )
            if doc.names[k] not in self._scheme_names:
                self._scheme_names.append(doc.names[k].copy())
                self._scheme_entries.append(doc.entries[k].copy())
        self._ops.append(document_path(path))
        self._ops.append(String(method).lower())
        self._ops.append(
            _operation[R](
                method,
                document_path(path),
                summary,
                tags,
                doc.json(R.anonymous),
                self._schemas,
                extras,
            )
        )
        if _has_inputs[R]():
            self._validation = True
        for entry in extras:
            self._validation = self._validation or entry.has_inputs

    def _check[
        T: AnyType, route: Bool, retained: Bool = False
    ](
        self,
        path: StringSpan,
        mut bodies: Int,
        mut forms: Int,
        *,
        paths: Bool = True,
    ):
        _check_inputs[T, Self.S, route, retained](
            path, bodies, forms, paths=paths
        )

    def get[
        R: _RouteMetadata
    ](
        mut self,
        path: StringSpan,
        *,
        summary: StringSpan = "",
        tags: StringSpan = "",
    ):
        self.add[R]("GET", path, summary=summary, tags=tags)

    def post[
        R: _RouteMetadata
    ](
        mut self,
        path: StringSpan,
        *,
        summary: StringSpan = "",
        tags: StringSpan = "",
    ):
        self.add[R]("POST", path, summary=summary, tags=tags)

    def put[
        R: _RouteMetadata
    ](
        mut self,
        path: StringSpan,
        *,
        summary: StringSpan = "",
        tags: StringSpan = "",
    ):
        self.add[R]("PUT", path, summary=summary, tags=tags)

    def patch[
        R: _RouteMetadata
    ](
        mut self,
        path: StringSpan,
        *,
        summary: StringSpan = "",
        tags: StringSpan = "",
    ):
        self.add[R]("PATCH", path, summary=summary, tags=tags)

    def delete[
        R: _RouteMetadata
    ](
        mut self,
        path: StringSpan,
        *,
        summary: StringSpan = "",
        tags: StringSpan = "",
    ):
        self.add[R]("DELETE", path, summary=summary, tags=tags)

    # ---------------------------------------------------- document

    def openapi(self) -> String:
        """The OpenAPI 3.1 document of the routes added so far."""
        var s = self._schemas.copy()
        if self._validation:
            s.add(
                "HTTPValidationError",
                "HTTPValidationError",
                HTTP_VALIDATION_ERROR,
            )
            s.add("ValidationError", "ValidationError", VALIDATION_ERROR)
        var out = String(
            '{"openapi":"3.1.0","info":{"title":',
            quote(self.title),
            ',"version":',
            quote(self.version),
            '},"paths":{',
        )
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
                    out += String(
                        '"', self._ops[3 * m + 1], '":', self._ops[3 * m + 2]
                    )
                    done[m] = True
            out += "}"
        out += "}"
        var components = String()
        if s.count() > 0:
            components = String('"schemas":', s.json())
        if len(self._scheme_names) > 0:
            var schemes = String()
            for k in range(len(self._scheme_names)):
                schemes += String(
                    "," if k > 0 else "",
                    quote(self._scheme_names[k]),
                    ":",
                    self._scheme_entries[k],
                )
            components += String(
                "," if components.byte_length() > 0 else "",
                '"securitySchemes":{',
                schemes,
                "}",
            )
        if components.byte_length() > 0:
            out += String(',"components":{', components, "}")
        out += "}"
        return out^

    def depends[U: _Depending](mut self):
        """Attach this Depends or Security use to subsequent typed routes."""
        self._extras.append(_extra[U, Self.S]())

    def include[
        *Uses: _Depending
    ](
        mut self,
        var router: ApiRouter[Self.S],
        prefix: StringSpan = "",
        tags: StringSpan = "",
    ):
        var common = self._extras.copy()
        comptime for i in range(len(Uses)):
            common.append(_extra[Uses[i], Self.S]())
        for pending in router._pending:
            var extras = common.copy()
            for entry in pending.extras:
                extras.append(entry.copy())
            pending.register(
                self,
                pending.method,
                String(prefix, router.prefix, pending.path),
                pending.summary,
                _joined_tags(_joined_tags(tags, router.tags), pending.tags),
                extras,
            )

    def override[T: _DependencyValue, U: _DependencyValue](mut self):
        """Replace each use of T once with U, while documenting T.

        Configure before serving. Output types must match exactly. Each
        worker owns its copied registry through every dispatch/cleanup join.
        """
        comptime assert (
            reflect[T.Out].name() == reflect[U.Out].name()
        ), "an override output type must match its original"
        comptime assert not (
            conforms_to(U, Cleanup) and conforms_to(U, AsyncCleanup)
        ), "a dependency implements only one cleanup kind"
        comptime assert not (
            _owns_cleanup[U]() and conforms_to(U, SecurityScheme)
        ), "cleanup belongs to dependency resolvers, not security schemes"
        var bodies = 0
        var forms = 0
        comptime if _with_inputs[U]():
            self._check[U, False]("", bodies, forms, paths=False)
        var entry = _Override(
            reflect[T].name(),
            reflect[U].name(),
            _resolve_value[U],
            _resolve_async_value[U],
            _owns_cleanup[U](),
            _graph_waits_node[U],
            _graph_cleans_node[U],
            _graph_forms_node[U],
            _graph_scopes_node[U],
            _graph_bodies_node[U],
            _graph_check_node[U],
        )
        for i in range(len(self._overrides)):
            if self._overrides[i].original == reflect[T].name():
                self._overrides[i] = entry^
                return
        self._overrides.append(entry^)

    def clear_overrides(mut self):
        """Remove all mappings before serving; originals become effective again.
        """
        self._overrides.clear()

    # --------------------------------------------------------- App

    def start(mut self, worker: Int):
        var registry = Int(Pointer(to=self._overrides)) if len(
            self._overrides
        ) else 0
        self._route_record = List[Int](length=len(self.router._routes), fill=-1)
        for i in range(len(self._api_routes)):
            ref record = self._api_routes[i]
            self._route_record[record.index] = i
            self.router._routes[record.index].endpoint = record.original
            var stack = List[StaticString]()
            var problem = record.check(registry, stack, False, record.path)
            if problem.byte_length():
                abort(
                    String(
                        "http_app.api: ",
                        record.name,
                        " (",
                        record.path,
                        "): ",
                        problem,
                    )
                )
            var names = List[String]()
            var embed = False
            record.bodies(registry, names, embed)
            var forms = record.forms(registry)
            var cleans = record.cleans(registry)
            var waits = record.waits(registry)
            for entry in record.extras:
                problem = entry.check(registry, stack, False, record.path)
                if problem.byte_length():
                    abort(
                        String(
                            "http_app.api: ",
                            record.name,
                            " (",
                            record.path,
                            "): ",
                            problem,
                        )
                    )
                entry.bodies(registry, names, embed)
                forms = forms or entry.forms(registry)
                cleans = cleans or entry.cleans(registry)
                waits = waits or entry.waits(registry)
            if forms and len(names) > 0:
                abort(
                    "http_app.api: effective graph has both Form or File and"
                    " Body inputs"
                )
            record.needs_cleanup = cleans
            record.has_forms = forms
            record.body_present = len(names) > 0
            record.body_embedded = embed or len(names) > 1
            if waits or forms:
                self.router._routes[
                    record.index
                ].endpoint = record.async_endpoint
        self._document = self.openapi()
        self._page = swagger_page(
            self.title, self.openapi_url, self.swagger_ui_oauth2_redirect_url
        )
        self._redirect_page = oauth2_redirect_page()

    def stop(mut self):
        self._uploads.stop()

    def endpoint(mut self, req: Request) -> Endpoint:
        self._uploads.limit = max(0, self.max_upload)
        self._uploads.directory = self.upload_directory
        self._uploads.capacity = self.upload_capacity
        req._ref.p[].api_uploads = Int(Pointer(to=self._uploads))
        req._ref.p[].api_route = 0
        req._ref.p[].api_overrides = Int(Pointer(to=self._overrides)) if len(
            self._overrides
        ) else 0
        comptime if reflect[Self.S].name() != reflect[NoState].name():
            req._ref.p[].application_state = Int(Pointer(to=self.state))
        if self.openapi_url.byte_length() > 0:
            var p = req.path()
            if (
                p == self.openapi_url
                or (
                    self.docs_url.byte_length() > 0
                    and (
                        p == self.docs_url
                        or (
                            self.swagger_ui_oauth2_redirect_url.byte_length()
                            > 0
                            and p == self.swagger_ui_oauth2_redirect_url
                        )
                    )
                )
            ) and not (req.method() == "GET" or req.method() == "HEAD"):
                req.add_param("*allow", "GET, HEAD")
                return Endpoint.call(_method_not_allowed)
            if p == self.openapi_url:
                req.add_param("*document", self._document)
                return Endpoint.call(_serve_document)
            if self.docs_url.byte_length() > 0 and p == self.docs_url:
                req.add_param("*page", self._page)
                return Endpoint.call(_serve_page)
            if (
                self.docs_url.byte_length() > 0
                and self.swagger_ui_oauth2_redirect_url.byte_length() > 0
                and p == self.swagger_ui_oauth2_redirect_url
            ):
                req.add_param("*page", self._redirect_page)
                return Endpoint.call(_serve_page)
        var selected = self.router._select(req)
        var index = selected[1]
        if index >= 0 and index < len(self._route_record):
            var record = self._route_record[index]
            if record >= 0:
                req._ref.p[].api_route = Int(
                    Pointer(to=self._api_routes[record])
                )
        return selected[0]
