"""Single-threaded cooperative executor.

One executor owns a set of tasks and runs them on the calling thread:

    loop:
        fire expired timers
        resume a bounded batch of ready tasks
        if nothing is ready: wait for the next deadline (or I/O, Milestone 2)

The executor records the task it is resuming in `current`; awaitables use it
to register waits. Tasks never migrate between executors.
"""

from std.atomic import Atomic, Ordering
from std.ffi import c_int, external_call
from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.os import abort
from std.sys import align_of, size_of

from mojo_http.platform.clock import WorkerClock, counter_trusted, thread_cpu_ns
from mojo_http.platform.tls import current_executor_addr, set_current_executor
from ._coro import (
    Coroutine,
    NoOrigins,
    RaisingCoroutine,
    adopt,
    adopt_raising,
    destroy_frame,
    frame_raised,
    resume_frame,
    suspend_into,
)
from .io import GUARD_ASK_SEQ, GUARD_SEQ, IoDriver, TURN_SEND_MAX, dispatch_events, guard_ask
from .queue import IntRing
from .share import CROWD_WINDOW_NS, core_share_spread, core_share_sharing, core_share_turn, crowded
from .task import (
    RecPtr,
    Status,
    TaskRecord,
    WaitToken,
    rec_at,
    inline_cell_addr,
    TASK_FREE,
    TASK_READY,
    TASK_RUNNING,
    TASK_WAITING,
    TASK_DONE,
    WAKE_NONE,
    WAKE_NOTIFY,
    WAKE_TIMER,
    WAKE_CANCEL,
    _noop_drop,
    fetch_line,
)
from .timer import TimerEntry, TimerHeap

comptime COOP_BUDGET = 128
"""Immediate completions a task may make per resume before it must yield."""

comptime RUN_BATCH = 256
"""Ready tasks resumed per tick before timers (and later I/O) are checked."""
comptime PrePoll = def(Int, Int) thin -> None
"""A hook `before_poll` runs once, with its two Ints."""


# --------------------------------------------------------------------------
# Result cells
# --------------------------------------------------------------------------


def _alloc_slot[T: AnyType]() -> Int:
    return Int(alloc(Layout[T].single()).unsafe_leak())


@always_inline
def _result_slot[T: AnyType](rec_addr: Int) -> Int:
    """Where a task's result lives: inline in its record when it fits."""
    comptime if size_of[T]() <= 32 and align_of[T]() <= 8:
        return inline_cell_addr(rec_addr)
    else:
        return _alloc_slot[T]()


@always_inline
def _release_result_slot[T: AnyType](rec_addr: Int, cell: Int):
    if cell != 0 and cell != inline_cell_addr(rec_addr):
        _free_slot[T](cell)


def _free_slot[T: AnyType](addr: Int):
    var p = Pointer[T, MutUntrackedOrigin](unsafe_from_address=addr)
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[T].single()))


def _drop_cells[T: AnyType](rec_addr: Int):
    """Destroy the live result or error of a finished task and free the cells.
    """
    var r = rec_at(rec_addr)
    var done = r[].state == TASK_DONE
    if r[].cell != 0:
        if done and not r[].failed:
            comptime if conforms_to(T, Deinitable):
                Pointer[T, MutUntrackedOrigin](
                    unsafe_from_address=r[].cell
                ).unsafe_deinit_pointee()
        _release_result_slot[T](rec_addr, r[].cell)
        r[].cell = 0
    if r[].err_cell != 0:
        if done and r[].failed:
            Pointer[Error, MutUntrackedOrigin](
                unsafe_from_address=r[].err_cell
            ).unsafe_deinit_pointee()
        _free_slot[Error](r[].err_cell)
        r[].err_cell = 0


def _free_cells[T: AnyType](rec_addr: Int):
    """Free the cells after their contents were moved out."""
    var r = rec_at(rec_addr)
    if r[].cell != 0:
        _release_result_slot[T](rec_addr, r[].cell)
        r[].cell = 0
    if r[].err_cell != 0:
        _free_slot[Error](r[].err_cell)
        r[].err_cell = 0


def _on_task_complete(rec_addr: Int):
    """Completion callback installed in every root frame.

    Runs inside the finishing frame's final tail call, so it only flips the
    state; the executor destroys the frame after `resume_frame` returns.
    """
    rec_at(rec_addr)[].state = TASK_DONE


# --------------------------------------------------------------------------
# Executor
# --------------------------------------------------------------------------


def _no_tick(ex: Int):
    pass


def _no_load(arg: Int, busy: Int):
    pass


