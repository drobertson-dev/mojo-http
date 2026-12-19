# A WebSocket whose connection two tasks wait on: the handler receives while
# a task it spawned sends (the shape of the reverse proxy's two directions,
# and of every WebSocket of the ASGI bridge). Over TLS without io_uring a
# read may have a record to write first, so both tasks can be waiting for
# room on the one socket, and each must still be woken: by room, and by the
# client going away. The clients here stop reading, so the server's sends
# have to wait (its send buffer and their receive buffers are made small:
# no megabytes are needed to fill them), then read everything, then leave.
# What is asserted is counted: every message arrives, and the server has no
# connection and no handler left afterwards. The deadlines only ever fail a
# test. Then the same socket with one task: what a handler's receive left
# queued goes out when the client reads again, without the client having to
# send anything first.

from std.ffi import c_int
from std.memory import alloc, dealloc, Layout
from std.os import abort
from std.pathlib import Path
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.client.client import Client, ClientTlsConfig, _call_stream
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import Request as ClientRequest
from mojo_http.client.websocket import ClientWebSocket, connect_websocket, ws_call
from mojo_http.http import WS_TEXT, HttpServer, Request, Response, Router, ServerConfig
from mojo_http.http.buffer import ByteBuf
from mojo_http.http.server import _conn, _live
from mojo_http.http.websocket import WebSocket
from mojo_http.net import connect
from mojo_http.platform.socket import SO_RCVBUF, SO_SNDBUF, SOL_SOCKET, sys_setsockopt_int
from mojo_http.runtime import Runtime, now_ns, sleep_ms, spawn
from mojo_http.runtime.io import src_at


comptime DATA = "tests/client/data/"

comptime SMALL = 1000
"""A message that waits to go out with the others (under the 64 KiB a
WebSocket queues before a send waits for the socket)."""
comptime BIG = 70000
"""One whose send waits for the socket."""

# The Ints a test shares with its server's handlers (at the query's address).
comptime STARTED = 0  # handlers begun
comptime RETURNED = 1  # handlers returned
comptime ROUNDS = 2  # what each second task sends: this many times a small message...
comptime BIG_TOO = 3  # ...and, if not 0, a big one after it
comptime PAUSE_MS = 4  # the second task's pause after each small message
comptime PAYLOAD = 5  # BIG bytes to send from
comptime HEARD = 6  # messages the handlers received
comptime SENDERS_DONE = 7  # second tasks that sent everything
comptime CELLS = 8

comptime IntPtr = Pointer[Int, MutUntrackedOrigin]


@no_inline
def at(cell: Int, i: Int) -> Int:
    return IntPtr(unsafe_from_address=cell)[unsafe_offset=i]


@no_inline
def bump(cell: Int, i: Int):
    IntPtr(unsafe_from_address=cell)[unsafe_offset=i] += 1


@no_inline
def cell_of(req: Request) -> Int:
    var cell = 0
    for b in req.query().as_bytes()[5:]:  # cell=ADDR
        cell = cell * 10 + Int(b) - 48
    return cell


@no_inline
def narrow_sends(h: Int, g: Int):
    """The connection's send buffer as small as the kernel makes one, so a
    few kilobytes nobody reads fill it."""
    var a = _live(h, g)
    if a != 0:
        _ = sys_setsockopt_int(c_int(src_at(_conn(a)[].src)[].fd), SOL_SOCKET, SO_SNDBUF, 4096)


__async def second(h: Int, g: Int, cell: Int) -> Int:
    """The second task: ROUNDS times a small message, a pause, and (with
    BIG_TOO) a big one."""
    var ws = WebSocket(h, g)
    var i = 0
    var ok = True
    while ok and i < at(cell, ROUNDS):
        ok = __await ws.send_binary(at(cell, PAYLOAD), SMALL) == 0
        if ok and at(cell, PAUSE_MS) > 0:
            _ = __await sleep_ms(at(cell, PAUSE_MS))
        if ok and at(cell, BIG_TOO) != 0:
            ok = __await ws.send_binary(at(cell, PAYLOAD), BIG) == 0
        i += 1
    if ok:
        bump(cell, SENDERS_DONE)
    return 0


