"""io_uring, by hand (Linux): one ring, its submission and completion
queues mapped in, and a provided-buffer ring for multishot receives.

    var r = Uring(4096, 16384)                 # raises if the kernel won't
    r.setup_buffers(4096, 2048, group=1)       # what multishot recvs fill
    var e = r.sqe()                            # a zeroed entry, or 0: full
    sqe_set(e, OP_RECV, fd, 0, 0, user_data)   # ...flags, group, ioprio
    r.submit()                                 # all queued, one syscall
    var n = r.cq_ready()
    for i in range(n): r.cqe_user_data(i), r.cqe_res(i), r.cqe_flags(i)
    r.cq_advance(n)

Only one thread drives a ring (the worker's), so it's made with
COOP_TASKRUN where the kernel has it (5.19): a completion doesn't
interrupt the thread (an IPI, then signal-style task work) but is posted
at its next kernel entry, which the event loop makes often (this
submission's, epoll's). DEFER_TASKRUN (posted only when asked) was
measured too and set aside: driven from epoll rather than from
io_uring_enter's own wait, its deferred completions were noticed
milliseconds late. Entries are published in one tail store when
submitted, not one each. The layouts are the kernel's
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
    var buf_size: Int
    var buf_tail: UInt16
    var buf_group: Int
    var coop: Bool
    """Made with COOP_TASKRUN."""
    var sq_flags: Int

    def __init__(out self, entries: Int, cq_entries: Int) raises:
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
        self.buf_ring = 0
        self.buf_ring_size = 0
        self.buf_mem = 0
        self.buf_mem_size = 0
        self.buf_count = 0
        self.buf_size = 0
        self.buf_tail = 0
        self.buf_group = 0
        self.coop = False
        self.sq_flags = 0
        comptime if not CompilationTarget.is_linux():
            raise Error("io_uring: Linux only")
        # io_uring_params, 120 bytes, on the heap (a stack buffer's stores can
        # be lost across a call on this compiler: finding C16).
        var p = List[UInt32](length=30, fill=0)
        var base = SETUP_CQSIZE | SETUP_SUBMIT_ALL
        var tries = List[Int]()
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

    def submit(mut self) -> Int:
        """Hand the kernel everything queued (one syscall): how many it
        took, or a negative errno."""
        if self.queued == 0:
            return 0
        _release(self.sq_tail, self.tail)
        self.enters += 1
        while True:
            var r = external_call["syscall", Int, num_fixed_args=1](Int(SYS_IO_URING_ENTER), self.fd, self.queued, Int(0), Int(0), Int(0), Int(0))
            if r >= 0:
                self.queued -= r
                return r
            var e = _errno()
            if e != 4:  # EINTR
                return -e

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

    def setup_buffers(mut self, count: Int, size: Int, group: Int) raises:
        """A provided-buffer ring of `count` (a power of two) buffers of
        `size` bytes, as group `group`, every buffer in it."""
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
        for b in range(count):
            self._put_buffer(b)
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
