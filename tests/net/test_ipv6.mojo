# IPv6: addresses as text (RFC 4291 2.2 in, RFC 5952 out), and servers that
# listen on ::1, and on :: (which takes IPv4 clients too: IPv4-mapped peers,
# which count as IPv4).

from std.os import remove
from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.http import AccessLog, App, Endpoint, HttpServer, ProxyHeaders, Request, Response
from mojo_http.http.buffer import ByteBuf
from mojo_http.net import connect
from mojo_http.platform.socket import Ipv6, format_ipv6, parse_ipv4, parse_ipv6
from mojo_http.runtime import Runtime, now_ns

comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]
comptime REQ = "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"


def text6(s: StringSpan) -> String:
    var a = Ipv6(0, 0)
    if not parse_ipv6(s, a):
        return "bad"
    return format_ipv6(a)


def test_ipv6_text() raises:
    assert_equal(text6("::"), "::")
    assert_equal(text6("::1"), "::1")
    assert_equal(text6("1::"), "1::")
    assert_equal(text6("2001:0DB8:0000:0000:0000:ff00:0042:8329"), "2001:db8::ff00:42:8329")
    assert_equal(text6("2001:db8:0:0:1:0:0:1"), "2001:db8::1:0:0:1")  # the first of two longest runs
    assert_equal(text6("2001:db8:0:1:1:1:1:1"), "2001:db8:0:1:1:1:1:1")  # one zero group stays
    assert_equal(text6("2001:db8:0:1:0:0:0:0"), "2001:db8:0:1::")
    assert_equal(text6("1:2:3:4:5:6:7:8"), "1:2:3:4:5:6:7:8")
    assert_equal(text6("::ffff:192.0.2.1"), "::ffff:192.0.2.1")
    assert_equal(text6("::1.2.3.4"), "::102:304")
    for bad in [":1", "1:", "1:::2", "1::2::3", "12345::", "1:2:3:4:5:6:7:8:9", "1:2:3:4:5:6:7", "fe80::1%eth0", "::g", "1.2.3.4", "::1.2.3"]:
        assert_equal(text6(bad), "bad", bad)
    var a = Ipv6(0, 0)
    assert_true(parse_ipv6("::ffff:10.1.2.3", a))
    assert_equal(a.mapped_ipv4(), 0x0A010203)
    assert_true(parse_ipv6("::1", a))
    assert_equal(a.mapped_ipv4(), -1)


def test_address_text_of_any_bytes() raises:
    """`parse_ipv6` and `parse_ipv4` read bytes: text that isn't UTF-8, with
    any byte first in a group or an IPv4 tail, is no address, and is
    answered."""
    var taken = 0
    var calls = 0
    for x in range(256):
        for shape in range(4):
            var b = List[UInt8]()
            if shape == 0:
                b.append(UInt8(x))
                b.append(46)
            elif shape == 1:
                b.extend("::".as_bytes())
                b.append(UInt8(x))
                b.extend(".1".as_bytes())
            elif shape == 2:
                b.extend("::ffff:1.2.3.".as_bytes())
                b.append(UInt8(x))
            else:
                b.extend("1.2.3.".as_bytes())
                b.append(UInt8(x))
            var text = StringSlice(unsafe_from_utf8=Span(b))
            var a = Ipv6(0, 0)
            calls += 1
            if shape == 3:
                if parse_ipv4(text) >= 0:
                    taken += 1
            elif parse_ipv6(text, a):
                taken += 1
    assert_equal(calls, 1024)
    assert_equal(taken, 20)  # a digit ends "::ffff:1.2.3." and "1.2.3."; nothing else is an address


def v6(s: StringSpan) raises -> Ipv6:
    var a = Ipv6(0, 0)
    if not parse_ipv6(s, a):
        raise Error("not IPv6: " + String(s))
    return a


