"""io_uring, by hand (Linux): one ring, its submission and completion
queues mapped in, and a provided-buffer ring for multishot receives.

    var r = Uring(4096, 16384)                 # raises if the kernel won't
    r.setup_buffers(2048, 4096, group=1, start=128)  # what multishot recvs fill
    var e = r.sqe()                            # a zeroed entry, or 0: full
    sqe_set(e, OP_RECV, fd, 0, 0, user_data)   # ...flags, group, ioprio
    r.submit()                                 # all queued, one syscall
    var n = r.cq_ready()
    for i in range(n): r.cqe_user_data(i), r.cqe_res(i), r.cqe_flags(i)
    r.cq_advance(n)

Only one thread drives a ring (the worker's). A ring the event loop waits
in (`Uring(..., main_wait=True)`: the executor blocks in `wait`, not in
epoll) is made with SINGLE_ISSUER and DEFER_TASKRUN (6.1): completions
are run in batches inside io_uring_enter, never by interrupting the
thread, and SQ_TASKRUN (`work_waiting`) says when some are pending. Any
other ring (a loop that waits elsewhere, as a host's does for the ASGI
bridge: DEFER_TASKRUN's completions don't wake an epoll of the ring's fd
in time) gets COOP_TASKRUN (5.19): posted at the thread's next kernel
entry. Entries are published in one tail store when submitted, not one
each. With SINGLE_ISSUER every call fails (EEXIST) from another thread:
`submit` and `wait` then return that, and callers give up waiting. The layouts are the kernel's
(include/uapi/linux/io_uring.h): io_uring_params' offsets in u32s, a
64-byte submission entry, a 16-byte completion, 16-byte provided-buffer
entries whose ring keeps its tail in the first entry's last u16.
"""

from std.atomic import Atomic, Ordering
from std.ffi import c_int, external_call
from std.memory import unsafe_memset
from std.sys.info import CompilationTarget
from std.time import sleep

from .socket import errno

comptime SYS_IO_URING_SETUP = 425
comptime SYS_IO_URING_ENTER = 426
comptime SYS_IO_URING_REGISTER = 427
"""The same numbers on x86-64 and arm64 (asm-generic)."""

comptime OP_NOP = 0
comptime OP_ASYNC_CANCEL = 14
comptime OP_SEND = 26
comptime OP_RECV = 27

comptime SQE_BUFFER_SELECT = 1 << 5
comptime RECV_MULTISHOT = 1 << 1
"""In the entry's ioprio, for OP_RECV."""

comptime CQE_F_BUFFER = 1 << 0
comptime CQE_F_MORE = 1 << 1

comptime ENTER_GETEVENTS = 1
comptime SETUP_CQSIZE = 1 << 3
comptime SETUP_SUBMIT_ALL = 1 << 7
comptime SETUP_COOP_TASKRUN = 1 << 8
comptime SETUP_TASKRUN_FLAG = 1 << 9
comptime SETUP_SINGLE_ISSUER = 1 << 12
comptime SETUP_DEFER_TASKRUN = 1 << 13
comptime SQ_TASKRUN = 1 << 2
"""In the submission ring's flags: deferred completions wait to be run."""
comptime ENTER_EXT_ARG = 1 << 3
comptime OP_POLL_ADD = 6
comptime OP_TIMEOUT = 11
comptime POLL_ADD_MULTI = 1 << 0
"""In a poll's len: multishot (a completion per wakeup, F_MORE while it
lasts)."""
comptime SQ_CQ_OVERFLOW = 1 << 1
"""In the submission ring's flags: completions wait in the kernel."""
comptime FEAT_SINGLE_MMAP = 1 << 0
comptime REGISTER_PBUF_RING = 22

comptime SQE_SIZE = 64
comptime CQE_SIZE = 16

comptime _OFF_SQ_RING = 0
comptime _OFF_CQ_RING = 0x8000000
comptime _OFF_SQES = 0x10000000


@always_inline
def _u32(addr: Int) -> UInt32:
    return Pointer[UInt32, ImmUntrackedOrigin](unsafe_from_address=addr)[]


@always_inline
def _acquire(addr: Int) -> UInt32:
    return Atomic[UInt32].load[ordering=Ordering.ACQUIRE](Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=addr))


