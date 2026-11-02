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
`Depends[T]` (`T.resolve(req)`, for authentication and the like) and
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

Endpoints are synchronous and run on the request's worker, after the whole
body has arrived (`max_body`). Each worker serves its own copy of the
`Api`, state included: like an application under several uvicorn workers,
a per-worker store isn't shared between workers.
"""

from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort, remove
from std.tempfile import NamedTemporaryFile
from std.sys import stderr

from mojo_http.http import App, Endpoint, ERR_TOO_LARGE, Handler, Request, Response, Router
from mojo_http.runtime.executor import spawn_raising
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
    is_integer_text,
    decode,
    detail_json,
    drop,
    encode,
    error_json,
    kind,
    length_error,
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


@fieldwise_init
struct Path[
    T: Copyable & Deinitable, *, ge: Int = _LOW, gt: Int = _LOW, le: Int = _HIGH, lt: Int = _HIGH,
    min_length: Int = -1, max_length: Int = -1,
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
    var value: Self.T


@fieldwise_init
struct Query[
    T: Copyable & Deinitable, *, default: StaticString = NO_DEFAULT, ge: Int = _LOW, gt: Int = _LOW,
    le: Int = _HIGH, lt: Int = _HIGH, min_length: Int = -1, max_length: Int = -1,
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
    var value: Self.T


@fieldwise_init
struct Header[
    T: Copyable & Deinitable, *, default: StaticString = NO_DEFAULT, ge: Int = _LOW, gt: Int = _LOW,
    le: Int = _HIGH, lt: Int = _HIGH, min_length: Int = -1, max_length: Int = -1,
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
    var value: Self.T


@fieldwise_init
struct Cookie[
    T: Copyable & Deinitable, *, default: StaticString = NO_DEFAULT, ge: Int = _LOW, gt: Int = _LOW,
    le: Int = _HIGH, lt: Int = _HIGH, min_length: Int = -1, max_length: Int = -1,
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
    var value: Self.T


@fieldwise_init
struct Form[
    T: Copyable & Deinitable, *, default: StaticString = NO_DEFAULT, ge: Int = _LOW, gt: Int = _LOW,
    le: Int = _HIGH, lt: Int = _HIGH, min_length: Int = -1, max_length: Int = -1,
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
        var f = open(self.path, "r")
        var b = f.read_bytes()
        f.close()
        return b^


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
struct Body[T: Copyable & Deinitable](Copyable, Input):
    """The request body, as JSON. A route has at most one."""

    comptime Value = Self.T
    comptime source = _BODY
    var value: Self.T


trait _DependencyValue(Copyable, Deinitable):
    pass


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


@fieldwise_init
struct Depends[T: _DependencyValue](Copyable, Input):
    comptime Value = Self.T
    comptime source = _DEPENDS
    var value: Self.T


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


@fieldwise_init
struct HTTPException(Writable):
    """`raise HTTPException(404, "Item not found")`: a response of that
    status with `{"detail": "Item not found"}`."""

    var status_code: Int
    var detail: String

    def write_to(self, mut w: Some[Writer]):
        w.write(_MARK, self.status_code, " ", self.detail)


def _send_json(res: Response, body: StringSpan):
    res.header("Content-Type", "application/json")
    res.text(body)


def _send_error(res: Response, message: String, route: StringSpan):
    """An exception from a dependency or a handler."""
    if message.startswith(_MARK):
        var rest = message[byte = _MARK.byte_length() :]
        var sp = rest.find(" ")
        var code = parse_int(rest[byte = 0 : max(sp, 0)])
        if sp > 0 and code and code.value() >= 200 and code.value() <= 999:
            res.status(code.value())
            _send_json(res, String('{"detail":', quote(rest[byte = sp + 1 :]), "}"))
            return
    print("mojo_http.api: ", route, " raised: ", message, sep="", file=stderr)
    res.status(500)
    res.header("Content-Type", "text/plain; charset=utf-8")
    res.text("Internal Server Error")


def _serve[R: Route](req: Request, res: Response):
    """What a route's requests run: build R from the request, then 422, or
    `handle` and its result as JSON."""
    var errors = List[String]()
    var slot = unsafe_alloc[R](1)
    try:
        _build[R](req, res, errors, Int(slot))
    except e:
        slot.unsafe_free()
        _send_error(res, String(e), reflect[R].base_name())
        return
    var r = slot.unsafe_take_pointee()
    slot.unsafe_free()
    if len(errors) > 0:
        res.status(422)
        _send_json(res, detail_json(errors))
        return
    res.status(R.status)
    try:
        var out = r.handle()
        comptime if R.status == 204 or R.status == 304:
            _ = out^
        else:
            var body = String(capacity_bytes=256)
            encode(out, body)
            _send_json(res, body)
    except e:
        _send_error(res, String(e), reflect[R].base_name())


__async def _serve_async[R: _RouteMetadata](req: Request, res: Response) -> Int:
    """What an AsyncRoute's requests run, and a Route's with an
    AsyncDependency or a File input: the body (a multipart one streamed,
    its files spooled); R built from the request, each async
    dependency resolved by a task of its own, joined, in field order; its
    422; then `handle` (an AsyncRoute's as a task too) and its result as
    JSON. The frame holds Ints only; a single return (the envelope's rule
    6)."""
    comptime types = reflect[R].field_types()
    var spool = _open_spool[R](req)
    var code = __await _receive(req, spool)
    var ctx = _prepare_async[R](req, res, code, spool)
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input):
            comptime if FT.source == _DEPENDS and conforms_to(FT.Value, AsyncDependency):
                if _build_async[R, _segment_start[R, i](), i](req, res, ctx):
                    var d = spawn_raising(FT.Value.resolve(req))
                    try:
                        var value = __await d^.join_linked()
                        _resolved[R, i](ctx, value^)
                    except e:
                        _unresolved[R, i](ctx, String(e))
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
    _close_spool(spool)
    return result


struct _AsyncBuild(Movable):
    """An async route's R as it is built, between the waits for its
    dependencies: on the heap, so the request's frame holds its address."""

    var slot: Int
    """The R, its fields initialized in order."""
    var spool: Int
    """The streamed form's `_Spool`, or 0."""
    var errors: List[String]
    var failed: Bool
    """A dependency raised, or the client left: the fields are destroyed,
    `message` is the error."""
    var message: String

    def __init__(out self, slot: Int, spool: Int):
        self.slot = slot
        self.spool = spool
        self.errors = List[String]()
        self.failed = False
        self.message = String()


def _segment_start[R: AnyType, upto: Int]() -> Int:
    """The first field after the last async dependency before `upto`."""
    comptime types = reflect[R].field_types()
    var start = 0
    comptime for j in range(reflect[R].field_count()):
        comptime if j < upto and _async_field[types[j]]():
            start = j + 1
    return start


def _async_field[T: AnyType]() -> Bool:
    comptime if conforms_to(T, Input):
        comptime if T.source == _DEPENDS:
            return conforms_to(T.Value, AsyncDependency)
    return False


def _async_dependencies[R: AnyType]() -> Bool:
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime if _async_field[types[i]]():
            return True
    return False


@no_inline
def _prepare_async[R: _RouteMetadata](req: Request, res: Response, code: Int, spool: Int) -> Int:
    """Before R is built: the body's outcome (`code`; 413, 408 or 400 for one
    that failed, FastAPI's 400 for a form past its limits). The address of
    an `_AsyncBuild`, or 0 when the request is answered already, or the
    client left."""
    if code != 0:
        if code == ERR_FORM:
            res.status(400)
            _send_json(res, String('{"detail":', quote(_spool_at(spool)[].problem), "}"))
        elif code != ERR_CANCELLED and code != ERR_CLOSED:
            res.status(413 if code == ERR_TOO_LARGE else (408 if code == ERR_TIMED_OUT else 400))
        return 0
    var ctx = unsafe_alloc[_AsyncBuild](1)
    ctx.unsafe_write(_AsyncBuild(Int(unsafe_alloc[R](1)), spool))
    return Int(ctx)


def _ctx(ctx: Int) -> Pointer[_AsyncBuild, MutUntrackedOrigin]:
    return Pointer[_AsyncBuild, MutUntrackedOrigin](unsafe_from_address=ctx)


@no_inline
def _build_async[R: _RouteMetadata, lo: Int, hi: Int](req: Request, res: Response, ctx: Int) -> Bool:
    """Fields `lo` to `hi` of R (none an async dependency), then whether the
    next one, an async dependency, is to be resolved."""
    if ctx == 0 or _ctx(ctx)[].failed:
        return False
    var c = _ctx(ctx)
    if req.context().cancelled():
        _drop_fields[R](c[].slot, lo)
        c[].failed = True
        return False
    try:
        _build[R, lo, hi](req, res, c[].errors, c[].slot, c[].spool)
    except e:
        c[].failed = True
        c[].message = String(e)
        return False
    return True


@no_inline
def _resolved[R: _RouteMetadata, i: Int, V: Movable](ctx: Int, var value: V):
    """Async dependency `i` resolved: its field gets the value."""
    comptime FT = reflect[R].field_types()[i]
    put(_ctx(ctx)[].slot + reflect[R].field_offset[index=i]() + reflect[FT].field_offset[index=0](), value^)


@no_inline
def _unresolved[R: _RouteMetadata, i: Int](ctx: Int, message: String):
    """Async dependency `i` raised (or was cancelled): the fields before it
    are destroyed."""
    var c = _ctx(ctx)
    _drop_fields[R](c[].slot, i)
    c[].failed = True
    c[].message = message


@no_inline
def _conclude_async[R: _RouteMetadata](req: Request, res: Response, ctx: Int, code: Int) -> Int:
    """The fields after the last async dependency, then R's address for
    `handle`, or the request's result (0, or ERR_CANCELLED or ERR_CLOSED
    when the client left) once it is answered: a dependency's error, or the
    422."""
    if ctx == 0:
        return code if code == ERR_CANCELLED or code == ERR_CLOSED else 0
    comptime N = reflect[R].field_count()
    _ = _build_async[R, _segment_start[R, N](), N](req, res, ctx)
    var c = _ctx(ctx)
    var slot = c[].slot
    var failed = c[].failed
    var message = c[].message.copy()
    var errors = c[].errors.copy()
    _ = c.unsafe_take_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[_AsyncBuild].single()))
    var p = Pointer[R, MutUntrackedOrigin](unsafe_from_address=slot)
    if failed or len(errors) > 0:
        if not failed:
            p.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[R].single()))
        if req.context().cancelled():
            return ERR_CANCELLED
        if failed:
            _send_error(res, message, reflect[R].base_name())
        else:
            res.status(422)
            _send_json(res, detail_json(errors))
        return 0
    res.status(R.status)
    return slot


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
        return ERR_CANCELLED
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
        var good = need > 0 and i + need < n
        if good:
            for k in range(1, need + 1):
                var d = Int(raw.as_bytes()[i + k])
                var a = lo if k == 1 else 0x80
                var z = hi if k == 1 else 0xBF
                if d < a or d > z:
                    good = False
                    break
        if good:
            out += span(p + i, need + 1)
            i += need + 1
        else:
            out += "�"
            i += 1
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