struct Executor(Movable):
    var _records: List[Int]
    var _free: Int
    var ready: IntRing
    var timers: TimerHeap
    var io: IoDriver
    var current: Int
    """Record address of the task being resumed, else 0."""
    var live: Int
    """Tasks spawned and not yet completed."""
    var manual_clock: Bool
    var _now: Int
    var budget: Int
    var _next_id: Int
    var stalled: Bool
    var io_error: Int
    """errno of a failed I/O poll that stopped `run_executor` (0 if none)."""
    var stop_flag: Atomic[Int]
    """Set (from any thread) by `request_stop`; the run loop then cancels
    every task and returns once they have all finished."""
    var stop_handled: Bool
    var drain_flag: Atomic[Int]
    """Set (from any thread) by `request_drain`: a graceful stop. The run
    loop then wakes the tasks waiting in `wait_drain`; what they do is up
    to them (an HTTP server stops accepting and finishes its requests)."""
    var drain_seen: Int
    """`drain_flag` as the run loop last saw it (0: no drain yet). Every
    new `request_drain` wakes the waiters again, so a later call (a
    shorter grace period, say) is noticed too."""
    var drain_waiters: List[WaitToken]
    var remote_lock: Atomic[Int]
    """Guards `remote` (a spinlock: the critical sections are a few stores)."""
    var remote_count: Atomic[Int]
    """`len(remote)`, readable without the lock: the run loop looks at it
    every tick and takes the lock only when it is nonzero."""
    var remote: List[WaitToken]
    """Wakes posted from other threads (`remote_wake`), applied by the run
    loop on the executor's own thread."""
    var parked: Int
    """Tasks waiting for a `Notice` (only another thread can wake them), so
    an executor with no I/O or timers waits instead of stopping."""
    var remote_users: Atomic[Int]
    """Other threads in the middle of waking a task here (`post_notice`):
    the executor isn't torn down until they are done."""
    var stale_timers: Int
    """Timer entries their task has left behind (it took an earlier one, or
    finished): see `arm_timer`."""
    # Counters.
    var resumes: Int
    var spawned: Int
    var completed: Int
    var pre_poll: List[PrePoll]
    var pre_poll_args: List[Int]
    """Hooks to run once before the next I/O poll (`before_poll`), and
    their arguments, two each."""
    var clock: WorkerClock
    """The real clock, as each turn reads it (`refresh_clock`): from the
    processor's counter where that serves, since the system's costs a worker
    most just after it has slept (`platform/clock.mojo`)."""
    var share: Int
    """The `CoreShare` of the pinned worker group this executor's thread belongs
    to (`share.mojo`), or 0."""
    var crowd_since: Int
    var crowd_tasks: Int
    """While the group shares cores: the tasks this worker's waits have woken
    since `crowd_since` (0: none counted), for `_share_woke`."""
    var wound_down: Bool
    """`wind_down` has run: it isn't run again (a worker's thread does it as
    it ends, the runtime's destructor would otherwise do it once more, on
    another thread)."""
    var tick_due: Int
    """When `tick_fn` is next called, by this executor's clock; 0: never. It is called
    between two batches of tasks, on a turn of the loop that comes at or after that
    time: so only while the executor has work, with no timer and no wake of its own.
    For what must be looked at while a worker is busy and need not be while it sleeps
    (a server's memory budget: nothing of a sleeping worker's grows)."""
    var tick_fn: def(Int) thin -> None
    """Called with this executor's address; it sets `tick_due` for its next call."""
    var tick_args: List[Int]
    """What `tick_fn` looks at: one entry for each user of the hook on this executor."""
    var tick_every: Int
    """0, or: `tick_fn` is also called, when due, after every so many tasks of a batch.
    A task can take milliseconds, and a batch of 256 of them is too long to go without
    a look when memory is nearly gone. (Within the batch, and not by making batches
    shorter: each turn of the loop reaps what has arrived, and a worker that did so
    every four tasks took a flood's input in faster than it could deal with it.)"""
    var load: Atomic[Int]
    """How busy this executor has been, for any thread to read (`executor_load`): when its
    last window ended, in milliseconds, << 11; the parts in a thousand of that window it
    was at work (`measure_load`), << 1; and 1 while it is asleep now. 0 until it is
    measured."""
    var load_every: Int
    """The window, in nanoseconds; 0: not measured (`measure_load`)."""
    var load_due: Int
    var load_from: Int
    """When the window in progress ends, and when it began."""
    var slept: Int
    """How much of it went by in the loop's waits for I/O or a timer."""
    var cpu_from: Int
    """The processor time the thread had used when it began (`thread_cpu_ns`)."""
    var sleep_from: Int
    """When the wait in progress began; 0 while awake."""
    var load_fn: def(Int, Int) thin -> None
    var load_arg: Int
    """Called at each window's end, between two batches of tasks, with `load_arg` and
    the window's parts in a thousand: so only while the executor has turns to make."""

    def __init__(out self, manual_clock: Bool = False):
        self._records = List[Int](capacity=64)
        self._free = 0
        self.ready = IntRing(256)
        self.timers = TimerHeap()
        self.io = IoDriver()
        self.current = 0
        self.live = 0
        self.manual_clock = manual_clock
        self.clock = WorkerClock(not manual_clock and counter_trusted())
        self.share = 0
        self.crowd_since = 0
        self.crowd_tasks = 0
        self.wound_down = False
        self.tick_due = 0
        self.tick_fn = _no_tick
        self.tick_args = List[Int]()
        self.tick_every = 0
        self.load = Atomic[Int](0)
        self.load_every = 0
        self.load_due = 0
        self.load_from = 0
        self.slept = 0
        self.cpu_from = 0
        self.sleep_from = 0
        self.load_fn = _no_load
        self.load_arg = 0
        self._now = 0 if manual_clock else self.clock.now()
        self.budget = COOP_BUDGET
        self._next_id = 1
        self.stalled = False
        self.io_error = 0
        self.stop_flag = Atomic[Int](0)
        self.stop_handled = False
        self.drain_flag = Atomic[Int](0)
        self.drain_seen = 0
        self.drain_waiters = List[WaitToken]()
        self.remote_lock = Atomic[Int](0)
        self.remote_count = Atomic[Int](0)
        self.remote = List[WaitToken]()
        self.parked = 0
        self.remote_users = Atomic[Int](0)
        self.stale_timers = 0
        self.resumes = 0
        self.spawned = 0
        self.completed = 0
        self.pre_poll = List[PrePoll]()
        self.pre_poll_args = List[Int]()

    @always_inline
    def addr(self) -> Int:
        return Int(Pointer(to=self))

    def before_poll(mut self, hook: PrePoll, a: Int, b: Int):
        """Run `hook(a, b)` once, on this executor's thread, before it next
        polls for I/O: after the tasks ready now have had their turn. For
        work that's better done once for many tasks' steps (the WebSocket
        replies to a burst of messages, written together)."""
        self.pre_poll.append(hook)
        self.pre_poll_args.append(a)
        self.pre_poll_args.append(b)

    # ---------------------------------------------------------------- time

    @always_inline
    def now(self) -> Int:
        """Current time in ns (cached per tick for the real clock)."""
        return self._now

    def refresh_clock(mut self):
        if not self.manual_clock:
            self._now = self.clock.now()

    # ------------------------------------------------------------- records

    def _alloc_record(mut self) -> Int:
        var addr = self._free
        if addr != 0:
            self._free = rec_at(addr)[].next_free
        else:
            var a = alloc(Layout[TaskRecord].single())
            a.unsafe_ptr().unsafe_write(TaskRecord())
            addr = Int(a^.unsafe_leak())
            self._records.append(addr)
        var r = rec_at(addr)
        r[].executor = self.addr()
        r[].id = self._next_id
        r[].timer_wseq = -1
        self._next_id += 1
        return addr

    def _release_record(mut self, addr: Int):
        var r = rec_at(addr)
        r[].gen += 1
        r[].state = TASK_FREE
        if r[].timer_at >= 0:
            self.stale_timers += 1  # its entry in the timer queue is nobody's now
            r[].timer_at = -1
        r[].root = 0
        r[].cont = 0
        r[].hint = 0
        r[].wake_reason = WAKE_NONE
        r[].cancel_requested = False
        r[].urgent = False
        r[].raising = False
        r[].failed = False
        r[].detached = False
        r[].joiner = 0
        r[].cell = 0
        r[].err_cell = 0
        r[].drop_fn = _noop_drop
        r[].next_free = self._free
        self._free = addr

    # --------------------------------------------------------------- spawn

    def spawn(
        mut self,
        var coro: Coroutine[_, NoOrigins],
        out handle: JoinHandle[coro.T],
    ):
        """Schedule a coroutine as a new task on this executor.

        The coroutine must not borrow from its caller (`NoOrigins`): a spawned
        task can outlive the frame that created it. Pass `Int`s, pointers and
        other trivially copyable handles by value.
        """
        var addr = self._alloc_record()
        var r = rec_at(addr)
        var cell = _result_slot[coro.T](addr)
        r[].cell = cell
        r[].drop_fn = _drop_cells[coro.T]
        r[].root = adopt(coro^, cell, _on_task_complete, addr)
        self._enqueue_new(addr)
        handle = JoinHandle[coro.T](addr, r[].gen)

    def spawn_raising(
        mut self,
        var coro: RaisingCoroutine[_, NoOrigins],
        out handle: RaisingJoinHandle[coro.T],
    ):
        """Schedule an `__async def ... raises` coroutine as a new task."""
        var addr = self._alloc_record()
        var r = rec_at(addr)
        var cell = _result_slot[coro.T](addr)
        var err = _alloc_slot[Error]()
        r[].cell = cell
        r[].err_cell = err
        r[].raising = True
        r[].drop_fn = _drop_cells[coro.T]
        r[].root = adopt_raising(coro^, cell, err, _on_task_complete, addr)
        self._enqueue_new(addr)
        handle = RaisingJoinHandle[coro.T](addr, r[].gen)

    def _spawn_any(
        mut self, var coro: Coroutine[...], out handle: JoinHandle[coro.T]
    ):
        """`spawn` without the origin check: for `block_on`, which outlives
        the task by construction."""
        var addr = self._alloc_record()
        var r = rec_at(addr)
        var cell = _result_slot[coro.T](addr)
        r[].cell = cell
        r[].drop_fn = _drop_cells[coro.T]
        r[].root = adopt(coro^, cell, _on_task_complete, addr)
        self._enqueue_new(addr)
        handle = JoinHandle[coro.T](addr, r[].gen)

    def _spawn_raising_any(
        mut self,
        var coro: RaisingCoroutine[...],
        out handle: RaisingJoinHandle[coro.T],
    ):
        var addr = self._alloc_record()
        var r = rec_at(addr)
        var cell = _result_slot[coro.T](addr)
        var err = _alloc_slot[Error]()
        r[].cell = cell
        r[].err_cell = err
        r[].raising = True
        r[].drop_fn = _drop_cells[coro.T]
        r[].root = adopt_raising(coro^, cell, err, _on_task_complete, addr)
        self._enqueue_new(addr)
        handle = RaisingJoinHandle[coro.T](addr, r[].gen)

    def _enqueue_new(mut self, addr: Int):
        var r = rec_at(addr)
        r[].cont = r[].root
        r[].state = TASK_READY
        # After a stop, a task spawned late (by a task still finishing) is
        # cancelled too: `cancel_all` ran once, before it existed.
        r[].cancel_requested = self.stop_handled
        self.ready.push(addr)
        self.live += 1
        self.spawned += 1

    # ----------------------------------------------------------- waiting

    @always_inline
    def begin_wait(mut self) -> WaitToken:
        """Mark the current task as waiting; returns the token wakers need."""
        var r = rec_at(self.current)
        r[].wait_seq += 1
        r[].state = TASK_WAITING
        r[].wake_reason = WAKE_NONE
        return WaitToken(self.current, r[].gen, r[].wait_seq)

    @always_inline
    def arm_timer(mut self, deadline: Int, token: WaitToken):
        """Wake the task for `token` with WAKE_TIMER at `deadline` unless the
        wait ends first (armed again for the same wait: at the earlier time).

        A task keeps one entry in the timer queue. A wait whose timer is due no
        earlier than that entry pushes nothing: the entry comes up first, finds
        the wait still on, and goes back in for the wait's own time
        (`_fire_timers`). A connection's read timeout moves forward with every
        request, so its entry is pushed once a timeout's length, not once a
        request, and the queue holds an entry a connection where it held the
        request rate's times the timeout, nearly all stale."""
        var r = rec_at(token.rec)
        if r[].gen != token.gen or r[].wait_seq != token.seq:
            return
        if r[].timer_wseq != token.seq or deadline < r[].timer_due:
            r[].timer_wseq = token.seq
            r[].timer_due = deadline
        if r[].timer_at >= 0:
            if r[].timer_at <= r[].timer_due:
                return
            self.stale_timers += 1  # the later entry stays queued, no longer the task's
        self.timers.push(r[].timer_due, token.rec, token.gen)
        r[].timer_at = r[].timer_due

    @always_inline
    def requeue_current(mut self):
        """Put the current task at the back of the ready queue (a yield)."""
        var r = rec_at(self.current)
        r[].wait_seq += 1
        r[].state = TASK_READY
        r[].wake_reason = WAKE_NONE
        self.ready.push(self.current)

    def wake(mut self, token: WaitToken, reason: Int) -> Bool:
        """Make a waiting task runnable if `token` is still its current wait.
        """
        if not token.is_current():
            return False
        var r = rec_at(token.rec)
        r[].state = TASK_READY
        r[].wake_reason = reason
        self.ready.push(token.rec)
        return True

    @always_inline
    def consume_budget(mut self) -> Bool:
        """Charge one immediate completion to the current task. Returns True
        when the task has used its budget and should yield."""
        self.budget -= 1
        return self.budget <= 0

    def cancel_all(mut self):
        """Request cooperative cancellation of every unfinished task."""
        for addr in self._records:
            var r = rec_at(addr)
            if r[].state != TASK_FREE and r[].state != TASK_DONE:
                self.cancel(addr, r[].gen)

    def cancel(mut self, rec_addr: Int, gen: Int, first: Bool = False):
        """Request cooperative cancellation of a task. `first`: one that is waiting
        runs before everything already waiting to run, so that what it holds is let
        go of now (a connection shed for the memory it holds)."""
        var r = rec_at(rec_addr)
        if r[].gen != gen or r[].state == TASK_DONE or r[].state == TASK_FREE:
            return
        r[].cancel_requested = True
        if first:
            r[].urgent = True
            if r[].state == TASK_WAITING:
                # `wake`, with the front of the queue for the back of it.
                r[].state = TASK_READY
                r[].wake_reason = WAKE_CANCEL
                self.ready.push_front(rec_addr)
                return
        if r[].state == TASK_WAITING:
            _ = self.wake(
                WaitToken(rec_addr, r[].gen, r[].wait_seq), WAKE_CANCEL
            )

    # ------------------------------------------------------------- running
    # The run loop lives in free functions over `ExecPtr` (see `run_executor`):
    # a `mut self` method is lowered as `noalias`, and resumed tasks mutate the
    # executor through their own raw pointer, so holding `mut self` across a
    # resume lets LLVM cache or drop stores the tasks depend on.

    def _finish(mut self, addr: Int):
        var r = rec_at(addr)
        if r[].raising:
            r[].failed = frame_raised(r[].root)
        destroy_frame(r[].root)
        r[].root = 0
        r[].cont = 0
        self.live -= 1
        self.completed += 1
        if r[].joiner != 0:
            _ = self.wake(
                WaitToken(r[].joiner, r[].joiner_gen, r[].joiner_seq),
                WAKE_NOTIFY,
            )
            r[].joiner = 0
        if r[].detached:
            r[].drop_fn(addr)
            self._release_record(addr)

    def _fire_timers(mut self):
        if self.stale_timers > STALE_TIMER_SLACK and 2 * self.stale_timers > len(self.timers):
            _ = self.timers.compact[_timer_live]()
            self.stale_timers = 0
        var now = self._now
        while not self.timers.is_empty() and self.timers.next_deadline() <= now:
            var e = self.timers.pop()
            var r = rec_at(e.rec)
            if r[].gen != e.gen or r[].timer_at != e.deadline:
                # Its task has finished, or took an earlier entry since.
                if self.stale_timers > 0:
                    self.stale_timers -= 1
                continue
            r[].timer_at = -1
            if r[].timer_wseq != r[].wait_seq or r[].state != TASK_WAITING:
                continue  # no wait with a timer is on
            if r[].timer_due <= now:
                _ = self.wake(WaitToken(e.rec, e.gen, r[].timer_wseq), WAKE_TIMER)
            else:
                # The wait that's on now ends later: back in, for then.
                self.timers.push(r[].timer_due, e.rec, e.gen)
                r[].timer_at = r[].timer_due


    # ------------------------------------------------------------ teardown

    def _teardown(mut self):
        """Free every record. `wind_down` has run first: a task still
        unfinished here ignored it, and its frame is freed without running
        the destructors of its live locals (they are leaked)."""
        # A post that claimed one of our notices may still be waking it.
        while self.remote_users.load[ordering=Ordering.acquire]() != 0:
            _ = external_call["sched_yield", c_int]()
        for addr in self._records:
            var r = rec_at(addr)
            if r[].state != TASK_FREE:
                if r[].root != 0:
                    destroy_frame(r[].root)
                    r[].root = 0
                r[].drop_fn(addr)
            var p = RecPtr(unsafe_from_address=addr)
            p.unsafe_deinit_pointee()
            dealloc(
                ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(
                    Layout[TaskRecord].single()
                )
            )
        self._records.clear()
        self._free = 0
        self.io.teardown()