@always_inline
def _release(addr: Int, v: UInt32):
    Atomic[UInt32].store[ordering=Ordering.RELEASE](Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=addr), v)


@always_inline
def _release16(addr: Int, v: UInt16):
    Atomic[UInt16].store[ordering=Ordering.RELEASE](Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=addr), v)


@always_inline
def _put8(addr: Int, v: Int):
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=addr)[] = UInt8(v)


@always_inline
def _put16(addr: Int, v: Int):
    Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=addr)[] = UInt16(v)


@always_inline
def _put32(addr: Int, v: Int):
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=addr)[] = UInt32(v)


@always_inline
def _put64(addr: Int, v: UInt64):
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=addr)[] = v


def sqe_set(e: Int, op: Int, fd: Int, addr: Int, length: Int, user_data: UInt64):
    """Fill the zeroed entry at `e`: opcode, fd, buffer, length, user data
    (the flags, ioprio, buffer group and op flags stay 0 unless set)."""
    _put8(e, op)
    Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=e + 4)[] = Int32(fd)
    _put64(e + 16, UInt64(addr))
    _put32(e + 24, length)
    _put64(e + 32, user_data)


@always_inline
def sqe_flags(e: Int, flags: Int):
    _put8(e + 1, flags)


@always_inline
def sqe_ioprio(e: Int, v: Int):
    _put16(e + 2, v)


@always_inline
def sqe_op_flags(e: Int, v: Int):
    """msg_flags for send and recv, cancel flags for a cancel."""
    _put32(e + 28, v)


@always_inline
def sqe_buf_group(e: Int, group: Int):
    _put16(e + 40, group)


@always_inline
def sqe_addr2(e: Int, v: UInt64):
    """The second address (a cancel's target user data)."""
    _put64(e + 8, v)


def _mmap(size: Int, prot: Int, flags: Int, fd: Int, offset: Int) -> Int:
    var a = external_call["mmap", Int](Int(0), UInt(size), c_int(prot), c_int(flags), c_int(fd), offset)
    return 0 if a == -1 else a


def _errno() -> Int:
    return errno()


