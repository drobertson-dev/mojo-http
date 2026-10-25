from std.memory.alloc import unsafe_alloc
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.runtime import Runtime, spawn
from mojo_http.net import TcpListener, TcpStream, connect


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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
