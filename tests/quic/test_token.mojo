# Address validation tokens (`mojo_http/quic/token.mojo`): a Retry's and a
# NEW_TOKEN's open for the address they were made for, with what was put
# in; not for another address (or, a Retry's, another port), not once
# expired, not altered, not under another key; and a token that isn't ours
# reads as none, one that says it's a Retry's but doesn't open as bad. And the log
# of NEW_TOKEN tokens presented (`TokenLog`): each number is taken once, by whichever
# copy of the log is asked; a number the log never gave, or one that as many newer
# ones as the log has bits have followed, is not taken at all.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.platform.socket import Ipv6, SockAddrIn6
from mojo_http.quic.token import (
    NEW_TOKEN_NS,
    RETRY_TOKEN_NS,
    TOKEN_BAD_RETRY,
    TOKEN_KEY_LEN,
    TOKEN_NEW,
    TOKEN_NONE,
    TOKEN_RETRY,
    TokenKey,
    TokenLog,
    make_token,
    open_token,
)


def _key(seed: Int) -> TokenKey:
    var k = List[UInt8](length=TOKEN_KEY_LEN, fill=0)
    for i in range(TOKEN_KEY_LEN):
        k[i] = UInt8((seed * 31 + i * 7) & 0xFF)
    var key = TokenKey(Int(k.unsafe_ptr()))
    _ = k^
    return key^


def _cid(n: Int, start: Int) -> List[UInt8]:
    var c = List[UInt8]()
    for i in range(n):
        c.append(UInt8(start + i))
    return c^


def _peer(a: UInt32, port: Int) -> List[UInt8]:
    """A sockaddr's bytes (32, as the server keeps them)."""
    var sa = SockAddrIn6.ipv4(a, port)
    var p = Pointer(to=sa)
    var out = List[UInt8](length=32, fill=0)
    for i in range(28):
        out[i] = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(p) + i)[]
    _ = sa
    return out^


def _peer6(lo: UInt64, port: Int) -> List[UInt8]:
    var sa = SockAddrIn6.ipv6(Ipv6(0x20010DB800000000, lo), port)
    var p = Pointer(to=sa)
    var out = List[UInt8](length=32, fill=0)
    for i in range(28):
        out[i] = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(p) + i)[]
    _ = sa
    return out^


def _open(key: TokenKey, t: List[UInt8], peer: List[UInt8], now: Int, mut odcid: List[UInt8], mut rscid: List[UInt8]) -> Int:
    var number = 0
    return _open_numbered(key, t, peer, now, odcid, rscid, number)


def _open_numbered(
    key: TokenKey, t: List[UInt8], peer: List[UInt8], now: Int, mut odcid: List[UInt8], mut rscid: List[UInt8], mut number: Int
) -> Int:
    """By reference, so the token and the address live while they're read."""
    return open_token(key, Int(t.unsafe_ptr()), len(t), Int(peer.unsafe_ptr()), now, odcid, rscid, number)


def test_retry_token() raises:
    var key = _key(1)
    var peer = _peer(0x7F000001, 50000)
    var t = List[UInt8]()
    var now = 5_000_000_000
    assert_true(make_token(key, TOKEN_RETRY, Int(peer.unsafe_ptr()), now, _cid(8, 1), _cid(8, 100), t))
    var odcid = List[UInt8]()
    var rscid = List[UInt8]()
    assert_equal(_open(key, t, peer, now + 1_000_000, odcid, rscid), TOKEN_RETRY)
    assert_true(odcid == _cid(8, 1))
    assert_true(rscid == _cid(8, 100))
    # Another port, another address, too late, before it was made.
    assert_equal(_open(key, t, _peer(0x7F000001, 50001), now, odcid, rscid), TOKEN_BAD_RETRY)
    assert_equal(_open(key, t, _peer(0x7F000002, 50000), now, odcid, rscid), TOKEN_BAD_RETRY)
    assert_equal(_open(key, t, peer, now + RETRY_TOKEN_NS + 1, odcid, rscid), TOKEN_BAD_RETRY)
    assert_equal(_open(key, t, peer, now - 1, odcid, rscid), TOKEN_BAD_RETRY)
    # Another key; any byte altered.
    assert_equal(_open(_key(2), t, peer, now, odcid, rscid), TOKEN_BAD_RETRY)
    for i in range(1, len(t)):
        var u = t.copy()
        u[i] ^= 0x40
        assert_equal(_open(key, u, peer, now, odcid, rscid), TOKEN_BAD_RETRY)
    # Its kind changed: the associated data differs.
    var u = t.copy()
    u[0] = UInt8(TOKEN_NEW)
    assert_equal(_open(key, u, peer, now, odcid, rscid), TOKEN_NONE)