__async def duo(req: Request, res: Response) -> Int:
    """Receives to the end while `second` sends."""
    var cell = cell_of(req)
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    bump(cell, STARTED)
    narrow_sends(ws._h, ws._g)
    var sender = spawn(second(ws._h, ws._g, cell))
    while True:
        if __await ws.receive() < 0:
            break
        bump(cell, HEARD)
    sender.cancel()
    _ = __await sender^.join()
    bump(cell, RETURNED)
    return 0


__async def answers_marks(req: Request, res: Response) -> Int:
    """One task: reads to the end, and answers the text message "mark" with
    "end" (anything else it only counts)."""
    var cell = cell_of(req)
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    bump(cell, STARTED)
    narrow_sends(ws._h, ws._g)
    var ok = True
    while ok:
        var kind = __await ws.receive()
        if kind < 0:
            ok = False
        else:
            bump(cell, HEARD)
            if kind == WS_TEXT and ws.message() == "mark":
                ok = __await ws.send_text("end") == 0
    bump(cell, RETURNED)
    return 0


def routes() -> Router:
    var r = Router()
    r.get[duo]("/duo")
    r.get[answers_marks]("/marks")
    return r^


# ------------------------------------------------------------ client side


@no_inline
def make_client(ca_file: StaticString = "") -> Client:
    try:
        return Client(ClientTlsConfig(ca_file), capacity=8, per_origin=2)
    except e:
        abort(String(e))


@no_inline
def make(url: String) -> ClientRequest:
    try:
        return ClientRequest(url)
    except e:
        abort(String(e))


@no_inline
def connected(var o: TaskOutcome[ClientWebSocket]) -> ClientWebSocket:
    if o.is_success():
        return o.take_value()
    return ClientWebSocket(0)


@no_inline
def narrow_receives(ws: ClientWebSocket):
    """The client's receive buffer as small as the kernel makes one."""
    if ws._state != 0:
        var s = _call_stream(ws_call(ws._state))
        _ = sys_setsockopt_int(c_int(src_at(s.src)[].fd), SOL_SOCKET, SO_RCVBUF, 32768)


@no_inline
def count_message(tally: Int, ws: ClientWebSocket, kind: Int) -> Bool:
    """Count the message by its size in the Ints at `tally` (small ones, big
    ones, anything else); False once the socket has ended."""
    if kind < 0:
        return False
    var n = len(ws.message_bytes())
    bump(tally, 0 if n == SMALL else (1 if n == BIG else 2))
    return True


comptime LATEST_NS = 30_000_000_000
"""Longer than anything here takes by far: a test that gets to it fails."""


__async def slow_reader(port: Int, cell: Int, tally: Int, says: Int, holds_ms: Int, slow: Int) -> Int:
    """A client of /duo that reads nothing for `holds_ms` (sending `says`
    small messages meanwhile, evenly spaced), then reads until it has the
    `ROUNDS` small messages and the big ones (the first `slow` of them a
    millisecond apart), counting them at `tally`; then goes, with no close."""
    var client = make_client(DATA + "ca.pem")
    var request = make(String("wss://localhost:", port, "/duo?cell=", cell))
    var o = __await connect_websocket(client, request)
    var ws = connected(o^)
    narrow_receives(ws)
    var step = holds_ms // max(says, 1)
    var i = 0
    while i < max(says, 1):
        if says > 0:
            _ = __await ws.send_text("still here")
        _ = __await sleep_ms(step)
        i += 1
    var want = at(cell, ROUNDS) * (2 if at(cell, BIG_TOO) != 0 else 1)
    var deadline = now_ns() + LATEST_NS
    var got = 0
    var more = True
    while more and got < want:
        var kind = __await ws.receive(deadline)
        more = count_message(tally, ws, kind)
        got += 1
        if got <= slow:
            _ = __await sleep_ms(1)
    return 0  # `ws` is dropped: its connection closes


