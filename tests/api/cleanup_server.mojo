# tests/api/fastapi_cleanup_app.py in mojo_http.api: the cleanup suite of
# tests/api/api_check.py (`--suite cleanup`). Dependencies with cleanup
# (FastAPI's with yield), at both scopes, sync and async: their order, the
# ending each one sees, errors they translate, a commit failing after
# success, validation after setup, a setup that fails, an unhandled error,
# an error raised after the response, and one a cleanup would swallow (it
# can't: returning keeps the ending). GET /log answers with the
# cleanup log once every cleanup has run, and forgets it.
#
#   pixi run mojo build -I . tests/api/cleanup_server.mojo -o build/cleanup_server
#   build/cleanup_server [PORT] [WORKERS]

from std.ffi import _Global
from std.sys import argv

from mojo_http.api import (
    Api, AsyncCleanup, AsyncRoute, Cleanup, CleanupContext, Depends, Ending, HTTPException, Query, Resolver, Route,
    serve,
)
from mojo_http.http import Request
from mojo_http.runtime import now_ns


struct Store(Movable):
    var log: List[String]
    var pending: Int
    """Dependencies set up and not yet cleaned up."""

    def __init__(out self):
        self.log = List[String]()
        self.pending = 0


def _make_store() -> Store:
    return Store()


comptime STORE = _Global["mojo_http.cleanup_server.store", _make_store]


def log(var line: String):
    try:
        STORE.get_or_create_ptr()[].log.append(line^)
    except:
        pass


def begin():
    try:
        STORE.get_or_create_ptr()[].pending += 1
    except:
        pass


def end():
    try:
        STORE.get_or_create_ptr()[].pending -= 1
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


def told(e: Ending) -> String:
    """What a cleanup saw: ok, an HTTPException's status (422 for
    validation), or error."""
    if not e.failed:
        return "ok"
    if e.cancelled:
        return "cancelled"
    return String(e.status) if e.status != 0 else "error"


@fieldwise_init
struct Out(Copyable):
    var text: String


@fieldwise_init
struct Log(Copyable):
    var log: List[String]


# ------------------------------------------------------------ dependencies


struct B(Cleanup, Resolver):
    comptime Out = String

    def resolve(self) raises -> String:
        log("b:setup")
        begin()
        return "B"

    def cleanup(self, value: String, ending: Ending) raises:
        log(String("b:exit ", told(ending)))
        end()


struct A(Cleanup, Resolver):
    comptime Out = String
    var b: Depends[B]

    def resolve(self) raises -> String:
        log("a:setup")
        begin()
        return String("A", self.b.value)

    def cleanup(self, value: String, ending: Ending) raises:
        log(String("a:exit ", told(ending)))
        end()


struct Translate(Cleanup, Resolver):
    """Turns another error into a 409 (at either scope)."""

    comptime Out = Int

    def resolve(self) raises -> Int:
        log("t:setup")
        begin()
        return 0

    def cleanup(self, value: Int, ending: Ending) raises:
        log(String("t:exit ", told(ending)))
        end()
        if told(ending) == "error":
            raise HTTPException(409, "translated")


struct AsyncTranslate(AsyncCleanup, Resolver):
    """Waits, then turns another error into a 409."""

    comptime Out = Int

    def resolve(self) raises -> Int:
        log("at:setup")
        begin()
        return 0

    __async def cleanup(self, ref value: Int, ending: Ending, context: CleanupContext) raises:
        _ = __await context.context().sleep_ms(10)
        log(String("at:exit ", told(ending)))
        end()
        if told(ending) == "error":
            raise HTTPException(409, "translated late")


struct Commit(Cleanup, Resolver):
    """A commit that fails after the handler succeeded (function scope)."""

    comptime Out = Int

    def resolve(self) raises -> Int:
        begin()
        return 0

    def cleanup(self, value: Int, ending: Ending) raises:
        log(String("commit:exit ", told(ending)))
        end()
        if not ending.failed:
            raise HTTPException(409, "commit failed")


struct Refuse(Cleanup, Resolver):
    """Fails after its own dependency set up: never cleaned up itself."""

    comptime Out = Int
    var b: Depends[B]

    def resolve(self) raises -> Int:
        raise HTTPException(403, "refused")

    def cleanup(self, value: Int, ending: Ending) raises:
        log("refuse:exit (never)")


