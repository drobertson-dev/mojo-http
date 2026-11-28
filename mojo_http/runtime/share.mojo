"""Pinned workers share a core or two while their process is nearly idle.

A worker per CPU, each kept on its own, is the arrangement for load: nothing
moves, and every worker has its caches to itself. With next to no load it is the
dearest one. Each request then wakes a different sleeping core, which runs the
kernel's way out of idle and the request's whole path on caches that have gone
cold since that core's last request. HttpArena's latency-10k is that case
(10,000 requests a second over 1,024 connections, 16 workers): on the bench box
sixteen workers each on its own CPU spent 18.0 us of CPU a request, with a mean
latency of 72 us and a p99.9 of 2 ms and more; the same sixteen let onto two
CPUs only, 15.1 us, 58 us and 0.1 ms (on one CPU 15.7 us, and a p99 of 85 us
for 77: two leave a waking worker somewhere to go when the other is busy).

So while the process uses under two fifths of one CPU its workers may all run
on the first two of their CPUs and nowhere else (thread affinity: the
connections, rings and tasks stay with their workers; the kernel picks between
the two), and the moment there is more to do than that each goes back to its
own. Two things say so. A worker whose waits wake a crowd of tasks, eight or
more within a millisecond at over four a millisecond, or 32 at once, has met a
burst or is being kept from a core: it spreads the group at once, a system
call a worker. (Eight after a long wait is neither: on the bench box a core is
held up for 30 ms every so often, under any server, and the worker on it comes
back to 18 requests.) And a look at the process's CPU time every so often
spreads it when over two thirds of a CPU is in use. Going back to sharing
takes half a second of quiet, the last tenth of it with the workers awake to
see it (a look that ends a long silence can't tell a trickle from the first of
a flood), and longer each time the sharing doesn't last.

Linux only; a group whose workers aren't pinned has no `CoreShare`.
"""

from std.atomic import Atomic, Ordering
from std.ffi import c_int, external_call
from std.memory import alloc, dealloc, Layout, ThinAllocation

from mojo_http.platform.clock import process_cpu_ns
from mojo_http.platform.thread import move_thread, thread_id

comptime _CROWD = 8
"""The fewest tasks a worker's waits wake that may say it must have a core of its
own back (`crowded`)..."""
comptime _CROWD_NS = 250_000
"""...if they came no further apart than this, on average..."""
comptime _CROWD_SURE = 32
"""...or are this many, however long it took."""
comptime CROWD_WINDOW_NS = 1_000_000
"""How long a worker goes on counting them before it starts again."""
comptime _SHARED_CPUS = 2
"""CPUs the workers share (one, in a group of fewer than four)."""
comptime _SHARE_BELOW = 400
"""Thousandths of a CPU: the group shares a core while the process uses less."""
comptime _SPREAD_ABOVE = 700
"""And spreads when, sharing, it uses more."""
comptime _QUIET_NS = 500_000_000
"""How long under `_SHARE_BELOW` before the workers share..."""
comptime _FRESH_NS = 300_000_000
"""...as a look says that covers no more than this: one after a longer silence
only dates the quiet."""
comptime _EVERY_NS = 100_000_000
"""Between looks while spread..."""
comptime _SHARED_EVERY_NS = 10_000_000
"""...and while sharing, where being late costs more."""
comptime _HOLD_NS = 1_000_000_000
"""After a sharing that lasted under `_SOON_NS`, how long before the next (on top
of the quiet it takes anyway); doubled each time, up to `_HOLD_MAX_NS`."""
comptime _HOLD_MAX_NS = 64_000_000_000
comptime _SOON_NS = 10_000_000_000

comptime SHARE_KEEP = 0
comptime SHARE_SHARE = 1
comptime SHARE_SPREAD = 2


