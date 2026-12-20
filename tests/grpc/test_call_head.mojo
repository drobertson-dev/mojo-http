# gRPC metadata for the unary and streaming server paths.

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from mojo_http.grpc.call import _CallHead, _DEFLATE, _GZIP, _IDENTITY, _UNKNOWN, _plain_prefix
from mojo_http.http.handles import Request, _Ctl
from mojo_http.http.server import Conn


def field(mut c: Conn, name: StringSpan, value: StringSpan):
    c.head.headers.append(c.inbuf.readable())
    c.head.headers.append(name.byte_length())
    c.inbuf.append_str(name)
    c.head.headers.append(c.inbuf.readable())
    c.head.headers.append(value.byte_length())
    c.inbuf.append_str(value)


def test_the_first_value_wins_even_when_empty() raises:
    var c = Conn(0, 0, 0, 0)
    var ctl = _Ctl(0)
    ctl.conn = Int(Pointer(to=c))
    var req = Request(Int(Pointer(to=ctl)), ctl.gen)
    var empty = _CallHead(req)
    assert_false(empty.grpc or empty.mentions_coding)
    assert_equal(empty.timeout_ns, 0)
    assert_equal(empty.encoding, _IDENTITY)
    assert_equal(empty.reply_encoding, _IDENTITY)
    field(c, "Grpc-Encoding", "")
    field(c, "Grpc-Accept-Encoding", "")
    field(c, "Grpc-Timeout", "not a time")
    field(c, "Content-Type", "application/grpc+proto")
    field(c, "content-type", "text/plain")
    field(c, "grpc-timeout", "1S")
    field(c, "grpc-encoding", "gzip")
    field(c, "grpc-accept-encoding", "deflate")
    var head = _CallHead(req)
    assert_true(head.grpc and head.mentions_coding)
    assert_equal(head.timeout_ns, 0)
    assert_equal(head.encoding, _IDENTITY)
    assert_equal(head.reply_encoding, _IDENTITY)
    _ = ctl^
    _ = c^


def test_request_and_reply_codings() raises:
    for coding in ["gzip", "deflate", "br"]:
        var c = Conn(0, 0, 0, 0)
        var ctl = _Ctl(0)
        ctl.conn = Int(Pointer(to=c))
        var req = Request(Int(Pointer(to=ctl)), ctl.gen)
        field(c, "Content-Type", "application/grpc")
        field(c, "GRPC-TIMEOUT", "28m")
        field(c, "grpc-encoding", coding)
        field(c, "grpc-timeout", "1S")
        var head = _CallHead(req)
        assert_true(head.grpc and head.mentions_coding)
        assert_equal(head.timeout_ns, 28_000_000)
        var enc = _GZIP if coding == "gzip" else (_DEFLATE if coding == "deflate" else _UNKNOWN)
        assert_equal(head.encoding, enc)
        assert_equal(head.reply_encoding, _IDENTITY if enc == _UNKNOWN else enc)
        field(c, "GRPC-Accept-encoding", "identity, deflate")
        field(c, "grpc-accept-encoding", "gzip")
        var again = _CallHead(req)
        assert_equal(again.reply_encoding, _DEFLATE if enc == _DEFLATE else _IDENTITY)
        _ = ctl^
        _ = c^


def test_uncompressed_prefix() raises:
    for n in [0, 1, 255, 256, 65535, 65536, 0x12345678]:
        var bytes = _plain_prefix(n)
        assert_equal(Int(bytes[0]), 0)
        var size = 0
        for i in range(1, 5):
            size = size * 256 + Int(bytes[i])
        assert_equal(size, n)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