comptime CLIENTS = 4


__async def several(port: Int, cell: Int, tally: Int, says: Int, holds_ms: Int, slow: Int) -> Int:
    """CLIENTS slow readers at once, each to its end."""
    var a = spawn(slow_reader(port, cell, tally, says, holds_ms, slow))
    var b = spawn(slow_reader(port, cell, tally, says, holds_ms, slow))
    var c = spawn(slow_reader(port, cell, tally, says, holds_ms, slow))
    var d = spawn(slow_reader(port, cell, tally, says, holds_ms, slow))
    _ = __await a^.join()
    _ = __await b^.join()
    _ = __await c^.join()
    _ = __await d^.join()
    return 0


__async def settled(server_addr: Int, cell: Int, handlers: Int) -> Int:
    """Wait until the server has no connection open and `handlers` handlers
    have returned (or LATEST_NS); how many connections it still has."""
    var deadline = now_ns() + LATEST_NS
    while (open_now(server_addr) != 0 or at(cell, RETURNED) < handlers) and now_ns() < deadline:
        _ = __await sleep_ms(5)
    return open_now(server_addr)


@no_inline
def open_now(server_addr: Int) -> Int:
    return Pointer[HttpServer, MutUntrackedOrigin](unsafe_from_address=server_addr)[].stats().connections


def two_tasks(rounds: Int, big: Bool, pause_ms: Int, says: Int, holds_ms: Int, slow: Int) raises:
    """CLIENTS slow readers of /duo over TLS (without io_uring: there a
    read waits for room only during the handshake). All their messages
    arrive, and when they have gone the server has no connection left and
    every handler has returned."""
    var cert = Path(String(DATA, "server_cert.pem")).read_text()
    var key = Path(String(DATA, "server_key.pem")).read_text()
    var config = ServerConfig.default()
    config.io_uring = False
    var server = HttpServer.start_tls(routes(), "127.0.0.1", 0, cert, key, workers=1, config=config)
    var payload = List[UInt8](length=BIG, fill=0x61)
    var cell = alloc(Layout[Int](length=CELLS))
    var out = alloc(Layout[Int](length=3))
    for i in range(CELLS):
        cell.unsafe_ptr()[unsafe_offset=i] = 0
    for i in range(3):
        out.unsafe_ptr()[unsafe_offset=i] = 0
    cell.unsafe_ptr()[unsafe_offset=ROUNDS] = rounds
    cell.unsafe_ptr()[unsafe_offset=BIG_TOO] = 1 if big else 0
    cell.unsafe_ptr()[unsafe_offset=PAUSE_MS] = pause_ms
    cell.unsafe_ptr()[unsafe_offset=PAYLOAD] = Int(payload.unsafe_ptr())
    var rt = Runtime()
    _ = rt.block_on(several(server.port(), Int(cell.unsafe_ptr()), Int(out.unsafe_ptr()), says, holds_ms, slow))
    var clients = CLIENTS
    var left = rt.block_on(settled(Int(Pointer(to=server)), Int(cell.unsafe_ptr()), clients))
    var started = cell.unsafe_ptr()[unsafe_offset=STARTED]
    var returned = cell.unsafe_ptr()[unsafe_offset=RETURNED]
    var senders = cell.unsafe_ptr()[unsafe_offset=SENDERS_DONE]
    var smalls = out.unsafe_ptr()[unsafe_offset=0]
    var bigs = out.unsafe_ptr()[unsafe_offset=1]
    var others = out.unsafe_ptr()[unsafe_offset=2]
    server.stop()
    _ = server.join()
    _ = payload^
    dealloc(cell^)
    dealloc(out^)
    assert_equal(started, clients, "handlers begun")
    assert_equal(senders, clients, "second tasks that sent everything")
    assert_equal(smalls, clients * rounds, "small messages that arrived")
    assert_equal(bigs, clients * rounds if big else 0, "big messages that arrived")
    assert_equal(others, 0, "messages of another size")
    assert_equal(left, 0, "connections the server still has after its clients left")
    assert_equal(returned, clients, "handlers returned after their clients left")


