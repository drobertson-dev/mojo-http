"""Dependencies with cleanup, FastAPI's dependencies with `yield`.

A dependency with cleanup (`Cleanup`, `AsyncCleanup`) that resolves keeps
its value, and a resolver its filled struct, in the request's `_Cleanups`
record (found by the request's "*cleanups" parameter), in order. The
record holds the worker (`app_work_begin`) from its first hook on.
- Function scope: once the handler is done (and its response built),
  before the response is committed, in reverse order (`_function_phase`
  for synchronous routes; `_serve_async`'s loop, which awaits the async
  ones, for the others).
- Request scope: once the handler has handed the record over AND the
  server has called `on_response` (whichever comes second starts it),
  in reverse order: inline when every hook is synchronous, else in a task
  the server supervises (`_request_phase`), each async hook with a fresh
  `cleanup_context`, all of them under one phase deadline. A streamed
  form's temporary file is closed after them (`_spool_to_record`)."""

from std.memory.alloc import unsafe_alloc
from std.os import abort
from std.sys import stderr
from mojo_http.http import Context, Request, Response, ResponseInfo
from mojo_http.http.server import (
    app_work_begin,
    app_work_end,
    app_work_track,
    app_work_untrack,
    cleanup_context,
    close_cleanup_context,
    request_ends_after_write,
    worker_drain_deadline,
)
from mojo_http.runtime.executor import JoinHandle, current_executor, spawn
from mojo_http.runtime.ops import cancel_requested
from .json import quote, span

from .multipart import _close_spool, _shed_spool
from mojo_http.platform.clock import deadline_after, ms_to_ns
from .api import (
    _DependencyValue,
    _Depending,
    _deps,
    _destroy,
    _exception_parts,
    _send_error,
    _with_inputs,
)


@fieldwise_init
struct Ending(Copyable):
    """How the request ended, for a dependency's cleanup (FastAPI's code after
    `yield`): a snapshot for the hook being called, rebuilt when a cleanup's
    error replaces the response."""

    var failed: Bool
    """The handler, a dependency or a cleanup raised, the request failed
    validation, or it was cancelled."""
    var cancelled: Bool
    """The client left, the stream was reset, or the server cancelled it."""
    var status: Int
    """An HTTPException's status, or 422 for validation; else 0 (success,
    another error, cancellation)."""
    var message: String
    """The HTTPException's detail, or a diagnostic; "" on success."""
    var committed: Bool
    """The response's head has gone out (its status can't change)."""

    @staticmethod
    def success() -> Self:
        return Self(False, False, 0, String(), False)


struct CleanupContext(ImplicitlyCopyable, TrivialRegisterPassable):
    """What an `AsyncCleanup` may wait on: `context()` is a `Context` for
    sleeping and for outbound calls (`client.request(cleanup.context(),
    request)`), live for this hook's call only. A request-scope cleanup's
    waits end at its phase's deadline (`deadline_ns()`, the Api's
    `cleanup_timeout_ms` from the phase's start; 0 for none) or when a
    shutdown's grace period ends, cancelled; a function-scope one's are the
    request's own. A copy, and every Context taken from it, goes stale when
    the hook returns."""

    var _context: Context

    def __init__(out self, context: Context):
        self._context = context

    def cancelled(self) -> Bool:
        return self._context.cancelled()

    def deadline_ns(self) -> Int:
        """The phase deadline (monotonic ns), or 0 for none: metadata, not an
        outbound deadline (outbound through `context()` is capped by it)."""
        return self._context.deadline_ns()

    def context(self) -> Context:
        return self._context


trait Cleanup(_DependencyValue):
    """A dependency with cleanup (FastAPI's dependency with `yield`): after
    the request, `cleanup` gets the value it resolved to and how the request
    ended. A request-scope one (the default) runs once the response has gone
    out; `Depends[T, scope="function"]`, once the handler is done, before the
    response does. A failing request runs both before its error response,
    as FastAPI does. Cleanups run in reverse order of resolution, each once
    per request, and only for dependencies that resolved. Raising while
    nothing is committed replaces the response (an HTTPException's, else a
    500); later, the error is reported. Returning keeps the ending: an error
    can't be swallowed."""

    def cleanup(self, value: Self.Out, ending: Ending) raises:
        ...


