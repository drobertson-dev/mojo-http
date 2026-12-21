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
- A source has three places for a waiter, each one task's at a time: the
  reading side waiting for input (`r_rec`), the sending side waiting for room
  (`w_rec`), and the reading side waiting for room (`rr_rec`: over TLS a read
  may have a record to write first; and a reader with output queued behind
  it wants to hear of room as well as of input). The third is its own place
  because a connection may be read by one task while another sends on it (a
  WebSocket's handler and its second sender, a proxy's two directions): a
  reader that waited in the sender's place took the sender's wake-up, or
  lost its own to it. Room wakes both; a hang-up or an error wakes all three;
  `close` returns all three.
- A place is written by the wait that begins, never looked at to decide
  whose it is: a token left by a wait that ended some other way (its
  deadline, a cancel, the other place) is no task's wait any more
  (`WaitToken.is_current`), and waking it does nothing.
Because events are only applied between task resumptions, "saw EAGAIN ->
cleared flag -> registered waiter" cannot interleave with an incoming edge:
the edge is applied afterwards and finds the waiter. No readiness is lost.

io_uring (Linux, a server's accepted connections when enabled:
`IoDriver.uring_wanted`): such a source isn't in epoll. Its recv and send
are operations on the worker's ring (`uring_recv`, `uring_send`, used by
`TcpTransport`), queued as tasks ask and handed to
the kernel together in one io_uring_enter before the executor polls
(`uring_before_poll`), which goes round (reap, arm again, submit) until
nothing it reaped left work undone. An executor run by `run_executor`
waits in the ring itself (`main_wait`: the ring is made with
DEFER_TASKRUN, `uring_wait` is the sleep, and the epoll fd is a multishot
poll in the ring, read with `poller.wait(0)` when that fires); one a host
drives keeps the ring's own fd in epoll (COOP_TASKRUN) and waits there.
Completions set the flags and wake the waiters as events do. The kernel
only touches
the worker's memory. A receive is multishot (kernel 6.0; single-shot
before): armed once, it fills a buffer from the provided-buffer ring each
time data arrives, queued on the source until `uring_recv` copies it out;
past _RX_QMAX unread it's cancelled, and armed again once they're read. A
completion without F_MORE ends it (not end of input: that's a 0). A send is
write-behind: `uring_send` copies the bytes to the source's queue and
reports them taken at once (as send(2) does when the socket buffer has
room); one send at a time goes to the kernel per source, from the
operation's own buffer (MSG_WAITALL: all of it, or an error), the next
from what queued meanwhile. A queue becomes a send just before the
ring's entries go to the kernel (`_rearm`), not when its first bytes
arrive, so everything a turn of the worker's tasks wrote goes in one
(TLS writes a batch record by record: handed over at the first, a batch
went as that record alone and then the rest). A queue that reaches
_TX_HIGH doesn't wait for that: with no send in flight it is written to
the socket there and then (`_tx_through`, a send(2) that doesn't wait), and
if the socket took it all the writer goes on into the same storage
(_THROUGH_MAX times at most before the ring has the source's sends again:
a writer whose peer keeps up must give up its turn too). A
large response so leaves a quarter of a megabyte at a time, each piece
taken by the kernel while it is still in the core's cache, and through one
warm buffer, where a turn's worth of full queues were as many buffers, all
cold by the time the kernel read them. What the socket didn't take stays
queued, `uring_send` says not yet and the writer waits for a send that
waits for room. A failed send fails the ones after. Every
operation is an entry in the driver's table (`ops`), its user data that
entry's index and a sequence number, and a completion for a source since
closed (its generation moved on) only frees the entry. A close cancels
the source's receive in flight, which would otherwise hold the socket.
Its fd closes at once even with a send in flight (submitted first: the
kernel keeps the socket for it, then closes it, the FIN after the bytes),
unless more is queued behind that send: then it lingers, the ring keeping
the fd to send the rest and closing it after, for _LINGER_NS at most. A
shutdown's FIN waits for the queue the same way (`uring_shutdown`). A
finished send wakes the writer only if it found the queue full.

A worker with nothing left to run sleeps in one call, not two: its queued
entries go to the kernel with the wait itself (`uring_before_poll`'s `lazy`),
and its small sends are asked not to wait for room, so each has completed,
whole, in part or not at all, before the sleep begins (`_tx_issue`); the
sleep then asks for one completion more than those. Their completions are
applied when the worker wakes, before any task runs. A send that found the
socket's buffer full is finished by one that waits.
"""

from std.ffi import c_int
from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.os import abort
from std.sys.info import CompilationTarget

from mojo_http.http.buffer import BufPool, ByteBuf, copy_bytes
from mojo_http.platform.clock import monotonic_ns
from mojo_http.platform.poller import Poller
from mojo_http.platform.readiness import READABLE, WRITABLE, HANGUP, ERROR
from mojo_http.platform.socket import EINTR, PEEK_EOF, PEEK_ERROR, PEEK_NONE, SHUT_WR, Ipv6, errno, sys_abort, sys_close, sys_peek, sys_send_now, sys_shutdown
from mojo_http.platform.uring import (
    OP_ASYNC_CANCEL,
    OP_POLL_ADD,
    OP_RECV,
    OP_SEND,
    OP_TIMEOUT,
    RECV_MULTISHOT,
    SQE_BUFFER_SELECT,
    CQE_F_BUFFER,
    CQE_F_MORE,
    POLL_ADD_MULTI,
    Uring,
    sqe_buf_group,
    sqe_flags,
    sqe_ioprio,
    sqe_op_flags,
    sqe_set,
)
from .task import WaitToken


struct IoSource(Movable):
    # By use: what a request touches first, flags together, the rest last (a source
    # that has waited is cold, and each cache line of it is a miss to come back to).
    var gen: Int
    var fd: Int
    var executor: Int
    var r_rec: Int
    var r_gen: Int
    var r_seq: Int
    var w_rec: Int
    var w_gen: Int
    var w_seq: Int
    var rr_rec: Int
    var rr_gen: Int
    var rr_seq: Int
    """The reading side's wait for room (module docs); 0 for none."""
    var rx_op: Int
    """The receive armed (multishot: until a completion without F_MORE),
    its op index + 1; or 0."""
    var rx_off: Int
    """How much of the oldest has been read."""
    var rx_end: Int
    """1 while the stream goes on; 0 at end of input; an error code."""
    var rx_q: List[Int]
    """Ring buffers holding bytes received and not yet read out, oldest
    first: buffer id << 32 | length."""
    var rx_hold: ByteBuf
    """Bytes received and left unread for a turn or more, moved out of the ring's
    buffers (`_rx_sweep`): read before `rx_q`'s, which came after them."""
    var rx_turn: Int
    """The driver's `sweeps` when `rx_q` last went from empty to not."""
    var rx_listed: Bool
    """In the driver's `rx_live`."""
    var tx_op: Int
    """The send in flight (its op index + 1), or 0."""
    var tx_err: Int
    """0, or the error a send failed with (every later send reports it)."""
    var tx_pend: ByteBuf
    """Bytes taken by `uring_send` (or a whole buffer swapped in by
    `uring_send_buf`), for the send after the one in flight."""
    var open: Bool
    var readable: Bool
    var writable: Bool
    var hup: Bool
    var err: Bool
    var uring: Bool
    """Its recv and send go through the worker's io_uring (module docs)."""
    var is_ring: Bool
    """The ring's own fd, in epoll: its events mean completions to reap."""
    var rx_stop: Bool
    """The receive was cancelled (too much queued); it ends on its own."""
    var leaving: Bool
    """The descriptor is being handed to another worker (`release_begin`): once the
    receive in flight has ended none is armed again, and the reader is woken to take
    the descriptor away (`release`)."""
    var tx_fin: Bool
    """A shutdown waits for the queue to be sent (the FIN goes after)."""
    var tx_full: Bool
    """`uring_send` said not yet (the queue was full): the writer is woken
    when there's room again, and only then (a send finishing otherwise
    wakes no one: write-behind always has room)."""
    var tx_kicked: Bool
    """The queue is to be handed to a send before the next submission (it's
    in the driver's `tx_kick`)."""
    var tx_wait: Bool
    """The socket's buffer was full for the last send: the next waits for room
    (`_tx_issue`), until one goes whole."""
    var tx_thru: UInt8
    """Times the queue has been written through (`_tx_through`) since the
    ring last took the source's sends (`_rearm`)."""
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
    var next_free: Int
    var peer: Int
    """An accepted connection's peer: its IPv4 address (host order) << 16
    | its port; 0 if unknown. An IPv6 peer has only its port here, and its
    address in `peer6` (an IPv4-mapped one is IPv4)."""
    var peer6: Ipv6
    var g_rec: Int
    var g_gen: Int
    """A guard (`guard_on_hangup`): the task cancelled if the peer closes or
    the connection fails, unless bytes come first; 0 for none."""
    var g_ctx: Int
    var g_check: GuardCheck
    """A guard whose bytes only its owner can read (`guard_with_check`: TLS
    records): `g_check(g_ctx)` says what they were. `g_ctx` 0 for none."""

    def __init__(out self):
        self.g_rec = 0
        self.g_gen = 0
        self.g_ctx = 0
        self.g_check = _guard_unasked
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
        self.rr_rec = 0
        self.rr_gen = 0
        self.rr_seq = 0
        self.executor = 0
        self.next_free = 0
        self.connecting = False
        self.borrowed = False
        self.has_write = False
        self.w_done = 0
        self.peer = 0
        self.peer6 = Ipv6(0, 0)
        self.uring = False
        self.is_ring = False
        self.rx_op = 0
        self.rx_q = List[Int]()
        self.rx_off = 0
        self.rx_stop = False
        self.leaving = False
        self.rx_end = 1
        self.rx_hold = ByteBuf(0)
        self.rx_turn = 0
        self.rx_listed = False
        self.tx_op = 0
        self.tx_pend = ByteBuf(0)
        self.tx_err = 0
        self.tx_fin = False
        self.tx_full = False
        self.tx_kicked = False
        self.tx_wait = False
        self.tx_thru = 0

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
        if self.rr_rec == t.rec and self.rr_seq == t.seq and self.rr_gen == t.gen:
            self.rr_rec = 0  # the same wait, registered for room as well: it is over
        return t

    @always_inline
    def take_writer(mut self) -> WaitToken:
        var t = WaitToken(self.w_rec, self.w_gen, self.w_seq)
        self.w_rec = 0
        return t

    @always_inline
    def set_reader_room(mut self, tok: WaitToken):
        """The reading side's wait is woken by room too (or by room alone,
        if `tok` isn't in the reader's place)."""
        self.rr_rec = tok.rec
        self.rr_gen = tok.gen
        self.rr_seq = tok.seq

    @always_inline
    def take_reader_room(mut self) -> WaitToken:
        var t = WaitToken(self.rr_rec, self.rr_gen, self.rr_seq)
        self.rr_rec = 0
        if self.r_rec == t.rec and self.r_seq == t.seq and self.r_gen == t.gen:
            self.r_rec = 0  # the same wait, registered for input as well: it is over
        return t

    @always_inline
    def reader_waits(self) -> WaitToken:
        """The reading side's wait, whichever it waits for, if it is still
        on; else a token with `rec` 0."""
        var t = WaitToken(self.r_rec, self.r_gen, self.r_seq)
        if t.rec != 0 and t.is_current():
            return t
        t = WaitToken(self.rr_rec, self.rr_gen, self.rr_seq)
        if t.rec != 0 and t.is_current():
            return t
        return WaitToken(0, 0, 0)


comptime SrcPtr = Pointer[IoSource, MutUntrackedOrigin]
comptime _RingPtr = Pointer[Uring, MutUntrackedOrigin]


@always_inline
def _ring_at(addr: Int) -> _RingPtr:
    return _RingPtr(unsafe_from_address=addr)


@always_inline
def src_at(addr: Int) -> SrcPtr:
    return SrcPtr(unsafe_from_address=addr)


@always_inline
def _drop_front(mut queue: List[Int], n: Int):
    """Discard the first n items in place. Keep both the suffix and the
    storage when the same queue is needed again on the next turn."""
    var left = len(queue) - n
    if left == 0:
        queue.clear()
        return
    for j in range(left):
        queue[j] = queue[j + n]
    queue.shrink(left)


comptime _OP_ORPHAN = 8
"""One last send on a closed source. gen is its deadline, or -1 once cancelled.
The operation keeps its original sequence and buffer until completion."""
comptime _OP_RECV = 1
comptime _OP_SEND = 2
comptime _OP_CANCEL = 3
comptime _OP_LINGER = 4
"""A send for a source closed meanwhile: its record holds the fd."""
comptime _OP_EPOLL = 5
"""The multishot poll of the epoll fd, when the loop waits in the ring."""
comptime _OP_SEND_NOW = 6
"""A send that ends within the call that submits it (`_tx_issue`), all else as _OP_SEND."""
comptime _OP_TICK = 7
"""A timeout that wakes the worker for a deadline (`_tick`): its record's `gen` is when."""


@fieldwise_init
struct _Op(ImplicitlyCopyable):
    """An operation in flight: an entry's user data is its index and `seq`."""

    var kind: Int
    """_OP_*, or 0 when the entry is free."""
    var src: Int
    """Its source. A lingering send's holds the fd instead."""
    var gen: Int
    """The source's generation when it began."""
    var seq: Int


comptime TURN_SEND_MAX = 1024 * 1024
"""`IoDriver.turn_bytes`' limit: about what a core's own cache holds."""
comptime _TX_HIGH = 256 * 1024
"""Queued bytes past which `uring_send` says not yet."""
comptime _THROUGH_MAX = TURN_SEND_MAX // _TX_HIGH
"""Full queues one source writes through (`_tx_through`) between two trips
to the ring: a turn's limit of them."""
comptime URING_TX_SLACK = 2 * _TX_HIGH
"""How many bytes an io_uring source may take beyond what its socket has:
the send in flight and the queue behind it (write-behind: module docs)."""
comptime _SWAP_MIN = 8192
"""The least `uring_send_buf` hands over rather than copies. Small batches
keep the copy, which is cheap (pipelined, h2c's baseline and WebSocket echo
measured the same either way); large ones skip it, which is what costs there
(json-h2c's batches, about 100 KB: +6 to 13%)."""
comptime _NO_LINGER = Int.max
"""`linger_next` with none due."""
comptime _LINGER_NS = 10_000_000_000
"""How long a closed source's sends may go on before they're cancelled."""
comptime _RING_ENTRIES = 4096
comptime _RING_CQ = 16384
comptime _RING_BUFFERS = 2048
comptime _RING_START = 128
"""Buffers in the ring to begin with (half a megabyte a worker), doubled each
time receives run out (a reap that saw ENOBUFS)."""
comptime _RING_BUFFER = 4096
comptime _RX_QMAX = 16
"""Buffers queued unread on one source past which its receive is
cancelled (armed again when they're read)."""
comptime _RX_HOLD_MAX = 64 * 1024
"""Bytes held unread for one source outside the ring past which its receive is
cancelled (armed again when they're read): about what a socket's own buffer
starts with."""
comptime _RX_AGE = 2
"""Sweeps a source's unread ring buffers may wait for their reader (a reader
woken for them has had its turn by then) before they are moved out."""
comptime _ECANCELED = 125
comptime _EINVAL = 22
comptime _BUF_GROUP = 1
comptime _ENOBUFS = 105
comptime _MSG_NOSIGNAL = 0x4000
comptime _MSG_WAITALL = 0x100
comptime _MSG_DONTWAIT = 0x40
comptime _EAGAIN = 11
comptime _NOW_MAX = 16 * 1024
"""The most a send may carry and be asked to end at once: what an idle socket's
buffer takes whole."""
comptime _TICK_NS = 1_000_000_000
"""A deadline further off than this isn't the wait's own timeout but a timeout
entry in the ring (`_tick`); and the longest sleep that counts on sends having
completed (`_tx_issue`)."""
comptime _CANCEL_ALL = 1 << 0
comptime _CANCEL_FD = 1 << 1
comptime _CANCEL_ANY = 1 << 2


struct IoDriver(Movable):
    var poller: Poller
    var _sources: List[Int]
    var _free: Int
    var open_sources: Int
    var uring_wanted: Bool
    """Accepted connections should use io_uring (Linux; a server's choice)."""
    var ring: Int
    """The worker's `Uring` (its address), made at the first such source;
    0 before, or -1 if the kernel won't."""
    var ring_src: Int
    var ops: List[_Op]
    var bufs: BufPool
    """The buffers this worker's connections borrow (`http/buffer.mojo`)."""
    var out_of_buffers: Bool
    """This reap saw a receive find the provided-buffer ring empty."""
    var op_bufs: List[ByteBuf]
    var op_free: List[Int]
    var op_seq: Int
    var ops_live: Int
    var rx_retry: List[Int]
    """Sources whose receive the buffer ring couldn't serve (ENOBUFS):
    queued again before the next submission."""
    var op_next: List[ByteBuf]
    """A lingering send's queue: what goes after it (by op index)."""
    var lingers: List[Int]
    """Lingering fds: (fd, deadline) pairs; the deadline -1 once cancelled."""
    var rx_live: List[Int]
    """Sources with ring buffers queued unread (`rx_q`), for `_rx_sweep`."""
    var sweeps: Int
    var tx_kick: List[Int]
    """Sources with bytes queued and no send in flight: each gets its send before
    the next submission (`_rearm`)."""
    var turn_bytes: Int
    """Bytes queued for sending since the ring's entries last went to the kernel.
    The executor stops running tasks and polls once this passes TURN_SEND_MAX:
    the kernel takes them, their buffers come back to the pool, and the next
    tasks write into those again while they're still in the cache. Without the
    limit a turn that answered 256 connections had 256 output batches in flight
    at once (32 MiB of them at 128 KiB each), every one cold when written."""
    var reaps: Int
    """Times completions have been applied, and connections taken with input
    another worker received (`Request.ring_reap`)."""
    var linger_next: Int
    """When the next lingering send is due to be cancelled."""
    var main_wait: Bool
    """The executor waits in the ring (`uring_wait`) rather than in epoll
    (set by `run_executor`; a host-driven loop leaves it off): the ring is
    then made with DEFER_TASKRUN, and the epoll fd is a multishot poll in
    it instead of the ring's fd being in epoll."""
    var epoll_op: Int
    """That poll's op index + 1, or 0."""
    var epoll_ready: Bool
    """It fired: epoll has events for `poller.wait(0)`."""
    var orphans: Int
    """Sends in flight for sources closed since (their fds closed: the
    kernel holds the sockets until they finish), for `uring_settle`."""
    var tearing: Bool
    """`teardown` is cancelling everything: no more sends start."""
    var multishot: Bool
    """Receives are multishot (one armed per source, many completions);
    False once the kernel refused one (before 6.0): single-shot then."""
    var tx_now: Int
    """Sends queued since the last submission that end within it (_OP_SEND_NOW):
    a wait that submits them asks for that many completions more (`uring_wait`)."""
    var now_live: Int
    """Such sends not yet reaped: none, whenever tasks run."""
    var now_ok: Bool
    """They may be used: False once one outlived its submission (no kernel
    should let it; sends then wait as before)."""
    var tick_at: Int
    """When the earliest timeout entry pending in the ring fires (`_tick`), on
    the worker's clock; 0 with none."""
    var tick_ts: List[Int]
    """The seconds and nanoseconds such an entry is given (read at submission)."""

    def __init__(out self):
        try:
            self.poller = Poller(1024)
        except e:
            abort(String("mojo_http: cannot create poller: ", e))
        self._sources = List[Int](capacity=64)
        self._free = 0
        self.open_sources = 0
        self.uring_wanted = False
        self.ring = 0
        self.ring_src = 0
        self.ops = List[_Op]()
        self.bufs = BufPool()
        self.out_of_buffers = False
        self.op_bufs = List[ByteBuf]()
        self.op_free = List[Int]()
        self.op_seq = 0
        self.ops_live = 0
        self.rx_retry = List[Int]()
        self.op_next = List[ByteBuf]()
        self.lingers = List[Int]()
        self.tx_kick = List[Int]()
        self.rx_live = List[Int]()
        self.sweeps = 0
        self.turn_bytes = 0
        self.reaps = 0
        self.linger_next = _NO_LINGER
        self.multishot = True
        self.tearing = False
        self.orphans = 0
        self.main_wait = False
        self.epoll_op = 0
        self.epoll_ready = False
        self.tx_now = 0
        self.now_live = 0
        self.now_ok = True
        self.tick_at = 0
        self.tick_ts = List[Int](length=2, fill=0)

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
        var addr = self._new_source(fd, executor, False)
        var s = src_at(addr)
        s[].borrowed = borrowed
        s[].has_write = want_write
        if not self.poller.register(fd, addr, want_write):
            self._recycle(addr)
            return 0
        self.open_sources += 1
        return addr

    def _new_source(mut self, fd: Int, executor: Int, uring: Bool) -> Int:
        """A source for `fd`, reused or new, in its starting state."""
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
        s[].rr_rec = 0
        s[].connecting = False
        s[].borrowed = False
        s[].has_write = False
        s[].w_done = 0
        s[].peer = 0
        s[].peer6 = Ipv6(0, 0)
        s[].g_rec = 0
        s[].g_ctx = 0
        s[].executor = executor
        s[].uring = uring
        s[].is_ring = False
        s[].rx_op = 0
        s[].rx_q.clear()
        s[].rx_off = 0
        s[].rx_stop = False
        s[].leaving = False
        s[].rx_end = 1
        s[].rx_hold.clear()
        s[].tx_op = 0
        s[].tx_err = 0
        s[].tx_fin = False
        s[].tx_full = False
        s[].tx_kicked = False
        s[].tx_wait = False
        s[].tx_thru = 0
        return addr

    def open_uring(mut self, fd: Int, executor: Int) -> Int:
        """`open`, for a connection whose I/O goes through the worker's
        io_uring (module docs), made here the first time; falls back to
        `open` (epoll) if the kernel won't."""
        if not self._ring_ready(executor):
            return self.open(fd, executor)
        var addr = self._new_source(fd, executor, True)
        self.open_sources += 1
        return addr

    def _ring_ready(mut self, executor: Int) -> Bool:
        """The ring, made (on this worker's thread) the first time."""
        if self.ring > 0:
            return True
        if self.ring < 0:
            return False
        comptime if not CompilationTarget.is_linux():
            self.ring = -1
            return False
        try:
            var made = Uring(_RING_ENTRIES, _RING_CQ, main_wait=self.main_wait)
            var mem = alloc(Layout[Uring].single())
            mem.unsafe_ptr().unsafe_write(made^)
            var addr = Int(mem^.unsafe_leak())
            var r = _ring_at(addr)
            try:
                r[].setup_buffers(_RING_BUFFERS, _RING_BUFFER, _BUF_GROUP, _RING_START)
            except e:
                r.unsafe_deinit_pointee()
                dealloc(ThinAllocation(unsafe_owned_ptr=r).unsafe_with_layout(Layout[Uring].single()))
                raise e^
            if r[].deferred:
                # The loop waits in the ring: epoll's own fd is polled there.
                self.ring = addr
                self._arm_epoll()
                return True
            var src = self.open(r[].fd, executor, want_write=False, borrowed=True)
            if src == 0:
                r.unsafe_deinit_pointee()
                dealloc(ThinAllocation(unsafe_owned_ptr=r).unsafe_with_layout(Layout[Uring].single()))
                self.ring = -1
                return False
            src_at(src)[].is_ring = True
            self.open_sources -= 1  # not a source anything waits on
            self.ring_src = src
            self.ring = addr
            return True
        except:
            self.ring = -1
            return False

    def held(self, addr: Int) -> Int:
        """The bytes this driver keeps for a source: input received and not yet read
        (in the ring's buffers, a whole buffer each, and moved off them), output queued,
        and the send in flight. For choosing which connections to shed when memory runs
        short (`abort`)."""
        var s = src_at(addr)
        if not s[].open:
            return 0
        var n = s[].rx_hold.readable() + s[].tx_pend.readable() + len(s[].rx_q) * _RING_BUFFER
        if s[].tx_op != 0:
            n += self.op_bufs[s[].tx_op - 1].readable()
        return n

    def abort(mut self, addr: Int):
        """Give a source's connection up at once, before its `close`: the kernel drops
        what it holds for it, the send in flight comes back failed (and its buffer with
        it) where it would have waited for a peer that does not read, nothing queued is
        sent or lingered for, and the close resets the connection. A task waiting on
        the source is not woken here: whoever aborts cancels it."""
        var s = src_at(addr)
        if not s[].open or s[].borrowed:
            return  # (a descriptor that is someone else's, a shared listener's, is not shut down)
        sys_abort(Int32(s[].fd))
        if s[].uring:
            self.bufs.give(s[].tx_pend)
            if s[].tx_err == 0:
                s[].tx_err = ERR_CLOSED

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
        if s[].rr_rec != 0:
            woken.append(s[].take_reader_room())
        if s[].uring and self._uring_forget(addr):
            # Lingering: the ring closes the fd once the queue is sent.
            self._recycle(addr)
            self.open_sources -= 1
            return woken^
        if s[].borrowed:
            self.poller.deregister(s[].fd, s[].has_write)
        else:
            # Closing the fd also removes its kqueue registrations.
            _ = sys_close(Int32(s[].fd))
        self._recycle(addr)
        self.open_sources -= 1
        return woken^

    # ------------------------------------------- handing a descriptor on

    def can_release(self, addr: Int) -> Bool:
        """Whether a connection's descriptor could leave this driver for another worker's
        now: it is open and the driver's own to close, its input has not ended or
        failed, and nothing of its output is left with the driver (io_uring: no send in
        flight, none queued, none failed, no FIN waiting for one). Whoever asks answers
        for the tasks: that the one asking is the only one using the source."""
        var s = src_at(addr)
        if not s[].open or s[].borrowed or s[].connecting or s[].hup or s[].err or s[].g_rec != 0:
            return False
        if s[].uring:
            return (
                s[].rx_end == 1 and s[].tx_op == 0 and s[].tx_err == 0 and not s[].tx_fin
                and not s[].tx_kicked and s[].tx_pend.readable() == 0
            )
        return True

    def release_begin(mut self, addr: Int) -> Bool:
        """Start handing the descriptor on (`can_release` said it may be). An io_uring
        source's receive in flight is cancelled; until its last completion has come
        the kernel may still deliver into this worker's buffers, so the descriptor
        stays here (`released` says when it need not), and its reader is woken by that
        completion as by any bytes before it. False: no entry was free to cancel with,
        and nothing has changed."""
        var s = src_at(addr)
        if s[].uring and s[].rx_op != 0 and not s[].rx_stop:
            if not self._try_cancel_op(s[].rx_op - 1):
                return False
            s[].rx_stop = True
        s[].leaving = True
        return True

    @always_inline
    def released(self, addr: Int) -> Bool:
        """No receive of the source's is in flight: `release` may take it."""
        return src_at(addr)[].rx_op == 0

    def release_cancel(mut self, addr: Int):
        """The descriptor stays after all. A receive still ending is armed again when
        it has ended, as one stopped for a reader behind is; with none in flight the
        next read arms one."""
        src_at(addr)[].leaving = False

    def release(mut self, addr: Int, mut into: ByteBuf) -> Int:
        """Take the descriptor out of this driver without closing it, and return it:
        what was received and not yet read is appended to `into`, in order, the ring's
        buffers go back to the ring, an epoll source is deregistered, and the source
        is recycled as by `close`. Only once `released`."""
        var s = src_at(addr)
        var fd = s[].fd
        if s[].uring:
            if s[].rx_hold.readable() > 0:
                into.append(s[].rx_hold.read_ptr(), s[].rx_hold.readable())
            self.bufs.give(s[].rx_hold)
            if len(s[].rx_q) > 0:
                var r = _ring_at(self.ring)
                for k in range(len(s[].rx_q)):
                    var q = s[].rx_q[k]
                    var bid = q >> 32
                    var skip = s[].rx_off if k == 0 else 0
                    into.append(r[].buffer(bid) + skip, (q & 0xFFFFFFFF) - skip)
                    r[].give_back(bid)
                s[].rx_q.clear()
            s[].rx_off = 0
        else:
            self.poller.deregister(fd, s[].has_write)
        s[].leaving = False
        self._recycle(addr)
        self.open_sources -= 1
        return fd

    # ---------------------------------------------------------------- io_uring

    def _op_new(mut self, kind: Int, src: Int) -> Int:
        """An op record for `src`: its index."""
        var i: Int
        if len(self.op_free) > 0:
            i = self.op_free.pop()
        else:
            i = len(self.ops)
            self.ops.append(_Op(0, 0, 0, 0))
            self.op_bufs.append(ByteBuf(0))
            self.op_next.append(ByteBuf(0))
        self.op_seq += 1
        self.ops[i] = _Op(kind, src, src_at(src)[].gen if src != 0 else 0, self.op_seq & 0xFFFFFFFF)
        self.ops_live += 1
        return i

    @always_inline
    def _op_data(self, i: Int) -> UInt64:
        """The user data an op's entry carries: its sequence and index."""
        return (UInt64(self.ops[i].seq) << 32) | UInt64(i)

    def _op_free(mut self, i: Int):
        self.ops[i].kind = 0
        self.op_free.append(i)
        self.ops_live -= 1

    def _sqe(mut self) -> Int:
        """A submission entry, submitting what's queued first if the queue
        is full."""
        var r = _ring_at(self.ring)
        var e = r[].sqe()
        if e == 0:
            _ = self._submit()
            e = r[].sqe()
        return e

    def _submit(mut self) -> Int:
        """The ring's `submit`. What's queued has gone, so none of it is left
        for a wait to count on (`tx_now`)."""
        self.tx_now = 0
        return _ring_at(self.ring)[].submit()

    def _arm_recv(mut self, src: Int):
        """A receive for `src`, into a buffer the kernel picks when data
        comes."""
        var s = src_at(src)
        var e = self._sqe()
        if e == 0:
            self.rx_retry.append(src)
            return
        var i = self._op_new(_OP_RECV, src)
        sqe_set(e, OP_RECV, s[].fd, 0, 0, self._op_data(i))
        sqe_flags(e, SQE_BUFFER_SELECT)
        sqe_buf_group(e, _BUF_GROUP)
        if self.multishot:
            sqe_ioprio(e, RECV_MULTISHOT)
        s[].rx_op = i + 1
        s[].rx_stop = False

    def uring_queued(self, src: Int) -> Int:
        """The bytes an io_uring source has received and not yet given to `uring_recv`."""
        var s = src_at(src)
        var n = s[].rx_hold.readable() - s[].rx_off
        for k in range(len(s[].rx_q)):
            n += s[].rx_q[k] & 0xFFFFFFFF
        return n

    def uring_recv(mut self, src: Int, dst: Int, room: Int) -> Int:
        """`TcpTransport.recv` for an io_uring source: bytes received, 0 at
        end of input, an error code, or URING_NOT_YET (a receive is then armed,
        unless one is)."""
        var s = src_at(src)
        var held = 0
        if s[].rx_hold.readable() > 0:
            # What was moved out of the ring came first.
            held = min(room, s[].rx_hold.readable())
            copy_bytes(dst, s[].rx_hold.read_ptr(), held)
            s[].rx_hold.consume(held)
            if s[].rx_hold.readable() == 0:
                self.bufs.give(s[].rx_hold)
            if held == room or len(s[].rx_q) == 0:
                return held
        if len(s[].rx_q) > 0:
            var r = _ring_at(self.ring)
            var n = held
            var k = 0
            while k < len(s[].rx_q) and n < room:
                var q = s[].rx_q[k]
                var bid = q >> 32
                var left = (q & 0xFFFFFFFF) - s[].rx_off
                var c = min(left, room - n)
                copy_bytes(dst + n, r[].buffer(bid) + s[].rx_off, c)
                n += c
                if c == left:
                    r[].give_back(bid)
                    s[].rx_off = 0
                    k += 1
                else:
                    s[].rx_off += c
            if k > 0:
                _drop_front(s[].rx_q, k)
            return n
        if s[].rx_end != 1:
            return s[].rx_end
        if s[].rx_op == 0:
            self._arm_recv(src)
        s[].readable = False
        return URING_NOT_YET

    def uring_send(mut self, src: Int, data: Int, n: Int) -> Int:
        """`TcpTransport.send` for an io_uring source: how many bytes it took
        (queued, write-behind: module docs), an error code (a send failed),
        or URING_NOT_YET (the queue is full; the writer is woken as
        sends finish)."""
        var s = src_at(src)
        if s[].tx_err != 0:
            return s[].tx_err
        var room = _TX_HIGH - s[].tx_pend.readable()
        if room <= 0 and self._tx_through(src):
            room = _TX_HIGH
        if s[].tx_err != 0:
            return s[].tx_err
        if room <= 0:
            s[].writable = False
            s[].tx_full = True
            return URING_NOT_YET
        var k = min(n, room)
        self.bufs.take(s[].tx_pend, k)
        s[].tx_pend.append(data, k)
        self.turn_bytes += k
        self._tx_kick(src)
        return k

    def uring_send_buf(mut self, src: Int, mut buf: ByteBuf) -> Int:
        """`uring_send` of a whole buffer's unread bytes, taking them out of
        it: by making it the queue when nothing is queued (no copy; `buf`
        comes back empty, with storage from the pool), else as
        `uring_send` (`buf` consumed by what was taken; always for less
        than _SWAP_MIN or more than _TX_HIGH). How many bytes, an error
        code, or URING_NOT_YET."""
        var s = src_at(src)
        if s[].tx_err != 0:
            return s[].tx_err
        var n = buf.readable()
        if n == 0:
            return 0
        if s[].tx_pend.readable() == 0 and n >= _SWAP_MIN and n <= _TX_HIGH:
            # (A larger buffer goes through the copy, which takes what fits:
            # the queue stays within _TX_HIGH, as URING_TX_SLACK promises.)
            swap(s[].tx_pend, buf)
            self.bufs.take(buf, 4096)
            buf.clear()
            self.turn_bytes += n
            self._tx_kick(src)
            return n
        var k = self.uring_send(src, buf.read_ptr(), n)
        if k > 0:
            buf.consume(k)
        return k

    def uring_tx_room(mut self, src: Int, n: Int) -> Int:
        """Room for `n` bytes at the end of the source's send queue, for a
        writer that fills them in place (TLS seals its records there, rather
        than sealing them in a buffer of its own and then copying): their
        address, an error code (a send failed), or URING_NOT_YET (the
        queue is full; the writer is woken as sends finish). The queue stays
        within _TX_HIGH, unless one piece alone is larger. `uring_tx_commit`
        says how many of the `n` were used and sends them."""
        var s = src_at(src)
        if s[].tx_err != 0:
            return s[].tx_err
        var held = s[].tx_pend.readable()
        if held > 0 and held + n > _TX_HIGH and self._tx_through(src):
            held = 0
        if s[].tx_err != 0:
            return s[].tx_err
        if held > 0 and held + n > _TX_HIGH:
            # Kept within _TX_HIGH: the largest buffer the pool keeps, so a full
            # queue never grows past it (a copy of all it holds, into storage
            # that then goes back to the allocator, not the pool).
            s[].writable = False
            s[].tx_full = True
            return URING_NOT_YET
        self.bufs.take(s[].tx_pend, n)
        s[].tx_pend.reserve(n)
        return s[].tx_pend.write_ptr()

    def uring_tx_commit(mut self, src: Int, used: Int):
        """After `uring_tx_room`: the first `used` bytes of the room were
        written; they go out."""
        var s = src_at(src)
        s[].tx_pend.commit(used)
        self.turn_bytes += used
        self._tx_kick(src)

    def uring_tx_expect(mut self, src: Int, n: Int):
        """A writer is about to queue `n` bytes in pieces (a batch of TLS
        records): an empty queue gets storage for them now (up to _TX_HIGH),
        so it doesn't grow piece by piece, copying what it holds each time."""
        var s = src_at(src)
        if s[].tx_err == 0:
            self.bufs.take(s[].tx_pend, min(n, _TX_HIGH), 0)

    @no_inline
    def _tx_through(mut self, src: Int) -> Bool:
        """The source's queue is full: write it to the socket now, without
        waiting, if no send is in flight ahead of it. True if all of it went:
        the queue is empty and keeps its storage, still in the cache, for what
        its writer queues next. False if not: a send is in flight, the last
        one found the socket full (`tx_wait`: this one would too), or the
        socket took a part or nothing; the rest goes as queued bytes do, by a
        send that waits for room. An error is the source's, as a failed
        send's is (`tx_err`).

        _THROUGH_MAX times at most between two trips to the ring: after that
        the queue waits for the ring, its writer for the queue, and the worker
        goes to the kernel and to its other tasks (those bytes alone are the
        turn's limit, `turn_bytes`). A writer whose peer reads as fast as it
        writes would otherwise never find a full queue, and so never give up
        its turn. The count is the source's own, not the turn's: stopping
        every writer once the turn had queued its limit cut their batches in
        two, a small send more for each, and cost a tenth of the rate where a
        worker has a core to itself (bench/README.md).

        The bytes are in order either way: nothing of this source's is in the
        kernel's hands when this writes, and what it leaves is the front of
        the queue."""
        var s = src_at(src)
        if s[].tx_op != 0 or s[].tx_wait or s[].tx_err != 0 or s[].tx_thru >= _THROUGH_MAX:
            return False
        var n = s[].tx_pend.readable()
        var k = sys_send_now(Int32(s[].fd), s[].tx_pend.read_ptr(), n)
        if k == n:
            s[].tx_pend.clear()
            s[].tx_thru += 1
            return True
        if k >= 0:
            s[].tx_pend.consume(k)
            s[].tx_wait = True
            return False
        var e = errno()
        if e == _EAGAIN:
            s[].tx_wait = True
        elif e != EINTR:
            s[].tx_err = errno_code(e)
            s[].err = True
            s[].tx_pend.clear()
        return False

    @always_inline
    def _tx_kick(mut self, src: Int):
        """The source has bytes queued: with no send in flight, its queue is
        handed to one before the next submission (`_rearm`), not now, so what
        the worker's tasks queue before then goes in the same send. (Handed
        over at once, a batch sealed record by record went as its first record
        alone and then the rest.)"""
        var s = src_at(src)
        if s[].tx_op == 0 and not s[].tx_kicked:
            s[].tx_kicked = True
            self.tx_kick.append(src)

    def _tx_issue(mut self, src: Int, now: Bool = False):
        """The source's queue handed to a send (none in flight).

        `now`: the worker is about to sleep, and the call that puts it to sleep
        submits this too. A small send is then asked not to wait for room
        (MSG_DONTWAIT): the kernel ends it within that call, sent whole, in part
        or not at all, and its completion is there before the sleep begins. So
        the sleep asks for one completion more than those (`uring_wait`), and a
        request costs one call where submitting and then sleeping cost two. A
        send that didn't go whole is finished by one that waits (`tx_wait`)."""
        var s = src_at(src)
        if s[].tx_pend.readable() == 0:
            # Written through since it was queued (`_tx_through`): its storage
            # back to the pool, as a finished send's goes.
            self.bufs.give(s[].tx_pend)
            return
        var e = self._sqe()
        if e == 0:
            s[].tx_kicked = True
            self.tx_kick.append(src)  # issued before the next submission
            return
        var i = self._op_new(_OP_SEND, src)
        swap(self.op_bufs[i], s[].tx_pend)
        # What the slot held before: nothing, or the unsent remains of a send
        # whose source closed. Those are another connection's bytes, gone here.
        self.bufs.give(s[].tx_pend)
        ref b = self.op_bufs[i]
        sqe_set(e, OP_SEND, s[].fd, b.read_ptr(), b.readable(), self._op_data(i))
        if now and not s[].tx_wait and not s[].tx_fin and b.readable() <= _NOW_MAX:
            # Without MSG_WAITALL: what went is then the completion's count on
            # every kernel (with it, a part sent is reported only since 6.1).
            # Not before a shutdown: the FIN goes when the completion is reaped,
            # which for these is after the sleep.
            sqe_op_flags(e, _MSG_NOSIGNAL | _MSG_DONTWAIT)
            self.ops[i].kind = _OP_SEND_NOW
            self.tx_now += 1
            self.now_live += 1
        else:
            sqe_op_flags(e, _MSG_NOSIGNAL | _MSG_WAITALL)
        s[].tx_op = i + 1

    @always_inline
    def ring_waits(self) -> Bool:
        """The executor's wait is the ring's (DEFER_TASKRUN): `uring_wait`."""
        return self.ring > 0 and _ring_at(self.ring)[].deferred

    def _arm_epoll(mut self):
        """A multishot poll of the epoll fd: a completion whenever it has
        events (the listener, other threads' wakes, everything not in the
        ring), so the loop can sleep in the ring alone."""
        var e = self._sqe()
        if e == 0:
            return
        var i = self._op_new(_OP_EPOLL, 0)
        sqe_set(e, OP_POLL_ADD, self.poller.native_fd(), 0, POLL_ADD_MULTI, self._op_data(i))
        sqe_op_flags(e, 1)  # POLLIN
        self.epoll_op = i + 1

    def uring_wait(mut self, timeout_ns: Int, mut woken: List[WaitToken], due: Int = -1, now: Int = 0):
        """Sleep in the ring until a completion (the epoll poll's too) or
        `timeout_ns` (< 0: no limit), then apply what completed.

        `due`: the time `timeout_ns` runs out, on the worker's clock, if the
        caller has it (and `now`, that clock at the turn's start). A timeout
        of the wait's own is set up in the kernel and taken down around every
        sleep; for a deadline more than _TICK_NS off, a timeout entry in the
        ring wakes the worker instead (`_tick`), armed when the deadline
        moves, not for every sleep."""
        var r = _ring_at(self.ring)
        r[].publish_buffers()
        var nap = timeout_ns
        var at = due
        if self.tx_now > 0 and now > 0 and (at < 0 or at > now + _TICK_NS):
            at = now + _TICK_NS  # never longer than that on the sends' count below
        if at > 0 and (nap < 0 or nap > _TICK_NS):
            nap = self._tick(at)
        elif self.tx_now > 0 and (nap < 0 or nap > _TICK_NS):
            nap = _TICK_NS
        # Sends that end within this call (`_tx_issue`) each post a completion
        # before it sleeps: one more than those, and than any not yet reaped,
        # is the first that is news.
        _ = r[].wait(1 + self.tx_now + r[].cq_ready(), nap)
        self.tx_now = 0
        self.uring_reap(woken)
        if self.now_live > 0:
            self._now_settle(woken)

    @no_inline
    def _tick(mut self, at: Int) -> Int:
        """See that the worker wakes by `at`: -1 if a timeout entry in the ring
        does (one pending that fires no later, or one queued now, to go with
        the wait's own call), else the nanoseconds left, for the wait to time
        out by itself (`at` is near after all, or no entry was free). Entries
        are relative, so the kernel's clock needn't be the worker's. One the
        deadline has moved ahead of still fires, and wakes the worker once
        for nothing."""
        if self.tick_at > 0 and self.tick_at <= at:
            return -1
        var left = at - monotonic_ns()
        if left <= _TICK_NS // 2:
            return max(left, 0)
        var e = _ring_at(self.ring)[].sqe()
        if e == 0:
            return left
        var i = self._op_new(_OP_TICK, 0)
        self.ops[i].gen = at
        self.tick_ts[0] = left // 1_000_000_000
        self.tick_ts[1] = left % 1_000_000_000
        sqe_set(e, OP_TIMEOUT, -1, Int(self.tick_ts.unsafe_ptr()), 1, self._op_data(i))
        self.tick_at = at
        return -1

    @no_inline
    def _now_settle(mut self, mut woken: List[WaitToken]):
        """After a wait, sends that were to end within it and haven't: the call
        took only some entries (the rest go now), or the completion queue was
        full. One still out once everything is submitted broke the rule the
        wait's count rests on: no more of them on this worker."""
        var r = _ring_at(self.ring)
        var tries = 0
        while self.now_live > 0 and tries < 4 and (r[].queued > 0 or r[].cq_overflowed()):
            if r[].cq_overflowed():
                _ = r[].wait_events(0, 0)
            _ = self._submit()
            self.uring_reap(woken)
            tries += 1
        if self.now_live > 0 and r[].queued == 0:
            self.now_ok = False

    def _cancel_op(mut self, target: Int):
        _ = self._try_cancel_op(target)

    def _try_cancel_op(mut self, target: Int) -> Bool:
        """Cancel the operation `target` (an op index); its last completion
        says when it's over."""
        var e = self._sqe()
        if e == 0:
            return False
        var i = self._op_new(_OP_CANCEL, 0)
        # The target's user data goes in addr (liburing's prep_cancel64).
        sqe_set(e, OP_ASYNC_CANCEL, -1, 0, 0, self._op_data(i))
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=e + 16)[] = self._op_data(target)
        return True

    def _linger_send(mut self, fd: Int, mut bytes: ByteBuf) -> Bool:
        """A send of `bytes` on a closed source's lingering fd; False if no
        entry was free."""
        var e = self._sqe()
        if e == 0:
            return False
        var i = self._op_new(_OP_LINGER, 0)
        self.ops[i].src = fd
        swap(self.op_bufs[i], bytes)
        ref b = self.op_bufs[i]
        sqe_set(e, OP_SEND, fd, b.read_ptr(), b.readable(), self._op_data(i))
        sqe_op_flags(e, _MSG_NOSIGNAL | _MSG_WAITALL)
        return True

    def _linger_end(mut self, fd: Int):
        """A lingering fd's queue is sent (or failed, or timed out)."""
        _ = sys_close(Int32(fd))
        var k = 0
        while k < len(self.lingers):
            if self.lingers[k] == fd:
                self.lingers[k] = self.lingers[len(self.lingers) - 2]
                self.lingers[k + 1] = self.lingers[len(self.lingers) - 1]
                _ = self.lingers.pop()
                _ = self.lingers.pop()
                return
            k += 2

    def _linger_live(self, fd: Int) -> Bool:
        """The lingering fd's deadline hasn't passed (it wasn't cancelled)."""
        var k = 0
        while k < len(self.lingers):
            if self.lingers[k] == fd:
                return self.lingers[k + 1] >= 0
            k += 2
        return False

    def uring_peek(mut self, src: Int) -> Int:
        """What a read would find, without taking it (`sys_peek`'s answer for
        an io_uring source): PEEK_DATA-like 1 (bytes queued), 0 (end of
        input or an error), URING_NOT_YET (a receive is armed, so its
        completion wakes the reader)."""
        var s = src_at(src)
        if len(s[].rx_q) > 0 or s[].rx_hold.readable() > 0:
            return 1
        if s[].rx_end != 1:
            return 0
        if s[].rx_op == 0:
            self._arm_recv(src)
        return URING_NOT_YET

    def uring_shutdown(mut self, src: Int):
        """`TcpStream.shutdown_write` for an io_uring source: the FIN now, or
        once what's queued is sent (as the kernel queues it behind a socket's
        buffered bytes)."""
        var s = src_at(src)
        if s[].tx_op == 0 and s[].tx_pend.readable() == 0:
            _ = sys_shutdown(Int32(s[].fd), SHUT_WR)
        else:
            s[].tx_fin = True

    def _uring_forget(mut self, src: Int) -> Bool:
        """`src` is closing: its receive in flight is cancelled (else it holds
        the socket), its buffered bytes go back to the ring. With a send in
        flight the fd lingers (True: the caller doesn't close it); otherwise
        what's queued is submitted now, before the fd (and its number, which
        an entry names) can be reused."""
        var s = src_at(src)
        if self.ring <= 0:
            return False
        var r = _ring_at(self.ring)
        for k in range(len(s[].rx_q)):
            r[].give_back(s[].rx_q[k] >> 32)
        s[].rx_q.clear()
        s[].rx_off = 0
        self.bufs.give(s[].rx_hold)
        if s[].rx_op != 0:
            self._cancel_op(s[].rx_op - 1)
            s[].rx_op = 0
            s[].rx_stop = False
        if s[].tx_op == 0 and s[].tx_err == 0 and s[].tx_pend.readable() > 0:
            self._tx_issue(src)  # queued since the last submission: it goes first
        var lingering = False
        var unsure = s[].tx_op != 0 and self.ops[s[].tx_op - 1].kind == _OP_SEND_NOW
        if s[].tx_op != 0 and s[].tx_err == 0 and (s[].tx_pend.readable() > 0 or unsure):
            # More queued behind the send in flight: that send becomes the
            # fd's, and closes the fd once the rest is sent. (With nothing
            # behind it the fd closes now: the kernel keeps the socket for
            # the submitted send, then closes it, FIN after the bytes. Not a
            # send that doesn't wait for room, which may come back unsent:
            # none is in flight while tasks run, but one that were lingers.)
            var i = s[].tx_op - 1
            if unsure:
                self.now_live -= 1
            self.ops[i].kind = _OP_LINGER
            self.ops[i].src = s[].fd
            self.ops[i].gen = 0
            swap(self.op_next[i], s[].tx_pend)
            var due = monotonic_ns() + _LINGER_NS
            self.lingers.append(s[].fd)
            self.lingers.append(due)
            self.linger_next = min(self.linger_next, due)
            lingering = True
        if s[].tx_op != 0 and not lingering:
            self.orphans += 1
            var i = s[].tx_op - 1
            if self.ops[i].kind == _OP_SEND:
                # Close the fd as before. If the last write still hasn't
                # completed by the deadline, cancel by operation, never fd.
                var due = monotonic_ns() + _LINGER_NS
                self.ops[i].kind = _OP_ORPHAN
                self.ops[i].src = 0
                self.ops[i].gen = due
                self.linger_next = min(self.linger_next, due)
        s[].tx_op = 0
        self.bufs.give(s[].tx_pend)
        s[].tx_err = 0
        s[].tx_fin = False  # a lingering fd's close sends it
        if not lingering and r[].queued > 0:
            _ = self._submit()
        return lingering

    def uring_settle(mut self):
        """What's queued goes, and closed sources' sends finish (a GOAWAY, a
        close_notify): for a second at most, as the kernel sends a closed
        socket's buffered bytes on its own. For when the executor stops
        polling (its run ends: the kernel cancels a thread's operations
        when it exits) and for `teardown`."""
        if self.ring <= 0:
            return
        var r = _ring_at(self.ring)
        var drained = List[WaitToken]()
        var until = monotonic_ns() + 1_000_000_000
        self._rearm()  # queues not yet handed to a send
        while (len(self.lingers) > 0 or r[].queued > 0 or self.orphans > 0) and monotonic_ns() < until:
            r[].publish_buffers()
            if r[].submit() < 0:
                return  # not the ring's thread (SINGLE_ISSUER): nothing to drive
            self.uring_reap(drained)
            if len(self.lingers) > 0 or r[].queued > 0 or self.orphans > 0:
                _ = r[].wait_events(1, 1_000_000)

    def uring_before_poll(mut self, mut woken: List[WaitToken], lazy: Bool = False) -> Bool:
        """Before the executor polls: completions reaped (their waiters added
        to `woken`), receives to arm again armed (ENOBUFS, or stopped for a
        reader behind), sends put off issued, and every queued entry handed
        to the kernel. Nothing reaped may leave work undone while the
        executor sleeps (a lingering fd's next send, a receive to arm
        again), so this goes round until none is left (a few rounds at most;
        past that the poll mustn't block either). True if something was
        woken or work is left (the poll then mustn't block).

        `lazy`: the caller sleeps in the ring next (`uring_wait`) if this says
        it may. With nothing found to do but that, the entries stay queued for
        the wait's own call to submit, their sends not waiting for room
        (`_tx_issue`): one call a sleep, where submitting first made two."""
        if self.ring <= 0:
            return False
        var before = len(woken)
        var r = _ring_at(self.ring)
        if (len(self.lingers) > 0 or self.orphans > 0) and monotonic_ns() >= self.linger_next:
            self._linger_check()
        self._rx_sweep()
        var rounds = 0
        while True:
            self.uring_reap(woken)
            if r[].cq_overflowed():
                # Completions the full queue couldn't take wait in the kernel.
                _ = r[].wait_events(0, 0)
                self.uring_reap(woken)
            # Only with room for every send: an entry that had to submit the
            # rest to find a place would leave completions behind it unreaped.
            var sleep = (
                lazy and self.now_ok and len(woken) == before and not self.epoll_ready
                and len(self.rx_retry) == 0 and r[].cq_ready() == 0 and len(self.tx_kick) <= r[].room()
            )
            self._rearm(sleep)
            r[].publish_buffers()
            self.turn_bytes = 0
            if sleep:
                return False
            _ = self._submit()
            rounds += 1
            var left = r[].queued > 0 or r[].cq_ready() > 0 or len(self.rx_retry) > 0 or len(self.tx_kick) > 0
            if not left or rounds == 4:
                break
        return len(woken) > before or r[].queued > 0 or r[].cq_ready() > 0 or len(self.rx_retry) > 0 or len(self.tx_kick) > 0

    def _rearm(mut self, now: Bool = False):
        """Receives to arm again, and sends that found the submission queue
        full, armed and issued now (`now`: as `_tx_issue`'s)."""
        # Each queue may grow as we walk it. Visit just the original
        # entries. Anything requeued after a full submission queue stays
        # in order for the next pass.
        var retry = len(self.rx_retry)
        if retry > 0:
            for k in range(retry):
                var src = self.rx_retry[k]
                var s = src_at(src)
                if (
                    s[].open and s[].uring and s[].rx_op == 0 and len(s[].rx_q) == 0 and s[].rx_hold.readable() == 0
                    and s[].rx_end == 1 and not s[].leaving
                ):
                    self._arm_recv(src)
            _drop_front(self.rx_retry, retry)
        var kicked = len(self.tx_kick)
        if kicked > 0:
            for k in range(kicked):
                var src = self.tx_kick[k]
                var s = src_at(src)
                s[].tx_kicked = False
                s[].tx_thru = 0
                if s[].open and s[].uring and s[].tx_op == 0 and s[].tx_err == 0:
                    self._tx_issue(src, now)
            _drop_front(self.tx_kick, kicked)

    def _rx_sweep(mut self):
        """Before the executor polls: ring buffers a source has held unread for
        `_RX_AGE` sweeps go back to the ring, their bytes kept on the source
        (`rx_hold`). The ring's buffers are the worker's, a fixed number for all
        its connections: a connection that isn't reading (its handler waits on
        something else, its client isn't taking the response) would otherwise
        keep up to `_RX_QMAX` of them, a byte in each if its peer sends them so,
        and a few hundred such connections left none for anyone else."""
        self.sweeps += 1
        var n = len(self.rx_live)
        if n == 0:
            return
        var keep = 0
        for k in range(n):
            var src = self.rx_live[k]
            var s = src_at(src)
            if not s[].open or not s[].uring or len(s[].rx_q) == 0:
                s[].rx_listed = False
                continue
            if self.sweeps - s[].rx_turn >= _RX_AGE:
                self._rx_move(src)
                s[].rx_listed = False
                continue
            self.rx_live[keep] = src
            keep += 1
        self.rx_live.shrink(keep)

    def _rx_move(mut self, src: Int):
        var s = src_at(src)
        var r = _ring_at(self.ring)
        var total = -s[].rx_off
        for k in range(len(s[].rx_q)):
            total += s[].rx_q[k] & 0xFFFFFFFF
        self.bufs.take(s[].rx_hold, s[].rx_hold.readable() + total)
        for k in range(len(s[].rx_q)):
            var q = s[].rx_q[k]
            var bid = q >> 32
            var skip = s[].rx_off if k == 0 else 0
            s[].rx_hold.append(r[].buffer(bid) + skip, (q & 0xFFFFFFFF) - skip)
            r[].give_back(bid)
        s[].rx_q.clear()
        s[].rx_off = 0
        if s[].rx_hold.readable() >= _RX_HOLD_MAX and s[].rx_op != 0 and not s[].rx_stop:
            # The reader is behind: stop receiving until it catches up.
            self._cancel_op(s[].rx_op - 1)
            s[].rx_stop = True

    def _linger_check(mut self):
        """Cancel the sends of lingering fds past their deadline (a peer not
        reading); their completions close the fds."""
        var now = monotonic_ns()
        var next = _NO_LINGER
        var k = 0
        while k < len(self.lingers):
            if self.lingers[k + 1] >= 0 and self.lingers[k + 1] <= now:
                var e = self._sqe()
                if e == 0:
                    return  # the queue's full: `linger_next` stays, so next turn
                var i = self._op_new(_OP_CANCEL, 0)
                sqe_set(e, OP_ASYNC_CANCEL, self.lingers[k], 0, 0, self._op_data(i))
                sqe_op_flags(e, _CANCEL_FD | _CANCEL_ALL)
                self.lingers[k + 1] = -1
            elif self.lingers[k + 1] >= 0:
                next = min(next, self.lingers[k + 1])
            k += 2
        if self.orphans > 0:
            for j in range(len(self.ops)):
                if self.ops[j].kind != _OP_ORPHAN or self.ops[j].gen < 0:
                    continue
                if self.ops[j].gen > now:
                    next = min(next, self.ops[j].gen)
                elif self._try_cancel_op(j):
                    self.ops[j].gen = -1
                else:
                    return  # no submission slot, retry next turn
        self.linger_next = next

    def poll_timeout(self, timeout_ns: Int) -> Int:
        """A wait's `timeout_ns` (< 0: none), cut short if a lingering send
        comes due first: nothing else need wake a quiet worker to cancel it."""
        if (len(self.lingers) == 0 and self.orphans == 0) or self.linger_next == _NO_LINGER:
            return timeout_ns
        var left = max(self.linger_next - monotonic_ns(), 0)
        return left if timeout_ns < 0 else min(timeout_ns, left)

    def uring_reap(mut self, mut woken: List[WaitToken]):
        """Apply every completion waiting: a receive's bytes (or end, or
        error) to its source, a send's count; waiters woken."""
        if self.ring <= 0:
            return
        var r = _ring_at(self.ring)
        self.out_of_buffers = False
        while True:
            var n = r[].cq_ready()
            if n == 0:
                break
            for k in range(n):
                var ud = r[].cqe_user_data(k)
                var res = r[].cqe_res(k)
                var flags = r[].cqe_flags(k)
                var i = Int(ud & 0xFFFFFFFF)
                if i >= len(self.ops) or UInt64(self.ops[i].seq) != (ud >> 32) or self.ops[i].kind == 0:
                    self._give_back(flags)
                    continue
                var op = self.ops[i]
                var more = (op.kind == _OP_RECV or op.kind == _OP_EPOLL) and (flags & CQE_F_MORE) != 0
                if not more:
                    self._op_free(i)  # a multishot receive's lasts until its last
                if op.kind == _OP_RECV:
                    self._reap_recv(i, op, res, flags, more, woken)
                elif op.kind == _OP_SEND:
                    self._reap_send(i, op, res, woken)
                elif op.kind == _OP_ORPHAN:
                    self.orphans -= 1
                    self._op_buf_back(i)
                elif op.kind == _OP_SEND_NOW:
                    self.now_live -= 1
                    self._reap_send(i, op, res, woken)
                elif op.kind == _OP_TICK:
                    if self.tick_at == op.gen:
                        self.tick_at = 0
                elif op.kind == _OP_LINGER:
                    self._reap_linger(i, op.src, res)
                elif op.kind == _OP_EPOLL:
                    self._reap_epoll(more)
            r[].cq_advance(n)
            self.reaps += 1
        if self.out_of_buffers:
            r[].grow_buffers()

    @always_inline
    def _give_back(mut self, flags: Int):
        """The provided buffer a completion carries, if it does, to the ring."""
        if (flags & CQE_F_BUFFER) != 0:
            _ring_at(self.ring)[].give_back(flags >> 16)

    @always_inline
    def _live(self, op: _Op) -> Bool:
        """The operation's source hasn't closed since it began."""
        return op.src != 0 and src_at(op.src)[].gen == op.gen and src_at(op.src)[].open

    @always_inline
    def _reap_recv(mut self, i: Int, op: _Op, res: Int, flags: Int, more: Bool, mut woken: List[WaitToken]):
        if not self._live(op):
            self._give_back(flags)
            return
        var s = src_at(op.src)
        if not more and s[].rx_op == i + 1:
            s[].rx_op = 0
            s[].rx_stop = False
        if s[].g_rec != 0:
            # Bytes first (a further request): the guard is off, unless its
            # owner has to read them to tell (`guard_with_check`), which it
            # is asked to once they are queued. The end of input, or an
            # error, with nothing queued before it: the client left.
            if res > 0 or len(s[].rx_q) > 0 or s[].rx_hold.readable() > 0:
                if s[].g_ctx != 0:
                    woken.append(WaitToken(op.src, s[].gen, GUARD_ASK_SEQ))
                else:
                    s[].g_rec = 0
            elif res == 0 or (res < 0 and res != -_ENOBUFS and res != -_ECANCELED and res != -_EINVAL):
                woken.append(WaitToken(s[].g_rec, s[].g_gen, GUARD_SEQ))
                s[].g_rec = 0
        if res > 0 and (flags & CQE_F_BUFFER) != 0:
            s[].rx_q.append(((flags >> 16) << 32) | res)
            if len(s[].rx_q) == 1:
                s[].rx_turn = self.sweeps
            if not s[].rx_listed:
                s[].rx_listed = True
                self.rx_live.append(op.src)
            if more and (len(s[].rx_q) > _RX_QMAX or s[].rx_hold.readable() >= _RX_HOLD_MAX) and not s[].rx_stop:
                # The reader is behind: stop receiving until it
                # catches up (it arms a receive again when empty).
                self._cancel_op(i)
                s[].rx_stop = True
        elif res == 0:
            s[].rx_end = 0
            s[].hup = True
        elif res == -_ENOBUFS or res == -_ECANCELED:
            # Out of buffers, or stopped for a reader behind:
            # armed again before the next submission if nothing
            # is queued (else the reader arms it when it's read).
            self.out_of_buffers = self.out_of_buffers or res == -_ENOBUFS
            if not s[].leaving:
                if len(s[].rx_q) == 0 and s[].rx_hold.readable() == 0 and s[].rx_op == 0:
                    self.rx_retry.append(op.src)
                return
            # (A descriptor on its way to another worker: no receive is armed again,
            # and its reader hears that this one is over.)
        elif res == -_EINVAL and self.multishot:
            self.multishot = False  # a kernel without multishot receives
            if not s[].leaving:
                self.rx_retry.append(op.src)
                return
        else:
            self._give_back(flags)
            s[].rx_end = errno_code(-res)
            s[].err = True
        s[].readable = True
        if s[].r_rec != 0:
            woken.append(s[].take_reader())

    def _op_buf_back(mut self, i: Int):
        """An operation's finished: its slot, kept for the next, holds no storage."""
        var done = ByteBuf(0)
        swap(done, self.op_bufs[i])
        self.bufs.give(done)

    @always_inline
    def _reap_send(mut self, i: Int, op: _Op, res: Int, mut woken: List[WaitToken]):
        if not self._live(op):
            self.orphans -= 1  # its source closed meanwhile
            self._op_buf_back(i)
            return
        var s = src_at(op.src)
        s[].tx_op = 0
        ref b = self.op_bufs[i]
        # A send that doesn't wait for room (`_tx_issue`) found none: nothing went.
        var sent = 0 if res == -_EAGAIN else res
        if sent < 0:
            s[].tx_err = errno_code(-res)
            s[].err = True
            s[].tx_pend.clear()
        elif sent < b.readable():
            # Short (no room for all of it; or a signal, despite MSG_WAITALL):
            # the rest first, by a send that waits.
            s[].tx_wait = True
            b.consume(sent)
            b.append(s[].tx_pend.read_ptr(), s[].tx_pend.readable())
            swap(b, s[].tx_pend)
        else:
            s[].tx_wait = False
        self._op_buf_back(i)
        if s[].tx_pend.readable() == 0:
            self.bufs.give(s[].tx_pend)
        if s[].tx_err == 0:
            self._tx_issue(op.src)
        if s[].tx_fin and s[].tx_op == 0:
            s[].tx_fin = False
            _ = sys_shutdown(Int32(s[].fd), SHUT_WR)
        s[].writable = True
        if (s[].tx_full or s[].tx_err != 0) and (s[].w_rec != 0 or s[].rr_rec != 0):
            s[].tx_full = False
            if s[].w_rec != 0:
                woken.append(s[].take_writer())
            if s[].rr_rec != 0:
                woken.append(s[].take_reader_room())

    def _reap_linger(mut self, i: Int, fd: Int, res: Int):
        var queued = ByteBuf(64)
        swap(queued, self.op_next[i])
        # (-EAGAIN: it began as a send that doesn't wait for room, and found none.)
        var sent = 0 if res == -_EAGAIN else res
        if sent >= 0 and sent < self.op_bufs[i].readable():
            self.op_bufs[i].consume(sent)
            self.op_bufs[i].append(queued.read_ptr(), queued.readable())
            swap(queued, self.op_bufs[i])
        self._op_buf_back(i)
        var go_on = sent >= 0 and queued.readable() > 0 and self._linger_live(fd) and not self.tearing
        if go_on:
            go_on = self._linger_send(fd, queued)
        if not go_on:
            self._linger_end(fd)

    def _reap_epoll(mut self, more: Bool):
        self.epoll_ready = True
        if not more:
            self.epoll_op = 0
            if not self.tearing:
                self._arm_epoll()  # ended (it can): again

    def _recycle(mut self, addr: Int):
        var s = src_at(addr)
        s[].gen += 1
        s[].open = False
        s[].fd = -1
        s[].next_free = self._free
        self._free = addr

    def teardown(mut self):
        if self.ring > 0:
            var r = _ring_at(self.ring)
            var drained = List[WaitToken]()
            self.uring_settle()
            # Then cancel what's in flight and let it finish before the
            # memory it reads or fills goes.
            self.tearing = True
            # Timeout entries aren't waited for (not every kernel's cancel
            # reaches them): the ring's end takes them.
            for i in range(len(self.ops)):
                if self.ops[i].kind == _OP_TICK:
                    self._op_free(i)
            self.tick_at = 0
            var e = self._sqe()
            if e != 0:
                sqe_set(e, OP_ASYNC_CANCEL, -1, 0, 0, 0)
                sqe_op_flags(e, _CANCEL_ANY | _CANCEL_ALL)
            var tries = 0
            if r[].submit() < 0:
                # Not the ring's thread (SINGLE_ISSUER): that thread has
                # exited, and the kernel cancelled its operations then.
                tries = 1000
            while self.ops_live > 0 and tries < 1000:
                self.uring_reap(drained)
                _ = r[].submit()
                if self.ops_live > 0:
                    _ = r[].wait_events(1, 10_000_000)
                tries += 1
            while len(self.lingers) > 0:
                self._linger_end(self.lingers[0])
            r.unsafe_deinit_pointee()
            dealloc(ThinAllocation(unsafe_owned_ptr=r).unsafe_with_layout(Layout[Uring].single()))
            self.ring = 0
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


comptime GUARD_SEQ = -7
"""A woken token with this wait sequence is a guard's (`guard_on_hangup`):
its task is to be cancelled, not woken (`wake_io` in the executor)."""
comptime GUARD_ASK_SEQ = -8
"""A woken token with this wait sequence asks a guard's owner what the
bytes that came were (`guard_with_check`); its `rec` and `gen` are the
source's, not a task's (`guard_ask`)."""

comptime GuardCheck = def(Int) thin -> Int
"""What a guard's owner makes of the bytes that came (`guard_with_check`),
given its context: one of the three below."""
comptime GUARD_KEEP = 0
"""Nothing to tell yet (part of a record): the guard stays."""
comptime GUARD_OFF = 1
"""A further request's bytes: the guard is off."""
comptime GUARD_LEFT = 2
"""The end of the peer's input: the task is cancelled."""


def _guard_unasked(ctx: Int) -> Int:
    return GUARD_OFF


def guard_on_hangup(src: Int, rec: Int, gen: Int):
    """While a task works for a connection without waiting on its socket (an
    async handler in the connection's own task): if the peer closes its side
    or the connection fails, cancel the task, as a watching connection
    cancels its handler's task (`mojo_http/http/server.mojo`). Bytes that
    arrive first take the guard off: they are a further request, answered in
    turn. `rec` 0 takes it off."""
    var s = src_at(src)
    s[].g_rec = rec
    s[].g_gen = gen
    s[].g_ctx = 0


def guard_with_check(src: Int, rec: Int, gen: Int, check: GuardCheck, ctx: Int):
    """`guard_on_hangup` for a connection whose bytes the socket cannot
    tell apart: over TLS a peer that leaves sends a record (close_notify),
    and may leave its side of the connection open. When bytes come,
    `check(ctx)` reads them and says what they were (`GUARD_KEEP`,
    `GUARD_OFF`, `GUARD_LEFT`). It is called on the worker, between tasks,
    once the bytes are there to read; the guarded task is not running."""
    var s = src_at(src)
    s[].g_rec = rec
    s[].g_gen = gen
    s[].g_check = check
    s[].g_ctx = ctx


@no_inline
def guard_ask(src: Int, gen: Int) -> WaitToken:
    """Bytes came for a source guarded with a check (`GUARD_ASK_SEQ`): ask
    its owner. The token of the task to cancel, or one with `rec` 0."""
    var s = src_at(src)
    if not s[].open or s[].gen != gen or s[].g_rec == 0 or s[].g_ctx == 0:
        return WaitToken(0, 0, 0)  # closed, or the guard taken off, since
    var verdict = s[].g_check(s[].g_ctx)
    if verdict == GUARD_KEEP or s[].g_rec == 0:
        return WaitToken(0, 0, 0)
    var tok = WaitToken(s[].g_rec, s[].g_gen, GUARD_SEQ)
    s[].g_rec = 0
    if verdict == GUARD_LEFT:
        return tok
    return WaitToken(0, 0, 0)


@no_inline
def _guard_check(src: Int, mut woken: List[WaitToken]):
    """The socket of a guarded source is ready (epoll): a peek tells bytes
    from the end of input or a failure (the task cancelled). Bytes are a
    further request's (the guard off), unless the guard has a check: then
    its owner is asked what they were, once this round's events are in."""
    var s = src_at(src)
    var p = sys_peek(c_int(s[].fd))
    if p == PEEK_NONE:
        return
    if p == PEEK_EOF or p == PEEK_ERROR:
        woken.append(WaitToken(s[].g_rec, s[].g_gen, GUARD_SEQ))
    elif s[].g_ctx != 0:
        woken.append(WaitToken(src, s[].gen, GUARD_ASK_SEQ))
        return
    s[].g_rec = 0


def dispatch_events(io_addr: Int, n: Int, mut woken: List[WaitToken]):
    """Apply `n` polled events to their sources; collect tokens to wake."""
    var io = Pointer[IoDriver, MutUntrackedOrigin](unsafe_from_address=io_addr)
    var i = 0
    while i < n:
        var token = io[].poller.token(i)
        if token != 0 and src_at(token)[].is_ring:
            io[].uring_reap(woken)
        elif token != 0:
            var s = src_at(token)
            if s[].open:
                var r = io[].poller.readiness(i)
                if s[].g_rec != 0 and (r & (READABLE | HANGUP | ERROR)) != 0:
                    _guard_check(token, woken)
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
                if s[].writable and s[].rr_rec != 0:
                    woken.append(s[].take_reader_room())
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

comptime URING_NOT_YET = -(1 << 59)
"""A `uring_*` operation can't go on yet (a value no error code has)."""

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