def _find(p: Int, n: Int, at: Int, needle: StringSpan) -> Int:
    """Where `needle` starts in the `n` bytes at `p`, from `at`; -1 if not."""
    var m = needle.byte_length()
    var q = needle.as_bytes()
    var i = at
    while i + m <= n:
        var same = True
        for k in range(m):
            if _byte(p + i, k) != q[k]:
                same = False
                break
        if same:
            return i
        i += 1
    return -1


def _delimiter(p: Int, n: Int, at: Int, delim: StringSpan, crlf: Bool) -> Int:
    """Where the next delimiter (after a CRLF, if `crlf`) starts, from `at`;
    -1 if none. It is one only if `--` or a CRLF follows it, or the body
    ends: `--XyZ-not-a-boundary` in a file is its content (python-multipart
    reads it so)."""
    var needle = String("\r\n", delim) if crlf else String(delim)
    var m = needle.byte_length()
    var i = at
    while True:
        var j = _find(p, n, i, needle)
        if j < 0:
            return -1
        var after = j + m
        if after + 2 > n:
            return j
        var a = _byte(p, after)
        var b = _byte(p, after + 1)
        if (a == 0x2D and b == 0x2D) or (a == 0x0D and b == 0x0A):
            return j
        i = j + 1


def _byte(addr: Int, i: Int) -> UInt8:
    return Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[unsafe_offset=i]


