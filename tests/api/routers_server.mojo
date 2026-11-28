# tests/api/fastapi_routers_app.py in mojo_http.api: the routers suite of
# tests/api/api_check.py (`--suite routers`). Dependencies on the app, a
# router and an inclusion (`depends`, `ApiRouter`, `include`), and their
# prefixes and tags. GET /log answers with the log so far (its own app
# dependencies' lines last), and forgets it.
#
#   pixi run mojo build -I . tests/api/routers_server.mojo -o build/routers_server
#   build/routers_server [PORT] [WORKERS]

from std.ffi import _Global
from std.sys import argv

from mojo_http.api import Api, ApiRouter, Body, Depends, HTTPException, Header, Query, Resolver, Route, serve


struct Store(Movable):
    var log: List[String]

    def __init__(out self):
        self.log = List[String]()


def _make_store() -> Store:
    return Store()


comptime STORE = _Global["mojo_http.routers_server.store", _make_store]


def log(var line: String):
    try:
        STORE.get_or_create_ptr()[].log.append(line^)
    except:
        pass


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


struct VerifyApp(Resolver):
    comptime Out = Int
    var x_app: Header[String]

    def resolve(self) raises -> Int:
        log("app")
        if self.x_app.value == "bad":
            raise HTTPException(401, "app refused")
        return 0


struct Shared(Resolver):
    comptime Out = String

    def resolve(self) raises -> String:
        log("shared")
        return "s"


struct IncludeDep(Resolver):
    comptime Out = Int

    def resolve(self) raises -> Int:
        log("include")
        return 0


struct RouterDep(Resolver):
    comptime Out = Int
    var x_router: Header[Optional[String]]

    def resolve(self) raises -> Int:
        log("router")
        return 0


struct RouteDep(Resolver):
    comptime Out = Int

    def resolve(self) raises -> Int:
        log("route")
        return 0


struct ReadX(Route):
    comptime Out = Out
    var _r: Depends[RouteDep]  # FastAPI's route-level dependencies=
    var s: Depends[Shared]
    var q: Query[Int, default="0"]

    def handle(self) raises -> Out:
        log("handler")
        return Out(String(self.s.value, self.q.value))


@fieldwise_init
struct Note(Copyable):
    var text: String


struct Audit(Resolver):
    """A router dependency with a JSON body."""

    comptime Out = Int
    var note: Body[Note]

    def resolve(self) raises -> Int:
        log(String("audit:", self.note.value.text))
        return 0


struct PostItem(Route):
    comptime Out = Out
    var item: Body[Note]

    def handle(self) raises -> Out:
        return Out(self.item.value.text.copy())


struct ReadLog(Route):
    comptime Out = Log

    def handle(self) raises -> Log:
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
    var api = Api(title="Routers")
    api.depends[Depends[VerifyApp]]()
    api.depends[Depends[Shared]]()
    var router = ApiRouter(prefix="/r", tags="r")
    router.depends[Depends[RouterDep]]()
    router.get[ReadX]("/x", tags="x")
    api.include[Depends[IncludeDep]](router^, prefix="/inc", tags="inc")
    var notes = ApiRouter(prefix="/notes")
    notes.depends[Depends[Audit]]()
    notes.post[PostItem]("/item")
    api.include(notes^)
    api.get[ReadLog]("/log")
    serve(api^, "0.0.0.0", arg_int(1, 8000), workers=arg_int(2, 1))
