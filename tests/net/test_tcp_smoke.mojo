from std.memory.alloc import unsafe_alloc
from std.testing import assert_equal, assert_true, TestSuite
from std.time import sleep

from mojo_http.runtime import Runtime, spawn
from mojo_http.net import TcpListener, TcpStream, connect
from mojo_http.platform.socket import (
    ECONNRESET,
    EPIPE,
    SockAddrIn,
    SockAddrIn6,
    errno,
    sys_accept,
    sys_bind,
    sys_close,
    sys_connect,
    sys_getsockname,
    sys_listen,
    sys_send,
    sys_socket,
)


__async def echo_once(l: TcpListener) -> Int:
    var a = __await l.accept()
    if not a.ok():
        return -1000 - a.err
    var buf = unsafe_alloc[UInt8](64)
    var p = Int(buf)
    var r = __await a.stream.read(p, 64)
    var w = __await a.stream.write_all(p, r.n)
    a.stream.close()
    buf.unsafe_free()
    return w.n


__async def client(port: Int) -> Int:
    var c = __await connect("127.0.0.1", port)
    if not c.ok():
        return -2000 - c.err
    var msg = String("hello")
    var w = __await c.stream.write_all(Int(msg.unsafe_ptr()), msg.byte_length())
    _ = msg^  # alive until the bytes are sent
    var buf = unsafe_alloc[UInt8](64)
    var r = __await c.stream.read(Int(buf), 64)
    var ok = r.n == 5 and buf[unsafe_offset=0] == UInt8(ord("h"))
    c.stream.close()
    buf.unsafe_free()
    return w.n * 10 + (1 if ok else 0)


__async def main_task() -> Int:
    # Non-raising root with try/except: a raising root that calls a raising
    # function taking a string literal and then awaits fails to lower on
    # Mojo 1.1.0 ('pop.store' op failed to verify).
    var l = TcpListener(0, 0)
    try:
        l = TcpListener.bind("127.0.0.1", 0)
    except:
        return -1
    var port = l.local_port()
    var s = spawn(echo_once(l))
    var c = spawn(client(port))
    var cr = __await c^.join()
    var sr = __await s^.join()
    l.close()
    return cr * 1000 + sr


def test_echo_once() raises:
    var rt = Runtime()
    assert_equal(rt.block_on(main_task()), 51 * 1000 + 5)


def test_send_to_closed_peer_fails_without_a_signal() raises:
    # A socket accepted without prepare_stream_socket, so without
    # SO_NOSIGPIPE: what a client that resets before it is accepted leaves
    # on macOS. Sending to it after the peer has gone must fail with an
    # error, not raise SIGPIPE and end the process.
    var l = sys_socket()
    assert_equal(Int(sys_bind(l, SockAddrIn.ipv4(0x7F000001, 0))), 0)
    assert_equal(Int(sys_listen(l, 4)), 0)
    var c = sys_socket()
    assert_equal(Int(sys_connect(c, SockAddrIn.ipv4(0x7F000001, sys_getsockname(l).port()))), 0)
    var peer = SockAddrIn6(0, 0, 0, 0, 0, 0)
    var a = sys_accept(l, peer)
    assert_true(a >= 0)
    # The peer's address, from accept: the client's end.
    assert_equal(Int(peer.ipv4_host_order()), 0x7F000001)
    assert_equal(peer.port(), sys_getsockname(c).port())
    _ = sys_close(c)
    var msg = String("x")
    var r = 0
    var e = 0
    for _ in range(200):
        r = sys_send(a, Int(msg.unsafe_ptr()), 1)
        if r < 0:
            e = errno()
            break
        sleep(0.005)
    _ = msg
    _ = sys_close(a)
    _ = sys_close(l)
    assert_true(r < 0 and (e == EPIPE or e == ECONNRESET), String(r, " ", e))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