struct Uring(Movable):
    var fd: Int
    var ring_mem: Int
    var ring_size: Int
    var cq_mem: Int
    var cq_size: Int
    var sqes: Int
    var sqes_size: Int
    var sq_head: Int
    var sq_tail: Int
    var sq_mask: Int
    var sq_entries: Int
    var sq_array: Int
    var cq_head: Int
    var cq_tail: Int
    var cq_mask: Int
    var cqes: Int
    var tail: UInt32
    """The next submission slot (published at `submit`)."""
    var queued: Int
    """Entries filled and not yet submitted."""
    var enters: Int
    var buf_ring: Int
    var buf_ring_size: Int
    var buf_mem: Int
    var buf_mem_size: Int
    var buf_count: Int
    var buf_live: Int
    """How many of the buffers are in the ring (`grow_buffers`)."""
    var buf_size: Int
    var buf_tail: UInt16
    var buf_group: Int
    var coop: Bool
    """Made with COOP_TASKRUN."""
    var deferred: Bool
    """Made with DEFER_TASKRUN: completions run only in io_uring_enter."""
    var sq_flags: Int
    var ext: List[UInt64]
    """`wait`'s io_uring_getevents_arg (sigmask, its size, ts) and the
    timespec its ts points to."""

    def __init__(out self, entries: Int, cq_entries: Int, main_wait: Bool = False) raises:
        self.fd = -1
        self.ring_mem = 0
        self.ring_size = 0
        self.cq_mem = 0
        self.cq_size = 0
        self.sqes = 0
        self.sqes_size = 0
        self.sq_head = 0
        self.sq_tail = 0
        self.sq_mask = 0
        self.sq_entries = 0
        self.sq_array = 0
        self.cq_head = 0
        self.cq_tail = 0
        self.cq_mask = 0
        self.cqes = 0
        self.tail = 0
        self.queued = 0
        self.enters = 0
        self.buf_live = 0
        self.buf_ring = 0
        self.buf_ring_size = 0
        self.buf_mem = 0
        self.buf_mem_size = 0
        self.buf_count = 0
        self.buf_size = 0
        self.buf_tail = 0
        self.buf_group = 0
        self.coop = False
        self.deferred = False
        self.sq_flags = 0
        self.ext = List[UInt64](length=5, fill=0)
        comptime if not CompilationTarget.is_linux():
            raise Error("io_uring: Linux only")
        # io_uring_params, 120 bytes, on the heap (a stack buffer's stores can
        # be lost across a call on this compiler: finding C16).
        var p = List[UInt32](length=30, fill=0)
        var base = SETUP_CQSIZE | SETUP_SUBMIT_ALL
        var tries = List[Int]()
        if main_wait:
            tries.append(base | SETUP_SINGLE_ISSUER | SETUP_DEFER_TASKRUN | SETUP_TASKRUN_FLAG)
        tries.append(base | SETUP_COOP_TASKRUN)
        tries.append(base)
        var fd = -1
        var used = 0
        for t in range(len(tries)):
            for k in range(30):
                p[k] = 0
            p[1] = UInt32(cq_entries)
            p[2] = UInt32(tries[t])
            fd = external_call["syscall", Int, num_fixed_args=1](Int(SYS_IO_URING_SETUP), entries, Int(p.unsafe_ptr()))
            if fd >= 0:
                used = tries[t]
                break
            if _errno() != 22:  # EINVAL: a flag this kernel lacks
                break
        if fd < 0:
            raise Error("io_uring_setup failed: errno ", _errno())
        self.fd = fd
        self.coop = (used & SETUP_COOP_TASKRUN) != 0
        self.deferred = (used & SETUP_DEFER_TASKRUN) != 0
        var sq_n = Int(p[0])
        var cq_n = Int(p[1])
        var features = Int(p[5])
        self.ring_size = Int(p[16]) + sq_n * 4
        self.cq_size = Int(p[25]) + cq_n * CQE_SIZE
        var single = (features & FEAT_SINGLE_MMAP) != 0
        if single:
            self.ring_size = max(self.ring_size, self.cq_size)
        self.ring_mem = _mmap(self.ring_size, 3, 0x1 | 0x8000, fd, _OFF_SQ_RING)  # MAP_SHARED | MAP_POPULATE
        if self.ring_mem == 0:
            raise Error("io_uring: mmap of the rings failed")
        if single:
            self.cq_mem = self.ring_mem
        else:
            self.cq_mem = _mmap(self.cq_size, 3, 0x1 | 0x8000, fd, _OFF_CQ_RING)
            if self.cq_mem == 0:
                raise Error("io_uring: mmap of the completion ring failed")
        self.sqes_size = sq_n * SQE_SIZE
        self.sqes = _mmap(self.sqes_size, 3, 0x1 | 0x8000, fd, _OFF_SQES)
        if self.sqes == 0:
            raise Error("io_uring: mmap of the entries failed")
        self.sq_head = self.ring_mem + Int(p[10])
        self.sq_tail = self.ring_mem + Int(p[11])
        self.sq_mask = Int(_u32(self.ring_mem + Int(p[12])))
        self.sq_entries = Int(_u32(self.ring_mem + Int(p[13])))
        self.sq_array = self.ring_mem + Int(p[16])
        self.sq_flags = self.ring_mem + Int(p[14])
        self.cq_head = self.cq_mem + Int(p[20])
        self.cq_tail = self.cq_mem + Int(p[21])
        self.cq_mask = Int(_u32(self.cq_mem + Int(p[22])))
        self.cqes = self.cq_mem + Int(p[25])
        self.tail = _acquire(self.sq_tail)
        _ = p^

    def __deinit__(deinit self):
        if self.buf_mem != 0:
            _ = external_call["munmap", c_int](self.buf_mem, UInt(self.buf_mem_size))
        if self.buf_ring != 0:
            _ = external_call["munmap", c_int](self.buf_ring, UInt(self.buf_ring_size))
        if self.sqes != 0:
            _ = external_call["munmap", c_int](self.sqes, UInt(self.sqes_size))
        if self.cq_mem != 0 and self.cq_mem != self.ring_mem:
            _ = external_call["munmap", c_int](self.cq_mem, UInt(self.cq_size))
        if self.ring_mem != 0:
            _ = external_call["munmap", c_int](self.ring_mem, UInt(self.ring_size))
        if self.fd >= 0:
            _ = external_call["close", c_int](c_int(self.fd))


    # ------------------------------------------------------------ submission

    def sqe(mut self) -> Int:
        """A zeroed entry to fill (queued for the next `submit`), or 0 if
        the queue is full (submit, then ask again)."""
        var head = _acquire(self.sq_head)
        if Int(self.tail - head) >= self.sq_entries:
            return 0
        var slot = Int(self.tail) & self.sq_mask
        var e = self.sqes + slot * SQE_SIZE
        unsafe_memset(Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=e), 0, SQE_SIZE)
        _put32(self.sq_array + slot * 4, slot)
        self.tail += 1
        self.queued += 1
        return e

    @always_inline
    def room(self) -> Int:
        """Entries `sqe` can still give before a submit."""
        return self.sq_entries - Int(self.tail - _acquire(self.sq_head))

    @always_inline
    def work_waiting(self) -> Bool:
        """Deferred completions wait to be run (by `submit` or `wait`)."""
        return self.deferred and (Int(_acquire(self.sq_flags)) & SQ_TASKRUN) != 0

    def submit(mut self) -> Int:
        """Hand the kernel everything queued (one syscall) and, deferred,
        have it run what has completed: how many entries it took, or a
        negative errno (EEXIST from a thread not the ring's)."""
        if self.queued == 0 and not self.work_waiting():
            return 0
        _release(self.sq_tail, self.tail)
        self.enters += 1
        var flags = ENTER_GETEVENTS if self.deferred else 0
        var took: Int
        while True:
            var r = external_call["syscall", Int, num_fixed_args=1](Int(SYS_IO_URING_ENTER), self.fd, self.queued, Int(0), flags, Int(0), Int(0))
            if r >= 0:
                self.queued -= r
                took = r
                break
            var e = _errno()
            if e != 4:  # EINTR
                return -e
        # A deferred enter runs at most 20 completions (kernels since 6.13)
        # and leaves SQ_TASKRUN set if more wait: a few more rounds.
        var rounds = 0
        while rounds < 8 and self.work_waiting():
            _ = external_call["syscall", Int, num_fixed_args=1](Int(SYS_IO_URING_ENTER), self.fd, Int(0), Int(0), flags, Int(0), Int(0))
            self.enters += 1
            rounds += 1
        return took

    def wait(mut self, minimum: Int, timeout_ns: Int) -> Int:
        """Submit what's queued and sleep until `minimum` completions are
        posted, or `timeout_ns` passes (< 0: no limit): the event loop's
        wait, when it waits in the ring. Entries taken, or a negative errno
        (ETIME when the time passed)."""
        _release(self.sq_tail, self.tail)
        self.enters += 1
        var ts = 0
        if timeout_ns >= 0:
            self.ext[3] = UInt64(timeout_ns // 1_000_000_000)
            self.ext[4] = UInt64(timeout_ns % 1_000_000_000)
            ts = Int(self.ext.unsafe_ptr()) + 24
        self.ext[2] = UInt64(ts)
        var r = external_call["syscall", Int, num_fixed_args=1](Int(SYS_IO_URING_ENTER), self.fd, self.queued, minimum, Int(ENTER_GETEVENTS | ENTER_EXT_ARG), Int(self.ext.unsafe_ptr()), Int(24))
        if r >= 0:
            self.queued -= r
            return r
        return -_errno()

    def wait_events(mut self, minimum: Int, nap_ns: Int) -> Int:
        """Flush any completions the kernel kept back (CQ overflow), then
        nap `nap_ns` if fewer than `minimum` are ready: for teardown, which
        waits for cancelled operations."""
        _ = external_call["syscall", Int, num_fixed_args=1](Int(SYS_IO_URING_ENTER), self.fd, Int(0), Int(0), Int(ENTER_GETEVENTS), Int(0), Int(0))
        if self.cq_ready() < minimum and nap_ns > 0:
            sleep(Float64(nap_ns) / 1e9)
        return self.cq_ready()

    # ------------------------------------------------------------ completion

    @always_inline
    def cq_overflowed(self) -> Bool:
        return (Int(_acquire(self.sq_flags)) & SQ_CQ_OVERFLOW) != 0

    @always_inline
    def cq_ready(self) -> Int:
        return Int(_acquire(self.cq_tail) - _u32(self.cq_head))

    @always_inline
    def _cqe(self, i: Int) -> Int:
        return self.cqes + ((Int(_u32(self.cq_head)) + i) & self.cq_mask) * CQE_SIZE

    @always_inline
    def cqe_user_data(self, i: Int) -> UInt64:
        return Pointer[UInt64, ImmUntrackedOrigin](unsafe_from_address=self._cqe(i))[]

    @always_inline
    def cqe_res(self, i: Int) -> Int:
        return Int(Pointer[Int32, ImmUntrackedOrigin](unsafe_from_address=self._cqe(i) + 8)[])

    @always_inline
    def cqe_flags(self, i: Int) -> Int:
        return Int(_u32(self._cqe(i) + 12))

    @always_inline
    def cq_advance(mut self, n: Int):
        _release(self.cq_head, _u32(self.cq_head) + UInt32(n))

    # ------------------------------------------------------------ buffers

    def setup_buffers(mut self, count: Int, size: Int, group: Int, start: Int) raises:
        """A provided-buffer ring with room for `count` (a power of two)
        buffers of `size` bytes, as group `group`, `start` of them in it for
        now. The kernel takes buffers in ring order, so every buffer in the
        ring gets written however few are in use at once: one too many is
        memory held and cache spent. `grow_buffers` adds more when they run
        out; the rest are never touched."""
        self.buf_count = count
        self.buf_size = size
        self.buf_group = group
        self.buf_ring_size = ((count * 16 + 4095) // 4096) * 4096
        self.buf_ring = _mmap(self.buf_ring_size, 3, 0x02 | 0x20, -1, 0)  # MAP_PRIVATE | MAP_ANONYMOUS
        if self.buf_ring == 0:
            raise Error("io_uring: the buffer ring's memory")
        self.buf_mem_size = count * size
        self.buf_mem = _mmap(self.buf_mem_size, 3, 0x02 | 0x20, -1, 0)
        if self.buf_mem == 0:
            raise Error("io_uring: the buffers' memory")
        # struct io_uring_buf_reg: ring_addr, ring_entries, bgid, flags, resv.
        var reg = List[UInt64](length=5, fill=0)
        reg[0] = UInt64(self.buf_ring)
        reg[1] = UInt64(count) | (UInt64(group) << 32)
        var r = external_call["syscall", Int, num_fixed_args=1](Int(SYS_IO_URING_REGISTER), self.fd, Int(REGISTER_PBUF_RING), Int(reg.unsafe_ptr()), Int(1))
        _ = reg^
        if r < 0:
            raise Error("io_uring: buffer ring registration failed: errno ", _errno())
        self.buf_tail = 0
        self.buf_live = min(start, count)
        for b in range(self.buf_live):
            self._put_buffer(b)
        self.publish_buffers()

    def grow_buffers(mut self):
        """Twice as many buffers in the ring, up to `buf_count`."""
        var more = min(self.buf_live, self.buf_count - self.buf_live)
        for b in range(self.buf_live, self.buf_live + more):
            self._put_buffer(b)
        self.buf_live += more
        self.publish_buffers()

    @always_inline
    def buffer(self, bid: Int) -> Int:
        """Buffer `bid`'s memory."""
        return self.buf_mem + bid * self.buf_size

    @always_inline
    def _put_buffer(mut self, bid: Int):
        var e = self.buf_ring + (Int(self.buf_tail) & (self.buf_count - 1)) * 16
        _put64(e, UInt64(self.buffer(bid)))
        _put32(e + 8, self.buf_size)
        _put16(e + 12, bid)
        self.buf_tail += 1

    def give_back(mut self, bid: Int):
        """Return buffer `bid` to the ring (seen by the kernel at the next
        `publish_buffers`)."""
        self._put_buffer(bid)

    def publish_buffers(mut self):
        _release16(self.buf_ring + 14, self.buf_tail)
