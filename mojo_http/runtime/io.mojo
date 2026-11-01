"""I/O driver: readiness tracking for file descriptors on one executor.

Every registered fd gets an `IoSource` record. Records are pooled and never
freed while the executor lives, so a (possibly stale) kernel event can only
ever touch a valid record: at worst it causes a spurious wake-up, and every
waiter re-checks its condition after waking.

Readiness protocol (edge-triggered backend):
- `readable`/`writable` start True: the first operation just tries.
- An operation that gets EAGAIN clears the flag, registers its wait token in
  `reader`/`writer` and suspends.
- `dispatch` (run by the executor, never while a task runs) sets flags from
  events and wakes the registered waiter.
Because events are only applied between task resumptions, "saw EAGAIN ->
cleared flag -> registered waiter" cannot interleave with an incoming edge:
the edge is applied afterwards and finds the waiter. No readiness is lost.
"""

from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.os import abort

from mojo_http.platform.poller import Poller
from mojo_http.platform.readiness import READABLE, WRITABLE, HANGUP, ERROR
from mojo_http.platform.socket import Ipv6, sys_close
from .task import WaitToken, WAKE_NOTIFY


struct IoSource(Movable):
    var gen: Int
    var fd: Int
    var open: Bool
    var readable: Bool
    var writable: Bool
    var hup: Bool
    var err: Bool
    var r_rec: Int
    var r_gen: Int
    var r_seq: Int
    var w_rec: Int
    var w_gen: Int
    var w_seq: Int
    var executor: Int
    var next_free: Int
    var connecting: Bool
    """A nonblocking connect() is in progress."""
    var borrowed: Bool
    """The fd is shared with other pollers (a worker's view of a shared
    listening socket): closing the source deregisters it but leaves the fd
    open."""
    var has_write: Bool
    """Write interest was registered (needed to deregister precisely)."""
    var w_done: Int
    """Bytes of the current `write_all` already sent. Operation progress lives
    here, not in coroutine locals: awaitables carry only a status code across
    their suspension (docs/ASYNC-ENVELOPE.md)."""
    var peer: Int
    """An accepted connection's peer: its IPv4 address (host order) << 16
    | its port; 0 if unknown. An IPv6 peer has only its port here, and its
    address in `peer6` (an IPv4-mapped one is IPv4)."""
    var peer6: Ipv6

    def __init__(out self):
        self.gen = 1
        self.fd = -1
        self.open = False
        self.readable = True
        self.writable = True
        self.hup = False
        self.err = False
        self.r_rec = 0
        self.r_gen = 0
        self.r_seq = 0
        self.w_rec = 0
        self.w_gen = 0
        self.w_seq = 0
        self.executor = 0
        self.next_free = 0
        self.connecting = False
        self.borrowed = False
        self.has_write = False
        self.w_done = 0
        self.peer = 0
        self.peer6 = Ipv6(0, 0)

    @always_inline
    def set_reader(mut self, tok: WaitToken):
        self.r_rec = tok.rec
        self.r_gen = tok.gen
        self.r_seq = tok.seq

    @always_inline
    def set_writer(mut self, tok: WaitToken):
        self.w_rec = tok.rec
        self.w_gen = tok.gen
        self.w_seq = tok.seq

    @always_inline
    def take_reader(mut self) -> WaitToken:
        var t = WaitToken(self.r_rec, self.r_gen, self.r_seq)
        self.r_rec = 0
        return t

    @always_inline
    def take_writer(mut self) -> WaitToken:
        var t = WaitToken(self.w_rec, self.w_gen, self.w_seq)
        self.w_rec = 0
        return t


comptime SrcPtr = Pointer[IoSource, MutUntrackedOrigin]


@always_inline
def src_at(addr: Int) -> SrcPtr:
    return SrcPtr(unsafe_from_address=addr)