def _param(header: String, key: String) -> String:
    """A parameter of a field value (`boundary=...`, `name="..."`), quotes
    removed; empty if absent."""
    for part in header.split(";"):
        var t = String(part.strip())
        var eq = t.find("=")
        if eq > 0 and String(t[byte=:eq].strip()).lower() == key:
            var v = String(t[byte = eq + 1 :].strip())
            if v.byte_length() >= 2 and v.startswith('"') and v.endswith('"'):
                return String(v[byte = 1 : v.byte_length() - 1])
            return v^
    return String()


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
    var ct = String(req.header("content-type")).lower()
    var b = req.body_bytes()
    var p = Int(b.unsafe_ptr())
    var n = len(b)
    var out = _FormData()
    if ct.startswith("application/x-www-form-urlencoded"):
        out.fields = _Query(span(p, n))
        for k in range(len(out.fields.keys)):
            out.parts.append(_Part(out.fields.keys[k].copy(), False, out.fields.values[k].copy(), String(), None, 0, 0))
        return out^
    if not ct.startswith("multipart/form-data"):
        return out^
    var boundary = _param(String(req.header("content-type")), "boundary")
    if boundary.byte_length() == 0:
        return out^
    var delim = String("--", boundary)
    var i = _delimiter(p, n, 0, delim, False)
    while i >= 0:
        i += delim.byte_length()
        if i + 2 > n or (_byte(p, i) == 0x2D and _byte(p, i + 1) == 0x2D):
            break  # the closing delimiter
        var head_end = _find(p, n, i, "\r\n\r\n")
        if head_end < 0:
            break
        var head = _text(span(p + i, head_end - i))
        var start = head_end + 4
        var end = _delimiter(p, n, start, delim, True)
        if end < 0:
            break
        var name = String()
        var file = False
        var filename = String()
        var content_type = Optional[String](None)
        for line in head.split("\r\n"):
            var l = String(line)
            var lower = l.lower()
            if lower.startswith("content-disposition:"):
                name = _param(l, "name")
                file = lower.find("filename=") >= 0
                filename = _param(l, "filename")
            elif lower.startswith("content-type:"):
                content_type = String(l[byte=13:].strip())
        if name.byte_length() > 0 and file:
            out.parts.append(_Part(name^, True, String(), filename^, content_type^, start, end - start))
        elif name.byte_length() > 0:
            var text = _text(span(p + start, end - start))
            out.fields.keys.append(name.copy())
            out.fields.values.append(text.copy())
            out.parts.append(_Part(name^, False, text^, String(), None, 0, 0))
        i = _delimiter(p, n, end + 2, delim, False)
    return out^


