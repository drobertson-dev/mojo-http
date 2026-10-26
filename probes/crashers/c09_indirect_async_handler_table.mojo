# EXPECT: build failure "TODO: indirect calls to async functions not yet supported"
# Indirect async calls in the shapes a handler table needs, beyond c08:
# raising callees, owned arguments, a table in a struct, the coroutine an
# indirect call returns spawned as a task on the mojo_http runtime, and a
# million indirect awaits of a suspending callee without memory growth.
# Passes on the http-mojo lab's patch 0019 (2026-10-26), also under ASAN
# (where RSS includes ASAN's quarantine; quarantine_size_mb=0 to compare).
from std.ffi import external_call
from std.sys.info import CompilationTarget
from std.runtime._asyncrt import _run, create_task

from mojo_http.runtime import Runtime, spawn

comptime Handler = __async def(Int) thin -> Int
comptime RaisingHandler = __async def(Int) raises thin -> Int
comptime Greeter = __async def(var String) thin -> Int


__async def one() -> Int:
    return 1


__async def double(x: Int) -> Int:
    return 2 * x


__async def suspend_then_add(x: Int) -> Int:
    return x + __await create_task(one())  # suspends


__async def checked(x: Int) raises -> Int:
    if x < 0:
        raise Error("negative")
    return x


__async def greet(var name: String) -> Int:
    var n = name.byte_length()
    _ = __await create_task(one())
    return n + name.byte_length()  # owned value survives the suspension


struct Router(Movable):
    var routes: List[Handler]

    def __init__(out self):
        self.routes = List[Handler]()
        self.routes.append(double)
        self.routes.append(suspend_then_add)


@no_inline
def route(r: Pointer[Router, MutUntrackedOrigin], i: Int) -> Handler:
    return r[].routes.unsafe_get(i)


__async def through_router(r: Pointer[Router, MutUntrackedOrigin], x: Int) -> Int:
    var total = 0
    var i = 0
    while i < 2:
        total += __await route(r, i)(x)
        i += 1
    return total


__async def call_raising(h: RaisingHandler, x: Int) -> Int:
    try:
        return __await h(x)
    except:
        return -1


__async def call_owned(g: Greeter) -> Int:
    return __await g(String("mojo"))


__async def many(h: Handler, n: Int) -> Int:
    var total = 0
    var i = 0
    while i < n:
        total += __await h(1)
        i += 1
    return total


__async def spawn_indirect(h: Handler, x: Int) -> Int:
    """Spawn the coroutine an indirect call returns as its own task."""
    var t = spawn(h(x))
    return __await t^.join()


def max_rss_kb() -> Int:
    var ru = Array[Int64, 18](fill=0)
    _ = external_call["getrusage", Int32](Int32(0), ru.unsafe_ptr())
    comptime if CompilationTarget.is_linux():
        return Int(ru[4])
    return Int(ru[4]) // 1024


def main() raises:
    var router = Router()
    var rp = Pointer(to=router).unsafe_origin_cast[MutUntrackedOrigin]()
    print("router", _run(through_router(rp, 5)), "(expect 16)")
    _ = router^
    print("raising", _run(call_raising(checked, 7)), _run(call_raising(checked, -2)), "(expect 7 -1)")
    print("owned", _run(call_owned(greet)), "(expect 8)")
    # On the mojo_http runtime: spawn the coroutine an indirect call returns.
    var rt = Runtime()
    print("runtime spawn", rt.block_on(spawn_indirect(double, 21)), "(expect 42)")
    _ = rt^
    # Frames of indirectly called suspending callees are freed.
    _ = _run(many(suspend_then_add, 1000))
    var r0 = max_rss_kb()
    var total = _run(many(suspend_then_add, 1_000_000))
    var grew = max_rss_kb() - r0
    print("1M indirect awaits: sum", total, "(expect 2000000), peak RSS +", grew, "KB")
