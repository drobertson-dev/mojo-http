"""A notification from another thread: one-shot, or rearmed by its waiter
(`rearm_notice`) for each next one.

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
No wake is lost.

A cancelled task withdraws its wait (waiting back to idle), so a later post
wakes nothing and never touches the executor, which may be gone by then.
A post that finds the task waiting claims the notice (`_WAKING`, so the task
can't withdraw), registers with the executor (`remote_users`, which holds
off its teardown), marks the notice posted, and only then pushes the wake
and interrupts the executor's poll (a system call) before letting go of
the executor. So the task never waits on that system call: it only waits
out the claim, a couple of atomic operations. The notice's own memory must
stay valid until both sides are done with it, which is the owner's
affair.

A rearmed notice has one more thing to get right. Its waiter makes the
notice idle and then reads what the posts signal; a poster writes what it
signals and then reads the notice's state. Each writes one thing and reads
the other's, and one of the two must see the other's write: the waiter sees
the news, or the poster sees the notice idle and posts. A processor does not
give that for an ordinary write followed by a read, on x86-64 either: the
write waits in the processor's store buffer while the read goes ahead, so
both can read the old values, the poster taking the notice for still posted
and the waiter the news for not there yet, and the waiter then waits for a
post that has already been made. So each side puts a full barrier (`fence`)
between its write and its read: `rearm_notice` after making the notice
idle, `post_notice` before reading the state. However the two sides keep
what the posts signal (a lock, an atomic, a plain field one side writes),
no post is lost.
"""

from std.atomic import Atomic, Ordering, fence
from std.ffi import c_int, external_call

from ._coro import suspend_into
from .executor import ExecPtr, _cont_slot, current_executor, remote_wake
from .task import Status, WAKE_NOTIFY, WAKE_TIMER, WaitToken, rec_at

comptime _IDLE = 0
comptime _WAITING = 1
comptime _POSTED = 2
comptime _WAKING = 3
"""Claimed by a post that is registering with the task's executor."""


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
        """Posted, and the poster is done with the executor."""
        return self.state.load[ordering=Ordering.ACQUIRE]() == _POSTED


comptime _NoticePtr = Pointer[Notice, MutUntrackedOrigin]


def post_notice(addr: Int):
    """Post the notice at `addr`, from any thread. Writes made before it are
    visible to the task once it sees the notice posted. A second post does
    nothing."""
    var n = _NoticePtr(unsafe_from_address=addr)
    # What this post signals is in memory before the state is read (module
    # docs: a waiter that rearms reads it after making the notice idle).
    fence()
    while True:
        var cur = n[].state.load[ordering=Ordering.ACQUIRE]()
        if cur == _POSTED or cur == _WAKING:
            return
        var expected = cur
        var next = _WAKING if cur == _WAITING else _POSTED
        if n[].state.compare_exchange[
            success_ordering=Ordering.ACQUIRE_RELEASE, failure_ordering=Ordering.ACQUIRE
        ](expected, next):
            if cur == _WAITING:
                var ex = ExecPtr(unsafe_from_address=n[].executor)
                var token = n[].token
                _ = ex[].remote_users.fetch_add[ordering=Ordering.ACQUIRE_RELEASE](1)
                n[].state.store[ordering=Ordering.RELEASE](_POSTED)
                remote_wake(ex, token)
                _ = ex[].remote_users.fetch_sub[ordering=Ordering.RELEASE](1)
            return


def _settle(n: _NoticePtr):
    """Wait out a post's claim (`_WAKING`): a couple of atomic operations,
    unless the poster's thread is preempted right there."""
    var spins = 0
    while n[].state.load[ordering=Ordering.ACQUIRE]() == _WAKING:
        spins += 1
        if spins > 64:
            _ = external_call["sched_yield", c_int]()