trait AsyncCleanup(_DependencyValue):
    """A `Cleanup` whose `cleanup` waits (on its `CleanupContext`: a
    connection returned over the network, say). A function-scope one is
    awaited in the request's own task; a request-scope one runs in a task
    the server supervises (after the response, or before a failing
    request's), even when the client has left. The
    value is taken by `ref`, in the conformance too (`ref value: Int`): with
    a plain borrowed one, Mojo 1.2 can't build a generic call when the value
    is register-passable (probes/crashers/c13)."""

    __async def cleanup(self, ref value: Self.Out, ending: Ending, context: CleanupContext) raises:
        ...


comptime _CleanupRun = def(Int, Int, Int) thin -> String
"""A synchronous cleanup: (its `self`, its value, the `Ending`) -> its
error, or ""."""


comptime _CleanupWait = __async def(Int, Int, Int, Context, Int) thin -> Int
"""An async cleanup, to await: (its `self`, its value, the `Ending`, its
context, where its error goes)."""


@fieldwise_init
struct _AsyncHook(Copyable):
    """An async cleanup about to be awaited, and what to call it with
    (`_start_function_hook`, `_start_request_hook`)."""

    var wait: _CleanupWait
    var node: Int
    var value: Int
    var ending: Int
    var context: Context
    var error: Int


comptime _Free = def(Int) thin -> None


def _has_cleanup[D: AnyType]() -> Bool:
    return conforms_to(D, Cleanup) or conforms_to(D, AsyncCleanup)


@fieldwise_init
struct _Hook(Copyable, Movable):
    var function_scope: Bool
    var is_async: Bool
    var node: Int
    """The cleanup's `self`: a resolver's filled struct, or the value."""
    var value: Int
    var run: _CleanupRun
    var wait: _CleanupWait
    var free_node: _Free
    var free_value: _Free
    var done: Bool


struct _Cleanups(Movable):
    var hooks: List[_Hook]
    var ending: Ending
    var worker: Int
    """The worker, held while the record lives (`app_work_begin`), or 0."""
    var timeout_ms: Int
    """The request phase's bound (the Api's `cleanup_timeout_ms`; 0: none)."""
    var handed_over: Bool
    """The handler is done (its function phase too)."""
    var responded: Bool
    """The server has called `on_response`."""
    var deadline: Int
    """The request phase's deadline (monotonic ns), once it starts; 0: none."""
    var context: Context
    """The running async hook's cleanup context."""
    var request: Context
    """The request's own: a function-scope async hook's."""
    var error: String
    """The running async hook's error, or "" (written by its task)."""
    var early: Bool
    """The request phase runs before the response: the request is failing,
    and its error response, not yet sent, may be replaced (FastAPI's
    order)."""
    var replacement: String
    """An early request phase's last cleanup error, to replace the response
    with, or ""."""
    var abort: Bool
    """An early phase's cleanup raised after the phase's deadline: no
    response replaces the error; the attempt is abandoned (board Q6)."""
    var spool: Int
    """The request's streamed form (`_spool_to_record`), closed when the
    record goes, or 0."""

    def __init__(out self, timeout_ms: Int, request: Context):
        self.hooks = List[_Hook]()
        self.ending = Ending.success()
        self.worker = 0
        self.timeout_ms = timeout_ms
        self.handed_over = False
        self.responded = False
        self.deadline = 0
        self.context = request
        self.request = request
        self.error = String()
        self.early = False
        self.replacement = String()
        self.abort = False
        self.spool = 0


comptime _CleanupsPtr = Pointer[_Cleanups, MutUntrackedOrigin]


def _record(addr: Int) -> _CleanupsPtr:
    return _CleanupsPtr(unsafe_from_address=addr)


def _cleanups(req: Request, create: Bool) -> Int:
    """The request's record, or 0 (made, when `create`)."""
    var p = req.param("*cleanups")
    if p.byte_length() == 1:
        return Int(p.unsafe_ptr())
    if not create:
        return 0
    var t = req.param("*cleanup_ms")
    var timeout = Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=Int(t.unsafe_ptr()))[] if t.byte_length() == 1 else 10000
    var mem = unsafe_alloc[_Cleanups](1)
    mem.unsafe_write(_Cleanups(timeout, req.context()))
    var addr = Int(mem)
    _record(addr)[].worker = app_work_begin(req)
    # The request phase runs once the response is written, not as soon as
    # a pipelined successor's is coalesced with it.
    request_ends_after_write(req)
    req.add_param("*cleanups", span(addr, 1))
    return addr