# ------------------------------------------------- streamed multipart forms
#
# A route with File inputs reads a multipart body as it arrives (`read`),
# into a `_Spool`: text parts in memory, file parts in memory up to
# _SPOOL_SIZE and in a temporary file past it, as Starlette's
# SpooledTemporaryFile does. Its limits are Starlette's too (a part of text
# up to 1 MiB, 1000 files, 1000 fields), and the body's is `Api.max_upload`.
# The parts are those the buffered parser (`_form`) finds in the same body.

comptime _SPOOL_SIZE = 1024 * 1024
comptime _MAX_PART = 1024 * 1024
comptime _MAX_FILES = 1000
comptime _MAX_FIELDS = 1000
comptime _MAX_HEAD = 16 * 1024
comptime ERR_FORM = -4000
"""`_Spool`: a form past Starlette's limits (answered 400, in its words)."""

comptime _S_SEEK = 0  # looking for a delimiter
comptime _S_AFTER = 1  # just past one: the end ("--"), or a part's head
comptime _S_HEAD = 2
comptime _S_BODY = 3
comptime _S_DONE = 4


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
    """Bytes kept for the next chunk: a delimiter's possible start."""
    var parts: List[_Part]
    var files: List[_Stored]
    var name: String
    var file: Bool
    var filename: String
    var content_type: Optional[String]
    var text: List[UInt8]
    var current: _Stored
    var total: Int
    var limit: Int
    var fields: Int
    var error: Int
    var problem: String
    """Starlette's words for the limit the form went past (FastAPI's 400)."""

    def __init__(out self, boundary: StringSpan, limit: Int):
        self.delim = List[UInt8]("--".as_bytes())
        for b in boundary.as_bytes():
            self.delim.append(b)
        self.state = _S_SEEK
        self.buf = List[UInt8]()
        self.parts = List[_Part]()
        self.files = List[_Stored]()
        self.name = String()
        self.file = False
        self.filename = String()
        self.content_type = None
        self.text = List[UInt8]()
        self.current = _Stored()
        self.total = 0
        self.limit = limit
        self.fields = 0
        self.error = 0
        self.problem = String()

    def fail(mut self, problem: StringSpan):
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


@no_inline
def _open_spool[R: AnyType](req: Request) -> Int:
    """A `_Spool` for the request's body, if R has File inputs and the body
    is multipart; else 0 (the body is collected, as for any route)."""
    comptime if _has_files[R]():
        var ct = String(req.header("content-type"))
        if not ct.lower().startswith("multipart/form-data"):
            return 0
        var boundary = _param(ct, "boundary")
        if boundary.byte_length() == 0:
            return 0
        var limit = Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=Int(req.param("*upload").unsafe_ptr()))[]
        var p = unsafe_alloc[_Spool](1)
        p.unsafe_write(_Spool(boundary, limit))
        return Int(p)
    else:
        return 0


def _has_files[R: AnyType]() -> Bool:
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime if conforms_to(types[i], Input):
            comptime if types[i].source == _FILE:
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
        var t = NamedTemporaryFile(delete=False, prefix="mojo-http-upload-")
        sp.current.path = t.name.copy()
        t.close()
        var f = open(sp.current.path, "a")
        f.write_bytes(Span(sp.current.data))
        f.close()
        sp.current.data = List[UInt8]()
    var f = open(sp.current.path, "a")
    f.write_bytes(Span(b)[start:end])
    f.close()


def _begin_part(mut sp: _Spool, head: String):
    sp.name = String()
    sp.file = False
    sp.filename = String()
    sp.content_type = None
    for line in head.split("\r\n"):
        var l = String(line)
        var lower = l.lower()
        if lower.startswith("content-disposition:"):
            sp.name = _param(l, "name")
            sp.file = lower.find("filename=") >= 0
            sp.filename = _param(l, "filename")
        elif lower.startswith("content-type:"):
            sp.content_type = String(l[byte=13:].strip())
    sp.text = List[UInt8]()
    sp.current = _Stored()


