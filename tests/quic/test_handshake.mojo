# The handshake under loss and version choice (mojo_http/quic/conn.mojo): a timeout
# probe during the handshake sends the lost flight again, in two datagrams, rather than
# a PING; so does a client's packet that shows it's still waiting, twice at most; a
# 1-RTT packet before the client's Finished goes unread and unacknowledged until it comes;
# and a client that lists v1 before v2 gets v1.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.net.udp import PEER_SIZE
from mojo_http.quic.conn import _ITEM_CRYPTO, STATE_CLOSING, _chosen_version, QuicConn
from mojo_http.quic.frames import CRYPTO_BUFFER_EXCEEDED
from mojo_http.quic.packet import QUIC_V2
from mojo_http.quic.protection import INITIAL_SECRET_LEN, QUIC_V1, PacketKeys, initial_secrets
from mojo_http.quic.recovery import APP_SPACE, HANDSHAKE_SPACE, INITIAL_SPACE
from mojo_http.tls.keys import TLS_AES_128_GCM_SHA256
from mojo_http.tls.session import QUIC_APP, QUIC_HANDSHAKE, QUIC_INITIAL, TlsConfig

comptime _CERT = "tests/tls/data/test_ecdsa_cert.pem"
comptime _KEY = "tests/tls/data/test_ecdsa_key.pem"


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _sent(mut c: QuicConn, level: Int, space: Int, n: Int):
    """`n` CRYPTO bytes at `level` went out in one packet, not yet acknowledged."""
    var data = List[UInt8](length=n, fill=7)
    c.crypto_tx[level].write(Int(data.unsafe_ptr()), n)
    var off = 0
    var length = 0
    _ = c.crypto_tx[level].next_chunk(n, off, length)
    c.crypto_tx[level].sent(off, length)
    var pn = c.recovery.take_pn(space)
    c.recovery.on_packet_sent(space, pn, 0, 1200, True, [_ITEM_CRYPTO, level, off, length])
    _ = data^


def test_a_probe_sends_the_lost_flight_again() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    _sent(c, QUIC_INITIAL, INITIAL_SPACE, 90)
    _sent(c, QUIC_HANDSHAKE, HANDSHAKE_SPACE, 1000)
    assert_false(c.crypto_tx[QUIC_INITIAL].has_data())
    assert_false(c.crypto_tx[QUIC_HANDSHAKE].has_data())
    # The flight was lost, and nothing came back: the timer fires.
    c.on_timer(c.recovery.timer_deadline())
    assert_true(c.probe_ping)
    assert_true(c.crypto_tx[QUIC_INITIAL].has_data())
    assert_true(c.crypto_tx[QUIC_HANDSHAKE].has_data())
    _ = config^


def _drain(mut c: QuicConn, now: Int) raises -> Int:
    """Datagrams the connection sends now, until it has none."""
    var buf = List[UInt8](length=1500, fill=0)
    var count = 0
    while c.next_datagram(Int(buf.unsafe_ptr()), len(buf), now) > 0:
        count += 1
        assert_true(count < 10)
    _ = buf^
    return count


def test_a_probe_goes_out_twice() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    c.validated = True
    _sent(c, QUIC_INITIAL, INITIAL_SPACE, 90)
    var now = c.recovery.timer_deadline()
    c.on_timer(now)
    # One lost datagram costs no doubled timeout: the flight goes in two.
    assert_equal(_drain(c, now), 2)
    _ = config^


def _client_ping(dcid: List[UInt8], pn: Int) raises -> List[UInt8]:
    """A client's Initial carrying a PING, padded to 1200 bytes, sealed with the client's
    Initial keys for `dcid`."""
    var ping: List[UInt8] = [0x01]
    return _client_initial(dcid, pn, ping)


