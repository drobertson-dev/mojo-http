# Adapted from mojo-http 2f8b440; Apache-2.0 WITH LLVM-exception.
"""FastAPI's security schemes (`fastapi.security`), as dependencies.

    comptime oauth2 = OAuth2PasswordBearer["token", Scope["items", "Read items"]]

    struct CurrentUser(Resolver):
        comptime Out = User
        var token: Depends[oauth2]          # the bearer token, a String
        var scopes: SecurityScopes

        def resolve(self) raises -> User:
            ...

    struct ReadItems(Route):
        comptime Out = List[Item]
        var user: Security[CurrentUser, "items"]

Each scheme reads its credential from the request as FastAPI's does, and
answers 401 `{"detail": "Not authenticated"}` with FastAPI's
`WWW-Authenticate` field when it's missing. With `auto_error=False` its
value is an `Optional` instead, None when the credential is missing (a
malformed Basic credential is still a 401, as in FastAPI). The document
gets each scheme in `components.securitySchemes`, under its
`scheme_name` (the type's name by default), and each route its `security`.

One difference from FastAPI, on purpose: a bearer field with no token
(`Authorization: Bearer`) is no token. FastAPI's `OAuth2PasswordBearer`
passes on the token "", where its `HTTPBearer` refuses it."""

from http_app import Request

from .api import (
    Form,
    HTTPException,
    Inputs,
    SecurityScheme,
    _Query,
    _cookies,
    _last,
    _latin1,
)
from .json import quote


trait ScopeDecl:
    """An OAuth2 scope a scheme declares: `Scope["items", "Read items"]`."""

    comptime scope_name: StaticString
    comptime scope_description: StaticString


struct Scope[name: StaticString, description: StaticString](ScopeDecl):
    comptime scope_name = Self.name
    comptime scope_description = Self.description


@fieldwise_init
struct HTTPAuthorizationCredentials(Copyable):
    """What `HTTPBearer` reads: the scheme, as sent, and the credentials."""

    var scheme: String
    var credentials: String


@fieldwise_init
struct HTTPBasicCredentials(Copyable):
    """What `HTTPBasic` reads."""

    var username: String
    var password: String


# ------------------------------------------------------------------ schemes


@fieldwise_init
struct OAuth2PasswordBearer[
    token_url: StaticString,
    *scopes: ScopeDecl,
    scheme_name: StaticString = "OAuth2PasswordBearer",
    auto_error: Bool = True,
    refresh_url: StaticString = "",
    description: StaticString = "",
](SecurityScheme):
    """FastAPI's `OAuth2PasswordBearer`: the token of an `Authorization:
    Bearer <token>` field (the scheme in any case), a `String`. The
    document gets an OAuth2 password flow with `token_url` and the
    scopes."""

    comptime Out = String if Self.auto_error else Optional[String]
    comptime security_name = Self.scheme_name
    comptime security_required = Self.auto_error

    @staticmethod
    def authenticate(req: Request) raises -> Self.Out:
        var sp = _scheme_param(_authorization(req))
        if _ascii_lower(sp[0]) == "bearer" and sp[1].byte_length() > 0:
            return _found[Self.Out](sp[1])
        comptime if Self.auto_error:
            raise _not_authenticated("Bearer")
        else:
            return _missing[Self.Out, String]()

    @staticmethod
    def scheme_json() -> String:
        var declared = String()
        comptime for i in range(len(Self.scopes)):
            comptime S = Self.scopes[i]
            declared += String(
                "," if i > 0 else "",
                quote(S.scope_name),
                ":",
                quote(S.scope_description),
            )
        var flow = String(
            '{"scopes":{', declared, '},"tokenUrl":', quote(Self.token_url)
        )
        comptime if Self.refresh_url.byte_length() > 0:
            flow += String(',"refreshUrl":', quote(Self.refresh_url))
        return _with_description(
            String('{"type":"oauth2","flows":{"password":', flow, "}}}"),
            Self.description,
        )