struct IoDriver(Movable):
    var poller: Poller
    var _sources: List[Int]
    var _free: Int
    var open_sources: Int

    def __init__(out self):
        try:
            self.poller = Poller(1024)
        except e:
            abort(String("mojo_http: cannot create poller: ", e))
        self._sources = List[Int](capacity=64)
        self._free = 0
        self.open_sources = 0

    def open(
        mut self,
        fd: Int,
        executor: Int,
        want_write: Bool = True,
        borrowed: Bool = False,
    ) -> Int:
        """Register `fd` and return its source address (0 on failure).

        A `borrowed` fd is not closed when the source is closed, only
        deregistered from this executor's poller."""
        var addr = self._free
        if addr != 0:
            self._free = src_at(addr)[].next_free
        else:
            var a = alloc(Layout[IoSource].single())
            a.unsafe_ptr().unsafe_write(IoSource())
            addr = Int(a^.unsafe_leak())
            self._sources.append(addr)
        var s = src_at(addr)
        s[].fd = fd
        s[].open = True
        s[].readable = True
        s[].writable = True
        s[].hup = False
        s[].err = False
        s[].r_rec = 0
        s[].w_rec = 0
        s[].connecting = False
        s[].borrowed = borrowed
        s[].has_write = want_write
        s[].w_done = 0
        s[].peer = 0
        s[].peer6 = Ipv6(0, 0)
        s[].executor = executor
        if not self.poller.register(fd, addr, want_write):
            self._recycle(addr)
            return 0
        self.open_sources += 1
        return addr

    def close(mut self, addr: Int) -> List[WaitToken]:
        """Close the fd and recycle the source. Returns the tokens of tasks
        that were waiting on it; the caller wakes them (they will see the
        generation change and report CLOSED)."""
        var s = src_at(addr)
        var woken = List[WaitToken]()
        if not s[].open:
            return woken^
        if s[].r_rec != 0:
            woken.append(s[].take_reader())
        if s[].w_rec != 0:
            woken.append(s[].take_writer())
        if s[].borrowed:
            self.poller.deregister(s[].fd, s[].has_write)
        else:
            # Closing the fd also removes its kqueue registrations.
            _ = sys_close(Int32(s[].fd))
        self._recycle(addr)
        self.open_sources -= 1
        return woken^

    def _recycle(mut self, addr: Int):
        var s = src_at(addr)
        s[].gen += 1
        s[].open = False
        s[].fd = -1
        s[].next_free = self._free
        self._free = addr

    def teardown(mut self):
        for addr in self._sources:
            var p = src_at(addr)
            if p[].open and not p[].borrowed:
                _ = sys_close(Int32(p[].fd))
            p.unsafe_deinit_pointee()
            dealloc(
                ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(
                    Layout[IoSource].single()
                )
            )
        self._sources.clear()
        self._free = 0
        self.open_sources = 0


def dispatch_events(io_addr: Int, n: Int, mut woken: List[WaitToken]):
    """Apply `n` polled events to their sources; collect tokens to wake."""
    var io = Pointer[IoDriver, MutUntrackedOrigin](unsafe_from_address=io_addr)
    var i = 0
    while i < n:
        var token = io[].poller.token(i)
        if token != 0:
            var s = src_at(token)
            if s[].open:
                var r = io[].poller.readiness(i)
                if (r & (HANGUP | ERROR)) != 0:
                    s[].hup = s[].hup or (r & HANGUP) != 0
                    s[].err = s[].err or (r & ERROR) != 0
                    # Let both directions observe EOF/errors.
                    s[].readable = True
                    s[].writable = True
                if (r & READABLE) != 0:
                    s[].readable = True
                if (r & WRITABLE) != 0:
                    s[].writable = True
                if s[].readable and s[].r_rec != 0:
                    woken.append(s[].take_reader())
                if s[].writable and s[].w_rec != 0:
                    woken.append(s[].take_writer())
        i += 1


# --------------------------------------------------------------------------
# Operation steps
#
# I/O awaitables are built from `@no_inline` step functions. A step makes one
# attempt; if it would block it registers the task's wait on the source and
# returns IO_PENDING. The awaitable body is then only:
#
#     var code = step(first)
#     while code == IO_PENDING:
#         suspend_into(slot); code = step(resumed)
#
# so a single Int is the only value live across the suspension. This keeps
# every awaitable out of the Mojo 1.1.0/1.2.0 lowering bugs around state in
# suspending loops (probes p14, r01); all progress lives in the IoSource.
# --------------------------------------------------------------------------

comptime IO_PENDING = -(1 << 60)
"""Step result: the task registered a wait and must suspend."""

comptime ERR_CANCELLED = -1
"""The waiting task was cancelled."""
comptime ERR_CLOSED = -2
"""The handle was closed (possibly by another task) or is stale."""
comptime ERR_TIMED_OUT = -3
"""The operation's deadline passed."""
comptime ERR_BAD_ADDRESS = -4
"""The address could not be parsed."""
comptime ERR_TLS = -5
"""A TLS session failed: an alert was sent or received."""

comptime _ERRNO_BASE = 1000


@always_inline
def errno_code(e: Int) -> Int:
    """Encode a positive errno as a step result (disjoint from ERR_*)."""
    return -(_ERRNO_BASE + e)


@always_inline
def decode_error(code: Int) -> Int:
    """Step result (< 0) to the public error value: errno (> 0) or ERR_*."""
    if code <= -_ERRNO_BASE:
        return -code - _ERRNO_BASE
    return code