def _client_initial(dcid: List[UInt8], pn: Int, frames: List[UInt8]) raises -> List[UInt8]:
    """A client's Initial carrying `frames`, padded to 1200 bytes, sealed with the client's
    Initial keys for `dcid` (which anyone can work out: the client chose the ID)."""
    var secrets = List[UInt8](length=2 * INITIAL_SECRET_LEN, fill=0)
    assert_true(initial_secrets(Int(dcid.unsafe_ptr()), len(dcid), Int(secrets.unsafe_ptr()), Int(secrets.unsafe_ptr()) + 32))
    var keys = PacketKeys(TLS_AES_128_GCM_SHA256, Int(secrets.unsafe_ptr()))
    var p = List[UInt8]()
    for b in [0xC0, 0, 0, 0, 1, len(dcid)]:  # Initial, v1, a one-byte packet number
        p.append(UInt8(b))
    for b in dcid:
        p.append(b)
    p.append(UInt8(len(dcid)))  # its own ID: the same bytes will do
    for b in dcid:
        p.append(b)
    p.append(0)  # no token
    var payload_len = 1200 - (len(p) + 2 + 1) - 16
    var length = 1 + payload_len + 16
    p.append(UInt8(0x40 | (length >> 8)))
    p.append(UInt8(length & 0xFF))
    p.append(UInt8(pn))
    var header_len = len(p)
    for b in frames:
        p.append(b)
    for _ in range(payload_len - len(frames)):  # then PADDING
        p.append(0)
    for _ in range(16):
        p.append(0)
    assert_true(keys.seal(Int(p.unsafe_ptr()), header_len, 1, pn, payload_len) > 0)
    _ = secrets^
    return p^


def test_a_waiting_client_gets_the_flight_again_twice_at_most() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var peer = List[UInt8](length=PEER_SIZE, fill=0)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, peer.copy(), 0)
    c.validated = True
    _sent(c, QUIC_INITIAL, INITIAL_SPACE, 90)
    for pn in range(3):
        var ping = _client_ping(id, pn)
        c.on_datagram(Int(ping.unsafe_ptr()), len(ping), Int(peer.unsafe_ptr()), 1000 + pn)
        _ = ping^
        # The first two: our flight again at once. The third: only an ACK.
        assert_equal(c.crypto_tx[QUIC_INITIAL].has_data(), pn < 2)
        assert_true(_drain(c, 1000 + pn) > 0)
    _ = peer^
    _ = config^


def _crypto_at(offset: Int) -> List[UInt8]:
    """A CRYPTO frame of one byte at `offset` (an 8-byte varint)."""
    var f: List[UInt8] = [0x06]
    f.append(UInt8(0xC0 | ((offset >> 56) & 0x3F)))
    for shift in [48, 40, 32, 24, 16, 8, 0]:
        f.append(UInt8((offset >> shift) & 0xFF))
    f.append(0x01)
    f.append(0x58)
    return f^


def _after_crypto_at(offset: Int) raises -> QuicConn:
    """A new connection after a client's first Initial with that frame."""
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var peer = List[UInt8](length=PEER_SIZE, fill=0)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, peer.copy(), 0)
    var first = _client_initial(id, 0, _crypto_at(offset))
    c.on_datagram(Int(first.unsafe_ptr()), len(first), Int(peer.unsafe_ptr()), 1000)
    _ = first^
    _ = peer^
    _ = config^
    return c^