@fieldwise_init
struct OAuth2AuthorizationCodeBearer[
    authorization_url: StaticString,
    token_url: StaticString,
    *scopes: ScopeDecl,
    scheme_name: StaticString = "OAuth2AuthorizationCodeBearer",
    auto_error: Bool = True,
    refresh_url: StaticString = "",
    description: StaticString = "",
](SecurityScheme):
    """FastAPI's `OAuth2AuthorizationCodeBearer`: the token of an
    `Authorization: Bearer <token>` field, as `OAuth2PasswordBearer` reads
    it. The document gets an OAuth2 authorization code flow with the two
    URLs, the refresh URL if given, and the scopes."""

    comptime Out = String if Self.auto_error else Optional[String]
    comptime security_name = Self.scheme_name
    comptime security_required = Self.auto_error

    @staticmethod
    def authenticate(req: Request) raises -> Self.Out:
        var sp = _scheme_param(_authorization(req))
        if _ascii_lower(sp[0]) == "bearer" and sp[1].byte_length() > 0:
            return _found[Self.Out](sp[1])
        comptime if Self.auto_error:
            raise _not_authenticated("Bearer")
        else:
            return _missing[Self.Out, String]()

    @staticmethod
    def scheme_json() -> String:
        var declared = String()
        comptime for i in range(len(Self.scopes)):
            comptime S = Self.scopes[i]
            declared += String(
                "," if i > 0 else "",
                quote(S.scope_name),
                ":",
                quote(S.scope_description),
            )
        var flow = String(
            '{"scopes":{',
            declared,
            '},"authorizationUrl":',
            quote(Self.authorization_url),
            ',"tokenUrl":',
            quote(Self.token_url),
        )
        comptime if Self.refresh_url.byte_length() > 0:
            flow += String(',"refreshUrl":', quote(Self.refresh_url))
        return _with_description(
            String(
                '{"type":"oauth2","flows":{"authorizationCode":', flow, "}}}"
            ),
            Self.description,
        )


@fieldwise_init
struct OpenIdConnect[
    open_id_connect_url: StaticString,
    scheme_name: StaticString = "OpenIdConnect",
    auto_error: Bool = True,
    description: StaticString = "",
](SecurityScheme):
    """FastAPI's `OpenIdConnect`: the whole `Authorization` field, whatever
    its scheme, a `String` (checking it is the application's). The
    document gets an OpenID Connect scheme with its discovery URL."""

    comptime Out = String if Self.auto_error else Optional[String]
    comptime security_name = Self.scheme_name
    comptime security_required = Self.auto_error

    @staticmethod
    def authenticate(req: Request) raises -> Self.Out:
        var authorization = _authorization(req)
        if authorization.byte_length() > 0:
            return _found[Self.Out](authorization^)
        comptime if Self.auto_error:
            raise _not_authenticated("Bearer")
        else:
            return _missing[Self.Out, String]()

    @staticmethod
    def scheme_json() -> String:
        return _with_description(
            String(
                '{"type":"openIdConnect","openIdConnectUrl":',
                quote(Self.open_id_connect_url),
                "}",
            ),
            Self.description,
        )


@fieldwise_init
struct HTTPBearer[
    scheme_name: StaticString = "HTTPBearer",
    auto_error: Bool = True,
    bearer_format: StaticString = "",
    description: StaticString = "",
](SecurityScheme):
    """FastAPI's `HTTPBearer`: an `Authorization: Bearer <credentials>`
    field, as `HTTPAuthorizationCredentials`."""

    comptime Out = HTTPAuthorizationCredentials if Self.auto_error else Optional[
        HTTPAuthorizationCredentials
    ]
    comptime security_name = Self.scheme_name
    comptime security_required = Self.auto_error

    @staticmethod
    def authenticate(req: Request) raises -> Self.Out:
        var sp = _scheme_param(_authorization(req))
        if _ascii_lower(sp[0]) == "bearer" and sp[1].byte_length() > 0:
            return _found[Self.Out](HTTPAuthorizationCredentials(sp[0], sp[1]))
        comptime if Self.auto_error:
            raise _not_authenticated("Bearer")
        else:
            return _missing[Self.Out, HTTPAuthorizationCredentials]()

    @staticmethod
    def scheme_json() -> String:
        var out = String('{"type":"http","scheme":"bearer"')
        comptime if Self.bearer_format.byte_length() > 0:
            out += String(',"bearerFormat":', quote(Self.bearer_format))
        return _with_description(out + "}", Self.description)


