# Redis's protocol (mojo_http/redis/resp.mojo): commands as bytes, the
# length of a reply that has (or hasn't yet) all arrived, and replies of
# each type read, arrays nested; malformed ones refused; a reply measured
# as it arrives, each part once. And a
# subscription's inbox (mojo_http/redis/client.mojo): what it holds while
# its oldest are dropped.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.tls.client import VERIFY_CA
from mojo_http.redis.client import _Sub, _sub_pop, _sub_push
from mojo_http.redis.resp import MAX_BULK
from mojo_http.redis import R_ARRAY, R_BULK, R_ERROR, R_INT, R_NIL, R_STATUS, Cmd, Reply, RedisConfig, ReplyScan, reply_length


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


def test_numbers_at_the_edge_of_their_range() raises:
    # The ends of Int64 are numbers (INCR can come to them)...
    assert_equal(_len(":9223372036854775807\r\n"), 22)
    assert_equal(_parse(":9223372036854775807\r\n").int(), 9223372036854775807)
    assert_equal(_len(":-9223372036854775808\r\n"), 23)
    assert_equal(_parse(":-9223372036854775808\r\n").int(), -9223372036854775807 - 1)
    assert_equal(_parse("$19\r\n9223372036854775807\r\n").int(), 9223372036854775807)
    # ...and one past either end is malformed, not another number.
    assert_equal(_len(":9223372036854775808\r\n"), -1)
    assert_equal(_len(":-9223372036854775809\r\n"), -1)
    assert_equal(_len(":9999999999999999999\r\n"), -1)
    assert_equal(_len(":-9999999999999999999\r\n"), -1)
    assert_equal(_len(":18446744073709551617\r\n"), -1)
    assert_equal(_parse("$19\r\n9223372036854775808\r\n").int(), 0)


def test_lengths_no_reply_can_have() raises:
    # A bulk string is at most MAX_BULK bytes: a longer one is refused when
    # its length is read, not waited for.
    assert_equal(MAX_BULK, 536870912)
    assert_equal(_len("$536870912\r\n"), 0)
    assert_equal(_len("$536870913\r\n"), -1)
    assert_equal(_len("$9223372036854775807\r\n"), -1)
    assert_equal(_len("*1\r\n$536870913\r\n"), -1)
    # A length past Int64 isn't one that wrapped round to something else:
    # the first of these came to 2^63-32, a reply to wait for.
    assert_equal(_len("$-9223372036854775840\r\n"), -1)
    assert_equal(_len("$9223372036854775808\r\n"), -1)
    assert_equal(_len("*9223372036854775808\r\n"), -1)
    assert_equal(_len("*-9223372036854775840\r\n"), -1)


def test_a_length_that_wrapped_the_sum() raises:
    # Last of these, since it once ended the process: such lengths came to
    # within 25 of 2^63-1, the reply's whole length wrapped below zero and
    # its final CRLF was looked for 2^63 bytes from the buffer.
    assert_equal(_len("$-9223372036854775809\r\n"), -1)
    assert_equal(_len("$-9223372036854775833\r\n"), -1)
    assert_equal(_len("*1\r\n$-9223372036854775809\r\n"), -1)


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


def test_nesting_has_a_depth() raises:
    # Thirty-two arrays one inside another hold an element (an empty
    # array is one); a thirty-third doesn't.
    assert_equal(_len(String(String("*1\r\n") * 32, ":1\r\n")), 32 * 4 + 4)
    assert_equal(_len(String(String("*1\r\n") * 32, "*0\r\n")), 32 * 4 + 4)
    assert_equal(_len(String(String("*1\r\n") * 33, ":1\r\n")), -1)
    assert_equal(_len(String(String("*1\r\n") * 33, "*0\r\n")), -1)
    assert_equal(_len(String("*1\r\n") * 32), 0)
    assert_equal(_scanned(String(String("*1\r\n") * 32, ":1\r\n"), 3), 32 * 4 + 4)
    assert_equal(_scanned(String(String("*1\r\n") * 33, ":1\r\n"), 3), -1)


def _scanned(text: StringSpan, piece: Int) -> Int:
    """Measure `text` as it arrives `piece` bytes at a time, and wipe what
    the scan has passed after each look: the answer is right only if what
    was measured once is never read again. Each look must also have
    passed everything whole: all but the last, unfinished element (here
    never longer than 24 bytes). Returns what the last look said, or -2
    for a look that said something too soon or fell behind."""
    var b = _bytes(text)
    var p = Int(b.unsafe_ptr())
    var scan = ReplyScan()
    var n = 0
    var said = 0
    var wiped = 0
    while n < len(b):
        n = min(n + piece, len(b))
        said = scan.measure(p, n)
        if said != 0:
            break
        if n - scan.at > 24 or scan.at < wiped:
            said = -2
            break
        for i in range(wiped, scan.at):
            b[i] = 88  # 'X'
        wiped = scan.at
    if said > 0 and (n != len(b) or scan.at != 0 or len(scan.owed) != 0):
        said = -2
    _ = b^
    return said


