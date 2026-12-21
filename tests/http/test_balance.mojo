# A worker with more to do than it has time for hands connections to workers that
# have time (`ServerConfig.balance_workers`, mojo_http/http/balance.mojo).
#
# The kernel spreads these tests' connections over four workers. Each asks who
# serves it (`/who`: the worker's executor), the worker with the most is picked,
# and only its connections go on: requests that each keep the worker busy for a
# third of a millisecond, as fast as they are answered. That worker has no time left
# and the other three sleep, which is the case the server is to mend: connections
# must come to be answered by other workers, every request answered once, in order,
# on the connection it was sent on. Some connections send two requests at a time,
# and some a second one a moment after the first, so that bytes are in hand, and
# arriving, as a connection goes.

from std.testing import assert_equal, assert_true, TestSuite
from std.time import perf_counter_ns

from mojo_http.http import HttpServer, Request, Response, Router, ServerConfig
from mojo_http.http.buffer import ByteBuf
from mojo_http.http.parser import find_head_end
from mojo_http.net import TcpStream, connect
from mojo_http.runtime import Channel, Runtime, current_executor, now_ns, sleep_ms, spawn, yield_now

comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]
comptime IntPtr = Pointer[Int, MutUntrackedOrigin]
comptime ServerPtr = Pointer[HttpServer, MutUntrackedOrigin]

comptime WORKERS = 4
comptime CONNECTIONS = 48
comptime SPIN_NS = 300_000


# ------------------------------------------------------------ server side


def who(req: Request, res: Response):
    res.text(Int(current_executor()))


def spin(req: Request, res: Response):
    var until = Int(perf_counter_ns()) + SPIN_NS
    while Int(perf_counter_ns()) < until:
        pass
    res.text(Int(current_executor()))


def start_server(config: ServerConfig) raises -> HttpServer:
    var r = Router()
    r.get("/who", who)
    r.get("/spin", spin)
    return HttpServer.start(r^, "127.0.0.1", 0, workers=WORKERS, config=config)


# ------------------------------------------------------------ client side


@no_inline
def alloc_buf() -> Int:
    from std.memory.alloc import unsafe_alloc

    var p = unsafe_alloc[ByteBuf](1)
    p.unsafe_write(ByteBuf(8192))
    return Int(p)


@no_inline
def buf_room(addr: Int, n: Int) -> Int:
    var b = BufPtr(unsafe_from_address=addr)
    b[].reserve(n)
    return b[].write_ptr()


@no_inline
def buf_writable(addr: Int) -> Int:
    return BufPtr(unsafe_from_address=addr)[].writable()


@no_inline
def buf_commit(addr: Int, n: Int):
    BufPtr(unsafe_from_address=addr)[].commit(n)


@no_inline
def free_buf(addr: Int):
    var p = BufPtr(unsafe_from_address=addr)
    p.unsafe_deinit_pointee()
    p.unsafe_free()


comptime NOT_YET = -1
comptime MALFORMED = -2


@no_inline
def take_response(addr: Int) -> Int:
    """The first response in the buffer, taken out of it: the worker its body names;
    NOT_YET if it is not all there; MALFORMED if it is not a 200 with a number."""
    var b = BufPtr(unsafe_from_address=addr)
    var end = find_head_end(b[].read_ptr(), b[].readable(), 0)
    if end < 0:
        return NOT_YET
    var text = b[].to_string()
    if not text.startswith("HTTP/1.1 200 "):
        return MALFORMED
    var at = text.find("Content-Length: ").or_else(-1)
    if at < 0 or at >= end:
        return MALFORMED
    var n = digits(text, at + 16, end)
    if n < 0:
        return MALFORMED
    if b[].readable() < end + n:
        return NOT_YET
    var worker = digits(text, end, end + n)
    if worker < 0:
        return MALFORMED
    b[].consume(end + n)
    b[].compact()
    return worker