@fieldwise_init
struct HTTPBasic[
    realm: StaticString = "",
    scheme_name: StaticString = "HTTPBasic",
    auto_error: Bool = True,
    description: StaticString = "",
](SecurityScheme):
    """FastAPI's `HTTPBasic`: an `Authorization: Basic <base64>` field, as
    `HTTPBasicCredentials` (the password is what follows the first `:`).
    Base64 that doesn't decode, or that isn't ASCII, or has no `:`, is a
    401 even with `auto_error=False`, as in FastAPI."""

    comptime Out = HTTPBasicCredentials if Self.auto_error else Optional[
        HTTPBasicCredentials
    ]
    comptime security_name = Self.scheme_name
    comptime security_required = Self.auto_error

    @staticmethod
    def authenticate(req: Request) raises -> Self.Out:
        var auth = _authorization(req)
        var sp = _scheme_param(auth)
        if auth.byte_length() == 0 or _ascii_lower(sp[0]) != "basic":
            comptime if Self.auto_error:
                raise Self._refused()
            else:
                return _missing[Self.Out, HTTPBasicCredentials]()
        var data = b64decode(sp[1])
        if not data:
            raise Self._refused()
        var colon = -1
        for i in range(len(data.value())):
            var c = data.value()[i]
            if c >= 0x80:
                raise Self._refused()  # not ASCII
            if c == 0x3A and colon < 0:
                colon = i
        if colon < 0:
            raise Self._refused()
        var text = String(unsafe_from_utf8=data.value())
        return _found[Self.Out](
            HTTPBasicCredentials(
                String(text[byte=:colon]), String(text[byte = colon + 1 :])
            )
        )

    @staticmethod
    def _refused() -> HTTPException:
        comptime if Self.realm.byte_length() > 0:
            return _not_authenticated(String('Basic realm="', Self.realm, '"'))
        return _not_authenticated("Basic")

    @staticmethod
    def scheme_json() -> String:
        return _with_description(
            '{"type":"http","scheme":"basic"}', Self.description
        )


@fieldwise_init
struct APIKeyHeader[
    name: StaticString,
    scheme_name: StaticString = "APIKeyHeader",
    auto_error: Bool = True,
    description: StaticString = "",
](SecurityScheme):
    """FastAPI's `APIKeyHeader`: the request field `name`, a `String`
    (missing or empty: a 401)."""

    comptime Out = String if Self.auto_error else Optional[String]
    comptime security_name = Self.scheme_name
    comptime security_required = Self.auto_error

    @staticmethod
    def authenticate(req: Request) raises -> Self.Out:
        var key = _latin1(req.header_bytes(Self.name)) if req.has_header(
            Self.name
        ) else String()
        return _key[Self.Out, Self.auto_error](key^)

    @staticmethod
    def scheme_json() -> String:
        return _api_key_json("header", Self.name, Self.description)


@fieldwise_init
struct APIKeyQuery[
    name: StaticString,
    scheme_name: StaticString = "APIKeyQuery",
    auto_error: Bool = True,
    description: StaticString = "",
](SecurityScheme):
    """FastAPI's `APIKeyQuery`: the query parameter `name` (its last
    value), a `String`."""

    comptime Out = String if Self.auto_error else Optional[String]
    comptime security_name = Self.scheme_name
    comptime security_required = Self.auto_error

    @staticmethod
    def authenticate(req: Request) raises -> Self.Out:
        var key = _last(_Query(req.query()), Self.name)
        return _key[Self.Out, Self.auto_error](
            key.value().copy() if key else String()
        )

    @staticmethod
    def scheme_json() -> String:
        return _api_key_json("query", Self.name, Self.description)


@fieldwise_init
struct APIKeyCookie[
    name: StaticString,
    scheme_name: StaticString = "APIKeyCookie",
    auto_error: Bool = True,
    description: StaticString = "",
](SecurityScheme):
    """FastAPI's `APIKeyCookie`: the cookie `name`, a `String`."""

    comptime Out = String if Self.auto_error else Optional[String]
    comptime security_name = Self.scheme_name
    comptime security_required = Self.auto_error

    @staticmethod
    def authenticate(req: Request) raises -> Self.Out:
        var key = _last(_cookies(req), Self.name)
        return _key[Self.Out, Self.auto_error](
            key.value().copy() if key else String()
        )

    @staticmethod
    def scheme_json() -> String:
        return _api_key_json("cookie", Self.name, Self.description)


