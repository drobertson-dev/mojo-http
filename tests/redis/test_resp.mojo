# Redis's protocol (mojo_http/redis/resp.mojo): commands as bytes, the
# length of a reply that has (or hasn't yet) all arrived, and replies of
# each type read, arrays nested; malformed ones refused.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.tls.client import VERIFY_CA
from mojo_http.redis import R_ARRAY, R_BULK, R_ERROR, R_INT, R_NIL, R_STATUS, Cmd, Reply, RedisConfig, reply_length


def _bytes(s: StringSpan) -> List[UInt8]:
    return List[UInt8](s.as_bytes())


def test_commands() raises:
    var out = List[UInt8]()
    Cmd("SET").arg("k").arg("héllo").arg("PX").arg_int(1000).encode(out)
    assert_equal(String(unsafe_from_utf8=Span(out)), "*5\r\n$3\r\nSET\r\n$1\r\nk\r\n$6\r\nhéllo\r\n$2\r\nPX\r\n$4\r\n1000\r\n")


def _len(s: StringSpan) -> Int:
    var b = _bytes(s)
    var n = reply_length(Int(b.unsafe_ptr()), len(b))
    _ = b^
    return n


def test_reply_lengths() raises:
    assert_equal(_len("+OK\r\n"), 5)
    assert_equal(_len("+OK\r"), 0)
    assert_equal(_len(":-42\r\n"), 6)
    assert_equal(_len("$5\r\nhello\r\n"), 11)
    assert_equal(_len("$5\r\nhel"), 0)
    assert_equal(_len("$-1\r\n"), 5)
    assert_equal(_len("*2\r\n$1\r\na\r\n:1\r\n"), 15)
    assert_equal(_len("*2\r\n$1\r\na\r\n"), 0)
    assert_equal(_len("*-1\r\n"), 5)
    assert_equal(_len("+OK\r\n+NEXT\r\n"), 5)  # just the first
    assert_equal(_len(":x\r\n"), -1)
    assert_equal(_len("$5\r\nhelloXY"), -1)
    assert_equal(_len("!3\r\n"), -1)  # RESP3's verbatim error: not spoken
    assert_equal(_len("$-2\r\n"), -1)


def _parse(s: StringSpan) -> Reply:
    var b = _bytes(s)
    var r = Reply.parse(Int(b.unsafe_ptr()), len(b))
    _ = b^
    return r^


def test_replies() raises:
    var ok = _parse("+OK\r\n")
    assert_equal(ok.kind(), R_STATUS)
    assert_equal(ok.text(), "OK")
    var err = _parse("-WRONGTYPE Operation against a key\r\n")
    assert_true(err.is_error())
    assert_equal(err.text(), "WRONGTYPE Operation against a key")
    assert_equal(_parse(":-7\r\n").int(), -7)
    var bulk = _parse("$6\r\nhéllo\r\n")
    assert_equal(bulk.kind(), R_BULK)
    assert_equal(bulk.text(), "héllo")
    assert_equal(_parse("$2\r\n12\r\n").int(), 12)
    assert_true(_parse("$-1\r\n").is_nil())
    var arr = _parse("*3\r\n$1\r\na\r\n*2\r\n:1\r\n$-1\r\n$1\r\nz\r\n")
    assert_equal(arr.kind(), R_ARRAY)
    assert_equal(arr.len(), 3)
    assert_equal(arr.text(arr.item(0)), "a")
    var inner = arr.item(1)
    assert_equal(arr.len(inner), 2)
    assert_equal(arr.int(arr.item(0, inner)), 1)
    assert_true(arr.is_nil(arr.item(1, inner)))
    assert_equal(arr.text(arr.item(2)), "z")
    assert_equal(_parse("*0\r\n").len(), 0)


def test_urls() raises:
    var c = RedisConfig.parse("redis://127.0.0.1:6379")
    assert_equal(c.host, "127.0.0.1")
    assert_equal(c.port, 6379)
    var d = RedisConfig.parse("redis://user:p%40ss@cache.internal:6380/3")
    assert_equal(d.user, "user")
    assert_equal(d.password, "p@ss")
    assert_equal(d.host, "cache.internal")
    assert_equal(d.port, 6380)
    assert_equal(d.db, 3)
    var e = RedisConfig.parse("redis://:secret@[::1]")
    assert_equal(e.password, "secret")
    assert_equal(e.host, "::1")
    assert_false(e.tls)
    var t = RedisConfig.parse("rediss://cache.internal?ca_file=/etc/ca.pem&verify=ca")
    assert_true(t.tls)
    assert_equal(t.host, "cache.internal")
    assert_equal(t.ca_file, "/etc/ca.pem")
    assert_equal(t.verify, VERIFY_CA)
    var m = RedisConfig.parse("rediss://cache.internal?cert_file=/etc/client.pem&key_file=/etc/client.key")
    assert_equal(m.cert_file, "/etc/client.pem")
    assert_equal(m.key_file, "/etc/client.key")
    var refusals = [
        "rediss://x?verify=maybe",
        "redis://x?verify=none",
        "rediss://x?colour=blue",
        "redis://x?cert_file=/c&key_file=/k",
        "rediss://x?cert_file=/c",
    ]
    for bad in refusals:
        var refused = False
        try:
            _ = RedisConfig.parse(bad)
        except:
            refused = True
        assert_true(refused, bad)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