@no_inline
def digits(text: String, at: Int, limit: Int) -> Int:
    """The number written at `at` (one digit at least, ending before `limit`), or -1."""
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(text.unsafe_ptr()))
    var v = 0
    var k = at
    while k < limit and p[unsafe_offset=k] >= UInt8(48) and p[unsafe_offset=k] <= UInt8(57):
        v = v * 10 + Int(p[unsafe_offset=k]) - 48
        k += 1
    return v if k > at else -1


comptime WHO = "GET /who HTTP/1.1\r\nHost: t\r\n\r\n"
comptime SPIN = "GET /spin HTTP/1.1\r\nHost: t\r\n\r\n"
comptime SPIN_TWICE = "GET /spin HTTP/1.1\r\nHost: t\r\n\r\nGET /spin HTTP/1.1\r\nHost: t\r\n\r\n"


__async def answers(stream: TcpStream, buf: Int, want: Int, deadline: Int) -> Int:
    """Read `want` responses. The worker that sent the last one, or a number below
    zero: MALFORMED, or -3 for a connection that ended or a read that failed."""
    var worker = NOT_YET
    var got = 0
    while got < want:
        var r = take_response(buf)
        if r == MALFORMED:
            return MALFORMED
        if r >= 0:
            worker = r
            got += 1
            continue
        var w = buf_room(buf, 2048)
        var read = __await stream.read_until(w, buf_writable(buf), deadline)
        if not read.ok() or read.n == 0:
            return -3
        buf_commit(buf, read.n)
    return worker


@no_inline
def new_flag() -> Int:
    """A flag the client's tasks read, on the heap: the address of a local would be
    that of a variable the compiler takes for unused once it has been passed."""
    from std.memory.alloc import unsafe_alloc

    var p = unsafe_alloc[Int](1)
    p.unsafe_write(0)
    return Int(p)


@no_inline
def free_flag(addr: Int):
    IntPtr(unsafe_from_address=addr).unsafe_free()


@no_inline
def slot(base: Int, i: Int) -> IntPtr:
    return IntPtr(unsafe_from_address=base).unsafe_offset(i)


__async def busy_client(stream: TcpStream, kind: Int, first: Int, until: Int, stopping: Int, results: Channel[Int]):
    """One connection of the busy worker's: requests until `until`. Reports how many
    were answered, doubled, plus one if a worker other than `first` answered any; or
    -1 if anything went wrong while the server was not being stopped (`stopping`
    holds 1 once it is)."""
    var buf = alloc_buf()
    var served = 0
    var elsewhere = 0
    var failed = False
    while now_ns() < until and not failed:
        var want = 1
        if kind == 1:
            _ = __await stream.write_all(Int(SPIN_TWICE.ptr()), SPIN_TWICE.byte_length())
            want = 2
        elif kind == 2:
            _ = __await stream.write_all(Int(SPIN.ptr()), SPIN.byte_length())
            _ = __await yield_now()
            _ = __await stream.write_all(Int(SPIN.ptr()), SPIN.byte_length())
            want = 2
        else:
            _ = __await stream.write_all(Int(SPIN.ptr()), SPIN.byte_length())
        var worker = __await answers(stream, buf, want, until + 5_000_000_000)
        if worker < 0:
            failed = True
        else:
            served += want
            if worker != first:
                elsewhere = 1
    stream.close()
    free_buf(buf)
    if failed and slot(stopping, 0)[] == 0:
        _ = results.try_send(-1)
    else:
        _ = results.try_send(served * 2 + elsewhere)


@no_inline
def end_server(server: Int, how: Int, stopping: Int):
    slot(stopping, 0)[] = 1
    if how == 1:
        ServerPtr(unsafe_from_address=server)[].stop()
    else:
        ServerPtr(unsafe_from_address=server)[].shutdown(2000)