def test_handshake_data_far_ahead_is_refused() raises:
    # A CRYPTO frame's offset is the sender's to choose, and anyone can seal
    # an Initial. What is kept out of order is what lies within 64 KiB of
    # what TLS has read; further is CRYPTO_BUFFER_EXCEEDED, and nothing is
    # set aside for it (a byte at 2^40 was a reservation of 2^40).
    var far = _after_crypto_at(1 << 40)
    assert_equal(far.state, STATE_CLOSING)
    assert_equal(far.close_code, CRYPTO_BUFFER_EXCEEDED)
    assert_true(far.crypto_rx[QUIC_INITIAL].buf.cap <= 1 << 20)
    var farthest = _after_crypto_at((1 << 62) - 2)
    assert_equal(farthest.close_code, CRYPTO_BUFFER_EXCEEDED)
    var just_over = _after_crypto_at(65536)
    assert_equal(just_over.close_code, CRYPTO_BUFFER_EXCEEDED)
    # Within it, the byte is kept for when the bytes before it come.
    var within = _after_crypto_at(65535)
    assert_true(within.state < STATE_CLOSING)
    assert_equal(within.crypto_rx[QUIC_INITIAL].highest, 65536)


def _one_rtt(keys: PacketKeys, dcid: List[UInt8], pn: Int) -> List[UInt8]:
    """A 1-RTT packet carrying a PING (and padding), sealed with `keys`."""
    var p = List[UInt8]()
    p.append(0x40)  # a short header, with a one-byte packet number
    for b in dcid:
        p.append(b)
    p.append(UInt8(pn))
    var header_len = len(p)
    p.append(0x01)  # PING
    for _ in range(20):
        p.append(0)  # padding: room for the header protection sample
    var payload_len = len(p) - header_len
    for _ in range(16):
        p.append(0)  # the tag
    _ = keys.seal(Int(p.unsafe_ptr()), header_len, 1, pn, payload_len)
    return p^


def test_nothing_1rtt_is_read_before_the_finished() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var peer = List[UInt8](length=PEER_SIZE, fill=0)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, peer.copy(), 0)
    var secret = List[UInt8](length=32, fill=3)
    c.rx[QUIC_APP] = PacketKeys(TLS_AES_128_GCM_SHA256, Int(secret.unsafe_ptr()))
    var keys = PacketKeys(TLS_AES_128_GCM_SHA256, Int(secret.unsafe_ptr()))
    # The client's Finished was lost; its request wasn't.
    var early = _one_rtt(keys, id, 0)
    c.on_datagram(Int(early.unsafe_ptr()), len(early), Int(peer.unsafe_ptr()), 1000)
    assert_true(c.recovery.spaces[APP_SPACE].received.is_empty())
    # The Finished came: what comes now is read, and so is the packet kept from before.
    c.handshake_done = True
    var again = _one_rtt(keys, id, 1)
    c.on_datagram(Int(again.unsafe_ptr()), len(again), Int(peer.unsafe_ptr()), 2000)
    assert_true(c.recovery.spaces[APP_SPACE].received.contains(1))
    assert_true(c.recovery.spaces[APP_SPACE].received.contains(0))
    assert_equal(len(c.early_app), 0)
    _ = early^
    _ = again^
    _ = peer^
    _ = secret^
    _ = config^


def _put(mut out: List[UInt8], version: Int):
    for i in range(4):
        out.append(UInt8((version >> (24 - 8 * i)) & 0xFF))


def _info(chosen: Int, versions: List[Int]) -> List[UInt8]:
    """A client's version_information: the version it chose, then those it lists."""
    var out = List[UInt8]()
    _put(out, chosen)
    for v in versions:
        _put(out, v)
    return out^


def test_the_client_order_decides_the_version() raises:
    assert_equal(_chosen_version(_info(QUIC_V1, [QUIC_V1, QUIC_V2]), QUIC_V1), QUIC_V1)
    assert_equal(_chosen_version(_info(QUIC_V1, [QUIC_V2, QUIC_V1]), QUIC_V1), QUIC_V2)
    assert_equal(_chosen_version(_info(QUIC_V1, [0x1A2A3A4A, QUIC_V2, QUIC_V1]), QUIC_V1), QUIC_V2)
    assert_equal(_chosen_version(_info(QUIC_V1, [QUIC_V1]), QUIC_V1), QUIC_V1)
    assert_equal(_chosen_version(List[UInt8](), QUIC_V1), QUIC_V1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