# ------------------------------------------------------------- token forms


struct OAuth2PasswordRequestForm(Inputs):
    """FastAPI's `OAuth2PasswordRequestForm`, a token route's form
    (`Depends[OAuth2PasswordRequestForm]`): `username` and `password`, and
    optionally `grant_type` (which must be "password"), `scope` (the scopes,
    space-separated: `scopes()`), `client_id` and `client_secret`."""

    var grant_type: Form[Optional[String], pattern="^password$"]
    var username: Form[String]
    var password: Form[String, format="password"]
    var scope: Form[String, default=""]
    var client_id: Form[Optional[String]]
    var client_secret: Form[Optional[String], format="password"]

    def scopes(self) -> List[String]:
        return _words(self.scope.value)


struct OAuth2PasswordRequestFormStrict(Inputs):
    """`OAuth2PasswordRequestForm`, with `grant_type` required. (FastAPI's
    marks neither secret `"format": "password"`; nor does this one)."""

    var grant_type: Form[String, pattern="^password$"]
    var username: Form[String]
    var password: Form[String]
    var scope: Form[String, default=""]
    var client_id: Form[Optional[String]]
    var client_secret: Form[Optional[String]]

    def scopes(self) -> List[String]:
        return _words(self.scope.value)


# ------------------------------------------------------------------ helpers


def _words(text: StringSpan) -> List[String]:
    """Python's `str.split()`: the runs between white space."""
    var b = text.as_bytes()
    var out = List[String]()
    var i = 0
    while i < len(b):
        var w = _py_space(b, i, False)
        if w > 0:
            i += w
            continue
        var j = i
        while j < len(b) and _py_space(b, j, False) == 0:
            j += 1
        out.append(String(text[byte=i:j]))
        i = j
    return out^


def _not_authenticated(www_authenticate: String) -> HTTPException:
    return HTTPException(
        401,
        "Not authenticated",
        headers=[("WWW-Authenticate", www_authenticate)],
    )


def _found[
    Out: Copyable & Deinitable, T: Copyable & Deinitable
](var value: T) -> Out:
    """A credential as the scheme's value: itself, or an `Optional` of it."""
    comptime if reflect[Out].name() == reflect[T].name():
        return rebind_var[Out](value^)
    return rebind_var[Out](Optional[T](value^))


def _missing[Out: Copyable & Deinitable, T: Copyable & Deinitable]() -> Out:
    return rebind_var[Out](Optional[T](None))


def _key[
    Out: Copyable & Deinitable, required: Bool
](var key: String) raises -> Out:
    """An API key: missing or empty is a 401 (`APIKey`), or None."""
    if key.byte_length() > 0:
        return _found[Out](key^)
    comptime if required:
        raise HTTPException(
            401, "Not authenticated", headers=[("WWW-Authenticate", "APIKey")]
        )
    else:
        return _missing[Out, String]()


def _authorization(req: Request) -> String:
    """The Authorization field as Starlette reads it (Latin-1), or ""."""
    if not req.has_header("authorization"):
        return String()
    return _latin1(req.header_bytes("authorization"))


def _scheme_param(value: String) -> Tuple[String, String]:
    """FastAPI's `get_authorization_scheme_param`: what precedes the first
    space, and the rest with Python's white space stripped."""
    var sp = value.find(" ")
    if sp < 0:
        return (value.copy(), String())
    return (String(value[byte=:sp]), _py_strip(value[byte = sp + 1 :]))