struct Pool(AsyncCleanup, Resolver):
    comptime Out = Int

    def resolve(self) raises -> Int:
        log("pool:setup")
        begin()
        return 7

    __async def cleanup(self, ref value: Int, ending: Ending, context: CleanupContext) raises:
        _ = __await context.context().sleep_ms(20)
        log(String("pool:exit ", told(ending)))
        end()


struct Swallow(Cleanup, Resolver):
    """Returns without raising: the error stands (FastAPI answers 500)."""

    comptime Out = Int

    def resolve(self) raises -> Int:
        begin()
        return 0

    def cleanup(self, value: Int, ending: Ending) raises:
        log(String("swallow:exit ", told(ending)))
        end()


struct Late(Cleanup, Resolver):
    """Raises after a successful response: too late to change it."""

    comptime Out = Int

    def resolve(self) raises -> Int:
        begin()
        return 0

    def cleanup(self, value: Int, ending: Ending) raises:
        log(String("late:exit ", told(ending)))
        end()
        if not ending.failed:
            raise HTTPException(409, "too late")


# ------------------------------------------------------------------ routes


struct ReadOk(Route):
    comptime Out = Out
    var a: Depends[A]
    var b: Depends[B]

    def handle(self) raises -> Out:
        log("handler")
        return Out(String(self.a.value, self.b.value))


struct ReadScopes(Route):
    comptime Out = Out
    var early: Depends[B, scope="function"]
    var late: Depends[B]

    def handle(self) raises -> Out:
        log("handler")
        return Out("scopes")


struct ReadTeapot(Route):
    comptime Out = Out
    var a: Depends[A]

    def handle(self) raises -> Out:
        log("handler")
        raise HTTPException(418, "teapot")


struct ReadBoom(Route):
    comptime Out = Out
    var b: Depends[B]
    var t: Depends[Translate, scope="function"]

    def handle(self) raises -> Out:
        log("handler")
        raise Error("boom")


struct ReadBoomLate(Route):
    comptime Out = Out
    var t: Depends[Translate]

    def handle(self) raises -> Out:
        log("handler")
        raise Error("boom")


struct ReadBoomAsync(Route):
    comptime Out = Out
    var t: Depends[AsyncTranslate]

    def handle(self) raises -> Out:
        log("handler")
        raise Error("boom")


struct ReadCrash(Route):
    comptime Out = Out
    var b: Depends[B]

    def handle(self) raises -> Out:
        log("handler")
        raise Error("crash")


struct ReadCommit(Route):
    comptime Out = Out
    var c: Depends[Commit, scope="function"]
    var b: Depends[B]

    def handle(self) raises -> Out:
        log("handler")
        return Out("committed")


struct ReadInvalid(Route):
    comptime Out = Out
    var b: Depends[B]
    var n: Query[Int]

    def handle(self) raises -> Out:
        return Out("never")


struct ReadSetupFails(Route):
    comptime Out = Out
    var r: Depends[Refuse]

    def handle(self) raises -> Out:
        return Out("never")


struct ReadPooled(Route):
    comptime Out = Out
    var p: Depends[Pool]

    def handle(self) raises -> Out:
        log("handler")
        return Out("pooled")


struct ReadPooledEarly(Route):
    comptime Out = Out
    var p: Depends[Pool, scope="function"]

    def handle(self) raises -> Out:
        log("handler")
        return Out("early")


struct ReadLate(Route):
    comptime Out = Out
    var l: Depends[Late]

    def handle(self) raises -> Out:
        log("handler")
        return Out("late")


struct ReadSwallowed(Route):
    comptime Out = Out
    var s: Depends[Swallow]

    def handle(self) raises -> Out:
        log("handler")
        raise HTTPException(418, "teapot")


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
    var api = Api(title="Cleanup")
    api.get[ReadOk]("/ok")
    api.get[ReadScopes]("/scopes")
    api.get[ReadTeapot]("/teapot")
    api.get[ReadBoom]("/boom")
    api.get[ReadBoomLate]("/boom-late")
    api.get[ReadBoomAsync]("/boom-async")
    api.get[ReadCrash]("/crash")
    api.get[ReadCommit]("/commit")
    api.get[ReadInvalid]("/invalid")
    api.get[ReadSetupFails]("/setup-fails")
    api.get[ReadPooled]("/pooled")
    api.get[ReadPooledEarly]("/pooled-early")
    api.get[ReadLate]("/late")
    api.get[ReadSwallowed]("/swallowed")
    api.get[ReadLog]("/log")
    serve(api^, "0.0.0.0", arg_int(1, 8000), workers=arg_int(2, 1))
