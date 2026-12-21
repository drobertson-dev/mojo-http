"""Monotonic time, and a way to read it often that stays on the reader's own core.

`monotonic_ns` is the system's clock. Reading it is cheap except right after a
sleep: the kernel keeps what the reading needs on a page it rewrites at every tick,
from another core, so a worker that wakes once a millisecond or less often finds
that page gone from its cache each time. On the bench box (x86-64, a 1 ms tick) a
reading straight after a 1.6 ms sleep took 230 ns where the next took 30. A
server's worker there gains less than that from not making it: 0.2 to 0.6% of a
request's CPU at 10,000 requests a second (bench/README.md).

`WorkerClock` is for that reader, an executor's turn: where the processor has a
counter the kernel itself keeps time by (x86-64 Linux whose clock source is the
TSC), it reads the system's clock once a second and the counter in between, scaled
by the rate the last two readings gave. Everywhere else it is `monotonic_ns`.
"""

from std.ffi import c_int, external_call
from std.sys import llvm_intrinsic
from std.sys.info import CompilationTarget
from std.time import monotonic

from .fs import close_file, open_read, pread


@always_inline
def monotonic_ns() -> Int:
    """Nanoseconds from an arbitrary fixed point; never goes backwards."""
    return monotonic()


comptime NEVER_NS = 1 << 62
"""A time on the monotonic clock that doesn't come (146 years from its start), and
the longest span there is: what a setting too large for the clock comes to. A
deadline there is armed, compared and waited for like any other; it is not a
value that reads as "already passed" or as "none" anywhere."""


@always_inline
def scaled(count: Int, unit: Int) -> Int:
    """`count` units of `unit` (more than 0) each, as one number: seconds as
    milliseconds, milliseconds or hours as nanoseconds. A product past
    `NEVER_NS` either way is `NEVER_NS`, or less than none by as much: it isn't
    left to wrap round, which made a figure written very large to mean "never"
    a time already past."""
    var most = NEVER_NS // unit
    if count > most:
        return NEVER_NS
    if count < -most:
        return -NEVER_NS
    return count * unit


@always_inline
def ms_to_ns(ms: Int) -> Int:
    """A setting in milliseconds as a span in nanoseconds: no more than
    `NEVER_NS` (see `scaled`). For where the setting is read, so that what
    runs for each request only adds (`deadline_after`)."""
    return scaled(ms, 1_000_000)


@always_inline
def deadline_after(now_ns: Int, span_ns: Int) -> Int:
    """The time `span_ns` after `now_ns` on the same clock; `NEVER_NS` if that
    is past the clock's end. A span less than none gives a time before
    `now_ns`, as the sum does."""
    if span_ns >= NEVER_NS - now_ns:
        return NEVER_NS
    return now_ns + span_ns


comptime _PROCESS_CPU = 2 if CompilationTarget.is_linux() else 12
"""CLOCK_PROCESS_CPUTIME_ID."""


def process_cpu_ns() -> Int:
    """The processor time this process has used, all its threads together, in
    nanoseconds: a system call each time, for an occasional look."""
    var ts = Array[Int, 2](fill=0)
    if external_call["clock_gettime", c_int](c_int(_PROCESS_CPU), ts.unsafe_ptr()) != 0:
        return 0
    return ts[0] * 1_000_000_000 + ts[1]


comptime _THREAD_CPU = 3 if CompilationTarget.is_linux() else 16
"""CLOCK_THREAD_CPUTIME_ID."""


def thread_cpu_ns() -> Int:
    """The processor time the calling thread has used, in nanoseconds, what the
    kernel did on its behalf included: a system call each time, for an occasional
    look."""
    var ts = Array[Int, 2](fill=0)
    if external_call["clock_gettime", c_int](c_int(_THREAD_CPU), ts.unsafe_ptr()) != 0:
        return 0
    return ts[0] * 1_000_000_000 + ts[1]


comptime _COUNTER = CompilationTarget.is_x86() and CompilationTarget.is_linux()
"""This build can read a counter (`_counter`); whether to is decided as it runs."""
comptime _SOURCE = "/sys/devices/system/clocksource/clocksource0/current_clocksource"
comptime _SHIFT = 24
"""A rate is nanoseconds for 2^24 counts: a count is a fraction of one."""
comptime _SPAN_NS = 1_000_000_000
"""How long a rate is used before the system's clock is read again."""
comptime _FIRST_NS = 100_000_000
"""The least time between the two readings a first rate comes from."""
comptime _LAST_NS = 60_000_000_000
"""The most time between the two readings a rate comes from. A worker that
slept longer measures nothing from the pair that spans its sleep: the reading
is only the next one's base. (The rate's arithmetic holds 2^39 ns, nine
minutes; past that it overflowed, and a first rate so made was a fraction of
the true one: a clock running slow until the next look.)"""
comptime _WIDTH_NS = 2_000
"""A reading that took longer than this was interrupted part-way: its time and
its count may not belong together, and no rate is measured from it. With
`_FIRST_NS`, a first rate is within 40 parts in a million; later ones, measured
over `_SPAN_NS`, within 4."""
comptime _DRIFT = 2_000
"""A rate may differ from the one before by one part in this: 500 in a million,
the most a system's clock is steered by. More, and the counter isn't steady."""
comptime _STRIKES = 3
"""Unsteady this many times, the counter isn't used again."""