def _no_free(addr: Int):
    pass


def _run_cleanup[D: _DependencyValue](node: Int, value: Int, ending: Int) -> String:
    comptime if conforms_to(D, Cleanup):
        try:
            Pointer[D, ImmUntrackedOrigin](unsafe_from_address=node)[].cleanup(
                Pointer[D.Out, ImmUntrackedOrigin](unsafe_from_address=value)[],
                Pointer[Ending, ImmUntrackedOrigin](unsafe_from_address=ending)[],
            )
        except e:
            return String(e)
    return String()


__async def _cleanup_task[D: _DependencyValue](node: Int, value: Int, ending: Int, context: Context, error: Int) -> Int:
    """An async cleanup: its `cleanup`, awaited here; its error, if any,
    to `error`."""
    comptime if conforms_to(D, AsyncCleanup):
        try:
            __await Pointer[D, ImmUntrackedOrigin](unsafe_from_address=node)[].cleanup(
                Pointer[D.Out, ImmUntrackedOrigin](unsafe_from_address=value)[],
                Pointer[Ending, ImmUntrackedOrigin](unsafe_from_address=ending)[],
                CleanupContext(context),
            )
        except e:
            _put_error(error, String(e))
    return 0


@no_inline
def _put_error(addr: Int, var message: String):
    Pointer[String, MutUntrackedOrigin](unsafe_from_address=addr)[] = message^


@no_inline
def _register[FT: _Depending](req: Request, ctx: Int, node: Int):
    _register_d[FT.Dep](req, ctx, node, FT.lifetime == "function")


def _register_d[D: _DependencyValue](req: Request, ctx: Int, node: Int, function_scope: Bool):
    """The dependency just stored resolved: if it has a cleanup, keep its
    value (and `node`, a resolver's filled struct, when not 0) for it."""
    comptime if _has_cleanup[D]():
        comptime assert not (conforms_to(D, Cleanup) and conforms_to(D, AsyncCleanup)), "mojo_http.api: a dependency has one kind of cleanup, Cleanup or AsyncCleanup"
        var c = _deps(ctx)
        var k = len(c[].values) - 1
        c[].retained[k] = True
        var value = c[].values[k]
        var rec = _cleanups(req, True)
        var free_node: _Free = _no_free
        if node != 0:
            free_node = _destroy[D]
        _record(rec)[].hooks.append(
            _Hook(
                function_scope,
                conforms_to(D, AsyncCleanup),
                node if node != 0 else value,
                value,
                _run_cleanup[D],
                _cleanup_task[D],
                free_node,
                _destroy[D.Out],
                False,
            )
        )


@no_inline
def _keep_node[FT: _Depending](req: Request, ctx: Int, slot: Int):
    _keep_node_d[FT.Dep](req, ctx, slot, FT.lifetime == "function")


@no_inline
def _keep_node_d[D: _DependencyValue](req: Request, ctx: Int, slot: Int, function_scope: Bool):
    """An async resolver resolved: its filled struct is its cleanup's `self`
    if it has one, else freed."""
    comptime if _has_cleanup[D]():
        _register_d[D](req, ctx, slot, function_scope)
    else:
        _destroy[D](slot)


def _described(message: String) -> String:
    """An error as a report shows it: an HTTPException's status and detail,
    or the error's text."""
    var status = 0
    var detail = String()
    var fields = List[String]()
    if _exception_parts(message, status, detail, fields):
        return String("HTTPException(", status, ", ", quote(detail), ")")
    return message


def _ending_of(message: String, cancelled: Bool, committed: Bool) -> Ending:
    """The ending an error makes: an HTTPException's status and detail, or
    status 0 and the error's text."""
    if cancelled:
        return Ending(True, True, 0, String("cancelled"), committed)
    var status = 0
    var detail = String()
    var fields = List[String]()
    if _exception_parts(message, status, detail, fields):
        return Ending(True, False, status, detail^, committed)
    return Ending(True, False, 0, message, committed)


def _note(req: Request, var ending: Ending):
    """The request's outcome so far, for its cleanups (if it has any)."""
    var rec = _cleanups(req, False)
    if rec != 0:
        _record(rec)[].ending = ending^


