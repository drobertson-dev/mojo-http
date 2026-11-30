"""Basic awaitables: yielding, sleeping, cancellation checkpoints.

All of them are inline awaitables (see docs/ASYNC-ENVELOPE.md):
the condition is checked first and the task only suspends when it must.
"""

from ._coro import suspend_into
from .executor import current_executor, _cont_slot
from mojo_http.platform.clock import deadline_after, ms_to_ns
from .task import Status, rec_at, WAKE_CANCEL


@fieldwise_init
struct YieldNow:
    """Let other ready tasks run; resumes after them (FIFO)."""

    @always_inline
    def __await__(self) -> Status:
        var ex = current_executor()
        var cur = ex[].current
        ex[].requeue_current()
        suspend_into(_cont_slot(cur))
        if rec_at(cur)[].cancel_requested:
            return Status.CANCELLED
        return Status.OK


@always_inline
def yield_now() -> YieldNow:
    return YieldNow()


struct SleepUntil:
    """Suspend until the executor clock reaches `deadline` (ns)."""

    var deadline: Int

    def __init__(out self, deadline: Int):
        self.deadline = deadline

    @always_inline
    def __await__(self) -> Status:
        var ex = current_executor()
        var cur = ex[].current
        var r = rec_at(cur)
        if r[].cancel_requested:
            return Status.CANCELLED
        if self.deadline <= ex[].now():
            # Already due: still a scheduling point, so sleep(0) yields.
            ex[].requeue_current()
            suspend_into(_cont_slot(cur))
        else:
            var tok = ex[].begin_wait()
            ex[].arm_timer(self.deadline, tok)
            suspend_into(_cont_slot(cur))
            if r[].wake_reason == WAKE_CANCEL:
                return Status.CANCELLED
        return Status.OK


@always_inline
def sleep_until(deadline_ns: Int) -> SleepUntil:
    return SleepUntil(deadline_ns)


@always_inline
def sleep_ns(ns: Int) -> SleepUntil:
    return SleepUntil(deadline_after(current_executor()[].now(), ns))


@always_inline
def sleep_ms(ms: Int) -> SleepUntil:
    return sleep_ns(ms_to_ns(ms))


@always_inline
def now_ns() -> Int:
    """The running executor's clock (cached per scheduler tick)."""
    return current_executor()[].now()


@always_inline
def cancel_requested() -> Bool:
    """Whether the current task has been asked to cancel."""
    var ex = current_executor()
    return rec_at(ex[].current)[].cancel_requested


@no_inline
def _drain_step() -> Int:
    """0 if a graceful stop was requested, 1 if the task is cancelled, else
    registers the wait and returns 2."""
    var ex = current_executor()
    if rec_at(ex[].current)[].cancel_requested:
        return 1
    if ex[].drain_seen != 0:
        return 0
    ex[].drain_waiters.append(ex[].begin_wait())
    return 2


@fieldwise_init
struct WaitDrain:
    """Wait until the executor is asked to stop gracefully
    (`WorkerGroup.drain`, `request_drain`)."""

    @always_inline
    def __await__(self) -> Status:
        var code = _drain_step()
        while code == 2:
            suspend_into(_cont_slot(current_executor()[].current))
            code = _drain_step()
        return Status.OK if code == 0 else Status.CANCELLED


@always_inline
def wait_drain() -> WaitDrain:
    """Awaitable: OK once a graceful stop is requested, CANCELLED if the
    task is cancelled first."""
    return WaitDrain()