def _end_part(mut sp: _Spool):
    """The current part is complete (its delimiter arrived)."""
    if sp.name.byte_length() == 0:
        _drop_stored(sp.current)
        return
    if sp.file:
        if len(sp.files) >= _MAX_FILES:
            _drop_stored(sp.current)
            sp.fail(String("Too many files. Maximum number of files is ", _MAX_FILES, "."))
            return
        sp.parts.append(_Part(sp.name.copy(), True, String(), sp.filename.copy(), sp.content_type.copy(), len(sp.files), sp.current.size))
        var done = _Stored()
        swap(done, sp.current)
        sp.files.append(done^)
    else:
        if sp.fields >= _MAX_FIELDS:
            sp.fail(String("Too many fields. Maximum number of fields is ", _MAX_FIELDS, "."))
            return
        sp.fields += 1
        sp.parts.append(_Part(sp.name.copy(), False, _text(StringSlice(unsafe_from_utf8=Span(sp.text))), String(), None, 0, 0))


def _drop_stored(mut st: _Stored):
    if st.path.byte_length() > 0:
        try:
            remove(st.path)
        except:
            pass
    st = _Stored()


def _next_delimiter(b: List[UInt8], at: Int, delim: Span[UInt8, _], crlf: Bool, end: Bool, mut wait: Bool) -> Int:
    """Where the next delimiter starts in `b`, from `at` (after a CRLF, if
    `crlf`); -1 if none. It is one only if `--` or a CRLF follows it (as
    `_delimiter` decides): `wait` when those bytes haven't arrived yet,
    unless the body has `end`ed."""
    var m = len(delim) + (2 if crlf else 0)
    var i = at
    wait = False
    while True:
        var j = _find_in(b, i, delim, crlf)
        if j < 0:
            return -1
        var after = j + m
        if after + 2 > len(b):
            wait = not end
            return j
        if (b[after] == 0x2D and b[after + 1] == 0x2D) or (b[after] == 0x0D and b[after + 1] == 0x0A):
            return j
        i = j + 1


def _feed(mut sp: _Spool, chunk: Span[UInt8, _], end: Bool = False) raises:
    """The next bytes of the body (none, and `end`, when it is over)."""
    for c in chunk:
        sp.buf.append(c)
    var b = sp.buf^
    sp.buf = List[UInt8]()
    var i = 0
    var dl = len(sp.delim)
    var wait = False
    while sp.error == 0:
        if sp.state == _S_SEEK:
            var at = _next_delimiter(b, i, Span(sp.delim), False, end, wait)
            if at < 0:
                i = max(i, len(b) - dl + 1)
                break
            if wait:
                i = at
                break
            i = at + dl
            sp.state = _S_AFTER
        elif sp.state == _S_AFTER:
            if len(b) - i < 2:
                if end:
                    sp.state = _S_DONE
                break
            if b[i] == 0x2D and b[i + 1] == 0x2D:
                sp.state = _S_DONE
            else:
                sp.state = _S_HEAD
        elif sp.state == _S_HEAD:
            var end = _find_in(b, i, "\r\n\r\n".as_bytes(), False)
            if end < 0:
                if len(b) - i > _MAX_HEAD:
                    sp.fail("There was an error parsing the body")
                break
            _begin_part(sp, _text(StringSlice(unsafe_from_utf8=Span(b)[i:end])))
            i = end + 4
            sp.state = _S_BODY
        elif sp.state == _S_BODY:
            var stop = _next_delimiter(b, i, Span(sp.delim), True, end, wait)
            if stop < 0:
                # Keep what could be the start of the delimiter.
                var keep = max(i, len(b) - (dl + 2) + 1)
                _sink(sp, b, i, keep)
                i = keep
                break
            _sink(sp, b, i, stop)
            i = stop
            if sp.error != 0 or wait:
                break
            _end_part(sp)
            i = stop + 2
            sp.state = _S_SEEK
        else:
            i = len(b)
            break
    if sp.error == 0:
        for k in range(i, len(b)):
            sp.buf.append(b[k])


def _spool_end(mut sp: _Spool) raises:
    """The body is over: a delimiter at its very end counts (as `_form`
    takes one), and a part without its delimiter is dropped."""
    _feed(sp, Span[UInt8, ImmUntrackedOrigin](), end=True)
    if sp.state == _S_BODY or sp.state == _S_HEAD:
        _drop_stored(sp.current)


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
    if n == 0:
        try:
            _spool_end(sp)
        except e:
            print("mojo_http.api: spooling an upload: ", e, sep="", file=stderr)
            sp.fail("There was an error parsing the body")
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
    if form.spool != 0:
        ref f = _spool_at(form.spool)[].files[part.start]
        return UploadFile(part.filename.copy(), part.content_type.copy(), f.size, f.data.copy(), f.path)
    var b = req.body_bytes()
    var content = List[UInt8](capacity=part.n)
    for k in range(part.n):
        content.append(b[part.start + k])
    return UploadFile(part.filename.copy(), part.content_type.copy(), part.n, content^)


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
        var v = parse_float(text).or_else(0.0) if float else Float64(parse_int(text).or_else(0))
        var iv = parse_int(text).or_else(0)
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
        var v = parse_int(raw)
        if not v and is_integer_text(raw):
            errors.append(error_json("int_parsing_size", _loc(where, name, index), "Unable to parse input string as an integer, exceeded maximum size", quote(raw)))
        elif not v:
            errors.append(error_json("int_parsing", _loc(where, name, index), "Input should be a valid integer, unable to parse string as an integer", quote(raw)))
        put(addr, v.or_else(0))
    elif K == K_FLOAT:
        var v = parse_float(raw)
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
        var v = parse_int(raw)
        if not v and not is_integer_text(raw):
            # "2.0", not an integer's text past 64 bits (its float rounds).
            var f = parse_float(raw)
            if f and f.value() == f.value() and f.value() > -9.2233720368547758e18 and f.value() < 9.2233720368547758e18 and Float64(Int(f.value())) == f.value():
                v = Int(f.value())
        if not v and T.choice_name.byte_length() > 0 and is_integer_text(raw):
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
    var b = req.body_bytes()
    if len(b) == 0:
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


