# ProxyHeaders (mojo_http/http/proxy.mojo): the trusted-proxy list, and the
# client an X-Forwarded-For chain names. Requests through it are covered in
# tests/http/test_app.mojo (the access log) and scripts/asgi-check.sh.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.http import ProxyHeaders
from mojo_http.platform.socket import parse_ipv4


def ip(text: StringSpan) -> UInt32:
    return UInt32(parse_ipv4(text))


def test_trusted_list() raises:
    var p = ProxyHeaders(" 127.0.0.1, 10.0.0.0/8,::1 ,192.168.1.77/24")
    assert_true(p.active())
    assert_true(p.trusts(ip("127.0.0.1")))
    assert_true(p.trusts(ip("10.200.3.4")))
    assert_true(p.trusts(ip("192.168.1.5")))  # the network of a host address
    assert_false(p.trusts(ip("127.0.0.2")))
    assert_false(p.trusts(ip("11.0.0.1")))
    assert_false(p.trusts(0))
    assert_true(ProxyHeaders("*").trusts(ip("203.0.113.7")))
    assert_true(ProxyHeaders("0.0.0.0/0").trusts(ip("203.0.113.7")))
    assert_false(ProxyHeaders().active())
    assert_false(ProxyHeaders(" , ").active())


def test_bad_lists() raises:
    for bad in ["*, 10.0.0.1", "10.0.0.0/33", "10.0.0.0/", "nginx", "localhost", "10.0.0", "1.2.3.4/8x"]:
        var raised = False
        try:
            _ = ProxyHeaders(bad)
        except:
            raised = True
        assert_true(raised, bad)


def test_chain() raises:
    var p = ProxyHeaders("127.0.0.1,10.0.0.0/8")
    assert_equal(p.client(""), "")
    assert_equal(p.client("203.0.113.7"), "203.0.113.7")
    # The rightmost hop that isn't a trusted proxy.
    assert_equal(p.client("198.51.100.1, 203.0.113.7, 10.1.1.1"), "203.0.113.7")
    assert_equal(p.client("203.0.113.7,127.0.0.1"), "203.0.113.7")
    # Every hop trusted: the leftmost.
    assert_equal(p.client("10.0.0.9, 127.0.0.1"), "10.0.0.9")
    # Canonical IPv4; IPv6 lowercased, never trusted unless '*'.
    assert_equal(p.client("010.0.0.9, 2001:DB8::1"), "2001:db8::1")
    assert_equal(ProxyHeaders("*").client("2001:db8::1, 10.0.0.1"), "2001:db8::1")
    # A malformed hop anywhere discards the chain.
    for bad in ["203.0.113.7, junk", "203.0.113.7:8080", "[2001:db8::1]", "localhost", "203.0.113.7,,10.0.0.1", "unknown"]:
        assert_equal(p.client(bad), "", bad)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
