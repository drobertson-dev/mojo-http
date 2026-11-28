"""Joined request finalization and services owned by one cleanup call.

The adapter transfers retained payloads to a separately owned cleanup task and
joins before releasing the request/App. Cancellation is never cleared.
Retain _CleanupCall explicitly through its awaited hook, then close/drop it;
its last use must not be merely producing a copy of the hook's context.
"""
from std.os import abort
from std.time import perf_counter_ns
from runtime.executor import TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from runtime.storage import ErasedOwned
from .context_state import _CallOwner, _CallRef
from .core import Context, Ref, Finalize


@fieldwise_init
struct Ending(Copyable):
    """Current request outcome, refreshed before each dependency cleanup."""

    var failed: Bool
    var cancelled: Bool
    var status: Int
    var message: String
    var committed: Bool


struct _FinalizerJob(TaskJob):
    comptime Result = Int
    var payload: ErasedOwned
    var handle: Ref
    var callback: Finalize
    var code: Int
    var committed: Bool
    var deadline: Int

    def __init__(
        out self,
        var payload: ErasedOwned,
        handle: Ref,
        callback: Finalize,
        code: Int,
        committed: Bool,
        deadline: Int,
    ):
        self.payload = payload^
        self.handle = handle
        self.callback = callback
        self.code = code
        self.committed = committed
        self.deadline = deadline

    __async def run(mut self, task: TaskContext[Int]) -> TaskOutcome[Int]:
        var result = __await self.callback(
            Int(self.payload.pointer),
            self.handle,
            task,
            self.code,
            self.committed,
            self.deadline,
        )
        # Task payload owns every retained dependency through the callback.
        return TaskOutcome[Int].success(result)


__async def finish_request(handle: Ref, code: Int, committed: Bool) -> Int:
    """Join a registered finalizer before an error or after a response attempt.

    The dispatch frame retains the App and native request/stream while joining.
    A cancelled request never cancels this child. Global executor stop does.
    Once the executor is closing, invoke remaining hooks on the already-cancelled
    parent instead: spawning new tasks then is forbidden and waits must cancel.
    """
    var payload = handle.p[].finalizer.take()
    var callback = handle.p[].finalize.take()
    var parent = handle.p[].context.value()
    var grace = 0
    if handle.p[].h1:
        grace = handle.p[].h1.value().pointer[].worker[].drain_deadline
    elif handle.p[].h2 and handle.p[].h2.value().reference.pointer[].service:
        grace = (
            handle.p[]
            .h2.value()
            .reference.pointer[]
            .service.value()[]
            .drain_deadline
        )
    elif handle.p[].h3 and handle.p[].h3.value().reference.pointer[].service:
        grace = (
            handle.p[]
            .h3.value()
            .reference.pointer[]
            .service.value()[]
            .drain_deadline
        )
    var deadline = 0
    try:
        deadline = _cleanup_deadline(
            perf_counter_ns(), handle.p[].options.cleanup_timeout_ms, grace
        )
    except:
        abort("invalid cleanup timeout reached request finalization")
    if parent.worker[].closing:
        var result = __await callback(
            Int(payload.pointer), handle, parent, code, committed, deadline
        )
        _ = payload^
        return result
    var child = parent.spawn(
        _FinalizerJob(payload^, handle, callback, code, committed, deadline)
    )
    var joined = __await parent.finish_join(child)
    if not joined.is_success():
        abort("request finalizer did not complete its owned join")
    return joined.take_value()


@fieldwise_init
struct CleanupContext(ImplicitlyCopyable):
    var _call: _CallRef

    def cancelled(self) -> Bool:
        return self._call.cancelled()

    def deadline_ns(self) -> Int:
        """Absolute monotonic phase deadline; 0 means no phase deadline."""
        return self._call.p[].deadline

    def context(self) -> Context:
        """Call-bound sleep/outbound services, inactive after this hook ends."""
        return Context(self._call)


struct _CleanupCall(Movable):
    var _owner: _CallOwner

    def __init__(out self, task: TaskContext[Int], deadline_ns: Int):
        self._owner = _CallOwner(task, deadline_ns)

    def close(self):
        self._owner.close()

    def context(self) -> CleanupContext:
        return CleanupContext(self._owner.ref())


def _cleanup_deadline(
    now_ns: Int, timeout_ms: Int = 10000, grace_deadline_ns: Int = 0
) raises -> Int:
    """Compute once per phase; 0 disables only its own timeout, not shutdown.

    The server must also cancel an active cleanup task when a later shutdown
    request shortens its grace. A captured time cannot replace that signal.
    """
    if timeout_ms < 0:
        raise Error("cleanup_timeout_ms must not be negative")
    var deadline = 0
    if timeout_ms:
        deadline = (
            Int.MAX if timeout_ms
            > (Int.MAX - now_ns) // 1_000_000 else now_ns
            + timeout_ms * 1_000_000
        )
    if grace_deadline_ns:
        deadline = min(
            deadline, grace_deadline_ns
        ) if deadline else grace_deadline_ns
    return deadline
