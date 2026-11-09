# The handshake under loss and version choice (mojo_http/quic/conn.mojo): a timeout
# probe during the handshake sends the lost flight again rather than a PING; a 1-RTT
# packet before the client's Finished goes unread and unacknowledged; and a client that
# lists v1 before v2 gets v1.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.net.udp import PEER_SIZE
from mojo_http.quic.conn import _ITEM_CRYPTO, _chosen_version, QuicConn
from mojo_http.quic.packet import QUIC_V2
from mojo_http.quic.protection import QUIC_V1, PacketKeys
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
    # The Finished came: the same packet, sent again, is read.
    c.handshake_done = True
    var again = _one_rtt(keys, id, 1)
    c.on_datagram(Int(again.unsafe_ptr()), len(again), Int(peer.unsafe_ptr()), 2000)
    assert_false(c.recovery.spaces[APP_SPACE].received.is_empty())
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
