# TCP behaviour on the kqueue/epoll driver (Milestone 2).
#
# Written inside the Mojo 1.1.0 async envelope (docs/ASYNC-ENVELOPE.md): non-raising
# root tasks, `while` loops, early returns on error paths, no Optional values
# across awaits, results collected through a Channel.

from std.memory.alloc import unsafe_alloc
from std.sys.info import CompilationTarget
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.net import (
    ERR_CANCELLED,
    ERR_CLOSED,
    ERR_TIMED_OUT,
    TcpListener,
    TcpStream,
    connect,
)
from mojo_http.net.transport import TcpTransport, WANT_READ
from mojo_http.platform.socket import ECONNREFUSED, SO_SNDBUF, SOL_SOCKET, sys_setsockopt_int
from mojo_http.runtime.executor import current_executor
from mojo_http.platform.uring import Uring
from mojo_http.runtime.io import _BUF_GROUP, _RING_BUFFER, _RING_BUFFERS, _RING_CQ, _RING_ENTRIES, _RING_START, _THROUGH_MAX, TURN_SEND_MAX, URING_TX_SLACK, src_at
from mojo_http.runtime import Channel, Runtime, now_ns, sleep_ms, spawn, yield_now

comptime Buf = Pointer[UInt8, MutUntrackedOrigin]


def listen_any() -> TcpListener:
    """Listen on an ephemeral localhost port; TcpListener(0, 0) on failure."""
    try:
        return TcpListener.bind("127.0.0.1", 0)
    except:
        return TcpListener(0, 0)


@always_inline
def pattern_byte(offset: Int, seed: Int) -> UInt8:
    return UInt8((offset * 7 + seed * 13 + (offset >> 11)) & 0xFF)


def fill_pattern(buf: Buf, n: Int, start: Int, seed: Int):
    var i = 0
    while i < n:
        buf[unsafe_offset=i] = pattern_byte(start + i, seed)
        i += 1


def check_pattern(buf: Buf, n: Int, start: Int, seed: Int) -> Bool:
    var i = 0
    while i < n:
        if buf[unsafe_offset=i] != pattern_byte(start + i, seed):
            return False
        i += 1
    return True


# ------------------------------------------------------------- echo server

__async def echo_handler(s: TcpStream) -> Int:
    var buf = unsafe_alloc[UInt8](16384)
    var total = 0
    var done = False
    while not done:
        var r = __await s.read(Int(buf), 16384)
        var n = r.n if r.ok() else 0
        if n == 0:
            done = True
        else:
            var w = __await s.write_all(Int(buf), n)
            if not w.ok():
                done = True
            total += n
    s.close()
    buf.unsafe_free()
    return total


__async def accept_n(l: TcpListener, count: Int) -> Int:
    """Accept and serve until `count` connections or the listener closes."""
    var accepted = 0
    while accepted < count:
        var a = __await l.accept()
        if not a.ok():
            return accepted
        spawn(echo_handler(a.stream)).detach()
        accepted += 1
    return accepted


__async def echo_client(
    port: Int, seed: Int, rounds: Int, size: Int, results: Channel[Int], delay_ms: Int
):
    # Stagger connects: macOS caps the listen backlog at kern.ipc.somaxconn
    # (128) and RSTs connections beyond it, so a burst of 200 connect() calls
    # issued in one scheduler batch would overflow it.
    _ = __await sleep_ms(delay_ms)
    var result = __await _echo_client_body(port, seed, rounds, size)
    _ = results.try_send(result)


@always_inline
__async def _echo_client_body(port: Int, seed: Int, rounds: Int, size: Int) -> Int:
    # Built-in retries: a burst of connects can overflow the listen backlog
    # (macOS resets them). A hand-written retry loop around `await connect`
    # hits a Mojo 1.1.0 miscompile (probes/repros/r01).
    var c = __await connect("127.0.0.1", port, attempts=20)
    if not c.ok():
        return -1000 - c.err
    var out = unsafe_alloc[UInt8](size)
    var inb = unsafe_alloc[UInt8](size)
    var bad = 0
    var round = 0
    while round < rounds:
        fill_pattern(out, size, round * size, seed)
        var w = __await c.stream.write_all(Int(out), size)
        if not w.ok():
            bad += 1
        var got = 0
        var failed = False
        while got < size and not failed:
            var r = __await c.stream.read(Int(inb) + got, size - got)
            if r.ok() and r.n > 0:
                got += r.n
            else:
                failed = True
        if failed or not check_pattern(inb, size, round * size, seed):
            bad += 1
        round += 1
    c.stream.close()
    out.unsafe_free()
    inb.unsafe_free()
    return 1 if bad == 0 else -bad