def test_proxy_trusts_ipv6() raises:
    var p = ProxyHeaders("10.0.0.0/8, ::1, fd00::/8, 2001:db8::/32")
    assert_true(p.trusts6(v6("::1")))
    assert_true(p.trusts6(v6("fd12:3456::5")))
    assert_true(p.trusts6(v6("2001:db8:ffff::1")))
    assert_false(p.trusts6(v6("2001:db9::1")))
    assert_false(p.trusts6(v6("::2")))
    assert_true(ProxyHeaders("::/0").trusts6(v6("2001:db8::7")))
    assert_true(ProxyHeaders("::/0").active())
    # The chain: trusted IPv6 hops are passed over like IPv4 ones.
    assert_equal(p.client("203.0.113.7, fd00::1"), "203.0.113.7")
    assert_equal(p.client("2001:DB9::7, fd00::2, 10.0.0.1"), "2001:db9::7")
    assert_equal(p.client("2001:db8::7, ::1"), "2001:db8::7")  # every hop trusted: the leftmost
    assert_equal(p.client("203.0.113.7, 2001:db8:::1"), "")  # malformed: the chain is discarded
    for bad in ["::1/129", "2001:db8:::1", "fe80::1%eth0", "fd00::/"]:
        var raised = False
        try:
            _ = ProxyHeaders(bad)
        except:
            raised = True
        assert_true(raised, bad)


struct ShowPeer(App):
    """Answers with what the request knows of its peer."""

    def __init__(out self):
        pass

    def endpoint(mut self, req: Request) -> Endpoint:
        return Endpoint.call(show_peer)


def show_peer(req: Request, res: Response):
    var six = req.peer_ipv6()
    res.text(String(req.peer_host(), "|", req.peer_ip() != 0, "|", six.hi != 0 or six.lo != 0, "|", req.peer_port() > 0))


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
def take_buf(addr: Int) -> String:
    var p = BufPtr(unsafe_from_address=addr)
    var s = p[].to_string()
    p.unsafe_deinit_pointee()
    p.unsafe_free()
    return s


__async def fetch6(port: Int) -> String:
    """REQ to [::1]:port; the answer, read until the server closes."""
    var c = __await connect("::1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    _ = __await c.stream.write_all(Int(REQ.unsafe_ptr()), REQ.byte_length())
    var buf = alloc_buf()
    var deadline = now_ns() + 3_000_000_000
    while True:
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


__async def fetch4(port: Int) -> String:
    """REQ to 127.0.0.1:port; the answer, read until the server closes."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    _ = __await c.stream.write_all(Int(REQ.unsafe_ptr()), REQ.byte_length())
    var buf = alloc_buf()
    var deadline = now_ns() + 3_000_000_000
    while True:
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


def body(resp: String) -> String:
    var at = resp.find("\r\n\r\n")
    return String(resp[byte = at + 4 :]) if at >= 0 else resp


def test_listen_on_ipv6_loopback() raises:
    var server = HttpServer.start(ShowPeer(), "::1", 0, workers=1)
    var rt = Runtime()
    var six = rt.block_on(fetch6(server.port()))
    var four = rt.block_on(fetch4(server.port()))
    server.stop()
    _ = server.join()
    assert_true(six.startswith("HTTP/1.1 200 "), six)
    assert_equal(body(six), "::1|False|True|True")
    assert_equal(four, "CONNECT-FAILED")  # ::1 is IPv6 only


def test_listen_on_both_families() raises:
    # "[::]" with brackets, as in a URL; IPv4 clients come in IPv4-mapped.
    var server = HttpServer.start(ShowPeer(), "[::]", 0, workers=1)
    var rt = Runtime()
    var six = rt.block_on(fetch6(server.port()))
    var four = rt.block_on(fetch4(server.port()))
    server.stop()
    _ = server.join()
    assert_equal(body(six), "::1|False|True|True")
    assert_equal(body(four), "127.0.0.1|True|False|True")


def test_access_log_ipv6() raises:
    var path = String("/tmp/mojo-http-access-ipv6-test.log")
    try:
        remove(path)
    except:
        pass
    var server = HttpServer.start(AccessLog(ShowPeer(), path), "::1", 0, workers=1)
    var rt = Runtime()
    _ = rt.block_on(fetch6(server.port()))
    server.shutdown(grace_ms=1000)
    _ = server.join()
    var text: String
    with open(path, "r") as f:
        text = f.read()
    assert_true(text.startswith("[::1]:") and " GET / HTTP/1.1 200 " in text, text)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
