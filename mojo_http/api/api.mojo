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

from std.memory.alloc import unsafe_alloc
from std.os import abort
from std.sys import stderr

from mojo_http.http import App, Endpoint, Handler, Request, Response, Router

from .json import (
    K_LIST,
    K_MODEL,
    K_NONE,
    K_OPTIONAL,
    K_BOOL,
    K_FLOAT,
    K_INT,
    K_STRING,
    JsonReader,
    decode,
    detail_json,
    drop,
    encode,
    error_json,
    kind,
    parse_bool,
    parse_float,
    parse_int,
    put,
    quote,
    span,
    zero,
)
from .schema import (
    HTTP_VALIDATION_ERROR,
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

comptime NO_DEFAULT = "\x00no default"
"""An input's `default` when it has none: then it's required, unless it is
an `Optional` (None)."""
comptime _LOW = Int.MIN
comptime _HIGH = Int.MAX


# ---------------------------------------------------------------- inputs


trait Input:
    """A route field filled from the request; `Value` is what the handler
    gets, `source` where it comes from."""

    comptime Value: Copyable & Deinitable
    comptime source: Int


trait Checked:
    """An input with FastAPI's `default` and constraints, as its parameters
    say (`Query[Int, default="10", ge=1, le=100]`): `ge`, `gt`, `le`, `lt`
    (integers) for a number; `min_length`, `max_length` for a string, in
    characters. A value that breaks one gets Pydantic's error; the default
    is text, read as the input's type, and checked when the route is added."""

    comptime fallback: StaticString
    comptime at_least: Int
    comptime above: Int
    comptime at_most: Int
    comptime below: Int
    comptime shortest: Int
    comptime longest: Int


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


@fieldwise_init
struct Body[T: Copyable & Deinitable](Copyable, Input):
    """The request body, as JSON. A route has at most one."""

    comptime Value = Self.T
    comptime source = _BODY
    var value: Self.T


trait Dependency(Copyable, Deinitable):
    """A value computed from the request before the handler runs (FastAPI's
    `Depends`): a user from a token, a connection from a pool. It may raise
    an `HTTPException` (401, say), which stops the request."""

    @staticmethod
    def resolve(req: Request) raises -> Self:
        ...


@fieldwise_init
struct Depends[T: Dependency](Copyable, Input):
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


trait Route(Movable, Deinitable):
    """An endpoint: its fields are its inputs (see the module docs),
    `handle` its body, `Out` what it returns (sent as JSON), `status` the
    response status."""

    comptime Out: Movable & Deinitable
    comptime status: Int = 200

    def handle(self) raises -> Self.Out:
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


def _form(req: Request) -> _Query:
    """The request's form fields: an urlencoded body, or the text parts of a
    multipart one (file parts aside). Another body has none."""
    var ct = String(req.header("content-type")).lower()
    var b = req.body_bytes()
    var p = Int(b.unsafe_ptr())
    var n = len(b)
    if ct.startswith("application/x-www-form-urlencoded"):
        return _Query(span(p, n))
    var out = _Query("")
    if not ct.startswith("multipart/form-data"):
        return out^
    var boundary = _param(String(req.header("content-type")), "boundary")
    if boundary.byte_length() == 0:
        return out^
    var delim = String("--", boundary)
    var i = _find(p, n, 0, delim)
    while i >= 0:
        i += delim.byte_length()
        if i + 2 > n or (_byte(p, i) == 0x2D and _byte(p, i + 1) == 0x2D):
            break  # the closing delimiter
        var head_end = _find(p, n, i, "\r\n\r\n")
        if head_end < 0:
            break
        var head = _text(span(p + i, head_end - i))
        var start = head_end + 4
        var end = _find(p, n, start, String("\r\n", delim))
        if end < 0:
            break
        var name = String()
        var file = False
        for line in head.split("\r\n"):
            var l = String(line)
            if l.lower().startswith("content-disposition:"):
                name = _param(l, "name")
                file = l.lower().find("filename") >= 0
        if name.byte_length() > 0 and not file:
            out.keys.append(name^)
            out.values.append(_text(span(p + start, end - start)))
        i = end + 2
    return out^


def _last(fields: _Query, name: StringSpan) -> Optional[String]:
    """The last value of `name` in `fields`, or None."""
    var k = len(fields.keys) - 1
    while k >= 0:
        if fields.keys[k] == name:
            return fields.values[k].copy()
        k -= 1
    return None


def _chars(s: StringSpan) -> Int:
    """The characters (code points) of UTF-8 text."""
    var n = 0
    for b in s.as_bytes():
        if (b & 0xC0) != 0x80:
            n += 1
    return n


def _error_ctx(type: StringSpan, loc: String, msg: String, input: String, ctx: String) -> String:
    var e = error_json(type, loc, msg, input)
    return String(e[byte = 0 : e.byte_length() - 1], ',"ctx":{', ctx, "}}")


def _bound(mut errors: List[String], type: StringSpan, words: StringSpan, key: StringSpan, b: Int, float: Bool, loc: String, text: StringSpan):
    """One number constraint broken: Pydantic's error (the bound as an
    integer in the message, as the field's type in the context)."""
    var shown = String(Float64(b)) if float else String(b)
    errors.append(_error_ctx(type, loc, String("Input should be ", words, " ", b), quote(text), String('"', key, '":', shown)))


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
        comptime if FT.above != _LOW:
            if (v <= Float64(FT.above)) if float else (iv <= FT.above):
                _bound(errors, "greater_than", "greater than", "gt", FT.above, float, loc, text)
                return
        comptime if FT.at_least != _LOW:
            if (v < Float64(FT.at_least)) if float else (iv < FT.at_least):
                _bound(errors, "greater_than_equal", "greater than or equal to", "ge", FT.at_least, float, loc, text)
                return
        comptime if FT.below != _HIGH:
            if (v >= Float64(FT.below)) if float else (iv >= FT.below):
                _bound(errors, "less_than", "less than", "lt", FT.below, float, loc, text)
                return
        comptime if FT.at_most != _HIGH:
            if (v > Float64(FT.at_most)) if float else (iv > FT.at_most):
                _bound(errors, "less_than_equal", "less than or equal to", "le", FT.at_most, float, loc, text)
                return
    elif K == K_STRING:
        var n = _chars(text)
        comptime if FT.shortest >= 0:
            if n < FT.shortest:
                errors.append(_error_ctx(
                    "string_too_short", _loc(where, name, -1),
                    String("String should have at least ", FT.shortest, " character", "" if FT.shortest == 1 else "s"),
                    quote(text), String('"min_length":', FT.shortest),
                ))
                return
        comptime if FT.longest >= 0:
            if n > FT.longest:
                errors.append(_error_ctx(
                    "string_too_long", _loc(where, name, -1),
                    String("String should have at most ", FT.longest, " character", "" if FT.longest == 1 else "s"),
                    quote(text), String('"max_length":', FT.longest),
                ))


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
        if not v:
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
        comptime assert False, "mojo_http.api: a path, query or header input is a String, Int, Float64, Bool, or an Optional or List of one"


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


def _build[R: Route](req: Request, res: Response, mut errors: List[String], base: Int) raises:
    """Initialize the R at `base` from the request, recording input errors.
    If a dependency raises, the fields done so far are destroyed and the
    error propagates (the memory is left uninitialized)."""
    comptime N = reflect[R].field_count()
    comptime names = reflect[R].field_names()
    comptime types = reflect[R].field_types()
    var query = Optional[_Query](None)
    var cookies = Optional[_Query](None)
    var form = Optional[_Query](None)
    comptime for i in range(N):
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
                    form = _form(req)
                var text = _last(form.value(), name)
                if text and text.value().byte_length() == 0:
                    text = None  # an empty form field is absent, as in FastAPI
                _input[FT, V](text, "body", name, errors, va)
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
            comptime assert False, "mojo_http.api: a route's fields are inputs (Path, Query, Header, Cookie, Form, Body, Depends, State), or the Request or Response"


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


def _constraint_keys[FT: Checked, V: AnyType]() -> String:
    """FT's constraints as JSON Schema keys (one order everywhere; FastAPI's
    varies between parameters and form bodies, which means nothing)."""
    comptime K = kind[V]()
    comptime if K == K_OPTIONAL and conforms_to(V, Iterable):
        return _constraint_keys[FT, V.IteratorType[ImmutAnyOrigin].Element]()
    var out = String()
    comptime if K == K_STRING:
        comptime if FT.shortest >= 0:
            out += String(',"minLength":', FT.shortest)
        comptime if FT.longest >= 0:
            out += String(',"maxLength":', FT.longest)
    elif K == K_INT or K == K_FLOAT:
        comptime if FT.at_least != _LOW:
            out += String(',"minimum":', FT.at_least)
        comptime if FT.at_most != _HIGH:
            out += String(',"maximum":', FT.at_most)
        comptime if FT.above != _LOW:
            out += String(',"exclusiveMinimum":', FT.above)
        comptime if FT.below != _HIGH:
            out += String(',"exclusiveMaximum":', FT.below)
    if out.byte_length() > 0:
        return String(out[byte=1:])
    return out^


def _default_json[FT: Checked, V: AnyType]() -> String:
    """FT's default as JSON, empty if it has none."""
    comptime if FT.fallback == NO_DEFAULT:
        return String()
    comptime K = kind[V]()
    comptime if K == K_OPTIONAL and conforms_to(V, Iterable):
        return _default_json[FT, V.IteratorType[ImmutAnyOrigin].Element]()
    elif K == K_STRING:
        return quote(FT.fallback)
    elif K == K_INT:
        return String(parse_int(FT.fallback).or_else(0))
    elif K == K_FLOAT:
        return String(parse_float(FT.fallback).or_else(0.0))
    elif K == K_BOOL:
        return "true" if parse_bool(FT.fallback).or_else(False) else "false"
    return String()


def _inject(schema: String, keys: String) -> String:
    """`keys` added to a schema: inside its first alternative if it is an
    anyOf (an Optional's), else at its end."""
    if keys.byte_length() == 0:
        return schema
    if schema.startswith('{"anyOf":['):
        var close = schema.find("}")
        return String(schema[byte=:close], ",", keys, schema[byte=close:])
    return String(schema[byte = 0 : schema.byte_length() - 1], ",", keys, "}")


def _with_default(schema: String, default: String) -> String:
    if default.byte_length() == 0:
        return schema
    return String(schema[byte = 0 : schema.byte_length() - 1], ',"default":', default, "}")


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
                    var sch = _inject(schema[FT.Value](s), _constraint_keys[FT, FT.Value]())
                    sch = _with_default(sch, _default_json[FT, FT.Value]())
                    if out.byte_length() > 0:
                        out += ","
                    out += String(
                        '{"name":', quote(shown), ',"in":"', where, '","required":',
                        "true" if required else "false",
                        ',"schema":', with_title(sch, title(shown)), "}",
                    )


def _form_body[R: AnyType](op_id: StringSpan, mut s: Schemas) -> String:
    """The requestBody of a route with Form inputs (empty if it has none):
    FastAPI's `Body_<operation id>` component."""
    comptime names = reflect[R].field_names()
    comptime types = reflect[R].field_types()
    var props = String()
    var required = String()
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input) and conforms_to(FT, Checked):
            comptime if FT.source == _FORM:
                var name = materialize[names[i]]()
                var sch = _inject(schema[FT.Value](s), _constraint_keys[FT, FT.Value]())
                sch = with_title(_with_default(sch, _default_json[FT, FT.Value]()), title(name))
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
        ',"requestBody":{"content":{"application/x-www-form-urlencoded":{"schema":{"$ref":"#/components/schemas/',
        name, '"}}},"required":', "true" if required.byte_length() > 0 else "false", "}",
    )