struct CoreShare(Movable):
    var cpus: List[Int]
    """Each worker's own CPU; the first `shared_cpus` are the ones they share."""
    var shared_cpus: Int
    var tids: List[Int]
    """Each worker's thread, once it has joined and until it leaves (else 0)."""
    var shared: Atomic[Int]
    """1 while the workers share a core."""
    var next_look: Atomic[Int]
    """When the process's CPU time is next compared (a worker's own clock)."""
    var lock: Atomic[Int]
    """Held by the worker that looks, or moves the threads. The rest is under it."""
    var wall_at: Int
    var cpu_at: Int
    """The last look: when, and the CPU time then."""
    var quiet_since: Int
    """Since when every look has found the process quiet, or 0."""
    var hold_until: Int
    var hold_ns: Int
    var shared_at: Int
    var switches: Int
    """Times the group has gone from one arrangement to the other."""

    def __init__(out self, cpus: List[Int]):
        self.tids = List[Int](length=len(cpus), fill=0)
        self.cpus = cpus.copy()
        self.shared_cpus = _SHARED_CPUS if len(cpus) >= 2 * _SHARED_CPUS else 1
        self.shared = Atomic[Int](0)
        self.next_look = Atomic[Int](0)
        self.lock = Atomic[Int](0)
        self.wall_at = 0
        self.cpu_at = 0
        self.quiet_since = 0
        self.hold_until = 0
        self.hold_ns = 0
        self.shared_at = 0
        self.switches = 0

    def judge(mut self, now: Int, cpu: Int) -> Int:
        """A look: the process had used `cpu` nanoseconds of CPU at `now`. What
        the group should do, SHARE_*; `settle` then records that it did."""
        var dt = now - self.wall_at
        if self.wall_at == 0 or dt <= 0:
            self.wall_at = now
            self.cpu_at = cpu
            return SHARE_KEEP
        var load = (cpu - self.cpu_at) * 1000 // dt
        var since = self.wall_at
        self.wall_at = now
        self.cpu_at = cpu
        if self.shared.load[ordering=Ordering.RELAXED]() != 0:
            return SHARE_SPREAD if load > _SPREAD_ABOVE else SHARE_KEEP
        if load >= _SHARE_BELOW:
            self.quiet_since = 0
            return SHARE_KEEP
        if self.quiet_since == 0:
            self.quiet_since = since
        if now - self.quiet_since < _QUIET_NS or dt > _FRESH_NS or now < self.hold_until:
            return SHARE_KEEP
        return SHARE_SHARE

    def settle(mut self, share: Bool, now: Int):
        """The group now shares a core (`share`), or has spread."""
        self.switches += 1
        self.quiet_since = 0
        if share:
            self.shared_at = now
        elif now - self.shared_at >= _SOON_NS:
            self.hold_ns = 0  # it had settled: what ended it may be a moment's
            self.hold_until = now
        else:
            self.hold_ns = min(max(2 * self.hold_ns, _HOLD_NS), _HOLD_MAX_NS)
            self.hold_until = now + self.hold_ns
        self.shared.store[ordering=Ordering.RELEASE](1 if share else 0)

    def place(self, tid: Int, worker: Int, share: Bool):
        """Keep the thread `tid` (0: the caller), which is `worker`, where the
        group's workers now run: the shared CPUs, or its own."""
        if share:
            _ = move_thread(tid, self.cpus, 0, self.shared_cpus)
        else:
            _ = move_thread(tid, self.cpus, worker)

    def _move(mut self, share: Bool, now: Int):
        for k in range(len(self.tids)):
            if self.tids[k] != 0:
                self.place(self.tids[k], k, share)
        self.settle(share, now)

    @always_inline
    def _try_lock(mut self) -> Bool:
        var free = 0
        return self.lock.compare_exchange[success_ordering=Ordering.ACQUIRE, failure_ordering=Ordering.RELAXED](free, 1)

    @always_inline
    def _unlock(mut self):
        self.lock.store[ordering=Ordering.RELEASE](0)

    def _lock(mut self):
        """For a worker joining or leaving: the holder may be on this very core,
        so the wait gives the core up."""
        while not self._try_lock():
            _ = external_call["sched_yield", c_int]()


comptime SharePtr = Pointer[CoreShare, MutUntrackedOrigin]


def core_share_new(cpus: List[Int]) -> Int:
    """A `CoreShare` for workers pinned to `cpus`, one each: its address."""
    var a = alloc(Layout[CoreShare].single())
    a.unsafe_ptr().unsafe_write(CoreShare(cpus))
    return Int(a^.unsafe_leak())


def core_share_free(addr: Int):
    var p = SharePtr(unsafe_from_address=addr)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[CoreShare].single()))


def core_share_join(addr: Int, worker: Int):
    """The calling thread is `worker`: put where the group's workers now are."""
    var p = SharePtr(unsafe_from_address=addr)
    p[]._lock()
    p[].tids[worker] = thread_id()
    p[].place(0, worker, p[].shared.load[ordering=Ordering.RELAXED]() != 0)
    p[]._unlock()


def core_share_leave(addr: Int, worker: Int):
    """`worker` (the calling thread) is finishing: back on its own CPU, and not
    moved again."""
    var p = SharePtr(unsafe_from_address=addr)
    p[]._lock()
    p[].tids[worker] = 0
    p[].place(0, worker, False)
    p[]._unlock()


@always_inline
def core_share_turn(addr: Int, now: Int):
    """Once a turn of a worker's loop: the look, when it's due."""
    var p = SharePtr(unsafe_from_address=addr)
    if now >= p[].next_look.load[ordering=Ordering.RELAXED]():
        _look(addr, now)


@no_inline
def _look(addr: Int, now: Int):
    var p = SharePtr(unsafe_from_address=addr)
    if not p[]._try_lock():
        return  # another worker is looking
    var what = p[].judge(now, process_cpu_ns())
    if what != SHARE_KEEP:
        p[]._move(what == SHARE_SHARE, now)
    var sharing = p[].shared.load[ordering=Ordering.RELAXED]() != 0
    p[].next_look.store[ordering=Ordering.RELEASE](now + (_SHARED_EVERY_NS if sharing else _EVERY_NS))
    p[]._unlock()


@always_inline
def core_share_sharing(addr: Int) -> Bool:
    return SharePtr(unsafe_from_address=addr)[].shared.load[ordering=Ordering.RELAXED]() != 0


def crowded(tasks: Int, took_ns: Int) -> Bool:
    """Whether `tasks` woken over `took_ns` are more than a worker sharing a core
    should find."""
    return tasks >= _CROWD_SURE or (tasks >= _CROWD and took_ns <= tasks * _CROWD_NS)


def core_share_spread(addr: Int, now: Int):
    """A worker has met a crowd: if the group shares cores, it stops."""
    _spread(addr, now)


@no_inline
def _spread(addr: Int, now: Int):
    var p = SharePtr(unsafe_from_address=addr)
    if not p[]._try_lock():
        return  # being looked at or moved: the next crowded wait tries again
    if p[].shared.load[ordering=Ordering.RELAXED]() != 0:
        # The CPU time used while sharing isn't the next look's to judge by.
        p[].wall_at = 0
        p[]._move(False, now)
        p[].next_look.store[ordering=Ordering.RELEASE](now + _EVERY_NS)
    p[]._unlock()


def core_share_state(addr: Int) -> Int:
    """For tests and reports: 2 * switches + (1 if sharing)."""
    var p = SharePtr(unsafe_from_address=addr)
    return 2 * p[].switches + p[].shared.load[ordering=Ordering.ACQUIRE]()
