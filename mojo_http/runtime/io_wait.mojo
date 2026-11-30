"""Wait helpers for I/O operation steps (see "Operation steps" in io.mojo).

All of these are `@no_inline` synchronous functions: they run outside the
coroutine's own lowering, so the only thing an awaitable keeps across its
suspension is the Int status its step returned.
"""

from .executor import exec_at, _cont_slot
from .io import (
    ERR_CANCELLED,
    ERR_TIMED_OUT,
    IO_PENDING,
    src_at,
)
from .task import rec_at, WAKE_CANCEL, WAKE_TIMER


@no_inline
def io_begin_wait[write: Bool](src: Int, deadline: Int) -> Int:
    """Register the running task as the source's reader (or writer), plus a
    deadline timer on the same wait token. Returns IO_PENDING, or an error if
    the task is already cancelled or the deadline has passed."""
    var s = src_at(src)
    var ex = exec_at(s[].executor)
    var cur = ex[].current
    if rec_at(cur)[].cancel_requested:
        return ERR_CANCELLED
    if deadline >= 0 and deadline <= ex[].now():
        return ERR_TIMED_OUT
    var tok = ex[].begin_wait()
    comptime if write:
        s[].set_writer(tok)
    else:
        s[].set_reader(tok)
    if deadline >= 0:
        ex[].arm_timer(deadline, tok)
    return IO_PENDING


@no_inline
def io_begin_wait_room(src: Int, deadline: Int) -> Int:
    """`io_begin_wait` for a read that has to write first (a TLS record
    unsent): the running task waits for room as the source's reading side,
    not in its sender's place, which may be another task's."""
    var s = src_at(src)
    var ex = exec_at(s[].executor)
    var cur = ex[].current
    if rec_at(cur)[].cancel_requested:
        return ERR_CANCELLED
    if deadline >= 0 and deadline <= ex[].now():
        return ERR_TIMED_OUT
    var tok = ex[].begin_wait()
    s[].set_reader_room(tok)
    if deadline >= 0:
        ex[].arm_timer(deadline, tok)
    return IO_PENDING


@no_inline
def io_begin_sleep(executor: Int, deadline: Int) -> Int:
    """Register a timer-only wait (used for retry back-off). IO_PENDING or
    ERR_CANCELLED."""
    var ex = exec_at(executor)
    var cur = ex[].current
    if rec_at(cur)[].cancel_requested:
        return ERR_CANCELLED
    var tok = ex[].begin_wait()
    ex[].arm_timer(deadline, tok)
    return IO_PENDING


@no_inline
def io_wake_check(executor: Int) -> Int:
    """After resuming from IO_PENDING: 0 to retry the operation, otherwise
    ERR_CANCELLED or ERR_TIMED_OUT (the wait's deadline timer fired)."""
    var reason = rec_at(exec_at(executor)[].current)[].wake_reason
    if reason == WAKE_CANCEL:
        return ERR_CANCELLED
    if reason == WAKE_TIMER:
        return ERR_TIMED_OUT
    return 0


@no_inline
def io_budget_yield(executor: Int) -> Bool:
    """Charge one operation to the running task's budget. When it is used up,
    requeue the task and return True: the caller returns IO_PENDING, and the
    resumed step sees no wake reason and simply proceeds. This keeps a task
    whose sockets are always ready from starving the others."""
    var ex = exec_at(executor)
    if ex[].consume_budget():
        ex[].requeue_current()
        return True
    return False


@no_inline
def io_slot(executor: Int) -> Pointer[Int, MutUntrackedOrigin]:
    """Where the running task's continuation is recorded at suspension."""
    return _cont_slot(exec_at(executor)[].current)
