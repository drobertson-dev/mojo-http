"""What mojo_http does one way on the stock Mojo release and another on the
patched toolchain: this package is the stock release's.

A build picks the toolchain's package by include path. Stock builds need
nothing (this one is found at the repository's root, beside `mojo_http`); a
patched build puts `toolchain/patched` first (`-I toolchain/patched -I .`),
so that its `mojo_http_toolchain` is found instead. Both have the same
names; the shared code imports them and branches with `comptime if` where
it must. A seam has to be a separate package because the stock compiler
rejects code it can't build even in a branch that is switched off (calling
an async function through a value: `TODO: indirect calls to async functions
not yet supported`), and crashes on some it accepts (an async function kept
in `Endpoint`, a value every connection copies: a segmentation fault in the
compiler, 2026-11-21), so such code may only live in the patched copy.

On the stock release:
- `DIRECT_HANDLERS` is False: an async handler runs as a task of its own,
  spawned for each request, and the connection waits for it (the async
  envelope's rule 3: an async function can't be awaited through a value).
- `TaskRef`, what an `Endpoint` keeps of its async handler, is a
  synchronous function made for that handler at compile time, which spawns
  its task; `run_direct` is never called.
- `DIRECT_AWAITS` is False: `await_raising`, which gives the result or the
  error of an `__async def ... raises`, runs it as a task of its own and
  joins it (the envelope's rule 2: only a task's root may raise).
"""

from mojo_http.http.app import AsyncHandler
from mojo_http.http.server import Request, Response
from mojo_http.runtime import spawn
from mojo_http.runtime._coro import NoOrigins, RaisingCoroutine
from mojo_http.runtime.executor import RaisingLinkedJoin, RawTask, exec_at, spawn_raising

comptime TOOLCHAIN = "stock"
"""Which toolchain's package this is."""

comptime DIRECT_HANDLERS = False
"""Whether an HTTP/1.1 connection's own task awaits its request's async
handler, rather than spawning a task for it."""

comptime DIRECT_AWAITS = False
"""Whether `await_raising` awaits its coroutine in the calling task, rather
than as a task of its own."""

comptime _Spawner = def(Request, Response) thin -> RawTask


def _spawn_handler[h: AsyncHandler](req: Request, res: Response) -> RawTask:
    """On the request's own worker, found from its connection rather than by the
    thread's lookup (`spawn`'s)."""
    var ex = req._executor()
    if ex == 0:
        return spawn(h(req, res)).into_raw()
    return exec_at(ex)[].spawn(h(req, res)).into_raw()


def _no_spawn(req: Request, res: Response) -> RawTask:
    return RawTask(0, 0)


@fieldwise_init
struct TaskRef(ImplicitlyCopyable, TrivialRegisterPassable):
    """What an `Endpoint` keeps of its async handler (one word on both
    toolchains: an `Endpoint` is in every connection's record, laid out by
    use, and tests/http/test_server.mojo holds its offsets)."""

    var _spawner: _Spawner

    @staticmethod
    @always_inline
    def of[h: AsyncHandler]() -> Self:
        return Self(_spawn_handler[h])

    @staticmethod
    @always_inline
    def none() -> Self:
        return Self(_no_spawn)

    @always_inline
    def spawn(self, req: Request, res: Response) -> RawTask:
        """Start the handler as a task of its own, on the request's worker."""
        return self._spawner(req, res)


@always_inline
__async def run_direct(t: TaskRef, req: Request, res: Response) -> Int:
    """Await the handler in the calling task (only with `DIRECT_HANDLERS`)."""
    return 0


@always_inline
def await_raising(var coro: RaisingCoroutine[_, NoOrigins]) -> RaisingLinkedJoin[coro.type]:
    """`__await await_raising(f(...))`, in a `try`: what an `__async def ...
    raises` returns, or its error. Here the coroutine becomes a task of its
    own, on the caller's worker, and what is awaited is its join, linked:
    a cancellation of the caller is passed on to it. (The patched
    toolchain's `await_raising` awaits it in the caller's task.)"""
    return spawn_raising(coro^).join_linked()