def _next_hook(rec: Int, function_scope: Bool) -> Int:
    """The next cleanup to run (the latest registered still to run), or -1."""
    var r = _record(rec)
    var i = len(r[].hooks) - 1
    while i >= 0:
        if not r[].hooks[i].done and r[].hooks[i].function_scope == function_scope:
            return i
        i -= 1
    return -1


def _hook_async(rec: Int, i: Int) -> Bool:
    return _record(rec)[].hooks[i].is_async


def _hook_done(rec: Int, i: Int):
    """A cleanup ran: its value (and node) go."""
    var r = _record(rec)
    ref h = r[].hooks[i]
    h.done = True
    if h.node != h.value:
        h.free_node(h.node)
    h.free_value(h.value)


def _cleanup_failed_early(req: Request, res: Response, rec: Int, error: String):
    """A function-scope cleanup raised: while nothing is committed (and the
    request isn't cancelled), its error replaces the response; the ending
    changes either way."""
    var r = _record(rec)
    var committed = res.committed()
    var cancelled = req.context().cancelled()
    if not committed and not cancelled:
        res.reset()
        _send_error(res, error, "a dependency's cleanup")
    else:
        print("mojo_http.api: a dependency's cleanup raised: ", _described(error), sep="", file=stderr)
    r[].ending = _ending_of(error, cancelled, committed)


def _cleanup_failed_late(rec: Int, error: String):
    """A request-scope cleanup raised. Before a failing request's response
    (an early phase), its error is the one to send; after the response,
    it's reported. The later cleanups see it in their ending either way."""
    var r = _record(rec)
    if r[].early:
        if _phase_over(rec):
            # Past the phase's deadline (or a shutdown's grace): nothing may
            # replace the pending response; the attempt is abandoned.
            print("mojo_http.api: a dependency's cleanup raised after its phase's deadline: ", _described(error), sep="", file=stderr)
            r[].abort = True
        else:
            r[].replacement = error.copy()
        r[].ending = _ending_of(error, False, False)
        return
    print("mojo_http.api: a dependency's cleanup raised after the response: ", _described(error), sep="", file=stderr)
    r[].ending = _ending_of(error, False, r[].ending.committed)


@no_inline
def _run_function_hook(req: Request, res: Response, rec: Int, i: Int):
    """A synchronous cleanup before the response: a function-scope one, or
    a failing request's request-scope one."""
    var r = _record(rec)
    r[].ending.committed = res.committed()
    ref h = r[].hooks[i]
    var error = h.run(h.node, h.value, Int(Pointer(to=r[].ending)))
    _hook_done(rec, i)
    if error.byte_length() > 0:
        _cleanup_failed_early(req, res, rec, error)


@no_inline
def _start_function_hook(res: Response, rec: Int, i: Int) -> _AsyncHook:
    """A function-scope async cleanup, to await in the request's own task:
    its context is the request's own (cancelled with it)."""
    var r = _record(rec)
    r[].ending.committed = res.committed()
    r[].error = String()
    ref h = r[].hooks[i]
    return _AsyncHook(h.wait, h.node, h.value, Int(Pointer(to=r[].ending)), r[].request, Int(Pointer(to=r[].error)))


@no_inline
def _function_hook_done(req: Request, res: Response, rec: Int, i: Int):
    _hook_done(rec, i)
    var error = _record(rec)[].error.copy()
    if error.byte_length() > 0:
        _cleanup_failed_early(req, res, rec, error)


@no_inline
def _function_phase(req: Request, res: Response):
    """A synchronous route's function-scope cleanups, then, if the request
    is failing, its request-scope ones (it has no async one: a route with
    one is served async), then the record handed over."""
    var rec = _cleanups(req, False)
    if rec == 0:
        return
    var i = _next_hook(rec, True)
    while i >= 0:
        _run_function_hook(req, res, rec, i)
        i = _next_hook(rec, True)
    _early_request_hooks(req, res, rec)
    _hand_over(rec)


def _failing(rec: Int) -> Bool:
    """The request failed (not cancelled): an error response is ready, not
    sent. Its request-scope cleanups then run before it, and may replace
    it: FastAPI's order, where an error passes through every dependency's
    exit before its handler answers."""
    var r = _record(rec)
    return r[].ending.failed and not r[].ending.cancelled


def _early_async(rec: Int) -> Bool:
    """A failing request has an async request-scope cleanup still to run."""
    if not _failing(rec):
        return False
    var r = _record(rec)
    for k in range(len(r[].hooks)):
        if not r[].hooks[k].done and not r[].hooks[k].function_scope and r[].hooks[k].is_async:
            return True
    return False