def header_name(field: StringSpan) -> String:
    return String(field).replace("_", "-")


def _drop_fields[R: AnyType](base: Int, upto: Int):
    """Destroy the first `upto` fields of the R at `base`."""
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        if i < upto:
            drop[types[i]](base + reflect[R].field_offset[index=i]())


def _build[R: _RouteMetadata, lo: Int = 0, hi: Int = -1](req: Request, res: Response, mut errors: List[String], base: Int, spool: Int = 0) raises:
    """Initialize the R at `base` from the request, recording input errors:
    its fields from `lo` to `hi` (all, by default), the ones before `lo`
    done already. If a dependency raises, the fields done so far are
    destroyed and the error propagates (the memory is left uninitialized).
    An async dependency is left to `_serve_async`."""
    comptime N = reflect[R].field_count()
    comptime H = N if hi < 0 else hi
    comptime names = reflect[R].field_names()
    comptime types = reflect[R].field_types()
    var query = Optional[_Query](None)
    var cookies = Optional[_Query](None)
    var form = Optional[_FormData](None)
    comptime for i in range(N):
        comptime if i >= lo and i < H:
            comptime FT = types[i]
            var a = base + reflect[R].field_offset[index=i]()
            comptime if conforms_to(FT, Input):
                comptime V = FT.Value
                var va = a + reflect[FT].field_offset[index=0]()
                var name = materialize[names[i]]()
                comptime if FT.source == _PATH and conforms_to(FT, Checked):
                    var raw = req.param(name)
                    var text = String(raw) if _plain(raw, False) else unquote(raw, False)
                    _input[FT, V](text, "path", name, errors, va)
                elif FT.source == _QUERY and conforms_to(FT, Checked):
                    if not query:
                        query = _Query(req.query())
                    comptime if kind[V]() == K_LIST:
                        _from_query[V](query.value(), name, errors, va)
                    else:
                        _input[FT, V](_last(query.value(), name), "query", name, errors, va)
                elif FT.source == _HEADER and conforms_to(FT, Checked):
                    var h = header_name(name)
                    var text = Optional[String](_latin1(req.header_bytes(h))) if req.has_header(h) else Optional[String](None)
                    _input[FT, V](text, "header", h, errors, va)
                elif FT.source == _COOKIE and conforms_to(FT, Checked):
                    if not cookies:
                        cookies = _cookies(req)
                    _input[FT, V](_last(cookies.value(), name), "cookie", name, errors, va)
                elif FT.source == _FORM and conforms_to(FT, Checked):
                    comptime assert kind[V]() != K_LIST, "mojo_http.api: a Form input is a String, Int, Float64, Bool, or an Optional of one"
                    if not form:
                        form = _form(req, spool)
                    var text = _last(form.value().fields, name)
                    if text and text.value().byte_length() == 0:
                        text = None  # an empty form field is absent, as in FastAPI
                    _input[FT, V](text, "body", name, errors, va)
                elif FT.source == _FILE:
                    if not form:
                        form = _form(req, spool)
                    try:
                        _from_files[V](req, form.value(), name, errors, va)
                    except e:
                        _drop_fields[R](base, i + 1)
                        raise e^
                elif FT.source == _BODY:
                    _from_body[V](req, errors, va)
                elif FT.source == _DEPENDS:
                    comptime if conforms_to(V, Dependency):
                        try:
                            put(va, V.resolve(req))
                        except e:
                            _drop_fields[R](base, i)
                            raise e^
                elif FT.source == _STATE:
                    put(va, Int(req.param("*state").unsafe_ptr()))
            elif reflect[FT].name() == reflect[Request].name():
                put(a, req)
            elif reflect[FT].name() == reflect[Response].name():
                put(a, res)
            else:
                comptime assert False, "mojo_http.api: a route's fields are inputs (Path, Query, Header, Cookie, Form, File, Body, Depends, State), or the Request or Response"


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
    """Whether R has inputs that can fail validation (FastAPI documents a
    422 response then)."""
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input):
            comptime if FT.source != _DEPENDS and FT.source != _STATE:
                return True
    return False