__async def many_clients(n: Int, rounds: Int) -> Int:
    var l = listen_any()
    if l.src == 0:
        return -1
    var results = Channel[Int].create(n)
    var acc = spawn(accept_n(l, n))
    var i = 0
    while i < n:
        # Sizes from 1 byte to ~40 KB (bigger than one read's 16 KB buffer).
        spawn(
            echo_client(l.local_port(), i, rounds, 1 + (i * 397) % 40_000, results, i // 32)
        ).detach()
        i += 1
    var ok = 0
    var k = 0
    while k < n:
        _ = __await results.ready()
        if results.pop() == 1:
            ok += 1
        k += 1
    l.close()  # ends accept_n even if some connection attempts were reset
    _ = __await acc^.join()
    results.free()
    return ok


def test_echo_many_concurrent_clients() raises:
    var rt = Runtime()
    assert_equal(rt.block_on(many_clients(200, 3)), 200)


# ------------------------------------------------- large transfer / splits

__async def big_sender(port: Int, total: Int, seed: Int) -> Int:
    var c = __await connect("127.0.0.1", port)
    if not c.ok():
        return -1
    var buf = unsafe_alloc[UInt8](total)
    fill_pattern(buf, total, 0, seed)
    # One write_all bigger than the socket buffers: it has to suspend on
    # EAGAIN and resume on writability several times.
    var w = __await c.stream.write_all(Int(buf), total)
    c.stream.shutdown_write()
    var ack = unsafe_alloc[UInt8](8)
    var r = __await c.stream.read(Int(ack), 8)
    var verdict = Int(ack[unsafe_offset=0]) if r.ok() and r.n >= 1 else -2
    c.stream.close()
    buf.unsafe_free()
    ack.unsafe_free()
    return verdict * 1_000_000_000 + w.n


__async def big_receiver(l: TcpListener, seed: Int) -> Int:
    var a = __await l.accept()
    if not a.ok():
        return -1
    var s = a.stream
    var buf = unsafe_alloc[UInt8](65536)
    var total = 0
    var reads = 0
    var good = True
    # Exit via `return` inside the loop: several loop-modified values are
    # needed afterwards (probes/p14).
    while True:
        var r = __await s.read(Int(buf), 65536)
        if not r.ok() or r.n == 0:
            buf[unsafe_offset=0] = 1 if good else 0
            _ = __await s.write_all(Int(buf), 1)
            s.close()
            buf.unsafe_free()
            return total * 1000 + (reads if reads < 1000 else 999)
        if not check_pattern(buf, r.n, total, seed):
            good = False
        total += r.n
        reads += 1


__async def large_transfer(total: Int) -> Int:
    var l = listen_any()
    if l.src == 0:
        return -1
    var recv = spawn(big_receiver(l, 5))
    var send = spawn(big_sender(l.local_port(), total, 5))
    var s = __await send^.join()
    var r = __await recv^.join()
    l.close()
    # verdict (1 = every byte in order) and bytes sent/received must agree.
    var verdict = s // 1_000_000_000
    var sent = s % 1_000_000_000
    var received = r // 1000
    var reads = r % 1000
    if verdict != 1 or sent != total or received != total:
        return -(verdict * 10 + (1 if sent == total else 0) * 2 + (1 if received == total else 0))
    return reads


def test_large_transfer_partial_writes() raises:
    var rt = Runtime()
    var reads = rt.block_on(large_transfer(8 * 1024 * 1024))
    # 8 MB in 64 KB reads: many reads, every byte verified in order.
    assert_true(reads > 50, String("reads=", reads))


__async def trickle_sender(port: Int) -> Int:
    var c = __await connect("127.0.0.1", port)
    if not c.ok():
        return -1
    var buf = unsafe_alloc[UInt8](10)
    var i = 0
    while i < 5:
        fill_pattern(buf, 10, i * 10, 9)
        _ = __await c.stream.write_all(Int(buf), 10)
        _ = __await sleep_ms(5)
        i += 1
    c.stream.close()
    buf.unsafe_free()
    return 50


__async def collect_all(l: TcpListener) -> Int:
    var a = __await l.accept()
    if not a.ok():
        return -1
    var buf = unsafe_alloc[UInt8](100)
    var got = 0
    var reads = 0
    while True:
        var r = __await a.stream.read(Int(buf) + got, 100 - got)
        if not r.ok() or r.n == 0:
            var good = check_pattern(buf, got, 0, 9)
            a.stream.close()
            buf.unsafe_free()
            return got * 100 + reads if good else -2
        got += r.n
        reads += 1


__async def split_reads() -> Int:
    var l = listen_any()
    var r = spawn(collect_all(l))
    _ = __await spawn(trickle_sender(l.local_port())).join()
    var v = __await r^.join()
    l.close()
    return v


def test_split_reads() raises:
    var rt = Runtime()
    var v = rt.block_on(split_reads())
    assert_equal(v // 100, 50)
    assert_true(v % 100 >= 3, String("expected several reads, got ", v % 100))


__async def piece_sender(port: Int, pieces: Int, size: Int) -> Int:
    """`pieces` writes of `size` bytes, a pause after each, so that each arrives
    by itself."""
    var c = __await connect("127.0.0.1", port)
    if not c.ok():
        return -1
    var buf = unsafe_alloc[UInt8](size)
    var i = 0
    while i < pieces:
        fill_pattern(buf, size, i * size, 9)
        _ = __await c.stream.write_all(Int(buf), size)
        _ = __await sleep_ms(4)
        i += 1
    c.stream.close()
    buf.unsafe_free()
    return pieces * size


__async def collect_late(l: TcpListener, total: Int, step: Int) -> Int:
    """Read `total` bytes, `step` at a time, once all of them have come: the
    count, plus 1 if they were read as io_uring handed them over (through the
    transport, as a server's connection reads)."""
    var a = __await l.accept()
    if not a.ok():
        return -1
    _ = __await sleep_ms(80)
    var buf = unsafe_alloc[UInt8](total)
    var got = 0
    var ring = src_at(a.stream.src)[].uring
    var idle = 0
    while got < total and idle < 500:
        var n: Int
        if ring:
            n = TcpTransport.recv(a.stream.src, a.stream.gen, 0, Int(buf) + got, min(step, total - got))
            if n == WANT_READ:
                idle += 1
                _ = __await sleep_ms(2)  # the first call asks for them; they come in buffers of the ring's
                continue
        else:
            var r = __await a.stream.read(Int(buf) + got, min(step, total - got))
            n = r.n if r.ok() else 0
        if n <= 0:
            break
        got += n
    var good = got == total and check_pattern(buf, got, 0, 9)
    a.stream.close()
    buf.unsafe_free()
    if not good:
        return -2 - got
    return got + (1 if ring else 0)


__async def late_reads() -> Int:
    # Accepted sockets on this worker's ring, as the server's workers have it.
    comptime if CompilationTarget.is_linux():
        current_executor()[].io.main_wait = True
        current_executor()[].io.uring_wanted = True
    var l = listen_any()
    var r = spawn(collect_late(l, 5 * 3000, 4500))
    _ = __await spawn(piece_sender(l.local_port(), 5, 3000)).join()
    var v = __await r^.join()
    l.close()
    return v


def test_reads_smaller_than_what_has_come_keep_the_rest_in_order() raises:
    # Five arrivals wait, each in a buffer of its own where io_uring hands them
    # over; every read takes one and a half of them, so each leaves some queued.
    var rt = Runtime()
    var v = rt.block_on(late_reads())
    assert_equal(v - v % 2, 15000)  # (odd: read as io_uring handed them over)


@no_inline
def _ring_buffers_held(s: TcpStream) -> Int:
    return len(src_at(s.src)[].rx_q)


@no_inline
def _recv_now(s: TcpStream, dst: Int, room: Int) -> Int:
    return TcpTransport.recv(s.src, s.gen, 0, dst, room)


@no_inline
def _queued_now(s: TcpStream) -> Int:
    return TcpTransport.queued(s.src, s.gen, 0)


__async def unread_arrivals_case() -> Int:
    """A connection whose owner waits on something else while its peer sends a
    byte at a time, then a burst, then stops being ignored. The ring's buffers
    are the worker's, for all its connections: 0 if the connection held none
    of them once it had left its bytes unread for a few turns, kept every byte
    in order, and was not let run ahead of its reader without bound; which
    check failed otherwise; -100 if not on io_uring here."""
    comptime if CompilationTarget.is_linux():
        current_executor()[].io.main_wait = True
        current_executor()[].io.uring_wanted = True
    comptime SINGLES = 6
    comptime BURST = 512 * 1024
    var l = listen_any()
    if l.src == 0:
        return -1
    var closed = Channel[Int].create(1)
    var go = Channel[Int].create(1)
    var client = spawn(bytes_then_burst(l.local_port(), SINGLES, BURST, go, closed))
    var a = __await l.accept()
    if not a.ok():
        return -2
    var s = a.stream
    var code = -100
    if _uring_of(s):
        var buf = unsafe_alloc[UInt8](SINGLES + BURST)
        code = 0
        if _recv_now(s, Int(buf), 1) != WANT_READ:  # (asks for them: a receive is armed)
            code = 1
        # The bytes come one by one, each in a ring buffer of its own, while
        # this task is busy elsewhere.
        var waited = 0
        while code == 0 and _queued_now(s) < SINGLES and waited < 500:
            _ = __await sleep_ms(2)
            waited += 1
        var turns = 0
        while turns < 10:  # a few more turns of the worker with them unread
            _ = __await sleep_ms(2)
            turns += 1
        if code == 0 and _queued_now(s) != SINGLES:
            code = 2
        elif code == 0 and _ring_buffers_held(s) != 0:
            code = 3  # still holding the worker's buffers, a byte in each
        # More than a connection may have waiting, sent at once: the receive
        # stops until the reader catches up, and the ring's buffers go back.
        _ = go.try_send(1)
        turns = 0
        while turns < 60:
            _ = __await sleep_ms(2)
            turns += 1
        var ahead = _queued_now(s)
        if code == 0 and (ahead <= SINGLES or ahead > 256 * 1024):
            code = 4  # nothing more came, or it was let run on without a reader
        elif code == 0 and _ring_buffers_held(s) != 0:
            code = 5
        # Everything, in the order sent: what was moved out, then what has
        # come since, then what comes once reading has it received again.
        var got = 0
        var idle = 0
        while code == 0 and got < SINGLES + BURST and idle < 1000:
            var n = _recv_now(s, Int(buf) + got, 3000)
            if n == WANT_READ:
                idle += 1
                _ = __await sleep_ms(2)
                continue
            if n <= 0:
                break
            got += n
        if code == 0 and (got != SINGLES + BURST or not check_pattern(buf, got, 0, 9)):
            code = 6
        buf.unsafe_free()
    s.close()
    _ = go.try_send(1)
    _ = closed.try_send(1)
    _ = __await client^.join()
    closed.free()
    go.free()
    l.close()
    return code


__async def bytes_then_burst(port: Int, singles: Int, burst: Int, go: Channel[Int], closed: Channel[Int]) -> Int:
    """`singles` bytes, each sent by itself; then, when told, `burst` more in
    one write; then wait to be let go."""
    var c = __await connect("127.0.0.1", port)
    if not c.ok():
        return -1
    var buf = unsafe_alloc[UInt8](singles + burst)
    fill_pattern(buf, singles + burst, 0, 9)
    var i = 0
    while i < singles:
        _ = __await c.stream.write_all(Int(buf) + i, 1)
        _ = __await sleep_ms(4)
        i += 1
    _ = __await go.ready()
    _ = go.pop()
    _ = __await c.stream.write_all(Int(buf) + singles, burst)
    _ = __await closed.ready()
    _ = closed.pop()
    c.stream.close()
    buf.unsafe_free()
    return 0


def test_a_connection_not_being_read_holds_none_of_the_rings_buffers() raises:
    # (Skipped in `main` where the kernel has no buffer ring: -100 here is a
    # connection that wasn't on the ring although there is one.)
    var rt = Runtime()
    var code = rt.block_on(unread_arrivals_case())
    assert_equal(code, 0)


# ------------------------------------------------ disconnects and errors

__async def connect_and_close(port: Int) -> Int:
    var c = __await connect("127.0.0.1", port)
    c.stream.close()
    return c.err


__async def read_expect_eof(l: TcpListener) -> Int:
    var a = __await l.accept()
    var buf = unsafe_alloc[UInt8](16)
    var r = __await a.stream.read(Int(buf), 16)
    a.stream.close()
    buf.unsafe_free()
    return 1 if r.is_eof() else -r.err - 100


__async def eof_case() -> Int:
    var l = listen_any()
    var r = spawn(read_expect_eof(l))
    _ = __await spawn(connect_and_close(l.local_port())).join()
    var v = __await r^.join()
    l.close()
    return v


def test_eof_when_peer_closes() raises:
    var rt = Runtime()
    assert_equal(rt.block_on(eof_case()), 1)


__async def accept_and_close(l: TcpListener) -> Int:
    var a = __await l.accept()
    a.stream.close()
    return a.err


__async def write_until_error(port: Int) -> Int:
    var c = __await connect("127.0.0.1", port)
    if not c.ok():
        return -1
    _ = __await sleep_ms(20)  # let the peer close first
    var buf = unsafe_alloc[UInt8](65536)
    var tries = 0
    var err = 0
    while err == 0 and tries < 200:
        var w = __await c.stream.write_all(Int(buf), 65536)
        err = w.err
        tries += 1
    c.stream.close()
    buf.unsafe_free()
    return err


__async def write_to_closed_peer() -> Int:
    var l = listen_any()
    var a = spawn(accept_and_close(l))
    var e = __await spawn(write_until_error(l.local_port())).join()
    _ = __await a^.join()
    l.close()
    return e


def test_write_to_closed_peer_errors_not_sigpipe() raises:
    var rt = Runtime()
    var e = rt.block_on(write_to_closed_peer())
    # EPIPE or ECONNRESET, depending on timing; the process must not die.
    assert_true(e == 32 or e == 54 or e == 104, String("errno ", e))


__async def refused() -> Int:
    var l = listen_any()
    var port = l.local_port()
    l.close()  # nothing listens there now
    var c = __await connect("127.0.0.1", port)
    return c.err


@no_inline
def _uring_of(s: TcpStream) -> Bool:
    return src_at(s.src)[].uring


@no_inline
def _send_in_flight(s: TcpStream) -> Bool:
    return src_at(s.src)[].tx_op != 0


@no_inline
def _queued(s: TcpStream) -> Int:
    """Bytes in the connection's send queue, no send holding them yet."""
    return src_at(s.src)[].tx_pend.readable()


__async def silent_client(port: Int, closed: Channel[Int]) -> Int:
    """Connect, read nothing, and leave once the server side has closed."""
    var c = __await connect("127.0.0.1", port)
    if not c.ok():
        return -1
    _ = __await closed.ready()
    _ = closed.pop()
    c.stream.close()  # the reset ends the send stuck on us
    return 0


__async def stuck_send_then_close(l: TcpListener, closed: Channel[Int]) -> Int:
    """A send the kernel can't finish (the peer isn't reading), with nothing
    queued behind it, when this side closes: its buffer stays in the ring's
    table until the send ends. 1 if that was reached, 0 if not on io_uring or
    the send never stuck, negative on failure."""
    var a = __await l.accept()
    if not a.ok():
        _ = closed.try_send(1)
        return -1
    var s = a.stream
    var reached = 0
    if _uring_of(s):
        comptime CHUNK = 64 * 1024
        var buf = unsafe_alloc[UInt8](CHUNK)
        fill_pattern(buf, CHUNK, 0, 7)
        var tries = 0
        while tries < 4096 and not _send_in_flight(s):
            # Only when the last send has finished, so none queues behind.
            if TcpTransport.send(s.src, s.gen, 0, Int(buf), CHUNK) != CHUNK:
                break
            _ = __await sleep_ms(2)
            tries += 1
        reached = 1 if _send_in_flight(s) else 0
        buf.unsafe_free()
    s.close()
    _ = closed.try_send(1)
    return reached


comptime _FIRST = "first"
comptime _SECOND = "second"


__async def two_sends(s: TcpStream) -> Int:
    """Send two small pieces through the transport's queue, then the end."""
    _ = TcpTransport.send(s.src, s.gen, 0, Int(_FIRST.ptr()), 5)
    _ = __await sleep_ms(2)
    _ = TcpTransport.send(s.src, s.gen, 0, Int(_SECOND.ptr()), 6)
    s.shutdown_write()
    _ = __await sleep_ms(50)
    s.close()
    return 0


__async def accept_two_sends(l: TcpListener, count: Int) -> Int:
    var accepted = 0
    while accepted < count:
        var a = __await l.accept()
        if not a.ok():
            return accepted
        spawn(two_sends(a.stream)).detach()
        accepted += 1
    return accepted


__async def expects_two_sends(port: Int, results: Channel[Int]) -> Int:
    """Connect and read to the end: 1 in `results` if it's those bytes and
    no others."""
    var c = __await connect("127.0.0.1", port)
    if not c.ok():
        _ = results.try_send(-1)
        return 0
    var s = c.stream
    var buf = unsafe_alloc[UInt8](4096)
    var total = 0
    while total < 4096:
        var r = __await s.read(Int(buf) + total, 4096 - total)
        if not r.ok() or r.n == 0:
            break
        total += r.n
    var good = total == 11 and buf[unsafe_offset=0] == 0x66 and buf[unsafe_offset=5] == 0x73  # f, s
    buf.unsafe_free()
    s.close()
    _ = results.try_send(1 if good else -total - 2)
    return 0


__async def unsent_bytes_case() -> Int:
    # Accepted sockets on this worker's ring, with the ring as its wait, as
    # the server's workers have it.
    comptime if CompilationTarget.is_linux():
        current_executor()[].io.main_wait = True
        current_executor()[].io.uring_wanted = True
    var l = listen_any()
    if l.src == 0:
        return -1
    var port = l.local_port()
    var closed = Channel[Int].create(1)
    var client = spawn(silent_client(port, closed))
    var server = spawn(stuck_send_then_close(l, closed))
    var stuck = __await server^.join()
    _ = __await client^.join()
    closed.free()
    if stuck < 0:
        l.close()
        return stuck
    _ = __await sleep_ms(20)  # the send's completion reaped: its entry is free
    # That entry is somewhere in the table: sends at once on several
    # connections reach further into it than one would.
    comptime CONNS = 16
    var results = Channel[Int].create(CONNS)
    var acceptor = spawn(accept_two_sends(l, CONNS))
    var i = 0
    while i < CONNS:
        spawn(expects_two_sends(port, results)).detach()
        i += 1
    var failed = 0
    var k = 0
    while k < CONNS:
        _ = __await results.ready()
        if results.pop() != 1:
            failed += 1
        k += 1
    _ = __await acceptor^.join()
    _ = __await sleep_ms(60)  # the servers' closes
    l.close()
    results.free()
    return failed


def test_unsent_bytes_stay_with_their_connection() raises:
    """A closed connection's unfinished send must not go out on the next
    connection to use the same table entry."""
    var rt = Runtime()
    assert_equal(rt.block_on(unsent_bytes_case()), 0)


@no_inline
def _queue_behind(s: TcpStream, buf: Int, n: Int) -> Int:
    return TcpTransport.send(s.src, s.gen, 0, buf, n)


@no_inline
def _poll_timeout(ns: Int) -> Int:
    return current_executor()[].io.poll_timeout(ns)


__async def linger_due_case() -> Int:
    """A closed connection with bytes queued behind a stuck send lingers, and a
    quiet worker's wait must end in time to cancel it. 0, or which check failed;
    -100 if the case wasn't reached (no ring, or the send never stuck)."""
    comptime if CompilationTarget.is_linux():
        current_executor()[].io.main_wait = True
        current_executor()[].io.uring_wanted = True
    var l = listen_any()
    if l.src == 0:
        return -1
    var closed = Channel[Int].create(1)
    var client = spawn(silent_client(l.local_port(), closed))
    var a = __await l.accept()
    if not a.ok():
        return -2
    var s = a.stream
    var code = -100
    if _uring_of(s):
        comptime CHUNK = 64 * 1024
        var buf = unsafe_alloc[UInt8](CHUNK)
        fill_pattern(buf, CHUNK, 0, 7)
        var tries = 0
        while tries < 4096 and not _send_in_flight(s):
            if TcpTransport.send(s.src, s.gen, 0, Int(buf), CHUNK) != CHUNK:
                break
            _ = __await sleep_ms(2)
            tries += 1
        if _send_in_flight(s) and _queue_behind(s, Int(buf), CHUNK) == CHUNK:
            if _poll_timeout(-1) != -1:
                code = 1  # nothing lingers yet: no limit from it
            else:
                s.close()  # with bytes behind the stuck send: it lingers
                var limit = _poll_timeout(-1)
                if limit < 0 or limit > 10_000_000_000:
                    code = 2  # no wait limit, or past the linger's deadline
                elif _poll_timeout(5) != 5:
                    code = 3  # a sooner timeout stays
                else:
                    code = 0
        buf.unsafe_free()
    if code != 0:
        s.close()
    _ = closed.try_send(1)
    _ = __await client^.join()
    closed.free()
    _ = __await sleep_ms(20)  # the reset ends the send; the fd closes
    l.close()
    return code


def test_a_lingering_send_limits_a_quiet_workers_wait() raises:
    var rt = Runtime()
    var code = rt.block_on(linger_due_case())
    if code == -100:
        return  # not on io_uring here
    assert_equal(code, 0)


@no_inline
def _send_waits(s: TcpStream) -> Bool:
    return src_at(s.src)[].tx_wait


@no_inline
def _sends_outliving_their_call() -> Int:
    """Sends that don't wait for room and haven't completed (-1: one ever did
    outlive the call that submitted it, and the worker stopped using them)."""
    var ex = current_executor()
    return ex[].io.now_live if ex[].io.now_ok else -1


comptime _PIECE = 8 * 1024


@no_inline
def _out_of_order(buf: Buf, n: Int, at: Int) -> Int:
    return 0 if check_pattern(buf, n, at, 11) else 1


__async def late_reader(port: Int, go: Channel[Int], results: Channel[Int]) -> Int:
    """Connect, read nothing until told how much was sent, then read that
    (1 in `results` if every byte came, in order) and on to the end (how many
    more came, or -1 if out of order)."""
    var c = __await connect("127.0.0.1", port)
    if not c.ok():
        _ = results.try_send(-1)
        _ = results.try_send(-1)
        return 0
    _ = __await go.ready()
    var want = go.pop()
    var s = c.stream
    var buf = unsafe_alloc[UInt8](65536)
    # Counts kept in memory, not in locals: several are read after a loop that
    # suspends (docs/ASYNC-ENVELOPE.md, rule 7). [0] bytes read, [1] reads out
    # of order, [2] 1 until the stream ends.
    var n = unsafe_alloc[Int](3)
    n[unsafe_offset=0] = 0
    n[unsafe_offset=1] = 0
    n[unsafe_offset=2] = 1
    while n[unsafe_offset=2] == 1 and n[unsafe_offset=0] < want:
        var r = __await s.read(Int(buf), min(65536, want - n[unsafe_offset=0]))
        if not r.ok() or r.n == 0:
            n[unsafe_offset=2] = 0
        else:
            n[unsafe_offset=1] += _out_of_order(buf, r.n, n[unsafe_offset=0])
            n[unsafe_offset=0] += r.n
    _ = results.try_send(1 if n[unsafe_offset=1] == 0 and n[unsafe_offset=0] == want else -n[unsafe_offset=0] - 2)
    while n[unsafe_offset=2] == 1:
        var r2 = __await s.read(Int(buf), 65536)
        if not r2.ok() or r2.n == 0:
            n[unsafe_offset=2] = 0
        else:
            n[unsafe_offset=1] += _out_of_order(buf, r2.n, n[unsafe_offset=0])
            n[unsafe_offset=0] += r2.n
    _ = results.try_send(n[unsafe_offset=0] - want if n[unsafe_offset=1] == 0 else -1)
    buf.unsafe_free()
    n.unsafe_free()
    s.close()
    return 0


@no_inline
def _send_piece(s: TcpStream, buf: Buf, sent: Pointer[Int, MutUntrackedOrigin]) -> Bool:
    """The next piece of the pattern queued whole: `sent[]` counts it."""
    fill_pattern(buf, _PIECE, sent[], 11)
    if TcpTransport.send(s.src, s.gen, 0, Int(buf), _PIECE) != _PIECE:
        return False
    sent[] += _PIECE
    return True


__async def small_sends_case() -> Int:
    """Small sends, one a sleep, to a peer that isn't reading. A quiet worker's
    send goes with the call that puts it to sleep and doesn't wait for room, so
    once the socket's buffer is full one comes back unsent or sent in part: it,
    and what's queued behind it, must still arrive whole and in order, by a
    send that waits. 0, or which check failed; -100 if the case wasn't
    reached (no ring, or the buffer never filled)."""
    comptime if CompilationTarget.is_linux():
        current_executor()[].io.main_wait = True
        current_executor()[].io.uring_wanted = True
    var l = listen_any()
    if l.src == 0:
        return -1
    var go = Channel[Int].create(1)
    var results = Channel[Int].create(2)
    var reader = spawn(late_reader(l.local_port(), go, results))
    var a = __await l.accept()
    if not a.ok():
        return -2
    var s = a.stream
    var buf = unsafe_alloc[UInt8](_PIECE)
    var sent = unsafe_alloc[Int](1)  # in memory: read after a loop that suspends
    sent[] = 0
    var code = -100
    if _uring_of(s):
        var tries = 0
        while tries < 4096 and not _send_waits(s):
            if not _send_piece(s, buf, sent):
                break
            _ = __await sleep_ms(1)  # the worker sleeps: the send goes with its wait
            tries += 1
        if _send_waits(s):
            code = 0
            if _sends_outliving_their_call() != 0:
                code = 1
            # Queued behind the send now waiting for room:
            if not (_send_piece(s, buf, sent) and _send_piece(s, buf, sent) and _send_piece(s, buf, sent)):
                code = 2
    _ = go.try_send(sent[])
    _ = __await results.ready()
    if results.pop() != 1 and code == 0:
        code = 3  # bytes lost, repeated or out of order
    if code == 0:
        _ = __await sleep_ms(5)
        if _send_waits(s):
            code = 4  # everything went: the next send needn't wait
        elif not _send_piece(s, buf, sent):
            code = 5
        _ = __await sleep_ms(5)
        if code == 0 and _sends_outliving_their_call() != 0:
            code = 6
    s.shutdown_write()
    _ = __await results.ready()
    if results.pop() != (_PIECE if code == 0 else 0) and code == 0:
        code = 7
    _ = __await reader^.join()
    buf.unsafe_free()
    sent.unsafe_free()
    s.close()
    l.close()
    go.free()
    results.free()
    return code


def test_small_sends_to_a_peer_not_reading_arrive_whole() raises:
    var rt = Runtime()
    var code = rt.block_on(small_sends_case())
    if code == -100:
        return  # not on io_uring here
    assert_equal(code, 0)


comptime _THROUGH_TOTAL = 8 * 1024 * 1024


@no_inline
def _send_more(s: TcpStream, buf: Buf, sent: Pointer[Int, MutUntrackedOrigin]) -> Bool:
    """The pattern's next piece, as much of it as the queue took (a queue
    written through in part has room for less than a piece): `sent[]` counts
    it. False when none was taken."""
    var n = min(_PIECE, _THROUGH_TOTAL - sent[])
    fill_pattern(buf, n, sent[], 11)
    var k = TcpTransport.send(s.src, s.gen, 0, Int(buf), n)
    if k <= 0:
        return False
    sent[] += k
    return True


__async def full_queue_case(turn_had: Bool) -> Int:
    """A writer that queues without waiting, far more than its connection's
    queue holds (half of URING_TX_SLACK), to a reader that doesn't read yet.
    A full queue with no send in flight is written to the socket there and
    then, so in its first step, before any trip to the ring, part of what
    the writer had taken has left the queue; and it has had no more taken
    than the turn's limit and a queue, whatever room the socket has. With
    `turn_had` the connection has written through as often as it may before
    the ring has its sends again: its queue then fills once and waits for
    the ring, as every full queue did.
    Turn after turn the socket fills; from there what is queued waits for a
    send that waits, and the rest follows once the reader reads. Every byte
    must arrive once, in order. 0, or which check failed; -100 if not on
    io_uring here."""
    comptime if CompilationTarget.is_linux():
        current_executor()[].io.main_wait = True
        current_executor()[].io.uring_wanted = True
    var l = listen_any()
    if l.src == 0:
        return -1
    var go = Channel[Int].create(1)
    var results = Channel[Int].create(2)
    var reader = spawn(late_reader(l.local_port(), go, results))
    var a = __await l.accept()
    if not a.ok():
        return -2
    var s = a.stream
    var buf = unsafe_alloc[UInt8](_PIECE)
    var sent = unsafe_alloc[Int](1)  # in memory: read after a loop that suspends
    sent[] = 0
    var code = -100
    if _uring_of(s):
        code = 0
        # Room for the turn's limit where the system allows it (it grants what
        # its own limit does: the checks hold for any size).
        _ = sys_setsockopt_int(Int32(src_at(s.src)[].fd), SOL_SOCKET, SO_SNDBUF, 1024 * 1024)
        if turn_had:
            src_at(s.src)[].tx_thru = _THROUGH_MAX
        # One step, no turn given up: only what is written through leaves.
        while sent[] < _THROUGH_TOTAL and _send_more(s, buf, sent):
            pass
        var queue = URING_TX_SLACK // 2
        if turn_had:
            if sent[] != queue:
                code = 7  # written through again, its turn already had
        elif _queued(s) == sent[]:
            code = 1  # all of it is still queued: nothing went through
        elif sent[] > TURN_SEND_MAX + queue:
            code = 8  # the writer went on past its turn
        if code == 0 and _send_in_flight(s):
            code = 3  # a send was handed to the ring within the step
        # Turn after turn, the reader not reading yet, until the socket is
        # full: nothing more taken for 50 ms.
        var quiet = 0
        while code == 0 and sent[] < _THROUGH_TOTAL and quiet < 50:
            if _send_more(s, buf, sent):
                quiet = 0
            else:
                _ = __await sleep_ms(1)
                quiet += 1
        if code == 0 and sent[] == _THROUGH_TOTAL:
            code = 2  # the socket never filled: a write taken in part isn't tested
        _ = go.try_send(_THROUGH_TOTAL)  # the reader reads from here
        var waits = 0
        while code == 0 and sent[] < _THROUGH_TOTAL and waits < 20000:
            if not _send_more(s, buf, sent):
                _ = __await sleep_ms(1)
                waits += 1
        if code == 0 and sent[] < _THROUGH_TOTAL:
            code = 4
    else:
        _ = go.try_send(0)
    s.shutdown_write()
    _ = __await results.ready()
    if results.pop() != 1 and code == 0:
        code = 5  # bytes lost, repeated or out of order
    _ = __await results.ready()
    if results.pop() != 0 and code == 0:
        code = 6  # more came than was sent
    _ = __await reader^.join()
    buf.unsafe_free()
    sent.unsafe_free()
    s.close()
    l.close()
    go.free()
    results.free()
    return code


def test_a_full_queue_is_written_to_the_socket_at_once() raises:
    var rt = Runtime()
    var code = rt.block_on(full_queue_case(False))
    if code == -100:
        return  # not on io_uring here
    assert_equal(code, 0)


def test_a_full_queue_waits_once_its_writer_has_had_a_turn() raises:
    var rt = Runtime()
    var code = rt.block_on(full_queue_case(True))
    if code == -100:
        return  # not on io_uring here
    assert_equal(code, 0)


__async def nap_took(ms: Int) -> Int:
    var t0 = now_ns()
    _ = __await sleep_ms(ms)
    return (now_ns() - t0) // 1_000_000


__async def far_deadline_case() -> Int:
    """A worker waiting in its ring, with a timer a few seconds off: it's a
    timeout entry in the ring that wakes it then, not a timeout of the wait's
    own (`IoDriver._tick`), while a nearer timer still is. 0, or which nap
    took the wrong time; -100 if not on io_uring here."""
    comptime if CompilationTarget.is_linux():
        current_executor()[].io.main_wait = True
        current_executor()[].io.uring_wanted = True
    var l = listen_any()
    if l.src == 0:
        return -1
    var closed = Channel[Int].create(1)
    var client = spawn(silent_client(l.local_port(), closed))
    var a = __await l.accept()
    if not a.ok():
        return -2
    var s = a.stream
    var code = -100
    if _uring_of(s):
        code = 0
        var far = spawn(nap_took(2300))
        var near = spawn(nap_took(150))
        var short = __await near^.join()
        if short < 150 or short > 450:
            code = 1
        var long = __await far^.join()
        if code == 0 and (long < 2300 or long > 2700):
            code = 2
        var again = spawn(nap_took(2100))  # with no entry pending now
        var second = __await again^.join()
        if code == 0 and (second < 2100 or second > 2500):
            code = 3
    s.close()
    _ = closed.try_send(1)
    _ = __await client^.join()
    closed.free()
    l.close()
    return code


def test_a_far_deadline_wakes_a_worker_waiting_in_its_ring() raises:
    var rt = Runtime()
    var code = rt.block_on(far_deadline_case())
    if code == -100:
        return  # not on io_uring here
    assert_equal(code, 0)


def test_connect_refused() raises:
    var rt = Runtime()
    assert_equal(rt.block_on(refused()), ECONNREFUSED)


# ---------------------------------------------- timeouts, close, cancel

__async def silent_client(port: Int, hold_ms: Int) -> Int:
    var c = __await connect("127.0.0.1", port)
    _ = __await sleep_ms(hold_ms)
    c.stream.close()
    return 0


__async def read_with_timeout(l: TcpListener) -> Int:
    var a = __await l.accept()
    var buf = unsafe_alloc[UInt8](16)
    var t0 = now_ns()
    var r = __await a.stream.read_until(Int(buf), 16, t0 + 50_000_000)
    var waited = (now_ns() - t0) // 1_000_000
    a.stream.close()
    buf.unsafe_free()
    return waited if r.err == ERR_TIMED_OUT else -1000 - r.err


__async def timeout_case() -> Int:
    var l = listen_any()
    var r = spawn(read_with_timeout(l))
    var c = spawn(silent_client(l.local_port(), 200))
    var v = __await r^.join()
    _ = __await c^.join()
    l.close()
    return v


def test_read_timeout() raises:
    var rt = Runtime()
    var waited = rt.block_on(timeout_case())
    assert_true(waited >= 49 and waited < 150, String("waited ", waited, " ms"))


__async def blocked_reader(s: TcpStream) -> Int:
    var buf = unsafe_alloc[UInt8](16)
    var r = __await s.read(Int(buf), 16)
    buf.unsafe_free()
    return r.err


__async def close_or_cancel(cancel: Bool) -> Int:
    var l = listen_any()
    var c = spawn(silent_client(l.local_port(), 100))
    var a = __await l.accept()
    var reader = spawn(blocked_reader(a.stream))
    _ = __await sleep_ms(10)
    if cancel:
        reader.cancel()
    else:
        a.stream.close()  # another task closing the socket under the reader
    var err = __await reader^.join()
    a.stream.close()
    _ = __await c^.join()
    l.close()
    return err


def test_close_wakes_blocked_reader() raises:
    var rt = Runtime()
    assert_equal(rt.block_on(close_or_cancel(False)), ERR_CLOSED)


def test_cancel_blocked_read() raises:
    var rt = Runtime()
    assert_equal(rt.block_on(close_or_cancel(True)), ERR_CANCELLED)


# ------------------------------------------------ slow reader isolation

__async def flood(s: TcpStream, total: Int) -> Int:
    var buf = unsafe_alloc[UInt8](total)
    var w = __await s.write_all(Int(buf), total)
    buf.unsafe_free()
    return w.err


__async def slow_reader_isolation() -> Int:
    var l = listen_any()
    var port = l.local_port()
    # Client A connects and never reads.
    var a_client = spawn(silent_client(port, 300))
    var a = __await l.accept()
    # The server floods A: write_all blocks once A's buffers are full.
    var flooder = spawn(flood(a.stream, 64 * 1024 * 1024))
    # Meanwhile a normal client B must be served promptly.
    var results = Channel[Int].create(1)
    var acc = spawn(accept_n(l, 1))
    var t0 = now_ns()
    spawn(echo_client(port, 3, 5, 1000, results, 0)).detach()
    _ = __await results.ready()
    var b_ok = results.pop()
    var b_ms = (now_ns() - t0) // 1_000_000
    # Unblock the flooder by closing A's server side.
    a.stream.close()
    var flood_err = __await flooder^.join()
    _ = __await acc^.join()
    _ = __await a_client^.join()
    results.free()
    l.close()
    if b_ok != 1:
        return -1
    if flood_err == 0:
        return -2  # 64 MB can't have fit into a peer that never reads
    return b_ms


def test_slow_reader_does_not_block_others() raises:
    var rt = Runtime()
    var b_ms = rt.block_on(slow_reader_isolation())
    assert_true(b_ms >= 0 and b_ms < 250, String("B took ", b_ms, " ms (or failed)"))


def buffer_ring_here() -> Bool:
    """Whether a worker here can have its connections on io_uring: what
    `IoDriver._ring_ready` tries, a ring and its provided buffers."""
    comptime if not CompilationTarget.is_linux():
        return False
    try:
        var r = Uring(_RING_ENTRIES, _RING_CQ, main_wait=True)
        r.setup_buffers(_RING_BUFFERS, _RING_BUFFER, _BUF_GROUP, _RING_START)
        return True
    except:
        return False


def main() raises:
    # The tests that need a connection on the ring are reported as skipped
    # where there is none, not as passed.
    var suite = TestSuite.discover_tests[__functions_in_module()]()
    if not buffer_ring_here():
        suite.skip[test_a_connection_not_being_read_holds_none_of_the_rings_buffers]()
        suite.skip[test_a_lingering_send_limits_a_quiet_workers_wait]()
        suite.skip[test_small_sends_to_a_peer_not_reading_arrive_whole]()
        suite.skip[test_a_full_queue_is_written_to_the_socket_at_once]()
        suite.skip[test_a_full_queue_waits_once_its_writer_has_had_a_turn]()
        suite.skip[test_a_far_deadline_wakes_a_worker_waiting_in_its_ring]()
    suite^.run()