__async def uneven(port: Int, run_ms: Int, server: Int, how: Int, stopping: Int, connections: Int = CONNECTIONS) -> Int:
    """Open `connections`, find the worker with the most, and keep that worker's
    busy for `run_ms`. Then, if `how` is not 0, stop the server (1) or shut it down
    gracefully (2) with the load still on. Returns the requests answered, times four;
    plus 1 if some connection was answered by more than one worker; plus 2 if
    anything went wrong."""
    var streams = List[TcpStream]()
    var workers = List[Int]()
    var buf = alloc_buf()
    var wrong = 0
    for _ in range(connections):
        var c = __await connect("127.0.0.1", port, attempts=20)
        if not c.ok():
            wrong = 2
            break
        _ = __await c.stream.write_all(Int(WHO.ptr()), WHO.byte_length())
        var w = __await answers(c.stream, buf, 1, now_ns() + 5_000_000_000)
        if w < 0:
            wrong = 2
            break
        streams.append(c.stream)
        workers.append(w)
    free_buf(buf)
    # The worker with the most connections is the one kept busy.
    var hot = 0
    var most = 0
    for i in range(len(workers)):
        var n = 0
        for j in range(len(workers)):
            if workers[j] == workers[i]:
                n += 1
        if n > most:
            most = n
            hot = workers[i]
    var results = Channel[Int].create(CONNECTIONS)
    var until = now_ns() + run_ms * 1_000_000
    var started = 0
    for i in range(len(streams)):
        if workers[i] == hot and wrong == 0:
            spawn(busy_client(streams[i], started % 3, hot, until, stopping, results)).detach()
            started += 1
        else:
            streams[i].close()
    if how != 0 and wrong == 0:
        _ = __await sleep_ms(run_ms // 2)
        end_server(server, how, stopping)
    var served = 0
    var elsewhere = 0
    for _ in range(started):
        _ = __await results.ready()
        var r = results.pop()
        if r < 0:
            wrong = 2
        else:
            served += r >> 1
            elsewhere = elsewhere | (r & 1)
    results.free()
    return served * 4 + elsewhere + wrong


comptime ELSEWHERE = 1
comptime WRONG = 2
comptime MOVED = 4


def run_uneven(config: ServerConfig, run_ms: Int) raises -> Int:
    """`uneven` without a stop: the requests answered, times eight; plus ELSEWHERE,
    WRONG (as `uneven` reports them), and MOVED if the server counts connections it
    moved (`ServerStats.moved`)."""
    var server = start_server(config)
    var stopping = new_flag()
    var rt = Runtime()
    var r = rt.block_on(uneven(server.port(), run_ms, 0, 0, stopping))
    var moved = server.stats().moved
    server.stop()
    _ = server.join()
    free_flag(stopping)
    return ((r >> 2) << 3) | (r & 3) | (MOVED if moved > 0 else 0)


# ------------------------------------------------------------------ tests


def check_moves(config: ServerConfig) raises:
    var r = run_uneven(config, 2500)
    assert_equal(r & WRONG, 0, "a request went unanswered, or was answered wrongly")
    assert_true((r & MOVED) != 0, "the busy worker handed no connection on")
    assert_true((r & ELSEWHERE) != 0, "no connection was answered by a second worker")
    # One worker alone answers 3,000 a second at a third of a millisecond each:
    # 7,500 in this time. With the others' help from half a second in, far more.
    assert_true((r >> 3) > 9000, String("only ", r >> 3, " requests answered"))


def test_a_busy_worker_hands_connections_to_idle_ones() raises:
    check_moves(ServerConfig.default())


def test_and_without_io_uring() raises:
    var config = ServerConfig.default()
    config.io_uring = False
    check_moves(config)


comptime FEW = 12


@no_inline
def open_now(server: Int) -> Int:
    return ServerPtr(unsafe_from_address=server)[].stats().connections


__async def fill(port: Int, server: Int, places: Int) -> Int:
    """Offer the server far more connections than it has places for. Returns how many
    it has open once it has had time to take every one it will, times a thousand, plus
    how many of them the worker with the most has."""
    var streams = List[TcpStream]()
    for _ in range(places * 5):
        var c = __await connect("127.0.0.1", port, attempts=20)
        if c.ok():
            streams.append(c.stream)
            _ = __await c.stream.write_all(Int(WHO.ptr()), WHO.byte_length())
    var until = now_ns() + 5_000_000_000
    while now_ns() < until and open_now(server) < places:
        _ = __await sleep_ms(10)
    _ = __await sleep_ms(300)  # (one place too many would be taken by now)
    var open = open_now(server)
    var workers = List[Int]()
    for stream in streams:
        # (The ones it has no place for wait in the kernel, unanswered.)
        var buf = alloc_buf()
        var w = __await answers(stream, buf, 1, now_ns() + 10_000_000)
        free_buf(buf)
        if w >= 0:
            workers.append(w)
    var most = 0
    for i in range(len(workers)):
        var n = 0
        for j in range(len(workers)):
            if workers[j] == workers[i]:
                n += 1
        most = max(most, n)
    for stream in streams:
        stream.close()
    return open * 1000 + most


def check_places(io_uring: Bool) raises:
    # Each of the four workers has twelve places of the 48 (`max_connections`), and
    # there are twelve connections: wherever the kernel sends them they are taken.
    # A connection that moves takes its place with it, so the worker it leaves can
    # accept no more than before and the one it comes to no fewer. When it closes the
    # place goes back to the worker that accepted it. So afterwards the places are all
    # there, no more of them, and where they were: offered 240 connections, the server
    # has 48 open, twelve on each worker.
    var config = ServerConfig.default()
    config.max_connections = WORKERS * FEW
    config.io_uring = io_uring
    var server = start_server(config)
    var stopping = new_flag()
    var rt = Runtime()
    var r = rt.block_on(uneven(server.port(), 2000, 0, 0, stopping, FEW))
    var moved = server.stats().moved
    var full = rt.block_on(fill(server.port(), Int(Pointer(to=server)), WORKERS * FEW))
    server.stop()
    _ = server.join()
    free_flag(stopping)
    assert_equal(r & WRONG, 0, "a request went unanswered, or was answered wrongly")
    assert_true(moved > 0, "the busy worker handed no connection on")
    assert_equal(full // 1000, WORKERS * FEW, "connections open")
    assert_equal(full % 1000, FEW, "connections on the worker with the most")


def test_places_under_a_limit_come_back_when_moved_connections_close() raises:
    check_places(True)
    check_places(False)


def test_off_every_connection_stays_where_it_was_accepted() raises:
    var config = ServerConfig.default()
    config.balance_workers = False
    var r = run_uneven(config, 400)
    assert_equal(r & 7, 0, "a connection moved, or a request went unanswered")


def check_ends(how: Int, io_uring: Bool) raises:
    """The server is stopped, or shut down, while a worker is handing connections on:
    it stops, and nothing is answered wrongly before it has."""
    # (A worker looks at the others every quarter of a second, counts for one window
    # and hands on during the next: connections are moving from half a second in.)
    for run_ms in [1100, 1300, 1500]:
        var config = ServerConfig.default()
        config.io_uring = io_uring
        var server = start_server(config)
        var stopping = new_flag()
        var rt = Runtime()
        var r = rt.block_on(uneven(server.port(), run_ms, Int(Pointer(to=server)), how, stopping))
        assert_equal(server.join(), 0)
        free_flag(stopping)
        assert_equal(r & WRONG, 0, "answered wrongly before the server was stopped")


def test_stopped_while_connections_move() raises:
    check_ends(1, True)
    check_ends(1, False)


def test_shut_down_gracefully_while_connections_move() raises:
    check_ends(2, True)
    check_ends(2, False)


def test_stopped_or_shut_down_before_a_worker_has_taken_a_turn() raises:
    # The task that takes other workers' connections may not have run yet when the
    # server is told to end: the workers end all the same.
    for how in [1, 2, 1, 2, 1, 2]:
        var server = start_server(ServerConfig.default())
        if how == 1:
            server.stop()
        else:
            server.shutdown(1000)
        assert_equal(server.join(), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
