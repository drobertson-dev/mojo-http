"""What mojo_http does one way on the stock Mojo release and another on the
patched toolchain: this package is the patched toolchain's (the stock one,
at the repository's root, explains the arrangement).

A build with the patched toolchain puts this directory first on the include
path: `-I toolchain/patched -I .`.

On the patched toolchain (its patches 0004, 0011, 0012 and 0019 make an
awaited child frame, and an async call through a value, work):
- `DIRECT_HANDLERS` is True: an HTTP/1.1 connection's own task awaits its
  request's async handler, so a request costs no task of its own (no frame
  to allocate, schedule, join and free). Measured on 2026-11-18 with an
  early version: +4.8 and +5.1% on HttpArena's `async` profile.
- `TaskRef` keeps the handler itself: `spawn` starts it as a task of its
  own (HTTP/2's and HTTP/3's streams, a WebSocket), `run_direct` awaits it.
- `DIRECT_AWAITS` is True: `await_raising`, which gives the result or the
  error of an `__async def ... raises`, awaits it where it is called (the
  toolchain's patches let an awaited function raise): `mojo_http.api`'s
  async routes, dependencies and cleanups cost no task each.
"""

from mojo_http.http.app import AsyncHandler
from mojo_http.http.server import Request, Response
from mojo_http.runtime import spawn
from mojo_http.runtime._coro import RaisingCoroutine
from mojo_http.runtime.executor import RawTask, exec_at

comptime TOOLCHAIN = "patched"
"""Which toolchain's package this is."""

comptime DIRECT_HANDLERS = True
"""Whether an HTTP/1.1 connection's own task awaits its request's async
handler, rather than spawning a task for it."""


comptime DIRECT_AWAITS = True
"""Whether `await_raising` awaits its coroutine in the calling task, rather
than as a task of its own."""


__async def _none(req: Request, res: Response) -> Int:
    return 0


@fieldwise_init
struct TaskRef(ImplicitlyCopyable, TrivialRegisterPassable):
    """What an `Endpoint` keeps of its async handler: the handler (one word,
    as on the stock release, so the records that hold an `Endpoint` keep
    their layout)."""

    var run: AsyncHandler

    @staticmethod
    @always_inline
    def of[h: AsyncHandler]() -> Self:
        return Self(h)

    @staticmethod
    @always_inline
    def none() -> Self:
        return Self(_none)

    def spawn(self, req: Request, res: Response) -> RawTask:
        """Start the handler as a task of its own, on the request's worker."""
        var ex = req._executor()
        if ex == 0:
            return spawn(self.run(req, res)).into_raw()
        return exec_at(ex)[].spawn(self.run(req, res)).into_raw()


@always_inline
__async def run_direct(t: TaskRef, req: Request, res: Response) -> Int:
    """Await the handler in the calling task."""
    return __await t.run(req, res)


@always_inline
__async def await_raising(var coro: RaisingCoroutine[...]) raises -> coro.type:
    """`__await await_raising(f(...))`, in a `try`: what an `__async def ...
    raises` returns, or its error, awaited in the caller's own task: no
    task is made, and a cancellation of the caller is the coroutine's own.
    (The stock release's `await_raising` runs it as a task and joins it.)"""
    return __await coro^