comptime ExecPtr = Pointer[Executor, MutUntrackedOrigin]


@always_inline
def exec_at(addr: Int) -> ExecPtr:
    return ExecPtr(unsafe_from_address=addr)


@always_inline
def current_executor() -> ExecPtr:
    """The executor running on this thread. Aborts outside a runtime."""
    var addr = current_executor_addr()
    if addr == 0:
        abort("mojo_http: no executor is running on this thread")
    return exec_at(addr)


comptime _FAR_NS = 2_000_000_000
"""A next timer further off than this is far: a worker about to sleep doesn't
read the clock again for it (`run_executor`)."""
comptime STALE_TIMER_SLACK = 1024
"""Stale timer entries tolerated before `_fire_timers` compacts the heap
(it also waits until they are more than half of it: amortized O(1))."""


@always_inline
def _timer_live(e: TimerEntry) -> Bool:
    """The entry is still its task's (`Executor.arm_timer`)."""
    var r = rec_at(e.rec)
    return r[].gen == e.gen and r[].timer_at == e.deadline


def run_executor(ex: ExecPtr) -> Bool:
    """Run until every task on `ex` has completed.

    Returns False if the executor stalled: tasks remain but none is runnable
    and no timer or I/O source can wake them, or polling for I/O failed
    (errno in `io_error`; the remaining tasks are torn down with the runtime).

    Deliberately a free function over a raw pointer: resumed tasks mutate the
    executor through their own pointer, which a `mut self` (noalias) borrow
    held across `resume_frame` would not allow.
    """
    var prev = current_executor_addr()
    set_current_executor(Int(ex))
    ex[].stalled = False
    ex[].io.main_wait = True  # an io_uring ring, if one is made, is the loop's wait

    var woken = List[WaitToken](capacity=64)
    while ex[].live > 0:
        if not ex[].stop_handled and ex[].stop_flag.load[ordering=Ordering.acquire]() != 0:
            ex[].stop_handled = True
            ex[].cancel_all()
        if ex[].remote_count.load[ordering=Ordering.acquire]() != 0:
            _take_remote(ex)
        var drains = ex[].drain_flag.load[ordering=Ordering.acquire]()
        if drains != ex[].drain_seen:
            ex[].drain_seen = drains
            for tok in ex[].drain_waiters:
                _ = ex[].wake(tok, WAKE_NOTIFY)
            ex[].drain_waiters.clear()
        ex[].refresh_clock()
        if ex[].load_every != 0:
            if ex[].sleep_from != 0:
                _load_woke(ex)
            if ex[]._now >= ex[].load_due:
                _load_window(ex)
        if ex[].share != 0:
            core_share_turn(ex[].share, ex[]._now)
        ex[]._fire_timers()
        if ex[].tick_due != 0 and ex[]._now >= ex[].tick_due:
            ex[].tick_fn(Int(ex))
        var n = 0
        while not ex[].ready.is_empty() and n < RUN_BATCH and ex[].io.turn_bytes < TURN_SEND_MAX:
            _fetch_ahead(ex)
            _run_one(ex, ex[].ready.pop())
            n += 1
            if ex[].tick_every != 0 and n % ex[].tick_every == 0:
                ex[].refresh_clock()
                if ex[]._now >= ex[].tick_due:
                    ex[].tick_fn(Int(ex))
        if ex[].live == 0:
            break
        var has_io = ex[].io.open_sources > 0
        if not ex[].ready.is_empty():
            # Busy: still pick up I/O readiness once per batch, without blocking.
            if has_io and not _poll_io(ex, 0, woken):
                ex[].stalled = True
                break
            continue
        var has_timers = not ex[].timers.is_empty()
        if not has_timers and not has_io and ex[].parked == 0:
            ex[].stalled = True
            break
        if ex[].manual_clock:
            # Virtual time: take any ready I/O, then jump to the next deadline.
            if has_io and not _poll_io(ex, 0, woken):
                ex[].stalled = True
                break
            if ex[].ready.is_empty() and has_timers:
                var d = ex[].timers.next_deadline()
                if d > ex[]._now:
                    ex[]._now = d
            elif ex[].ready.is_empty() and not _poll_io(ex, -1, woken):
                ex[].stalled = True
                break
            continue
        var timeout = -1
        var due = -1
        if has_timers:
            due = ex[].timers.next_deadline()
            timeout = due - ex[]._now
            if timeout <= _FAR_NS or not ex[].io.ring_waits():
                # Soon: by the clock now. (Far off, the turn's own start will
                # do: the ring wakes the worker for `due` itself, `uring_wait`.)
                timeout = due - ex[].clock.now()
                if timeout < 0:
                    timeout = 0
        if ex[].load_every != 0 and timeout != 0:
            _load_sleeps(ex)
        if not _poll_io(ex, timeout, woken, due):
            ex[].stalled = True
            break
    if ex[].io.ring > 0:
        ex[].io.uring_settle()  # closed connections' last bytes, on this thread
    set_current_executor(prev)
    return not ex[].stalled


