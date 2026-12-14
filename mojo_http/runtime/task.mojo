"""Task records, wait tokens and status codes.

A *coroutine* is the compiler's resumable frame. A *task* is the runtime's
record for one root coroutine: scheduling state, continuation, result storage,
cancellation and join bookkeeping. Records are pooled by their executor and
only freed when the executor is torn down, so a record address plus its
generation is always safe to check for staleness.
"""

from std.sys.intrinsics import PrefetchOptions, prefetch


@always_inline
def fetch_line(addr: Int):
    """Ask for the cache line at `addr`, to be read soon. Nothing waits for it, and an
    address that is nothing's any more does no harm."""
    prefetch[PrefetchOptions().for_read().high_locality().to_data_cache()](
        Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)
    )


# Task states.
comptime TASK_FREE = 0
comptime TASK_READY = 1
comptime TASK_RUNNING = 2
comptime TASK_WAITING = 3
comptime TASK_DONE = 4

# Why a waiting task was woken (stored in `TaskRecord.wake_reason`).
comptime WAKE_NONE = 0
comptime WAKE_NOTIFY = 1  # a source it waited on signalled; re-check it
comptime WAKE_TIMER = 2  # its deadline passed
comptime WAKE_CANCEL = 3  # cancellation was requested


def _noop_drop(rec: Int):
    pass


struct TaskRecord(Movable):
    var gen: Int
    """Bumped whenever the record is recycled; stale references compare it."""
    var state: Int
    var root: Int
    """Root frame address (0 once destroyed)."""
    var cont: Int
    """Frame to resume next: the innermost frame at the last suspension."""
    var hint: Int
    """What the task works on (a connection's record), or 0: `HINT_LINES` cache lines
    from here are asked for with the task's frame a few tasks before it runs
    (`executor._fetch_ahead`)."""
    var wait_seq: Int
    """Bumped at every wait; wakers must present the current value."""
    var wake_reason: Int
    var timer_wseq: Int
    """`wait_seq` of the wait that last armed a timer, or -1."""
    var timer_due: Int
    """When that wait's timer is due."""
    var timer_at: Int
    """The deadline of this task's entry in the executor's timer queue, or -1:
    one entry serves every wait whose timer is due no earlier
    (`Executor.arm_timer`)."""
    var cancel_requested: Bool
    var raising: Bool
    var failed: Bool
    """Completed by raising (raising tasks only)."""
    var detached: Bool
    """No join handle: the executor drops the result on completion."""
    var urgent: Bool
    """It was cancelled to run first (`Executor.cancel` with `first`): what it holds is
    wanted back now, and what it cancels in its turn (a connection's handler) is
    cancelled the same way."""
    var joiner: Int
    """Record of the task waiting in `join`, or 0."""
    var joiner_gen: Int
    var joiner_seq: Int
    var cell: Int
    """Result storage (uninitialized until completion)."""
    var err_cell: Int
    """Error storage for raising tasks, or 0."""
    var drop_fn: def(Int) thin -> None
    """Destroys whatever result/error is live in the cells and frees them."""
    var executor: Int
    var next_free: Int
    var id: Int
    var inline_cell: Array[Int, 4]
    """Result storage for results up to 32 bytes / 8-byte alignment, so most
    spawns need no separate allocation. Records never move, so its address
    is stable."""

    def __init__(out self):
        self.gen = 1
        self.state = TASK_FREE
        self.root = 0
        self.cont = 0
        self.hint = 0
        self.wait_seq = 0
        self.wake_reason = WAKE_NONE
        self.timer_wseq = -1
        self.timer_due = -1
        self.timer_at = -1
        self.cancel_requested = False
        self.urgent = False
        self.raising = False
        self.failed = False
        self.detached = False
        self.joiner = 0
        self.joiner_gen = 0
        self.joiner_seq = 0
        self.cell = 0
        self.err_cell = 0
        self.drop_fn = _noop_drop
        self.executor = 0
        self.next_free = 0
        self.id = 0
        self.inline_cell = Array[Int, 4](fill=0)


comptime RecPtr = Pointer[TaskRecord, MutUntrackedOrigin]


@always_inline
def rec_at(addr: Int) -> RecPtr:
    return RecPtr(unsafe_from_address=addr)


@always_inline
def inline_cell_addr(rec_addr: Int) -> Int:
    return Int(rec_at(rec_addr)[].inline_cell.unsafe_ptr())


@fieldwise_init
struct WaitToken(TrivialRegisterPassable):
    """Identifies one particular wait of one task incarnation."""

    var rec: Int
    var gen: Int
    var seq: Int

    @always_inline
    def is_current(self) -> Bool:
        """True if the task is still waiting in exactly this wait."""
        var r = rec_at(self.rec)
        return (
            r[].gen == self.gen
            and r[].wait_seq == self.seq
            and r[].state == TASK_WAITING
        )


@fieldwise_init
struct Status(Equatable, TrivialRegisterPassable, Writable):
    """Outcome of a runtime wait. Awaitables return this instead of raising,
    because awaited raising helpers do not compile on Mojo 1.1.0 or 1.2.0."""

    var code: Int

    comptime OK = Status(0)
    comptime CANCELLED = Status(1)
    comptime TIMED_OUT = Status(2)
    comptime CLOSED = Status(3)

    @always_inline
    def ok(self) -> Bool:
        return self.code == 0

    def check(self) raises:
        """Raise unless OK (for use in raising root tasks)."""
        if self.code != 0:
            raise Error(self)

    def write_to(self, mut writer: Some[Writer]):
        if self.code == 0:
            writer.write("ok")
        elif self.code == 1:
            writer.write("cancelled")
        elif self.code == 2:
            writer.write("timed out")
        elif self.code == 3:
            writer.write("closed")
        else:
            writer.write("status(", self.code, ")")