def test_a_reply_is_measured_as_it_arrives_each_part_once() raises:
    # An array of 20,000 integers, read 7 bytes at a time (17,000 looks):
    # each look goes on from where the last one stopped.
    var many = String("*20000\r\n", String(":1\r\n") * 20000)
    assert_equal(_scanned(many, 7), many.byte_length())
    assert_equal(_scanned(many, 1), many.byte_length())
    assert_equal(_scanned(many, 65536), many.byte_length())
    # Arrays inside arrays, bulk strings and nils, a byte at a time: an
    # array ends with its last element, and so does the one it is in.
    var nested = String("*4\r\n*2\r\n:1\r\n$3\r\nabc\r\n*0\r\n*1\r\n*2\r\n$-1\r\n+x\r\n$5\r\nhello\r\n")
    assert_equal(_len(nested), nested.byte_length())
    assert_equal(_scanned(nested, 1), nested.byte_length())
    assert_equal(_scanned(nested, 3), nested.byte_length())
    # What's malformed is found when it arrives, wherever that is.
    assert_equal(_scanned(String("*3\r\n:1\r\n:2\r\n:x\r\n"), 1), -1)
    assert_equal(_scanned(String("*2\r\n$3\r\nabcXY:1\r\n"), 2), -1)
    assert_equal(_scanned(String("*2\r\n:1\r\n$-9223372036854775809\r\n"), 5), -1)


def test_a_scan_goes_on_to_the_next_reply() raises:
    # Replies one after another in what was read: each measured from its
    # own first byte, the scan as new for each.
    var b = _bytes("*2\r\n:1\r\n:2\r\n+OK\r\n$3\r\nabc\r\n")
    var p = Int(b.unsafe_ptr())
    var scan = ReplyScan()
    assert_equal(scan.measure(p, 6), 0)
    assert_equal(scan.at, 4)
    assert_equal(scan.measure(p, 11), 0)
    assert_equal(scan.at, 8)
    assert_equal(scan.measure(p, len(b)), 12)
    assert_equal(scan.measure(p + 12, len(b) - 12), 5)
    assert_equal(scan.measure(p + 17, 4), 0)
    assert_equal(scan.measure(p + 17, len(b) - 17), 9)
    # After a malformed one too.
    var bad = _bytes("*2\r\n:1\r\n?\r\n")
    assert_equal(scan.measure(Int(bad.unsafe_ptr()), len(bad)), -1)
    assert_equal(scan.measure(p, len(b)), 12)
    _ = bad^
    _ = b^


def test_a_subscription_s_inbox_gives_back_what_it_drops() raises:
    # A subscription nobody takes from: 100 may wait, 5000 are published,
    # each about a kilobyte. What it holds is what waits (and as much
    # again before it tidies), not everything that was ever published.
    var s = _Sub(0, List[UInt8](), 100)
    var at = Int(Pointer(to=s))
    var one = 4 + 4 + 2 + 4 + 1000  # no pattern, and each part behind its length
    var most = 0
    for i in range(5000):
        var payload = String(i)
        payload += String("x") * (1000 - payload.byte_length())
        var m = _bytes(String("*3\r\n$7\r\nmessage\r\n$2\r\nch\r\n$1000\r\n", payload, "\r\n"))
        assert_equal(reply_length(Int(m.unsafe_ptr()), len(m)), len(m))
        _sub_push(at, Int(m.unsafe_ptr()), len(m))
        _ = m^
        most = max(most, len(s.inbox))
    assert_equal(s.count, 100)
    assert_equal(s.dropped, 4900)
    assert_true(most <= 2 * 100 * one + 65536 + one, String("the inbox came to ", most, " bytes"))
    # And what waits is the last hundred, whole and in order.
    for i in range(4900, 5000):
        _sub_pop(Pointer[_Sub, MutUntrackedOrigin](unsafe_from_address=at))
        assert_equal(String(unsafe_from_utf8=Span(s.channel)), "ch")
        assert_equal(len(s.pattern), 0)
        assert_equal(len(s.payload), 1000)
        assert_true(String(unsafe_from_utf8=Span(s.payload)).startswith(String(i, "x")))
    assert_equal(s.count, 0)
    assert_equal(len(s.inbox), 0)
    _ = s^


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