def test_a_second_task_s_messages_reach_a_slow_reader_which_then_leaves() raises:
    # Small messages only: each is queued and written before the worker
    # polls, as far as the socket takes it, and the handler's receive is
    # what writes the rest when there is room. The reader takes them a few
    # kilobytes at a time. (The receive, waiting for room, was once left
    # with no registration at all: the client got part of them, and its
    # connection and handler stayed after it had gone.)
    two_tasks(rounds=300, big=False, pause_ms=1, says=0, holds_ms=200, slow=200)


def test_a_waiting_send_and_a_receive_are_both_woken() raises:
    # Small and big messages in turn, to clients that say something now and
    # then while they aren't reading: the second task's send waits for the
    # socket, and the handler's receive, woken by what the client said, has
    # a record to write before it can read on, so it waits for the same.
    # (They shared one place to wait in: whichever came second took the
    # other's wake-up. The send then failed at its timeout and messages
    # were lost; or the receive never heard of the client's leaving.)
    two_tasks(rounds=12, big=True, pause_ms=3, says=40, holds_ms=400, slow=8)


# ------------------------------------------------- one task, cleartext, raw

comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]

comptime HANDSHAKE_A = "GET /marks?cell="
comptime HANDSHAKE_B = " HTTP/1.1\r\nHost: t\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"

comptime PING_FRAME = 131  # 2 + a mask of 4 + 125
comptime PONG_FRAME = 127
comptime PINGS = 8192  # their pongs are a megabyte: far more than the two small buffers hold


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
def take_bytes(addr: Int) -> List[UInt8]:
    var p = BufPtr(unsafe_from_address=addr)
    var out = List[UInt8](capacity=p[].readable())
    var q = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p[].read_ptr())
    for i in range(p[].readable()):
        out.append(q[unsafe_offset=i])
    p.unsafe_deinit_pointee()
    p.unsafe_free()
    return out^


@no_inline
def texts_whole(addr: Int) -> Int:
    """How many whole text frames the buffer holds after the 101 (no frame
    here is longer than 125 bytes)."""
    var b = BufPtr(unsafe_from_address=addr)
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b[].read_ptr())
    var n = b[].readable()
    var at_ = -1
    for i in range(n - 3):
        if p[unsafe_offset=i] == 13 and p[unsafe_offset=i + 1] == 10 and p[unsafe_offset=i + 2] == 13 and p[unsafe_offset=i + 3] == 10:
            at_ = i + 4
            break
    if at_ < 0:
        return 0
    var texts = 0
    while at_ + 2 <= n and at_ + 2 + Int(p[unsafe_offset=at_ + 1]) <= n:
        if p[unsafe_offset=at_] == 0x81:
            texts += 1
        at_ += 2 + Int(p[unsafe_offset=at_ + 1])
    return texts


@no_inline
def narrow_stream(src: Int):
    _ = sys_setsockopt_int(c_int(src_at(src)[].fd), SOL_SOCKET, SO_RCVBUF, 32768)