def _required[FT: Input]() -> Bool:
    """Whether an input must be given: not an Optional, and no default."""
    comptime if conforms_to(FT, Checked):
        comptime if FT.fallback != NO_DEFAULT:
            return False
    return kind[FT.Value]() != K_OPTIONAL


def _parameters[R: AnyType](source: Int, mut s: Schemas, mut out: String):
    """The document's parameters of one source (path, query, header or
    cookie)."""
    comptime names = reflect[R].field_names()
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input) and conforms_to(FT, Checked):
            comptime if FT.source == _PATH or FT.source == _QUERY or FT.source == _HEADER or FT.source == _COOKIE:
                if FT.source == source:
                    var name = materialize[names[i]]()
                    var shown = header_name(name) if source == _HEADER else name
                    var where = "path" if source == _PATH else (
                        "query" if source == _QUERY else ("header" if source == _HEADER else "cookie")
                    )
                    var required = source == _PATH or _required[FT]()
                    var sch = inject(schema[FT.Value](s), constraint_keys[FT, FT.Value]())
                    sch = with_default(sch, default_json[FT, FT.Value]())
                    if out.byte_length() > 0:
                        out += ","
                    out += String(
                        '{"name":', quote(shown), ',"in":"', where, '","required":',
                        "true" if required else "false",
                        ',"schema":', with_title(sch, title(shown)), "}",
                    )


comptime _BINARY = '{"type":"string","contentMediaType":"application/octet-stream"}'


def _file_schema[V: AnyType]() -> String:
    """A File input's schema: binary, a list of it, or an optional one."""
    comptime K = kind[V]()
    comptime if K == K_OPTIONAL and conforms_to(V, Iterable):
        return String('{"anyOf":[', _file_schema[V.IteratorType[ImmutAnyOrigin].Element](), ',{"type":"null"}]}')
    elif K == K_LIST and conforms_to(V, Iterable) and reflect[V].name() != reflect[List[UInt8]].name():
        return String('{"items":', _BINARY, ',"type":"array"}')
    return _BINARY


def _form_body[R: AnyType](op_id: StringSpan, mut s: Schemas) -> String:
    """The requestBody of a route with Form or File inputs (empty if it has
    neither): FastAPI's `Body_<operation id>` component, urlencoded, or
    multipart when there are files."""
    comptime names = reflect[R].field_names()
    comptime types = reflect[R].field_types()
    var props = String()
    var required = String()
    var files = False
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input) and conforms_to(FT, Checked):
            comptime if FT.source == _FORM or FT.source == _FILE:
                var name = materialize[names[i]]()
                var sch: String
                comptime if FT.source == _FILE:
                    sch = with_title(_file_schema[FT.Value](), title(name))
                    files = True
                else:
                    sch = inject(schema[FT.Value](s), constraint_keys[FT, FT.Value]())
                    sch = with_title(with_default(sch, default_json[FT, FT.Value]()), title(name))
                props += String("," if props.byte_length() > 0 else "", quote(name), ":", sch)
                if _required[FT]():
                    required += String("," if required.byte_length() > 0 else "", quote(name))
    if props.byte_length() == 0:
        return String()
    var name = String("Body_", op_id)
    var body = String('{"properties":{', props, '},"type":"object"')
    if required.byte_length() > 0:
        body += String(',"required":[', required, "]")
    body += String(',"title":', quote(name), "}")
    s.add(name, name.copy(), body^)
    return String(
        ',"requestBody":{"content":{"', "multipart/form-data" if files else "application/x-www-form-urlencoded",
        '":{"schema":{"$ref":"#/components/schemas/', name, '"}}},"required":',
        "true" if required.byte_length() > 0 else "false", "}",
    )