def test_new_token() raises:
    var key = _key(3)
    var peer = _peer6(0x42, 443)
    var t = List[UInt8]()
    var now = 7_000_000_000
    assert_true(make_token(key, TOKEN_NEW, Int(peer.unsafe_ptr()), now, List[UInt8](), List[UInt8](), t))
    var odcid = List[UInt8]()
    var rscid = List[UInt8]()
    # Any port of the same address, within its life.
    assert_equal(_open(key, t, _peer6(0x42, 61234), now + RETRY_TOKEN_NS * 3, odcid, rscid), TOKEN_NEW)
    assert_equal(len(odcid), 0)
    assert_equal(_open(key, t, _peer6(0x43, 443), now, odcid, rscid), TOKEN_NONE)
    assert_equal(_open(key, t, _peer(0x7F000001, 443), now, odcid, rscid), TOKEN_NONE)
    assert_equal(_open(key, t, peer, now + NEW_TOKEN_NS + 1, odcid, rscid), TOKEN_NONE)
    var u = t.copy()
    u[len(u) - 1] ^= 1
    assert_equal(_open(key, u, peer, now, odcid, rscid), TOKEN_NONE)


def test_new_token_carries_its_number() raises:
    var key = _key(5)
    var peer = _peer(0x7F000001, 443)
    var odcid = List[UInt8]()
    var rscid = List[UInt8]()
    for n in [0, 1, 77, (1 << 40) + 3]:
        var t = List[UInt8]()
        assert_true(make_token(key, TOKEN_NEW, Int(peer.unsafe_ptr()), 9, List[UInt8](), List[UInt8](), t, n))
        assert_equal(len(t), 45)
        var number = -5
        assert_equal(_open_numbered(key, t, peer, 10, odcid, rscid, number), TOKEN_NEW)
        assert_equal(number, n)
        # One that doesn't open leaves no number to ask the log about.
        t[20] ^= 1
        assert_equal(_open_numbered(key, t, peer, 10, odcid, rscid, number), TOKEN_NONE)
        assert_equal(number, -1)


def test_the_log_takes_a_number_once() raises:
    var log = TokenLog(64)
    assert_equal(log.size(), 64)
    assert_false(log.take(0))  # never given
    var a = log.issue()
    var b = log.issue()
    assert_equal(a, 0)
    assert_equal(b, 1)
    assert_true(log.take(b))
    assert_false(log.take(b))
    assert_true(log.take(a))
    assert_false(log.take(a))
    assert_false(log.take(b))
    assert_false(log.take(2))  # not given yet
    assert_false(log.take(-1))
    assert_false(log.take(1 << 62))
    # A copy is the same log: what one took the other won't, either way round.
    var other = log.copy()
    var c = other.issue()
    var d = log.issue()
    assert_equal(c, 2)
    assert_equal(d, 3)
    assert_true(other.take(d))
    assert_false(log.take(d))
    assert_true(log.take(c))
    assert_false(other.take(c))


def test_the_log_keeps_its_last_numbers_only() raises:
    # 64 bits: of the numbers given, the last 64 can be vouched for. One more than
    # that given, and the oldest is refused, used or not; it never comes back.
    var log = TokenLog(64)
    for _ in range(64):
        _ = log.issue()
    assert_true(log.take(5))  # used: number 69 will have its bit
    var held = log.issue()  # 64: number 0's bit, and 0 is too old from here on
    assert_equal(held, 64)
    assert_false(log.take(0))
    assert_true(log.take(1))
    assert_true(log.take(held))
    for _ in range(5):
        _ = log.issue()  # 65..69
    assert_false(log.take(5))
    assert_true(log.take(69))  # its bit was cleared when it was given
    assert_false(log.take(69))
    assert_true(log.take(6))
    # Many laps on, nothing old is taken and the log is the size it was.
    for _ in range(64 * 50):
        _ = log.issue()
    assert_equal(log.size(), 64)
    for n in range(0, 64 * 50 + 6):
        assert_false(log.take(n))
    var taken = 0
    for n in range(64 * 50 + 6, 64 * 51 + 6):
        if log.take(n):
            taken += 1
    assert_equal(taken, 64)


def test_foreign_tokens() raises:
    var key = _key(4)
    var peer = _peer(0x0A000001, 9)
    var odcid = List[UInt8]()
    var rscid = List[UInt8]()
    var t = List[UInt8]()
    assert_equal(_open(key, t, peer, 1, odcid, rscid), TOKEN_NONE)
    for b in [0x02, 0x7F, 0xFF]:
        t = List[UInt8](length=60, fill=UInt8(b))
        assert_equal(_open(key, t, peer, 1, odcid, rscid), TOKEN_NONE)
    t = List[UInt8](length=60, fill=0)
    assert_equal(_open(key, t, peer, 1, odcid, rscid), TOKEN_BAD_RETRY)
    t = List[UInt8](length=3, fill=0)
    assert_equal(_open(key, t, peer, 1, odcid, rscid), TOKEN_BAD_RETRY)
    t = List[UInt8](length=500, fill=1)
    assert_equal(_open(key, t, peer, 1, odcid, rscid), TOKEN_NONE)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
