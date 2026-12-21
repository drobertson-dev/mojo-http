# tests/api/fastapi_auth_app.py in mojo_http.api: the auth suite of
# tests/api/api_check.py (`--suite auth`). The security schemes, with and
# without auto_error; the token form; scopes through Security and
# SecurityScopes; a route-level scheme; two schemes on one route.
#
#   pixi run mojo build -I . tests/api/auth_server.mojo -o build/auth_server
#   build/auth_server [PORT] [WORKERS]

from std.sys import argv

from mojo_http.api import (
    APIKeyCookie,
    APIKeyHeader,
    APIKeyQuery,
    Api,
    Depends,
    HTTPBasic,
    HTTPBearer,
    HTTPException,
    OAuth2AuthorizationCodeBearer,
    OAuth2PasswordBearer,
    OAuth2PasswordRequestForm,
    OAuth2PasswordRequestFormStrict,
    OpenIdConnect,
    Resolver,
    Route,
    Scope,
    Security,
    SecurityScopes,
    serve,
)

comptime oauth2 = OAuth2PasswordBearer["token", Scope["items", "Read items"], Scope["me", "Read me"]]
comptime maybe_oauth2 = OAuth2PasswordBearer["token", scheme_name="MaybeOAuth2", auto_error=False]
comptime bearer = HTTPBearer[]
comptime maybe_bearer = HTTPBearer[scheme_name="MaybeBearer", auto_error=False]
comptime basic = HTTPBasic[realm="api"]
comptime maybe_basic = HTTPBasic[scheme_name="MaybeBasic", auto_error=False]
comptime key_header = APIKeyHeader["X-Key"]
comptime key_query = APIKeyQuery["key", auto_error=False]
comptime key_cookie = APIKeyCookie["session"]
comptime code = OAuth2AuthorizationCodeBearer[
    "https://auth.example/authorize",
    "https://auth.example/token",
    Scope["read", "Read things"],
    scheme_name="Code",
    refresh_url="https://auth.example/refresh",
]
comptime maybe_code = OAuth2AuthorizationCodeBearer["/authorize", "/token", scheme_name="MaybeCode", auto_error=False]
comptime oidc = OpenIdConnect["https://auth.example/.well-known/openid-configuration"]
comptime maybe_oidc = OpenIdConnect["/openid", scheme_name="MaybeOidc", auto_error=False]


@fieldwise_init
struct Token(Copyable):
    var access_token: String
    var token_type: String
    var scopes: List[String]
    var grant_type: Optional[String]


@fieldwise_init
struct Strict(Copyable):
    var username: String
    var grant_type: String


@fieldwise_init
struct Bearer(Copyable):
    var token: String


@fieldwise_init
struct Maybe(Copyable):
    var token: Optional[String]


@fieldwise_init
struct Credentials(Copyable):
    var scheme: String
    var credentials: String


@fieldwise_init
struct Basic(Copyable):
    var username: String
    var password: String


@fieldwise_init
struct Keys(Copyable):
    var header: String
    var query: Optional[String]


@fieldwise_init
struct Session(Copyable):
    var session: String


@fieldwise_init
struct Me(Copyable):
    var name: String
    var scopes: List[String]


@fieldwise_init
struct Done(Copyable):
    var ok: Bool


struct CurrentUser(Resolver):
    comptime Out = Me
    var scopes: SecurityScopes
    var token: Depends[oauth2]

    def resolve(self) raises -> Me:
        if self.token.value != "good":
            raise HTTPException(401, "Invalid token", headers=[("WWW-Authenticate", String('Bearer scope="', self.scopes.scope_str, '"'))])
        return Me("ana", self.scopes.scopes.copy())


struct LogIn(Route):
    comptime Out = Token
    comptime status = 200
    var form: Depends[OAuth2PasswordRequestForm]

    def handle(self) raises -> Token:
        ref f = self.form.value
        return Token(f.username.value.copy(), "bearer", f.scopes(), f.grant_type.value.copy())


struct LogInStrictly(Route):
    comptime Out = Strict
    var form: Depends[OAuth2PasswordRequestFormStrict]

    def handle(self) raises -> Strict:
        return Strict(self.form.value.username.value.copy(), self.form.value.grant_type.value.copy())