__async def pings_then_silence(port: Int, cell: Int, chunk: Int, chunk_len: Int, writes: Int) -> List[UInt8]:
    """The handshake and `writes` chunks of pings written without reading;
    a pause; "mark"; then reading only, until the handler's "end" has come.
    Then one ping more and a close, and everything the server sent."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return List[UInt8]()
    narrow_stream(c.stream.src)
    var hs = String(HANDSHAKE_A, cell, HANDSHAKE_B)
    _ = __await c.stream.write_all(Int(hs.unsafe_ptr()), hs.byte_length())
    _ = hs^  # alive until the bytes are sent
    var i = 0
    while i < writes:
        _ = __await c.stream.write_all(chunk, chunk_len)
        i += 1
    # The server has read every ping (the writes are over), its socket is
    # full of pongs and it waits. "mark" ends that wait by input; the
    # handler queues "end" behind the pongs and waits again.
    _ = __await sleep_ms(50)
    var mark = bytes_of([0x81, 0x84, 0, 0, 0, 0, 0x6D, 0x61, 0x72, 0x6B])
    _ = __await c.stream.write_all(Int(mark.unsafe_ptr()), len(mark))
    _ = mark^
    var waited = now_ns() + LATEST_NS
    while at(cell, HEARD) < 1 and now_ns() < waited:
        _ = __await sleep_ms(1)
    _ = __await sleep_ms(50)
    # From here the client only reads, until "end" has come.
    var buf = alloc_buf()
    var deadline = now_ns() + LATEST_NS
    var open = True
    while open and texts_whole(buf) < 1:
        var w = buf_room(buf, 65536)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            open = False
        else:
            buf_commit(buf, r.n)
    if open:
        # One ping (its payload "one"), and a close with 1000.
        var tail = bytes_of([0x89, 0x83, 0, 0, 0, 0, 0x6F, 0x6E, 0x65, 0x88, 0x82, 0x37, 0xFA, 0x21, 0x3D, 0x34, 0x12])
        _ = __await c.stream.write_all(Int(tail.unsafe_ptr()), len(tail))
        _ = tail^
    while open:
        var w = buf_room(buf, 65536)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            open = False
        else:
            buf_commit(buf, r.n)
    c.stream.close()
    return take_bytes(buf)


def bytes_of(xs: List[Int]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(xs)):
        out.append(UInt8(xs[i]))
    return out^


def test_what_a_receive_left_queued_goes_when_the_client_reads_again() raises:
    # A client pings without reading until the server's socket is full and
    # pongs wait in the server, then sends one message, which the handler
    # answers; then it only reads. The answer is behind the pongs that were
    # waiting: all of it comes, though the client sends nothing more (it
    # was once left there until the client's next message). After it, one
    # ping gets one pong: nothing older was still held back.
    var server = HttpServer.start(routes(), "127.0.0.1", 0, workers=1)
    var cell = alloc(Layout[Int](length=CELLS))
    for i in range(CELLS):
        cell.unsafe_ptr()[unsafe_offset=i] = 0
    var chunk = List[UInt8](capacity=64 * PING_FRAME)
    for _ in range(64):
        chunk.append(0x89)
        chunk.append(0xFD)  # masked, 125 bytes
        for _ in range(4):
            chunk.append(0)  # a mask of zeros
        for _ in range(125):
            chunk.append(0x70)
    var rt = Runtime()
    var raw = rt.block_on(pings_then_silence(server.port(), Int(cell.unsafe_ptr()), Int(chunk.unsafe_ptr()), len(chunk), PINGS // 64))
    _ = chunk^
    server.stop()
    _ = server.join()
    dealloc(cell^)
    var at_ = -1
    for i in range(len(raw) - 3):
        if raw[i] == 13 and raw[i + 1] == 10 and raw[i + 2] == 13 and raw[i + 3] == 10:
            at_ = i + 4
            break
    assert_true(at_ > 0, "no 101")
    var pongs = 0
    var ends = 0
    var after_end = 0
    var one = 0
    var closed = False
    while at_ + 2 <= len(raw) and at_ + 2 + Int(raw[at_ + 1]) <= len(raw):
        var op = Int(raw[at_])
        var n = Int(raw[at_ + 1])
        if op == 0x8A and ends == 0:
            pongs += 1
            assert_equal(n, 125)
        elif op == 0x8A:
            after_end += 1
            if n == 3:
                one += 1
        elif op == 0x81:
            assert_equal(n, 3)
            ends += 1
        else:
            assert_equal(op, 0x88)
            closed = True
        at_ += 2 + n
    assert_equal(at_, len(raw), "the bytes end inside a frame")
    assert_true(pongs > 0 and pongs < PINGS, String(pongs, " pongs for ", PINGS, " pings: the server's socket was never full"))
    assert_equal(ends, 1, "the handler's answer, with the client only reading")
    assert_equal(after_end, 1, "pongs after the answer, for one ping")
    assert_equal(one, 1, "the pong of the one ping")
    assert_true(closed, "no close")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