@always_inline
def _counter() -> Int:
    comptime if _COUNTER:
        return Int(llvm_intrinsic["llvm.x86.rdtsc", Int64]())
    else:
        return 0


def has_counter() -> Bool:
    """This build has a counter for `WorkerClock` to read, if it's trusted."""
    return _COUNTER


def counter_trusted() -> Bool:
    """The kernel keeps time by the counter `WorkerClock` would read: it has
    found it steady, and the same on every core."""
    comptime if _COUNTER:
        var fd = open_read(_SOURCE)
        if fd < 0:
            return False
        var name = Array[UInt8, 16](fill=0)
        var n = pread(fd, Int(name.unsafe_ptr()), 16, 0)
        close_file(fd)
        var tsc = n >= 3 and name[0] == UInt8(116) and name[1] == UInt8(115) and name[2] == UInt8(99)  # "tsc"
        return tsc and (n == 3 or name[3] == UInt8(10))
    else:
        return False


struct WorkerClock(Movable):
    """One thread's reading of the monotonic clock (module docs). `now` never goes
    backwards, and stays within microseconds of `monotonic_ns`."""

    var base_ns: Int
    """The system's clock at the last reading kept."""
    var base_count: Int
    """The counter then."""
    var base_width: Int
    """How many counts that reading took."""
    var rate: Int
    """Nanoseconds for 2^24 counts, or 0 with none measured."""
    var span: Int
    """How many counts past the base the rate serves: 0 without a rate, so every
    `now` reads the system's clock."""
    var last: Int
    """What `now` last returned."""
    var strikes: Int
    var trusted: Bool
    """The counter may be used (`counter_trusted`, until `_STRIKES`)."""

    def __init__(out self, trusted: Bool):
        """`trusted`: `counter_trusted()`, asked as the program runs."""
        self.base_ns = 0
        self.base_count = 0
        self.base_width = 0
        self.rate = 0
        self.span = 0
        self.last = 0
        self.strikes = 0
        self.trusted = trusted

    @always_inline
    def now(mut self) -> Int:
        comptime if _COUNTER:
            if self.span != 0:
                # A counter behind the base (this thread on another core, a few
                # counts apart) reads the system's clock too.
                var d = _counter() - self.base_count
                if d >= 0 and d < self.span:
                    var t = self.base_ns + ((d * self.rate) >> _SHIFT)
                    if t > self.last:
                        self.last = t
                    return self.last
            return self._look()
        else:
            return monotonic_ns()

    @no_inline
    def _look(mut self) -> Int:
        """Read the system's clock; with a counter, keep the pair, and take the
        rate from this pair and the one kept before."""
        var ns: Int
        if self.trusted:
            var before = _counter()
            ns = monotonic_ns()
            self._pair(ns, before, _counter() - before)
        else:
            ns = monotonic_ns()
        if ns > self.last:
            self.last = ns
        return self.last

    def _pair(mut self, ns: Int, count: Int, width: Int):
        self.span = 0
        var dns = ns - self.base_ns
        var dc = count - self.base_count
        if self.base_count == 0 or dc <= 0:
            self._base(ns, count, width)
            return
        if dns < _FIRST_NS:
            return  # too close to the base to measure from: the clock is read until it isn't
        if dns > _LAST_NS:
            self._base(ns, count, width)  # too far: the next pair is measured from this one
            return
        var rate = (dns << _SHIFT) // dc
        if rate <= 0:
            self._base(ns, count, width)  # a counter that fast isn't one to keep time by
            return
        if (width * rate) >> _SHIFT > _WIDTH_NS:
            return  # this reading was interrupted: the next one, then
        if (self.base_width * rate) >> _SHIFT > _WIDTH_NS:
            self._base(ns, count, width)  # the base's was
            return
        self._base(ns, count, width)
        if self.rate != 0 and abs(rate - self.rate) * _DRIFT > self.rate:
            # Not the rate of a second ago: measured again from here, and after
            # `_STRIKES` of these left alone.
            self.rate = 0
            self.strikes += 1
            if self.strikes >= _STRIKES:
                self.trusted = False
            return
        self.rate = rate
        self.span = (_SPAN_NS << _SHIFT) // rate

    @always_inline
    def _base(mut self, ns: Int, count: Int, width: Int):
        self.base_ns = ns
        self.base_count = count
        self.base_width = width
