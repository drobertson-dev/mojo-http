# Address validation tokens (`mojo_http/quic/token.mojo`): a Retry's and a
# NEW_TOKEN's open for the address they were made for, with what was put
# in; not for another address (or, a Retry's, another port), not once
# expired, not altered, not under another key; and a token that isn't ours
# reads as none, one that says it's a Retry's but doesn't open as bad.

from std.testing import assert_equal, assert_true, TestSuite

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
    return open_token(key, Int(t.unsafe_ptr()), len(t), Int(peer.unsafe_ptr()), now, odcid, rscid)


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
