"""A one-shot notification from another thread.

A task on an executor waits for a `Notice`; any thread posts it, once.
This is how work handed to another thread (the Python thread of the ASGI
bridge, for one) wakes the task that waits for its result:

    var n = Notice()                   # in memory that outlives both sides
    hand_off(work, Int(Pointer(to=n)))
    if __await wait_notice(Int(Pointer(to=n))) == Status.OK:
        ...                            # the other thread posted: read the result

    # on the other thread, after writing the result:
    post_notice(addr)

One atomic state orders the two sides: idle, then waiting (the task stored
its wait token first), then posted. Whichever side moves second acts: a
post that finds the task waiting wakes it through the executor's inbox
(`remote_wake`); a task that finds the notice already posted doesn't wait.
No wake is lost, and a post after the task gave up (cancelled) wakes
nothing, because its token is stale by then. The memory must stay valid
until both sides are done with it, which is the owner's affair.
"""

from std.atomic import Atomic, Ordering

from ._coro import suspend_into
from .executor import ExecPtr, _cont_slot, current_executor, remote_wake
from .task import Status, WAKE_NOTIFY, WaitToken, rec_at

comptime _IDLE = 0
comptime _WAITING = 1
comptime _POSTED = 2


struct Notice(Movable):
    var state: Atomic[Int]
    var token: WaitToken
    """The waiting task's token: written before `state` becomes waiting."""
    var executor: Int

    def __init__(out self):
        self.state = Atomic[Int](_IDLE)
        self.token = WaitToken(0, 0, 0)
        self.executor = 0

    def posted(self) -> Bool:
        return self.state.load[ordering=Ordering.ACQUIRE]() == _POSTED


comptime _NoticePtr = Pointer[Notice, MutUntrackedOrigin]


def post_notice(addr: Int):
    """Post the notice at `addr`, from any thread. Writes made before it are
    visible to the task once it sees the notice posted. A second post does
    nothing."""
    var n = _NoticePtr(unsafe_from_address=addr)
    while True:
        var cur = n[].state.load[ordering=Ordering.ACQUIRE]()
        if cur == _POSTED:
            return
        var expected = cur
        if n[].state.compare_exchange[
            success_ordering=Ordering.ACQUIRE_RELEASE, failure_ordering=Ordering.ACQUIRE
        ](expected, _POSTED):
            if cur == _WAITING:
                remote_wake(ExecPtr(unsafe_from_address=n[].executor), n[].token)
            return


@no_inline
def _notice_step(addr: Int, resumed: Bool) -> Int:
    """0: posted; 1: cancelled; 2: the wait is registered."""
    var ex = current_executor()
    if resumed:
        ex[].parked -= 1
    var n = _NoticePtr(unsafe_from_address=addr)
    if n[].posted():
        return 0
    if rec_at(ex[].current)[].cancel_requested:
        return 1
    if resumed:
        # Only a post or a cancellation wakes this wait, and neither holds:
        # by construction this doesn't happen. Don't wait again on a token
        # the poster may already have read.
        return 1
    var tok = ex[].begin_wait()
    n[].token = tok
    n[].executor = ex[].addr()
    var expected = _IDLE
    if not n[].state.compare_exchange[
        success_ordering=Ordering.RELEASE, failure_ordering=Ordering.ACQUIRE
    ](expected, _WAITING):
        # Posted between the check and here: resume at once.
        _ = ex[].wake(tok, WAKE_NOTIFY)
    ex[].parked += 1
    return 2


@fieldwise_init
struct WaitNotice:
    var addr: Int

    @always_inline
    def __await__(self) -> Status:
        var code = _notice_step(self.addr, False)
        while code == 2:
            suspend_into(_cont_slot(current_executor()[].current))
            code = _notice_step(self.addr, True)
        return Status.OK if code == 0 else Status.CANCELLED


@always_inline
def wait_notice(addr: Int) -> WaitNotice:
    """Awaitable: OK once the notice at `addr` is posted, CANCELLED if the
    task is cancelled first."""
    return WaitNotice(addr)
