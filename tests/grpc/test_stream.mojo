# A streaming call on the server (`GrpcStream`, mojo_http/grpc/call.mojo)
# beside its worker's other tasks. The request is written by hand over raw
# TCP, in the style of tests/http/test_websocket.mojo: its messages are all
# in one piece, so the handler never has to wait for one. What the calls
# themselves carry is tests/grpc/grpc_check.py's (`pixi run grpc-check`).

from std.memory import alloc, dealloc, Layout
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.grpc import GrpcStream
from mojo_http.http import HttpServer, Request, Response, Router
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns, spawn, yield_now


@no_inline
def turn_taken(cell: Int) -> Bool:
    """Count a turn of the other task in the Ints at `cell`; True once the
    handler has ended."""
    var c = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=cell)
    c[unsafe_offset=1] += 1
    return c[unsafe_offset=2] != 0


@no_inline
def note_message(cell: Int, ended: Bool):
    """Count a message, and note how many turns the other task has had by
    then; or note that the handler has ended."""
    var c = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=cell)
    if ended:
        c[unsafe_offset=2] = 1
    else:
        c[unsafe_offset=0] += 1
        c[unsafe_offset=3] = c[unsafe_offset=1]


__async def other_task(cell: Int) -> Int:
    """Another task on the handler's worker, ready whenever it is asked: it
    counts its turns until the handler has ended."""
    while True:
        if turn_taken(cell):
            return 0
        _ = __await yield_now()


__async def gather(req: Request, res: Response) -> Int:
    """t.T/Gather: reads the client's messages to the end beside
    `other_task`, awaiting each `recv` itself."""
    var cell = 0
    for b in req.query().as_bytes()[5:]:  # cell=ADDR
        cell = cell * 10 + Int(b) - 48
    var call = GrpcStream(req, res)
    if not call.ok():
        return 0
    spawn(other_task(cell)).detach()
    while True:
        if __await call.recv() != 1:
            note_message(cell, True)
            call.finish()
            return 0
        note_message(cell, False)


@no_inline
def status_line(p: Int, n: Int) -> String:
    var text = String()
    var q = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)
    for i in range(n):
        if q[unsafe_offset=i] == 13:
            break
        text += chr(Int(q[unsafe_offset=i]))
    return text


__async def post(port: Int, p: Int, n: Int) -> String:
    """Send the request; the status line of what comes back."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "no connection"
    _ = __await c.stream.write_all(p, n)
    var room = alloc(Layout[UInt8](length=4096))
    var at = Int(room.unsafe_ptr())
    var r = __await c.stream.read_until(at, 4096, now_ns() + 5_000_000_000)
    var line = status_line(at, r.n if r.ok() else 0)
    dealloc(room^)
    c.stream.close()
    return line


comptime MESSAGES = 4000


def test_a_call_whose_messages_are_all_in_gives_way() raises:
    # 4,000 empty messages arrive with the request in one piece, so every
    # `recv` finds its message there. Another task on the same worker still
    # gets its turns while they are read: a message that is already in
    # counts against the task's budget of 128 a turn. Without that the
    # other task ran only after the last message.
    var r = Router()
    r.post[gather]("/t.T/Gather")
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=1)
    # Messages, the other task's turns, ended, turns by the last message.
    var cell = alloc(Layout[Int](length=4))
    for i in range(4):
        cell.unsafe_ptr()[unsafe_offset=i] = 0
    var head = String(
        "POST /t.T/Gather?cell=", Int(cell.unsafe_ptr()), " HTTP/1.1\r\nHost: t\r\nContent-Type: application/grpc\r\n",
        "Connection: close\r\nContent-Length: ", 5 * MESSAGES, "\r\n\r\n",
    )
    var req = List[UInt8]()
    for b in head.as_bytes():
        req.append(b)
    for _ in range(5 * MESSAGES):
        req.append(0)  # not compressed, and no bytes long
    var rt = Runtime()
    var line = rt.block_on(post(server.port(), Int(req.unsafe_ptr()), len(req)))
    _ = req^
    server.stop()
    _ = server.join()
    var messages = cell.unsafe_ptr()[unsafe_offset=0]
    var ended = cell.unsafe_ptr()[unsafe_offset=2]
    var turns = cell.unsafe_ptr()[unsafe_offset=3]
    dealloc(cell^)
    assert_equal(line, "HTTP/1.1 200 OK")
    assert_equal(messages, MESSAGES, "messages read")
    assert_equal(ended, 1, "the handler ended")
    # A turn for every 128 messages, less what a wait for the socket
    # restarts: half of that is asked for, none of it by the clock.
    assert_true(
        turns >= MESSAGES // 256,
        String("the other task had ", turns, " turns while ", MESSAGES, " messages were read"),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