def post_notice_here(addr: Int):
    """Post from the waiting task's own thread, between its executor's turns
    (an event loop that drives the executor, as the ASGI bridge's inline
    mode does). No other thread is involved, so the task is made ready
    directly: no inbox, no system call. The caller then drives the
    executor."""
    var n = _NoticePtr(unsafe_from_address=addr)
    var cur = n[].state.load[ordering=Ordering.ACQUIRE]()
    if cur == _POSTED or cur == _WAKING:
        return
    n[].state.store[ordering=Ordering.RELEASE](_POSTED)
    if cur == _WAITING:
        _ = ExecPtr(unsafe_from_address=n[].executor)[].wake(n[].token, WAKE_NOTIFY)


@no_inline
def _notice_step(addr: Int, resumed: Bool, deadline: Int) -> Int:
    """0: posted; 1: cancelled; 2: the wait is registered; 3: the deadline
    (absolute, as the executor's clock; -1 for none) passed first."""
    var ex = current_executor()
    if resumed:
        ex[].parked -= 1
    var n = _NoticePtr(unsafe_from_address=addr)
    _settle(n)
    if n[].posted():
        return 0
    if resumed:
        # Woken without a post: cancelled, or the deadline's timer. Withdraw,
        # so that a later post doesn't wake this executor; if a post got in
        # first, it is a post after all.
        var waiting = _WAITING
        if n[].state.compare_exchange[
            success_ordering=Ordering.ACQUIRE_RELEASE, failure_ordering=Ordering.ACQUIRE
        ](waiting, _IDLE):
            return 3 if rec_at(ex[].current)[].wake_reason == WAKE_TIMER else 1
        _settle(n)
        return 0
    if rec_at(ex[].current)[].cancel_requested:
        return 1
    if deadline >= 0 and deadline <= ex[].now():
        return 3
    var tok = ex[].begin_wait()
    n[].token = tok
    n[].executor = ex[].addr()
    var expected = _IDLE
    if not n[].state.compare_exchange[
        success_ordering=Ordering.RELEASE, failure_ordering=Ordering.ACQUIRE
    ](expected, _WAITING):
        # Posted between the check and here: resume at once.
        _ = ex[].wake(tok, WAKE_NOTIFY)
    elif deadline >= 0:
        ex[].arm_timer(deadline, tok)
    ex[].parked += 1
    return 2


@fieldwise_init
struct WaitNotice:
    var addr: Int
    var deadline: Int

    @always_inline
    def __await__(self) -> Status:
        var code = _notice_step(self.addr, False, self.deadline)
        while code == 2:
            suspend_into(_cont_slot(current_executor()[].current))
            code = _notice_step(self.addr, True, self.deadline)
        return Status.OK if code == 0 else (Status.TIMED_OUT if code == 3 else Status.CANCELLED)


def rearm_notice(addr: Int):
    """Make a posted notice waitable again, for one that signals many times
    (the ASGI bridge's streams). Only the waiting task calls it, after
    `wait_notice` returned OK: the notice is posted then, and a post that
    finds it posted does nothing, so no post races with this. Read what the
    posts signal after rearming: a post that comes later is a new one, and
    the next wait returns at once."""
    var n = _NoticePtr(unsafe_from_address=addr)
    n[].state.store[ordering=Ordering.RELEASE](_IDLE)
    # The notice is idle in memory before the caller reads what the posts
    # signal (module docs): a poster from here on sees it idle, and posts.
    fence()


@always_inline
def wait_notice(addr: Int) -> WaitNotice:
    """Awaitable: OK once the notice at `addr` is posted, CANCELLED if the
    task is cancelled first."""
    return WaitNotice(addr, -1)


@always_inline
def wait_notice_until(addr: Int, deadline: Int) -> WaitNotice:
    """`wait_notice`, or TIMED_OUT once `deadline` (absolute, on the
    executor's clock, `now_ns()`; -1 for none) passes first. The wait is
    withdrawn then, as for cancellation: a later post wakes nothing."""
    return WaitNotice(addr, deadline)