def _operation[R: _RouteMetadata](method: StringSpan, path: StringSpan, summary: StringSpan, tags: StringSpan, mut s: Schemas) -> String:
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
    out += String('"summary":', quote(String(summary) if summary.byte_length() > 0 else words(name)))
    var op_id = snake(name)
    for b in path.as_bytes():
        var c = Int(b)
        var word = (c >= 0x30 and c <= 0x39) or (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A) or c == 0x5F
        op_id += chr(c) if word else "_"
    op_id += "_"
    op_id += String(method).lower()
    out += String(',"operationId":', quote(op_id))
    var params = String()
    _parameters[R](_PATH, s, params)
    _parameters[R](_QUERY, s, params)
    _parameters[R](_HEADER, s, params)
    _parameters[R](_COOKIE, s, params)
    if params.byte_length() > 0:
        out += String(',"parameters":[', params, "]")
    out += _form_body[R](op_id, s)
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input):
            comptime if FT.source == _BODY:
                comptime optional = kind[FT.Value]() == K_OPTIONAL
                out += String(
                    ',"requestBody":{"content":{"application/json":{"schema":',
                    schema[FT.Value](s), '}},"required":', "false" if optional else "true", "}",
                )
    out += String(',"responses":{"', R.status, '":{"description":"Successful Response"')
    comptime if R.status != 204 and R.status != 304:
        comptime if kind[R.Out]() == K_NONE:
            out += ',"content":{"application/json":{"schema":{}}}'
        else:
            # FastAPI titles a response schema that isn't a model's.
            var response = with_title(schema[R.Out](s), title(String("Response_", op_id)))
            out += String(',"content":{"application/json":{"schema":', response, "}}")
    out += "}"
    if _has_inputs[R]():
        out += ',"422":{"description":"Validation Error","content":{"application/json":{"schema":{"$ref":"#/components/schemas/HTTPValidationError"}}}}'
    out += "}}"
    return out^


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
    var max_upload: Int
    """The most bytes a multipart body may have on a route with File
    inputs, which is streamed (not bounded by the server's `max_body`):
    1 GiB. Past it, 413."""
    var _ops: List[String]
    """Three strings per route: document path, method, operation."""
    var _schemas: Schemas
    var _validation: Bool
    var _document: String
    var _page: String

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
        self.max_upload = 1 << 30
        self._ops = List[String]()
        self._schemas = Schemas()
        self._validation = False
        self._document = String()
        self._page = String()

    # ------------------------------------------------------ routes

    def add[R: _RouteMetadata](mut self, method: StringSpan, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        """Route `method` requests for `path` (FastAPI's syntax:
        `/items/{item_id}`, `/files/{rest:path}`) to R. `tags` is a
        comma-separated list, for the document."""
        comptime names = reflect[R].field_names()
        comptime types = reflect[R].field_types()
        var bodies = 0
        var forms = 0
        comptime for i in range(reflect[R].field_count()):
            comptime FT = types[i]
            comptime if conforms_to(FT, Input) and conforms_to(FT, Checked):
                comptime if FT.source == _FORM or FT.source == _FILE:
                    forms += 1
                comptime if FT.fallback != NO_DEFAULT:
                    # The default is read when the input is absent: it must
                    # be a valid value of the input's type.
                    var errors = List[String]()
                    var slot = unsafe_alloc[FT.Value](1)
                    _from_text[FT.Value](FT.fallback, errors, "query", "", -1, Int(slot))
                    drop[FT.Value](Int(slot))
                    slot.unsafe_free()
                    if len(errors) > 0:
                        abort(String("mojo_http.api: ", reflect[R].base_name(), ".", materialize[names[i]](), "'s default \"", FT.fallback, "\" isn't a valid value of its type"))
            comptime if conforms_to(FT, Input):
                comptime if FT.source == _STATE:
                    comptime assert reflect[FT.Value].name() == reflect[Self.S].name(), "mojo_http.api: a State input must have the Api's state type"
                comptime if FT.source == _BODY:
                    bodies += 1
                comptime if FT.source == _PATH:
                    var name = materialize[names[i]]()
                    if String("{", name, "}") not in path and String("{", name, ":") not in path:
                        abort(String("mojo_http.api: ", reflect[R].base_name(), ".", name, " is a path input, but ", path, " has no {", name, "}"))
        if bodies > 1:
            abort(String("mojo_http.api: ", reflect[R].base_name(), " has more than one Body input"))
        if bodies > 0 and forms > 0:
            abort(String("mojo_http.api: ", reflect[R].base_name(), " has both Form or File and Body inputs: its form is its body"))
        comptime if conforms_to(R, AsyncRoute) or _async_dependencies[R]() or _has_files[R]():
            self.router.route[_serve_async[R]](method, router_pattern(path))
        else:
            comptime assert conforms_to(R, Route), "mojo_http.api: a route implements Route or AsyncRoute"
            self.router.route(method, router_pattern(path), _serve[R])
        self._ops.append(document_path(path))
        self._ops.append(String(method).lower())
        self._ops.append(_operation[R](method, document_path(path), summary, tags, self._schemas))
        if _has_inputs[R]():
            self._validation = True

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
        if s.count() > 0:
            out += String(',"components":{"schemas":', s.json(), "}")
        out += "}"
        return out^

    # --------------------------------------------------------- App

    def start(mut self, worker: Int):
        self._document = self.openapi()
        self._page = swagger_page(self.title, self.openapi_url)

    def endpoint(mut self, req: Request) -> Endpoint:
        comptime if reflect[Self.S].name() != reflect[NoState].name():
            req.add_param("*state", span(Int(Pointer(to=self.state)), 0))
        req.add_param("*upload", span(Int(Pointer(to=self.max_upload)), 0))
        if self.openapi_url.byte_length() > 0:
            var p = req.path()
            if p == self.openapi_url:
                req.add_param("*document", self._document)
                return Endpoint.call(_serve_document)
            if self.docs_url.byte_length() > 0 and p == self.docs_url:
                req.add_param("*page", self._page)
                return Endpoint.call(_serve_page)
        return self.router.endpoint(req)