def _space_at(b: Span[UInt8, _], i: Int) -> Int:
    """The length of the UTF-8 character at `i` if Python's `str.isspace`
    takes it (3.14: the ASCII and Latin-1 ones, U+1680, U+2000-U+200A,
    U+2028, U+2029, U+202F, U+205F, U+3000), else 0."""
    var n = len(b)
    if i >= n:
        return 0
    var c = b[i]
    if c == 0x20 or (c >= 0x09 and c <= 0x0D) or (c >= 0x1C and c <= 0x1F):
        return 1
    if c == 0xC2 and i + 1 < n and (b[i + 1] == 0x85 or b[i + 1] == 0xA0):
        return 2
    if i + 2 < n:
        var c1 = b[i + 1]
        var c2 = b[i + 2]
        if c == 0xE1 and c1 == 0x9A and c2 == 0x80:
            return 3
        if (
            c == 0xE2
            and c1 == 0x80
            and (
                (c2 >= 0x80 and c2 <= 0x8A)
                or c2 == 0xA8
                or c2 == 0xA9
                or c2 == 0xAF
            )
        ):
            return 3
        if c == 0xE2 and c1 == 0x81 and c2 == 0x9F:
            return 3
        if c == 0xE3 and c1 == 0x80 and c2 == 0x80:
            return 3
    return 0


def _py_space(b: Span[UInt8, _], i: Int, back: Bool) -> Int:
    """The length of the white space (as Python's `str.isspace`) that starts
    at `i`, or with `back`, ends there; 0 if none."""
    if not back:
        return _space_at(b, i)
    for w in range(1, 4):
        if i - w >= 0 and _space_at(b, i - w) == w:
            return w
    return 0


def _py_strip(s: StringSpan) -> String:
    var b = s.as_bytes()
    var start = 0
    var end = len(b)
    while start < end:
        var w = _py_space(b, start, False)
        if w == 0:
            break
        start += w
    while end > start:
        var w = _py_space(b, end, True)
        if w == 0:
            break
        end -= w
    return String(s[byte=start:end])


def _ascii_lower(s: StringSpan) -> String:
    var out = String(capacity_bytes=s.byte_length())
    for b in s.as_bytes():
        out += chr(Int(b) + 32) if b >= 0x41 and b <= 0x5A else chr(Int(b))
    return out^


def _b64_value(c: UInt8) -> Int:
    if c >= 0x41 and c <= 0x5A:
        return Int(c) - 0x41
    if c >= 0x61 and c <= 0x7A:
        return Int(c) - 0x61 + 26
    if c >= 0x30 and c <= 0x39:
        return Int(c) - 0x30 + 52
    if c == 0x2B:
        return 62
    if c == 0x2F:
        return 63
    return -1


def b64decode(text: StringSpan) -> Optional[List[UInt8]]:
    """Python 3.14's `base64.b64decode(text)` (not strict), or None where it
    raises. Text that isn't ASCII is an error. Other characters outside the
    alphabet are skipped, `=` included, wherever it is. The data is every
    alphabet character in order. Only the end is checked: a last group of
    one character is an error; one of two needs two `=` after it, one of
    three needs one."""
    var b = text.as_bytes()
    for c in b:
        if c >= 0x80:
            return None
    var out = List[UInt8]()
    var quad = 0
    var left = 0
    var pads = 0
    for i in range(len(b)):
        if b[i] == 0x3D:
            pads += 1
            continue
        var v = _b64_value(b[i])
        if v < 0:
            continue
        pads = 0
        if quad == 0:
            left = v
            quad = 1
        elif quad == 1:
            out.append(UInt8(((left << 2) | (v >> 4)) & 0xFF))
            left = v & 0x0F
            quad = 2
        elif quad == 2:
            out.append(UInt8(((left << 4) | (v >> 2)) & 0xFF))
            left = v & 0x03
            quad = 3
        else:
            out.append(UInt8(((left << 6) | v) & 0xFF))
            quad = 0
    if quad == 1 or (quad == 2 and pads < 2) or (quad == 3 and pads < 1):
        return None
    return out^


def _with_description(var entry: String, description: StaticString) -> String:
    if description.byte_length() == 0:
        return entry^
    return String(
        entry[byte = 0 : entry.byte_length() - 1],
        ',"description":',
        quote(description),
        "}",
    )


def _api_key_json(
    location: StaticString, name: StaticString, description: StaticString
) -> String:
    return _with_description(
        String(
            '{"type":"apiKey","in":"', location, '","name":', quote(name), "}"
        ),
        description,
    )