def _operation[R: Route](method: StringSpan, path: StringSpan, summary: StringSpan, tags: StringSpan, mut s: Schemas) -> String:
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
        self._ops = List[String]()
        self._schemas = Schemas()
        self._validation = False
        self._document = String()
        self._page = String()

    # ------------------------------------------------------ routes

    def add[R: Route](mut self, method: StringSpan, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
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
                comptime if FT.source == _FORM:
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
            abort(String("mojo_http.api: ", reflect[R].base_name(), " has both Form and Body inputs: its form fields are its body"))
        self.router.route(method, router_pattern(path), _serve[R])
        self._ops.append(document_path(path))
        self._ops.append(String(method).lower())
        self._ops.append(_operation[R](method, document_path(path), summary, tags, self._schemas))
        if _has_inputs[R]():
            self._validation = True

    def get[R: Route](mut self, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        self.add[R]("GET", path, summary=summary, tags=tags)

    def post[R: Route](mut self, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        self.add[R]("POST", path, summary=summary, tags=tags)

    def put[R: Route](mut self, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        self.add[R]("PUT", path, summary=summary, tags=tags)

    def patch[R: Route](mut self, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
        self.add[R]("PATCH", path, summary=summary, tags=tags)

    def delete[R: Route](mut self, path: StringSpan, *, summary: StringSpan = "", tags: StringSpan = ""):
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
        if self.openapi_url.byte_length() > 0:
            var p = req.path()
            if p == self.openapi_url:
                req.add_param("*document", self._document)
                return Endpoint.call(_serve_document)
            if self.docs_url.byte_length() > 0 and p == self.docs_url:
                req.add_param("*page", self._page)
                return Endpoint.call(_serve_page)
        return self.router.endpoint(req)