@no_inline
def _early_request_hooks(req: Request, res: Response, rec: Int):
    """A failing request's synchronous request-scope cleanups, before its
    response (none of them async: `_early_async` said so)."""
    if not _failing(rec):
        return
    var i = _next_hook(rec, False)
    while i >= 0:
        _run_function_hook(req, res, rec, i)
        i = _next_hook(rec, False)


@no_inline
def _early_phase_start(rec: Int) -> JoinHandle[Int]:
    """A failing request's request-scope cleanups, async ones among them, as
    the request phase's supervised task, run before the response: joined
    unlinked, so the client leaving doesn't cancel them (their contexts are
    their own, as after the response)."""
    _record(rec)[].early = True
    return spawn(_request_phase(rec))


def _phase_over(rec: Int) -> Bool:
    """The request phase's deadline has passed, or its task was cancelled
    (a shutdown's grace period ended)."""
    var r = _record(rec)
    return (r[].deadline != 0 and current_executor()[].now() >= r[].deadline) or cancel_requested()


@no_inline
def _early_phase_done(req: Request, res: Response, rec: Int) -> Bool:
    """The early phase is over: its last error, if any, replaces the
    response; or, if one raised past the phase's deadline, the response is
    abandoned (True)."""
    var r = _record(rec)
    r[].early = False
    if r[].abort:
        res.abort()
        return True
    if r[].replacement.byte_length() > 0:
        var error = r[].replacement.copy()
        r[].replacement = String()
        _cleanup_failed_early(req, res, rec, error)
    return False


@no_inline
def _spool_to_record(rec: Int, spool: Int) -> Int:
    """The request's form is the record's from here: its temporary file
    stays open for the request-scope cleanups (one may read an upload its
    dependency had as an input) and is closed when the record goes. What
    the caller still has to close: nothing (0)."""
    _shed_spool(spool)
    _record(rec)[].spool = spool
    return 0


@no_inline
def _hand_over(rec: Int):
    """The handler is done: the request phase starts if the server is done
    with the request too, else at `on_response`."""
    var r = _record(rec)
    r[].handed_over = True
    if r[].responded:
        _start_request_phase(rec)


@no_inline
def _responded(rec: Int, info: ResponseInfo):
    """The server is done with the request (`Api.on_response`)."""
    var r = _record(rec)
    r[].responded = True
    r[].ending.committed = info.status != 0
    if not info.complete and not r[].ending.failed:
        # The response didn't get out whole: the client left, or the
        # connection failed or was cancelled.
        r[].ending = Ending(True, True, 0, String("cancelled"), info.status != 0)
    if r[].handed_over:
        _start_request_phase(rec)


@no_inline
def _start_request_phase(rec: Int):
    """Request-scope cleanups: inline when none waits, else in a supervised
    task."""
    var r = _record(rec)
    var any_async = False
    for k in range(len(r[].hooks)):
        if not r[].hooks[k].done and not r[].hooks[k].function_scope and r[].hooks[k].is_async:
            any_async = True
    if not any_async or r[].worker == 0:
        var i = _next_hook(rec, False)
        while i >= 0:
            if _hook_async(rec, i):
                # No worker to supervise it: never expected (a record is made
                # while its request is live), so reported, not run.
                _cleanup_failed_late(rec, String("an async cleanup had no worker to run on"))
                _hook_done(rec, i)
            else:
                _run_request_hook(rec, i)
            i = _next_hook(rec, False)
        _free_cleanups(rec)
        return
    spawn(_request_phase(rec)).detach()


@no_inline
def _run_request_hook(rec: Int, i: Int):
    var r = _record(rec)
    ref h = r[].hooks[i]
    var error = h.run(h.node, h.value, Int(Pointer(to=r[].ending)))
    _hook_done(rec, i)
    if error.byte_length() > 0:
        _cleanup_failed_late(rec, error)


@no_inline
def _phase_begin(rec: Int):
    """The request phase's task starts: supervised, its deadline fixed now
    (shortened by a shutdown's grace deadline)."""
    var r = _record(rec)
    var live = app_work_track(r[].worker)
    var now = current_executor()[].now()
    r[].deadline = deadline_after(now, ms_to_ns(r[].timeout_ms)) if r[].timeout_ms > 0 else 0
    var grace = worker_drain_deadline(r[].worker)
    if grace > 0 and (r[].deadline == 0 or grace < r[].deadline):
        r[].deadline = grace
    if not live:
        r[].deadline = 1  # the grace period has ended: every wait is cancelled