# --------------------------------------------------------------------------
# How busy an executor is
# --------------------------------------------------------------------------

comptime _LOAD_STAMP = 11
comptime _LOAD_BUSY = 1023 << 1
comptime _LOAD_ASLEEP = 1


def measure_load(ex: ExecPtr, every_ns: Int, hook: def(Int, Int) thin -> None, arg: Int):
    """Have `ex` measure how busy it is (`Executor.load`) over windows of `every_ns`,
    and call `hook(arg, busy)` at the end of each, `busy` the window's parts in a
    thousand spent at work. Called on the executor's own thread.

    At work is the larger of two shares of the window. One is the time outside the
    loop's waits (a wait timed from just before it to the turn that follows): a
    worker that never comes to wait is behind, whether or not its thread had a
    processor for all of that time. The other is the processor time its thread
    used, read once a window: a wait is also where the kernel sends what the turn
    queued and takes in what has arrived, and for a server of small requests that
    is most of the work there is, done inside the call that the first share counts
    as waiting. A worker that empties its queue every turn and is kept at that
    without a pause is as busy as one that never empties it."""
    ex[].load_from = ex[]._now
    ex[].cpu_from = thread_cpu_ns()
    ex[].slept = 0
    ex[].sleep_from = 0
    ex[].load_due = ex[]._now + every_ns
    ex[].load_fn = hook
    ex[].load_arg = arg
    ex[].load_every = every_ns


def measure_load_end(ex: ExecPtr):
    """Stop measuring, and calling the hook. What was last published stays, and goes
    stale: `executor_load` then reads the executor as busy, so nothing is sent its way."""
    ex[].load_every = 0
    ex[].load_fn = _no_load
    ex[].load_arg = 0
    ex[].load.store[ordering=Ordering.relaxed](ex[].load.load[ordering=Ordering.relaxed]() & ~_LOAD_ASLEEP)


@no_inline
def _load_sleeps(ex: ExecPtr):
    ex[].sleep_from = ex[].clock.now()
    ex[].load.store[ordering=Ordering.relaxed](ex[].load.load[ordering=Ordering.relaxed]() | _LOAD_ASLEEP)


@no_inline
def _load_woke(ex: ExecPtr):
    if ex[]._now > ex[].sleep_from:
        ex[].slept += ex[]._now - ex[].sleep_from
    ex[].sleep_from = 0
    ex[].load.store[ordering=Ordering.relaxed](ex[].load.load[ordering=Ordering.relaxed]() & ~_LOAD_ASLEEP)