struct ReadOauth(Route):
    comptime Out = Bearer
    var token: Depends[oauth2]

    def handle(self) raises -> Bearer:
        return Bearer(self.token.value.copy())


struct ReadMaybeOauth(Route):
    comptime Out = Maybe
    var token: Depends[maybe_oauth2]

    def handle(self) raises -> Maybe:
        return Maybe(self.token.value.copy())


struct ReadCode(Route):
    comptime Out = Bearer
    var token: Depends[code]

    def handle(self) raises -> Bearer:
        return Bearer(self.token.value.copy())


struct ReadMaybeCode(Route):
    comptime Out = Maybe
    var token: Depends[maybe_code]

    def handle(self) raises -> Maybe:
        return Maybe(self.token.value.copy())


struct ReadOidc(Route):
    comptime Out = Bearer
    var token: Depends[oidc]

    def handle(self) raises -> Bearer:
        return Bearer(self.token.value.copy())


struct ReadMaybeOidc(Route):
    comptime Out = Maybe
    var token: Depends[maybe_oidc]

    def handle(self) raises -> Maybe:
        return Maybe(self.token.value.copy())


struct ReadBearer(Route):
    comptime Out = Credentials
    var c: Depends[bearer]

    def handle(self) raises -> Credentials:
        return Credentials(self.c.value.scheme.copy(), self.c.value.credentials.copy())


struct ReadMaybeBearer(Route):
    comptime Out = Maybe
    var c: Depends[maybe_bearer]

    def handle(self) raises -> Maybe:
        if self.c.value:
            return Maybe(self.c.value.value().credentials.copy())
        return Maybe(None)


struct ReadBasic(Route):
    comptime Out = Basic
    var c: Depends[basic]

    def handle(self) raises -> Basic:
        return Basic(self.c.value.username.copy(), self.c.value.password.copy())


struct ReadMaybeBasic(Route):
    comptime Out = Maybe
    var c: Depends[maybe_basic]

    def handle(self) raises -> Maybe:
        if self.c.value:
            return Maybe(self.c.value.value().username.copy())
        return Maybe(None)


struct ReadKeys(Route):
    comptime Out = Keys
    var header: Depends[key_header]
    var query: Depends[key_query]

    def handle(self) raises -> Keys:
        return Keys(self.header.value.copy(), self.query.value.copy())


struct ReadSession(Route):
    comptime Out = Session
    var session: Depends[key_cookie]

    def handle(self) raises -> Session:
        return Session(self.session.value.copy())


struct ReadItems(Route):
    comptime Out = Me
    var user: Security[CurrentUser, "items"]

    def handle(self) raises -> Me:
        return self.user.value.copy()


struct ReadMe(Route):
    """FastAPI's `dependencies=[Security(...)]`: a field never read."""

    comptime Out = Done
    var _user: Security[CurrentUser, "me"]

    def handle(self) raises -> Done:
        return Done(True)


struct ReadBoth(Route):
    comptime Out = Keys
    var token: Depends[oauth2]
    var key: Depends[key_header]

    def handle(self) raises -> Keys:
        return Keys(self.key.value.copy(), self.token.value.copy())


def arg_int(i: Int, default: Int) -> Int:
    var args = argv()
    if len(args) > i:
        try:
            return Int(String(args[i]))
        except:
            pass
    return default


def main() raises:
    var api = Api(title="Auth")
    api.post[LogIn]("/token")
    api.post[LogInStrictly]("/token/strict")
    api.get[ReadOauth]("/oauth")
    api.get[ReadMaybeOauth]("/oauth/maybe")
    api.get[ReadCode]("/code")
    api.get[ReadMaybeCode]("/code/maybe")
    api.get[ReadOidc]("/oidc")
    api.get[ReadMaybeOidc]("/oidc/maybe")
    api.get[ReadBearer]("/bearer")
    api.get[ReadMaybeBearer]("/bearer/maybe")
    api.get[ReadBasic]("/basic")
    api.get[ReadMaybeBasic]("/basic/maybe")
    api.get[ReadKeys]("/keys")
    api.get[ReadSession]("/session")
    api.get[ReadItems]("/items")
    api.get[ReadMe]("/me")
    api.get[ReadBoth]("/both")
    serve(api^, "0.0.0.0", arg_int(1, 8000), workers=arg_int(2, 1))
