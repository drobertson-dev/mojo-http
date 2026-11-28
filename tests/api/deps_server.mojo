# tests/api/fastapi_deps_app.py in mojo_http.api: the dependencies suite of
# tests/api/api_check.py (`--suite deps`). Dependencies that take inputs
# (Inputs, Resolver, AsyncResolver), nest, run once per request, set a
# response field and raise; HTTPException's headers.
#
#   pixi run mojo build -I . tests/api/deps_server.mojo -o build/deps_server
#   build/deps_server [PORT] [WORKERS]

from std.sys import argv

from mojo_http.api import (
    Api, AsyncResolver, Cookie, Depends, Form, HTTPException, Header, Inputs, Path, Query, Resolver, Response, Route,
    State, serve,
)
from mojo_http.runtime import sleep_ms


@fieldwise_init
struct Store(Copyable, Defaultable):
    var stamps: Int

    def __init__(out self):
        self.stamps = 0


@fieldwise_init
struct Listed(Copyable):
    var limit: Int
    var offset: Int
    var q: Optional[Int]


@fieldwise_init
struct Thing(Copyable):
    var thing_id: Int
    var q: Int


@fieldwise_init
struct User(Copyable):
    var name: String
    var admin: Bool


@fieldwise_init
struct Paged(Copyable):
    var name: String
    var limit: Int


@fieldwise_init
struct Same(Copyable):
    var same: Bool


@fieldwise_init
struct Flag(Copyable):
    var ok: Bool


@fieldwise_init
struct Welcome(Copyable):
    var username: String
    var remember: Bool


@fieldwise_init
struct Owned(Copyable):
    var user_id: Int
    var limit: Int
    var offset: Int


@fieldwise_init
struct Pair(Copyable):
    var name: String
    var token: String


# ------------------------------------------------------------ dependencies


struct Page(Inputs):
    """FastAPI's class dependency: its fields are inputs."""

    var limit: Query[Int, default="10", le=100]
    var offset: Query[Int, default="0"]


struct Token(Resolver):
    comptime Out = String
    var x_token: Header[String]

    def resolve(self) raises -> String:
        if self.x_token.value == "bad":
            raise HTTPException(401, "Invalid token", headers=[("WWW-Authenticate", "Bearer")])
        return self.x_token.value.copy()


struct CurrentUser(Resolver):
    comptime Out = User
    var tok: Depends[Token]
    var lang: Cookie[String, default="en"]

    def resolve(self) raises -> User:
        return User(String(self.tok.value, ":", self.lang.value), self.tok.value == "root")


struct SlowUser(AsyncResolver):
    comptime Out = User
    var user: Depends[CurrentUser]

    __async def resolve(self) raises -> User:
        _ = __await sleep_ms(1)
        return self.user.value.copy()


struct Admin(Resolver):
    """A synchronous dependency over an async one."""

    comptime Out = User
    var user: Depends[SlowUser]

    def resolve(self) raises -> User:
        if not self.user.value.admin:
            raise HTTPException(403, "Not an admin")
        return self.user.value.copy()


struct Stamp(Resolver):
    comptime Out = Int
    var store: State[Store]

    def resolve(self) raises -> Int:
        self.store[].stamps += 1
        return self.store[].stamps


struct StampAgain(Resolver):
    comptime Out = Int
    var s: Depends[Stamp]

    def resolve(self) raises -> Int:
        return self.s.value


struct Mark(Resolver):
    comptime Out = Bool
    var res: Response

    def resolve(self) raises -> Bool:
        self.res.header("X-Dep", "seen")
        return True


struct Login(Inputs):
    var username: Form[String]
    var password: Form[String, min_length=3]
    var remember: Form[Bool, default="false"]


struct Owner(Resolver):
    comptime Out = Int
    var user_id: Path[Int, ge=1]

    def resolve(self) raises -> Int:
        return self.user_id.value


# ------------------------------------------------------------------ routes


struct ListItems(Route):
    comptime Out = Listed
    var q: Query[Optional[Int]]
    var page: Depends[Page]

    def handle(self) raises -> Listed:
        return Listed(self.page.value.limit.value, self.page.value.offset.value, self.q.value)


struct ReadThing(Route):
    comptime Out = Thing
    var q: Query[Int]
    var thing_id: Path[Int]

    def handle(self) raises -> Thing:
        return Thing(self.thing_id.value, self.q.value)


struct ReadMe(Route):
    comptime Out = User
    var user: Depends[CurrentUser]

    def handle(self) raises -> User:
        return self.user.value.copy()


struct ReadMeSlowly(Route):
    comptime Out = User
    var user: Depends[SlowUser]

    def handle(self) raises -> User:
        return self.user.value.copy()


struct ReadAdmin(Route):
    comptime Out = Paged
    var page: Depends[Page]
    var user: Depends[Admin]

    def handle(self) raises -> Paged:
        return Paged(self.user.value.name.copy(), self.page.value.limit.value)


struct ReadStamps(Route):
    comptime Out = Same
    var a: Depends[Stamp]
    var b: Depends[StampAgain]

    def handle(self) raises -> Same:
        return Same(self.a.value == self.b.value)


struct ReadMarked(Route):
    comptime Out = Flag
    var ok: Depends[Mark]

    def handle(self) raises -> Flag:
        return Flag(self.ok.value)


struct LogIn(Route):
    comptime Out = Welcome
    var form: Depends[Login]

    def handle(self) raises -> Welcome:
        return Welcome(self.form.value.username.value.copy(), self.form.value.remember.value)


struct UserItems(Route):
    comptime Out = Owned
    var user_id: Depends[Owner]
    var page: Depends[Page]

    def handle(self) raises -> Owned:
        return Owned(self.user_id.value, self.page.value.limit.value, self.page.value.offset.value)


struct ReadTwice(Route):
    comptime Out = Pair
    var user: Depends[CurrentUser]
    var tok: Depends[Token]

    def handle(self) raises -> Pair:
        return Pair(self.user.value.name.copy(), self.tok.value.copy())


struct ReadTeapot(Route):
    comptime Out = Flag

    def handle(self) raises -> Flag:
        raise HTTPException(418, "I'm a teapot", headers=[("X-Reason", "tea")])


def arg_int(i: Int, default: Int) -> Int:
    var args = argv()
    if len(args) > i:
        try:
            return Int(String(args[i]))
        except:
            pass
    return default


def main() raises:
    var api = Api[Store](Store(), title="Dependencies")
    api.get[ListItems]("/items")
    api.get[ReadThing]("/things/{thing_id}")
    api.get[ReadMe]("/me")
    api.get[ReadMeSlowly]("/me/slow")
    api.get[ReadAdmin]("/admin")
    api.get[ReadStamps]("/stamps")
    api.get[ReadMarked]("/marked")
    api.post[LogIn]("/login")
    api.get[UserItems]("/users/{user_id}/items")
    api.get[ReadTwice]("/twice")
    api.get[ReadTeapot]("/teapot")
    serve(api^, "0.0.0.0", arg_int(1, 8000), workers=arg_int(2, 1))
