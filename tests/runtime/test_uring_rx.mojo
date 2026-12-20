# The io_uring driver's keeping of received bytes (runtime/io.mojo:
# `_reap_recv`, `_rx_sweep`, `_rx_move`, `uring_recv`), driven with made-up
# completions, so that it is tested on a kernel that has no provided-buffer
# ring as well as on one that has. tests/net/test_tcp.mojo has the same over
# a socket, where there is a ring.
#
# `Uring.setup_buffers` maps the ring's table and the buffers' memory before
# it asks the kernel to register them, and raises only after: a `Uring` whose
# registration was refused still has its buffers, and `buffer` and
# `give_back` touch only that memory. `buf_tail` goes up by one for every
# buffer handed to the ring. Nothing here is submitted to the kernel.

from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.sys.info import CompilationTarget
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.platform.uring import CQE_F_BUFFER, CQE_F_MORE, Uring
from mojo_http.runtime.io import IoDriver, URING_NOT_YET, _OP_RECV, _RX_HOLD_MAX, _ring_at, src_at
from mojo_http.runtime.task import WaitToken

comptime BUFFERS = 64
comptime SIZE = 4096


def driver_with_ring(mut io: IoDriver) raises:
    """`io.ring` set to a `Uring` whose buffers exist in this process, whether
    or not the kernel took their registration."""
    var made = Uring(256, 1024)
    try:
        made.setup_buffers(BUFFERS, SIZE, 1, 8)
    except:
        pass  # refused (no buffer ring on this kernel): the memory is mapped all the same
    assert_true(made.buf_mem != 0 and made.buf_ring != 0, "the buffers' memory")
    var mem = alloc(Layout[Uring].single())
    mem.unsafe_ptr().unsafe_write(made^)
    io.ring = Int(mem^.unsafe_leak())


def drop_ring(mut io: IoDriver):
    var r = _ring_at(io.ring)
    r.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=r).unsafe_with_layout(Layout[Uring].single()))
    io.ring = 0


def arrive(mut io: IoDriver, src: Int, bid: Int, n: Int, fill: UInt8, mut woken: List[WaitToken]):
    """A multishot receive's completion: `n` bytes of `fill` in buffer `bid`."""
    var r = _ring_at(io.ring)
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=r[].buffer(bid))
    for k in range(n):
        p[unsafe_offset=k] = fill
    var i = src_at(src)[].rx_op - 1
    var op = io.ops[i]  # (a copy: `_Op` is ImplicitlyCopyable, as `uring_reap` takes it)
    io._reap_recv(i, op, n, CQE_F_BUFFER | CQE_F_MORE | (bid << 16), True, woken)


def test_unread_arrivals_leave_the_rings_buffers() raises:
    var io = IoDriver()
    driver_with_ring(io)
    var r = _ring_at(io.ring)
    var src = io._new_source(0, 0, True)  # (fd 0: nothing is submitted for it)
    var s = src_at(src)
    s[].rx_op = io._op_new(_OP_RECV, src) + 1
    var woken = List[WaitToken]()
    var given = Int(r[].buf_tail)
    # Six bytes, each alone in a buffer of the ring.
    for b in range(6):
        arrive(io, src, 20 + b, 1, UInt8(97 + b), woken)
    assert_equal(len(s[].rx_q), 6)
    assert_equal(Int(r[].buf_tail) - given, 0)
    io._rx_sweep()
    assert_equal(len(s[].rx_q), 6)  # one sweep: their reader may yet come
    io._rx_sweep()
    # Two sweeps unread: the ring has its six buffers back, the bytes are the source's.
    assert_equal(len(s[].rx_q), 0)
    assert_equal(Int(r[].buf_tail) - given, 6)
    assert_equal(s[].rx_hold.readable(), 6)
    assert_equal(len(io.rx_live), 0)
    assert_true(not s[].rx_stop)
    # What comes after is read after them, in order.
    arrive(io, src, 30, 2, UInt8(122), woken)
    var out = List[UInt8](length=16, fill=0)
    assert_equal(io.uring_recv(src, Int(out.unsafe_ptr()), 16), 8)
    assert_equal(String(unsafe_from_utf8=Span(out)[0:8]), "abcdefzz")
    assert_equal(Int(r[].buf_tail) - given, 7)
    assert_equal(s[].rx_hold.readable(), 0)
    _ = out^
    drop_ring(io)


def test_a_reader_far_behind_stops_its_receive() raises:
    var io = IoDriver()
    driver_with_ring(io)
    var r = _ring_at(io.ring)
    var src = io._new_source(0, 0, True)
    var s = src_at(src)
    s[].rx_op = io._op_new(_OP_RECV, src) + 1
    var woken = List[WaitToken]()
    var given = Int(r[].buf_tail)
    # Whole buffers, in batches of eight, each batch left for two sweeps:
    # nothing stays in the ring, and at _RX_HOLD_MAX the receive is cancelled.
    var sent = 0
    var batch = 0
    while not s[].rx_stop and batch < 8:
        for b in range(8):
            arrive(io, src, 8 + b, SIZE, UInt8(65 + batch), woken)
        sent += 8 * SIZE
        io._rx_sweep()
        io._rx_sweep()
        assert_equal(len(s[].rx_q), 0)
        batch += 1
    assert_true(s[].rx_stop, "the receive was never stopped")
    assert_equal(sent, _RX_HOLD_MAX)  # stopped at the bound, not after it
    assert_equal(s[].rx_hold.readable(), sent)
    assert_equal(Int(r[].buf_tail) - given, sent // SIZE)
    assert_equal(r[].queued, 1)  # the cancel, waiting to be submitted (it never is, here)
    drop_ring(io)


def test_retries_keep_just_the_unissued_work_in_order() raises:
    var io = IoDriver()
    driver_with_ring(io)
    var r = _ring_at(io.ring)
    var first = io._new_source(0, 0, True)
    var last = io._new_source(0, 0, True)
    var done = io._new_source(0, 0, True)
    src_at(done)[].rx_end = 0
    for src in [first, done, last]:
        io.rx_retry.append(src)
        if src != done:
            src_at(src)[].tx_pend.append_str("pending")
        io._tx_kick(src)
    # No entries, even after a submit. Nothing was queued to the kernel.
    var entries = r[].sq_entries
    r[].sq_entries = 0
    for _ in range(3):
        io._rearm()
        assert_equal(len(io.rx_retry), 2)
        assert_equal(io.rx_retry[0], first)
        assert_equal(io.rx_retry[1], last)
        assert_equal(len(io.tx_kick), 2)
        assert_equal(io.tx_kick[0], first)
        assert_equal(io.tx_kick[1], last)
        assert_equal(r[].queued, 0)
    r[].sq_entries = entries
    io._rearm()
    assert_equal(r[].queued, 4)
    assert_equal(len(io.rx_retry), 0)
    assert_equal(len(io.tx_kick), 0)
    for src in [first, last]:
        assert_true(src_at(src)[].rx_op != 0 and src_at(src)[].tx_op != 0)
    io._rearm()
    assert_equal(r[].queued, 4)
    drop_ring(io)


def main() raises:
    var suite = TestSuite.discover_tests[__functions_in_module()]()
    comptime if not CompilationTarget.is_linux():
        suite.skip[test_unread_arrivals_leave_the_rings_buffers]()
        suite.skip[test_a_reader_far_behind_stops_its_receive]()
    suite^.run()