@no_inline
def _start_request_hook(rec: Int, i: Int) -> _AsyncHook:
    """A request-scope async cleanup, to await in the phase's task, with a
    fresh cleanup context under the phase deadline (expired already once
    the phase is cancelled)."""
    var r = _record(rec)
    var deadline = r[].deadline
    if cancel_requested():
        deadline = 1
    r[].context = cleanup_context(r[].worker, deadline)
    r[].error = String()
    ref h = r[].hooks[i]
    return _AsyncHook(h.wait, h.node, h.value, Int(Pointer(to=r[].ending)), r[].context, Int(Pointer(to=r[].error)))


@no_inline
def _request_hook_done(rec: Int, i: Int):
    var r = _record(rec)
    close_cleanup_context(r[].worker, r[].context)
    _hook_done(rec, i)
    var error = r[].error.copy()
    if error.byte_length() > 0:
        _cleanup_failed_late(rec, error)


__async def _request_phase(rec: Int) -> Int:
    """The request-scope cleanups, in reverse order, the async ones awaited
    here (a cancellation of this task is theirs)."""
    _phase_begin(rec)
    var i = _next_hook(rec, False)
    while i >= 0:
        if _hook_async(rec, i):
            var h = _start_request_hook(rec, i)
            _ = __await h.wait(h.node, h.value, h.ending, h.context, h.error)
            _request_hook_done(rec, i)
        else:
            _run_request_hook(rec, i)
        i = _next_hook(rec, False)
    _phase_end(rec)
    return 0


@no_inline
def _phase_end(rec: Int):
    """After the response, the record goes. Before it (an early phase), the
    request still has it: only this task's supervision ends."""
    var r = _record(rec)
    if r[].early:
        app_work_untrack(r[].worker)
    else:
        _free_cleanups(rec)


@no_inline
def _free_cleanups(rec: Int):
    """Every cleanup has run: the record goes, and its hold on the worker
    (which may free the worker's context: nothing of it is used after)."""
    var r = _record(rec)
    for k in range(len(r[].hooks)):
        if not r[].hooks[k].done:
            _hook_done(rec, k)
    var worker = r[].worker
    _close_spool(r[].spool)
    _destroy[_Cleanups](rec)
    if worker != 0:
        app_work_end(worker)


def _async_cleanup[T: AnyType]() -> Bool:
    """Whether an async cleanup is in T's dependency tree. Its route is then
    served async: a function-scope one is awaited before the response, and
    so is a request-scope one when the request fails."""
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime if conforms_to(types[i], _Depending):
            comptime FT = types[i]
            comptime if conforms_to(FT.Dep, AsyncCleanup):
                return True
            comptime if _with_inputs[FT.Dep]():
                comptime if _async_cleanup[FT.Dep]():
                    return True
    return False


def _lifetimes_ok[T: AnyType, under_request: Bool]() -> Bool:
    """No request-scope cleanup depends (through any dependency) on a
    function-scope one: its value would be cleaned up first (FastAPI
    checks direct uses only)."""
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime if conforms_to(types[i], _Depending):
            comptime FT = types[i]
            comptime cleans = _has_cleanup[FT.Dep]()
            comptime if under_request and cleans and FT.lifetime == "function":
                return False
            comptime if _with_inputs[FT.Dep]():
                comptime if not _lifetimes_ok[FT.Dep, under_request or (cleans and FT.lifetime == "request")]():
                    return False
    return True


# ------------------------------------------------------ app and router dependencies
#
# `Api.depends[U]()`, `ApiRouter.depends[U]()` and `Api.include[*Us]`
# (FastAPI's `dependencies=` on the app, a router and an inclusion): uses of
# dependencies (`Depends[T]`, `Security[T, ...]`, the types a route's
# field would declare) whose values are discarded, resolved before a
# route's own, app's first. Each is an `_Extra`, made when it is
# registered: its functions over `_One[U]`, a one-field struct the walks
# take as they take a route, and its document entries. A route keeps the
# list it was added with (what was registered before it), and a request
# reaches it through its `_Deps` (`extras`).
