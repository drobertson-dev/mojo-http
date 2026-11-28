# tests/api/fastapi_overrides_app.py in mojo_http.api: the overrides suite of
# tests/api/api_check.py (`--suite overrides`). `Api.override[T, U]`: every
# use of an original resolves its replacement, once per request; the
# replacement's own inputs are read and checked; a use is looked up once; an
# async original replaced; a replacement with a cleanup; scopes through a
# replaced scope-blind dependency; the document, which describes the
# originals. GET /log answers with the log once every cleanup has run, and
# forgets it.
#
#   pixi run mojo build -I . tests/api/overrides_server.mojo -o build/overrides_server
#   build/overrides_server [PORT] [WORKERS]

from std.ffi import _Global
from std.sys import argv

from mojo_http.api import (
    Api, AsyncResolver, AsyncRoute, Body, Cleanup, Depends, Ending, Header, Query, Resolver, Route, Security,
    SecurityScopes, serve,
)
from mojo_http.http import Request
from mojo_http.runtime import now_ns, sleep_ms


struct Store(Movable):
    var log: List[String]
    var pending: Int

    def __init__(out self):
        self.log = List[String]()
        self.pending = 0


def _make_store() -> Store:
    return Store()


comptime STORE = _Global["mojo_http.overrides_server.store", _make_store]


def log(var line: String):
    try:
        STORE.get_or_create_ptr()[].log.append(line^)
    except:
        pass


def add_pending(n: Int):
    try:
        STORE.get_or_create_ptr()[].pending += n
    except:
        pass


def pending() -> Int:
    try:
        return STORE.get_or_create_ptr()[].pending
    except:
        return 0


def take_log() -> List[String]:
    try:
        ref s = STORE.get_or_create_ptr()[]
        var out = s.log.copy()
        s.log.clear()
        return out^
    except:
        return List[String]()


@fieldwise_init
struct Out(Copyable):
    var text: String


@fieldwise_init
struct Log(Copyable):
    var log: List[String]


# ------------------------------------------------------------ dependencies


struct NeedsHeader(Resolver):
    comptime Out = String
    var x_token: Header[String]

    def resolve(self) raises -> String:
        log("needs:setup")
        return self.x_token.value.copy()


struct FromQuery(Resolver):
    comptime Out = String
    var user: Query[String]

    def resolve(self) raises -> String:
        log("query:setup")
        return String("q:", self.user.value)


struct Constant(Resolver):
    comptime Out = String

    def resolve(self) raises -> String:
        log("constant:setup")
        return "constant"


struct Wrapper(Resolver):
    comptime Out = String
    var inner: Depends[NeedsHeader]

    def resolve(self) raises -> String:
        return String("w(", self.inner.value, ")")


struct WrapAgain(Resolver):
    comptime Out = String
    var inner: Depends[NeedsHeader]

    def resolve(self) raises -> String:
        return String("w2(", self.inner.value, ")")


struct Slowly(AsyncResolver):
    comptime Out = String

    __async def resolve(self) raises -> String:
        _ = __await sleep_ms(5)
        return "slow"


struct Plain(Resolver):
    comptime Out = String

    def resolve(self) raises -> String:
        return "plain"


struct Fake(Cleanup, Resolver):
    """A replacement with a cleanup."""

    comptime Out = String

    def resolve(self) raises -> String:
        log("fake:setup")
        add_pending(1)
        return "fake"

    def cleanup(self, value: String, ending: Ending) raises:
        log(String("fake:exit ", "failed" if ending.failed else "ok"))
        add_pending(-1)


struct Blind(Resolver):
    comptime Out = String

    def resolve(self) raises -> String:
        return "blind"


struct ReadsScopes(Resolver):
    comptime Out = String
    var security_scopes: SecurityScopes

    def resolve(self) raises -> String:
        log(String("reads:", self.security_scopes.scope_str))
        return self.security_scopes.scope_str.copy()


struct Reader(Resolver):
    comptime Out = String
    var n: Depends[Blind]

    def resolve(self) raises -> String:
        return self.n.value.copy()


struct Writer(Resolver):
    comptime Out = String
    var n: Depends[Blind]

    def resolve(self) raises -> String:
        return self.n.value.copy()


@fieldwise_init
struct Named(Copyable):
    var name: String


struct PlainValue(Resolver):
    comptime Out = String

    def resolve(self) raises -> String:
        return "plain"


struct WithBody(Resolver):
    """A replacement with a JSON body, where the original has none."""

    comptime Out = String
    var item: Body[Named]

    def resolve(self) raises -> String:
        return String("body:", self.item.value.name)


# ------------------------------------------------------------------ routes


struct ReadWho(Route):
    comptime Out = Out
    var a: Depends[NeedsHeader]
    var b: Depends[Wrapper]

    def handle(self) raises -> Out:
        log("handler")
        return Out(String(self.a.value, "|", self.b.value))


struct ReadMe(Route):
    comptime Out = Out
    var a: Depends[NeedsHeader]

    def handle(self) raises -> Out:
        return Out(self.a.value.copy())


struct ReadSlow(Route):
    comptime Out = Out
    var s: Depends[Slowly]

    def handle(self) raises -> Out:
        return Out(self.s.value.copy())


struct ReadFaked(Route):
    comptime Out = Out
    var a: Depends[Plain]
    var b: Depends[Plain, scope="request"]

    def handle(self) raises -> Out:
        log("handler")
        return Out(String(self.a.value, ",", self.b.value))


struct ReadScoped(Route):
    comptime Out = Out
    var r: Security[Reader, "read"]
    var w: Security[Writer, "write"]

    def handle(self) raises -> Out:
        return Out(String(self.r.value, ",", self.w.value))


struct ReadPosted(Route):
    comptime Out = Out
    var p: Depends[PlainValue]

    def handle(self) raises -> Out:
        return Out(self.p.value.copy())


struct ReadLog(AsyncRoute):
    """The log, once every cleanup has run (up to 2 s), then forgotten."""

    comptime Out = Log
    var req: Request

    __async def handle(self) raises -> Log:
        var deadline = now_ns() + 2_000_000_000
        while pending() > 0 and now_ns() < deadline:
            _ = __await self.req.context().sleep_ms(5)
        return Log(take_log())


def arg_int(i: Int, default: Int) -> Int:
    var args = argv()
    if len(args) > i:
        try:
            return Int(String(args[i]))
        except:
            pass
    return default


def main() raises:
    var api = Api(title="Overrides")
    api.get[ReadWho]("/who")
    api.get[ReadMe]("/me")
    api.get[ReadSlow]("/slow")
    api.get[ReadFaked]("/faked")
    api.get[ReadScoped]("/scoped")
    api.post[ReadPosted]("/posted")
    api.get[ReadLog]("/log")
    api.override[NeedsHeader, FromQuery]()
    api.override[FromQuery, Constant]()
    api.override[Wrapper, WrapAgain]()
    api.override[Slowly, Constant]()
    api.override[Plain, Fake]()
    api.override[Blind, ReadsScopes]()
    api.override[PlainValue, WithBody]()
    serve(api^, "0.0.0.0", arg_int(1, 8000), workers=arg_int(2, 1))