@no_inline
def _load_window(ex: ExecPtr):
    """A window is over: publish it, start the next, tell the hook."""
    var span = ex[]._now - ex[].load_from
    var cpu = thread_cpu_ns()
    var busy = 1000
    if span > 0:
        var awake = (span - min(ex[].slept, span)) * 1000 // span
        var worked = min((cpu - ex[].cpu_from) * 1000 // span, 1000)
        busy = max(awake, worked)
    ex[].cpu_from = cpu
    ex[].load.store[ordering=Ordering.relaxed](((ex[]._now // 1_000_000) << _LOAD_STAMP) | (busy << 1))
    ex[].load_from = ex[]._now
    ex[].slept = 0
    ex[].load_due = ex[]._now + ex[].load_every
    ex[].load_fn(ex[].load_arg, busy)


def executor_load(ex: ExecPtr, now_ns: Int, fresh_ns: Int) -> Int:
    """How busy `ex` is, in parts in a thousand, read from any thread while its memory
    is alive: its last window's figure while that is no older than `fresh_ns` (by
    `now_ns`, the reader's clock: every worker's stays within microseconds of the
    system's); after that 0 if it is asleep, and 1000 if it is not: an executor that
    has not come round to publishing for that long is in the middle of a long turn,
    or is not measured at all."""
    var v = ex[].load.load[ordering=Ordering.relaxed]()
    if now_ns // 1_000_000 - (v >> _LOAD_STAMP) <= fresh_ns // 1_000_000:
        return (v & _LOAD_BUSY) >> 1
    return 0 if (v & _LOAD_ASLEEP) != 0 else 1000


comptime WIND_DOWN_RESUMES = 4096
"""`wind_down`: once every task left at a runtime's end has had its turn, the
resumes those that still haven't returned are given, all together."""


def wind_down(ex: ExecPtr):
    """A runtime ending with tasks unfinished: its run stalled, its poll
    failed, or the host that drove it stopped. Each task is asked to stop, as
    at `request_stop`, and resumed, so that it returns and what it holds is
    destroyed. Nothing is polled and no time passes: a task comes back from
    whatever it waited on with CANCELLED. Every task gets one turn, however
    many there are: one that returns when it is cancelled always gets to.
    Those that gave way instead get `WIND_DOWN_RESUMES` more between them;
    one that still hasn't returned, or that waits where a cancellation
    doesn't reach, is left for `_teardown` to free as it stands. (A task
    that ignores the cancellation and never gives way keeps running, here
    as at a stop: a wait on a cancelled task returns at once.)

    On the thread that ran the executor, where there is one: a worker's
    thread calls this as it ends (`_worker_thread`), since what a task's
    cleanup reaches through the thread's own state isn't there on another.
    It runs once (`wound_down`).

    A free function over a raw pointer, as `run_executor` is, and for its
    reason."""
    if ex[].wound_down:
        return
    ex[].wound_down = True
    if ex[].live == 0:
        return
    var prev = current_executor_addr()
    set_current_executor(Int(ex))
    ex[].stop_handled = True
    # Each task's turn: `cancel_all` has every unfinished one ready (the
    # waiting are woken, the rest were ready already), and one that gives way
    # goes to the back, behind the turns still owed.
    ex[].cancel_all()
    var turns = len(ex[].ready)
    while turns > 0 and not ex[].ready.is_empty():
        _run_one(ex, ex[].ready.pop())
        turns -= 1
    var resumes = 0
    while ex[].live > 0 and resumes < WIND_DOWN_RESUMES:
        ex[].cancel_all()  # wakes the waiting; a task made since is told too
        if ex[].ready.is_empty():
            break
        while not ex[].ready.is_empty() and resumes < WIND_DOWN_RESUMES:
            _run_one(ex, ex[].ready.pop())
            resumes += 1
    if ex[].io.ring > 0:
        ex[].io.uring_settle()
    set_current_executor(prev)


comptime DRIVE_DONE = -2
"""`drive_executor`: every task has completed."""
comptime DRIVE_IDLE = -1
"""`drive_executor`: no timer is pending; only I/O or a wake from another
thread (both make the poller's fd readable) can give it work."""


def drive_executor(ex: ExecPtr) -> Int:
    """Run `ex` on the calling thread without blocking, for a host event
    loop that drives it (the ASGI bridge's inline mode): turns until no
    task is ready, I/O polled without waiting, at most 64 turns so the host
    keeps running. Returns the nanoseconds until its next timer (0: call
    again soon), `DRIVE_IDLE`, or `DRIVE_DONE`. Between calls the host waits
    for the poller's fd (`ex[].io.poller.fd`) to become readable, or for the
    delay to pass."""
    var prev = current_executor_addr()
    set_current_executor(Int(ex))
    var woken = List[WaitToken](capacity=64)
    var turns = 0
    if ex[].io.ring == 0:
        ex[].io.main_wait = False  # the host waits on the poller's fd
    while ex[].live > 0 and turns < 64:
        turns += 1
        if not ex[].stop_handled and ex[].stop_flag.load[ordering=Ordering.acquire]() != 0:
            ex[].stop_handled = True
            ex[].cancel_all()
        if ex[].remote_count.load[ordering=Ordering.acquire]() != 0:
            _take_remote(ex)
        var drains = ex[].drain_flag.load[ordering=Ordering.acquire]()
        if drains != ex[].drain_seen:
            ex[].drain_seen = drains
            for tok in ex[].drain_waiters:
                _ = ex[].wake(tok, WAKE_NOTIFY)
            ex[].drain_waiters.clear()
        ex[].refresh_clock()
        ex[]._fire_timers()
        if ex[].tick_due != 0 and ex[]._now >= ex[].tick_due:
            ex[].tick_fn(Int(ex))
        var n = 0
        while not ex[].ready.is_empty() and n < RUN_BATCH and ex[].io.turn_bytes < TURN_SEND_MAX:
            _fetch_ahead(ex)
            _run_one(ex, ex[].ready.pop())
            n += 1
            if ex[].tick_every != 0 and n % ex[].tick_every == 0:
                ex[].refresh_clock()
                if ex[]._now >= ex[].tick_due:
                    ex[].tick_fn(Int(ex))
        if ex[].live == 0:
            break
        _ = _poll_io(ex, 0, woken)
        if ex[].ready.is_empty():
            break
    var result: Int
    if ex[].live == 0:
        result = DRIVE_DONE
    elif not ex[].ready.is_empty():
        result = 0
    else:
        var due = -1
        if not ex[].timers.is_empty():
            due = max(0, ex[].timers.next_deadline() - ex[].clock.now())
        due = ex[].io.poll_timeout(due)
        result = due if due >= 0 else DRIVE_IDLE
    set_current_executor(prev)
    return result


@no_inline
def _run_pre_poll(ex: ExecPtr):
    """Each hook once (one a hook adds runs in this round too)."""
    var i = 0
    while i < len(ex[].pre_poll):
        var hook = ex[].pre_poll[i]
        hook(ex[].pre_poll_args[2 * i], ex[].pre_poll_args[2 * i + 1])
        i += 1
    ex[].pre_poll.clear()
    ex[].pre_poll_args.clear()


@always_inline
def wake_io(ex: ExecPtr, tok: WaitToken):
    """A token the I/O driver collected: a wait to wake, a guard's task to
    cancel (`guard_on_hangup`), or a guard whose owner is to say what came
    (`guard_with_check`)."""
    if tok.seq == GUARD_SEQ:
        ex[].cancel(tok.rec, tok.gen)
    elif tok.seq == GUARD_ASK_SEQ:
        var left = guard_ask(tok.rec, tok.gen)
        if left.rec != 0:
            ex[].cancel(left.rec, left.gen)
    else:
        _ = ex[].wake(tok, WAKE_NOTIFY)


def _poll_io(ex: ExecPtr, timeout_ns: Int, mut woken: List[WaitToken], due: Int = -1) -> Bool:
    """Wait for I/O (or just the timeout) and wake tasks whose fd is ready,
    once the `before_poll` hooks have run. False when the poll itself failed
    (errno recorded in `io_error`). `due`: when `timeout_ns` runs out, on the
    executor's clock, if the caller has it (`uring_wait`)."""
    if len(ex[].pre_poll) > 0:
        _run_pre_poll(ex)
    var timeout = ex[].io.poll_timeout(timeout_ns)
    if ex[].io.ring_waits():
        # (A lingering send due sooner has its own, shorter timeout.)
        return _poll_ring(ex, timeout, woken, due if timeout == timeout_ns else -1)
    if ex[].io.ring > 0:
        # io_uring: completions reaped and everything queued submitted in one
        # call; a completion that woke a task means the poll mustn't block.
        woken.clear()
        if ex[].io.uring_before_poll(woken):
            timeout = 0
            for tok in woken:
                wake_io(ex, tok)
    var n = ex[].io.poller.wait(timeout)
    if n < 0:
        ex[].io_error = ex[].io.poller.last_error()
        return False
    if n == 0:
        return True
    woken.clear()
    dispatch_events(Int(Pointer(to=ex[].io)), n, woken)
    if ex[].share != 0 and len(woken) > 0 and core_share_sharing(ex[].share):
        _share_woke(ex, len(woken))
    for tok in woken:
        wake_io(ex, tok)
    return True


@no_inline
def _share_woke(ex: ExecPtr, tasks: Int):
    """While the workers share cores (`share.mojo`), a wait of this one's woke
    `tasks`. They're counted from the start of the turn that first met some, for
    a millisecond at most: a crowd in that time (`crowded`) and the group spreads."""
    var now = ex[].clock.now()
    if ex[].crowd_since == 0:
        ex[].crowd_since = ex[]._now
        ex[].crowd_tasks = 0
    ex[].crowd_tasks += tasks
    var took = now - ex[].crowd_since
    if crowded(ex[].crowd_tasks, took):
        ex[].crowd_since = 0
        core_share_spread(ex[].share, now)
    elif took >= CROWD_WINDOW_NS:
        ex[].crowd_since = 0


def _poll_ring(ex: ExecPtr, timeout_ns: Int, mut woken: List[WaitToken], due: Int = -1) -> Bool:
    """`_poll_io` when the loop waits in the worker's io_uring ring
    (DEFER_TASKRUN): what's queued is submitted and what has completed
    applied; with nothing woken and time to wait, it sleeps in the ring,
    whose multishot poll of the epoll fd wakes it for everything else too;
    epoll itself is read only when that poll has fired."""
    woken.clear()
    var busy = ex[].io.uring_before_poll(woken, timeout_ns != 0 and not ex[].io.epoll_ready)
    # Not when the epoll poll already fired (reaped just now): its events
    # are waiting, and nothing would wake the sleep for them.
    if not busy and timeout_ns != 0 and not ex[].io.epoll_ready:
        ex[].io.uring_wait(timeout_ns, woken, due, ex[]._now)
    if ex[].share != 0 and len(woken) > 0 and core_share_sharing(ex[].share):
        _share_woke(ex, len(woken))
    for tok in woken:
        wake_io(ex, tok)
    if not ex[].io.epoll_ready:
        return True
    ex[].io.epoll_ready = False
    var n = ex[].io.poller.wait(0)
    if n < 0:
        ex[].io_error = ex[].io.poller.last_error()
        return False
    if n == 0:
        return True
    if n >= ex[].io.poller.capacity():
        ex[].io.epoll_ready = True  # maybe more than one wait's worth
    woken.clear()
    dispatch_events(Int(Pointer(to=ex[].io)), n, woken)
    for tok in woken:
        wake_io(ex, tok)
    return True


comptime HINT_LINES = 11
"""Cache lines fetched from a task's hint: what a request touches of a connection's
record, which is laid out with those first."""
comptime _FETCH_RECORD = 8
comptime _FETCH_STATE = 4
"""How far back in the ready queue `_fetch_ahead` looks: a task's record that many
tasks before it runs, and what the record points to this many before."""


@always_inline
def _fetch_ahead(ex: ExecPtr):
    """Ask for the memory of tasks about to run, before the one in front does.

    With thousands of connections a worker comes back to each cold: its task's record,
    its frame and the connection's own record have left the cache since its last turn,
    and read one after another each waits out a miss (98 a request on the async
    profile, a third of the time in our code). The queue says which tasks are next, so
    their lines are requested early and arrive together while other tasks run. The
    record first, because the frame and the hint are found in it."""
    var far = ex[].ready.peek_at(_FETCH_RECORD)
    if far != 0:
        fetch_line(far)
    var near = ex[].ready.peek_at(_FETCH_STATE)
    if near != 0:
        var r = rec_at(near)
        var frame = r[].cont
        if frame != 0:
            fetch_line(frame)
            fetch_line(frame + 64)
        var hint = r[].hint
        if hint != 0:
            comptime for k in range(HINT_LINES):
                fetch_line(hint + 64 * k)


def task_hint(t: RawTask, addr: Int):
    """Name what the task works on (`TaskRecord.hint`): fetched ahead of its turns."""
    if t.rec != 0 and rec_at(t.rec)[].gen == t.gen:
        rec_at(t.rec)[].hint = addr


@always_inline
def _run_one(ex: ExecPtr, addr: Int):
    var r = rec_at(addr)
    if r[].state != TASK_READY:
        return
    r[].state = TASK_RUNNING
    ex[].current = addr
    ex[].budget = COOP_BUDGET
    resume_frame(r[].cont)
    ex[].current = 0
    ex[].resumes += 1
    if r[].state == TASK_DONE:
        ex[]._finish(addr)
    elif r[].state == TASK_RUNNING:
        abort(
            "mojo_http: task suspended without going through a runtime"
            " awaitable (foreign __await?)"
        )


def request_stop(ex: ExecPtr):
    """Ask an executor to cancel all its tasks and return from `run`.

    Safe to call from any thread while the executor's memory is alive: it only
    sets an atomic flag and interrupts the executor's poll. Tasks observe the
    cancellation at their next wait (ERR_CANCELLED / Status.CANCELLED) and must
    return; a task that ignores it keeps the executor running."""
    _ = ex[].stop_flag.fetch_add[ordering=Ordering.release](1)
    ex[].io.poller.wake()


@always_inline
def _lock(mut a: Atomic[Int]):
    while True:
        var expected = 0
        if a.compare_exchange[success_ordering=Ordering.acquire, failure_ordering=Ordering.relaxed](expected, 1):
            return


@always_inline
def _unlock(mut a: Atomic[Int]):
    a.store[ordering=Ordering.release](0)


def remote_wake(ex: ExecPtr, token: WaitToken):
    """Wake the task waiting for `token`, from any thread, while the
    executor's memory is alive. The executor applies it on its own thread
    at its next tick (where a stale token is ignored, as for any wake), and
    is interrupted only when its inbox goes from empty to non-empty."""
    _lock(ex[].remote_lock)
    ex[].remote.append(token)
    var before = ex[].remote_count.load[ordering=Ordering.relaxed]()
    ex[].remote_count.store[ordering=Ordering.release](before + 1)
    _unlock(ex[].remote_lock)
    if before == 0:
        ex[].io.poller.wake()


@no_inline
def _take_remote(ex: ExecPtr):
    """Apply the wakes other threads posted (see `remote_wake`)."""
    var taken = List[WaitToken]()
    _lock(ex[].remote_lock)
    swap(taken, ex[].remote)
    ex[].remote_count.store[ordering=Ordering.relaxed](0)
    _unlock(ex[].remote_lock)
    for tok in taken:
        _ = ex[].wake(tok, WAKE_NOTIFY)


def request_drain(ex: ExecPtr):
    """Ask an executor's tasks to stop gracefully: those waiting in
    `wait_drain` (and any that call it later) return OK, and each later
    call wakes the tasks waiting in `drain_waiters` again. Safe from any
    thread while the executor's memory is alive; `request_stop` still
    cancels everything."""
    _ = ex[].drain_flag.fetch_add[ordering=Ordering.release](1)
    ex[].io.poller.wake()


@always_inline
def _cont_slot(rec_addr: Int) -> Pointer[Int, MutUntrackedOrigin]:
    return Pointer(to=rec_at(rec_addr)[].cont).unsafe_origin_cast[
        MutUntrackedOrigin
    ]()


# --------------------------------------------------------------------------
# Join handles
# --------------------------------------------------------------------------


def _detach(rec_addr: Int, gen: Int):
    var r = rec_at(rec_addr)
    if r[].gen != gen:
        return
    if r[].state == TASK_DONE:
        r[].drop_fn(rec_addr)
        exec_at(r[].executor)[]._release_record(rec_addr)
    else:
        r[].detached = True


@always_inline
def _await_done(rec_addr: Int, gen: Int):
    """Suspend the current task until the task `rec_addr` has completed.

    Joining ignores the joiner's own cancellation: the target's result must be
    collected. A pending cancel is observed at the joiner's next wait.
    """
    var target = rec_at(rec_addr)
    while target[].state != TASK_DONE:
        var ex = exec_at(target[].executor)
        var tok = ex[].begin_wait()
        target[].joiner = tok.rec
        target[].joiner_gen = tok.gen
        target[].joiner_seq = tok.seq
        suspend_into(_cont_slot(tok.rec))


@always_inline
def _await_done_linked(rec_addr: Int, gen: Int):
    """As `_await_done`, but a cancellation of the joining task is passed on
    to the target, once: the target is the joiner's own work, run as a task
    of its own (the API layer's async handlers), so it stops at its next wait
    when the joiner would have. The joiner still waits for it to finish."""
    var target = rec_at(rec_addr)
    var passed = False
    while target[].state != TASK_DONE:
        var ex = exec_at(target[].executor)
        if not passed and rec_at(ex[].current)[].cancel_requested:
            ex[].cancel(rec_addr, gen)
            passed = True
        var tok = ex[].begin_wait()
        target[].joiner = tok.rec
        target[].joiner_gen = tok.gen
        target[].joiner_seq = tok.seq
        suspend_into(_cont_slot(tok.rec))


struct JoinHandle[T: Deinitable](Movable):
    """Owning handle to a spawned task's result. Dropping it detaches."""

    var rec: Int
    var gen: Int

    def __init__(out self, rec: Int, gen: Int):
        self.rec = rec
        self.gen = gen

    def __deinit__(deinit self):
        _detach(self.rec, self.gen)

    def join(deinit self) -> Join[Self.T]:
        """Awaitable for the task's result: `var v = __await h^.join()`."""
        return Join[Self.T](self.rec, self.gen)

    def join_linked(deinit self) -> LinkedJoin[Self.T]:
        """As `join`, and a cancellation of the joining task cancels this
        one too (once): the API layer's dependency cleanups."""
        return LinkedJoin[Self.T](self.rec, self.gen)

    def detach(deinit self):
        _detach(self.rec, self.gen)

    def cancel(self):
        """Request cooperative cancellation (observed at the task's next wait).
        """
        var r = rec_at(self.rec)
        if r[].gen == self.gen:
            exec_at(r[].executor)[].cancel(self.rec, self.gen)

    def is_finished(self) -> Bool:
        var r = rec_at(self.rec)
        return r[].gen == self.gen and r[].state == TASK_DONE

    def into_raw(deinit self) -> RawTask:
        """Give up the handle without detaching, for runtime-internal code
        that joins from a synchronous step function (`raw_join_step`). The
        caller must eventually `raw_release[T]` the finished task."""
        return RawTask(self.rec, self.gen)

    def _take(deinit self) -> Self.T where conforms_to(Self.T, Movable):
        """Take the result of a finished task. Only valid while its runtime is
        alive; use `Runtime.block_on` from outside tasks."""
        var r = rec_at(self.rec)
        if r[].state != TASK_DONE:
            abort("mojo_http: result taken from an unfinished task")
        var v = Pointer[Self.T, MutUntrackedOrigin](
            unsafe_from_address=r[].cell
        ).unsafe_take_pointee()
        _free_cells[Self.T](self.rec)
        exec_at(r[].executor)[]._release_record(self.rec)
        return v^


@fieldwise_init
struct RawTask(TrivialRegisterPassable):
    """A task identity (record address + generation) held without a handle.
    """

    var rec: Int
    var gen: Int


@no_inline
def raw_join_step(t: RawTask) -> Bool:
    """True if the task has finished. Otherwise registers the *running* task
    as its joiner and returns False: the caller returns IO_PENDING and
    retries after resuming. The joiner's own cancellation is ignored (the
    target's result must still be collected)."""
    var target = rec_at(t.rec)
    if target[].gen != t.gen or target[].state == TASK_DONE:
        return True
    var ex = exec_at(target[].executor)
    var tok = ex[].begin_wait()
    target[].joiner = tok.rec
    target[].joiner_gen = tok.gen
    target[].joiner_seq = tok.seq
    return False


@no_inline
def raw_done(t: RawTask) -> Bool:
    """Whether the task has finished (without registering a joiner)."""
    var target = rec_at(t.rec)
    return target[].gen != t.gen or target[].state == TASK_DONE


@no_inline
def raw_set_joiner(t: RawTask, tok: WaitToken):
    """Make `tok` (a wait the caller has begun) the unfinished task's
    joiner: its completion ends that wait with WAKE_NOTIFY. Lets one wait
    cover several tasks and other events (each waker checks that the token
    is still current)."""
    var target = rec_at(t.rec)
    if target[].gen != t.gen or target[].state == TASK_DONE:
        return
    target[].joiner = tok.rec
    target[].joiner_gen = tok.gen
    target[].joiner_seq = tok.seq


@no_inline
def raw_release[T: AnyType](t: RawTask):
    """Drop a finished task's result and recycle its record."""
    var r = rec_at(t.rec)
    if r[].gen != t.gen:
        return
    r[].drop_fn(t.rec)
    exec_at(r[].executor)[]._release_record(t.rec)


@no_inline
def raw_cancel(t: RawTask):
    var r = rec_at(t.rec)
    if r[].gen == t.gen:
        exec_at(r[].executor)[].cancel(t.rec, t.gen)


def raw_cancel_first(t: RawTask):
    """`raw_cancel`, the task's turn put ahead of everything already waiting to run."""
    var r = rec_at(t.rec)
    if r[].gen == t.gen:
        exec_at(r[].executor)[].cancel(t.rec, t.gen, True)


struct LinkedJoin[T: Deinitable]:
    var rec: Int
    var gen: Int

    def __init__(out self, rec: Int, gen: Int):
        self.rec = rec
        self.gen = gen

    @always_inline
    def __await__(self) -> Self.T where conforms_to(Self.T, Movable):
        _await_done_linked(self.rec, self.gen)
        var r = rec_at(self.rec)
        var v = Pointer[Self.T, MutUntrackedOrigin](
            unsafe_from_address=r[].cell
        ).unsafe_take_pointee()
        _free_cells[Self.T](self.rec)
        exec_at(r[].executor)[]._release_record(self.rec)
        return v^


struct Join[T: Deinitable]:
    var rec: Int
    var gen: Int

    def __init__(out self, rec: Int, gen: Int):
        self.rec = rec
        self.gen = gen

    @always_inline
    def __await__(self) -> Self.T where conforms_to(Self.T, Movable):
        _await_done(self.rec, self.gen)
        var r = rec_at(self.rec)
        var v = Pointer[Self.T, MutUntrackedOrigin](
            unsafe_from_address=r[].cell
        ).unsafe_take_pointee()
        _free_cells[Self.T](self.rec)
        exec_at(r[].executor)[]._release_record(self.rec)
        return v^


struct RaisingJoinHandle[T: AnyType](Movable):
    """Handle to a raising task. Joining raises the task's error, if any."""

    var rec: Int
    var gen: Int

    def __init__(out self, rec: Int, gen: Int):
        self.rec = rec
        self.gen = gen

    def __deinit__(deinit self):
        _detach(self.rec, self.gen)

    def join(deinit self) -> RaisingJoin[Self.T]:
        return RaisingJoin[Self.T](self.rec, self.gen)

    def join_linked(deinit self) -> RaisingLinkedJoin[Self.T]:
        """As `join`, and a cancellation of the joining task cancels this
        one too (once), so the work it does on the joiner's behalf stops."""
        return RaisingLinkedJoin[Self.T](self.rec, self.gen)

    def detach(deinit self):
        _detach(self.rec, self.gen)

    def cancel(self):
        var r = rec_at(self.rec)
        if r[].gen == self.gen:
            exec_at(r[].executor)[].cancel(self.rec, self.gen)

    def is_finished(self) -> Bool:
        var r = rec_at(self.rec)
        return r[].gen == self.gen and r[].state == TASK_DONE

    def _take(deinit self) raises -> Self.T where conforms_to(Self.T, Movable):
        var r = rec_at(self.rec)
        if r[].state != TASK_DONE:
            abort("mojo_http: result taken from an unfinished task")
        return _take_raising_result[Self.T](self.rec)


def _take_raising_result[T: AnyType](
    rec_addr: Int,
) raises -> T where conforms_to(T, Movable):
    var r = rec_at(rec_addr)
    var ex = exec_at(r[].executor)
    if r[].failed:
        var e = Pointer[Error, MutUntrackedOrigin](
            unsafe_from_address=r[].err_cell
        ).unsafe_take_pointee()
        _free_cells[T](rec_addr)
        ex[]._release_record(rec_addr)
        raise e^
    var v = Pointer[T, MutUntrackedOrigin](
        unsafe_from_address=r[].cell
    ).unsafe_take_pointee()
    _free_cells[T](rec_addr)
    ex[]._release_record(rec_addr)
    return v^


struct RaisingJoin[T: AnyType]:
    var rec: Int
    var gen: Int

    def __init__(out self, rec: Int, gen: Int):
        self.rec = rec
        self.gen = gen

    @always_inline
    def __await__(self) raises -> Self.T where conforms_to(Self.T, Movable):
        _await_done(self.rec, self.gen)
        return _take_raising_result[Self.T](self.rec)


struct RaisingLinkedJoin[T: AnyType]:
    var rec: Int
    var gen: Int

    def __init__(out self, rec: Int, gen: Int):
        self.rec = rec
        self.gen = gen

    @always_inline
    def __await__(self) raises -> Self.T where conforms_to(Self.T, Movable):
        _await_done_linked(self.rec, self.gen)
        return _take_raising_result[Self.T](self.rec)


# --------------------------------------------------------------------------
# Runtime: owns a heap-pinned executor
# --------------------------------------------------------------------------


struct Runtime(Movable):
    """Owns one executor at a stable address (tasks hold raw pointers to it).

    Mojo destroys values after their last use, and join handles hold raw
    addresses that do not keep the runtime alive. So results are collected
    through the runtime itself (`block_on`), never by using a handle after
    the runtime's last use.
    """

    var _ex: ThinAllocation[Executor]

    def __init__(out self, manual_clock: Bool = False):
        var a = alloc(Layout[Executor].single())
        a.unsafe_ptr().unsafe_write(Executor(manual_clock))
        self._ex = a^.into_thin()

    def __deinit__(deinit self):
        var p = self._ex.unsafe_ptr()
        wind_down(exec_at(Int(p)))
        p[]._teardown()
        p.unsafe_deinit_pointee()
        dealloc(self._ex^.unsafe_with_layout(Layout[Executor].single()))

    @always_inline
    def executor(self) -> ExecPtr:
        return exec_at(Int(self._ex.unsafe_ptr()))

    def spawn(
        mut self,
        var coro: Coroutine[_, NoOrigins],
        out handle: JoinHandle[coro.T],
    ):
        handle = self.executor()[].spawn(coro^)

    def spawn_raising(
        mut self,
        var coro: RaisingCoroutine[_, NoOrigins],
        out handle: RaisingJoinHandle[coro.T],
    ):
        handle = self.executor()[].spawn_raising(coro^)

    def run(mut self) -> Bool:
        """Run all tasks to completion. False if the executor stalled."""
        return run_executor(self.executor())

    def block_on(
        mut self, var coro: Coroutine[...]
    ) -> coro.T where conforms_to(coro.T, Movable):
        """Spawn `coro`, run every task to completion, return its result.
        Aborts if the executor stalls before `coro` finishes."""
        var h = self.executor()[]._spawn_any(coro^)
        _ = run_executor(self.executor())
        if not h.is_finished():
            _stalled_abort(self.executor())
        return h^._take()

    def block_on_raising(
        mut self, var coro: RaisingCoroutine[...]
    ) raises -> coro.T where conforms_to(coro.T, Movable):
        """Like `block_on` for `__async def ... raises`; re-raises its error."""
        var h = self.executor()[]._spawn_raising_any(coro^)
        _ = run_executor(self.executor())
        if not h.is_finished():
            _stalled_abort(self.executor())
        return h^._take()


@no_inline
def _stalled_abort(ex: ExecPtr):
    if ex[].io_error != 0:
        abort(
            String(
                "mojo_http: block_on: I/O polling failed (errno ",
                ex[].io_error,
                ") before the task finished",
            )
        )
    abort("mojo_http: block_on: executor stalled before the task finished")


# --------------------------------------------------------------------------
# Spawning from inside a task
# --------------------------------------------------------------------------


def spawn(
    var coro: Coroutine[_, NoOrigins], out handle: JoinHandle[coro.T]
):
    """Spawn onto the executor running on this thread.

    `coro` must borrow nothing (see `Executor.spawn`); a borrowed argument is
    a compile error here instead of a dangling reference later.
    """
    handle = current_executor()[].spawn(coro^)


def spawn_raising(
    var coro: RaisingCoroutine[_, NoOrigins],
    out handle: RaisingJoinHandle[coro.T],
):
    handle = current_executor()[].spawn_raising(coro^)
