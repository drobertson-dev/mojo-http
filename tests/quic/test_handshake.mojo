# The handshake under loss and version choice (mojo_http/quic/conn.mojo): a timeout
# probe during the handshake sends the lost flight again, in two datagrams, rather than
# a PING; so does a client's packet that shows it's still waiting, twice at most; a
# 1-RTT packet before the client's Finished goes unread and unacknowledged until it comes;
# and a client that lists v1 before v2 gets v1. And what one client's Initial packets
# alone can ask of a connection: CRYPTO data kept only within a window, an ACK Delay
# that adds nothing to the RTT estimate (and, wrapping to a small one, takes nothing
# off it), and a closed connection gone within a bound.
# A copy of a packet already taken (or older than the numbers kept) is dropped unread.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.net.udp import PEER_SIZE
from mojo_http.quic.conn import (
    _ITEM_CRYPTO,
    CRYPTO_WINDOW,
    IDLE_TIMEOUT_MS,
    STATE_CLOSING,
    STATE_DRAINING,
    _chosen_version,
    QuicConn,
)
from mojo_http.quic.frames import CRYPTO_BUFFER_EXCEEDED, PROTOCOL_VIOLATION
from mojo_http.quic.packet import QUIC_V2
from mojo_http.quic.protection import INITIAL_SECRET_LEN, QUIC_V1, PacketKeys, initial_secrets
from mojo_http.quic.recovery import APP_SPACE, HANDSHAKE_SPACE, INITIAL_SPACE
from mojo_http.tls.keys import TLS_AES_128_GCM_SHA256
from mojo_http.tls.session import QUIC_APP, QUIC_HANDSHAKE, QUIC_INITIAL, TlsConfig

comptime _CERT = "tests/tls/data/test_ecdsa_cert.pem"
comptime _KEY = "tests/tls/data/test_ecdsa_key.pem"
comptime _MS = 1_000_000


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


def _client_initial(dcid: List[UInt8], pn: Int, frames: List[UInt8], reserved: Int = 0) raises -> List[UInt8]:
    """A client's Initial carrying `frames`, padded to 1200 bytes, sealed with the
    client's Initial keys for `dcid`."""
    var secrets = List[UInt8](length=2 * INITIAL_SECRET_LEN, fill=0)
    assert_true(initial_secrets(Int(dcid.unsafe_ptr()), len(dcid), Int(secrets.unsafe_ptr()), Int(secrets.unsafe_ptr()) + 32))
    var keys = PacketKeys(TLS_AES_128_GCM_SHA256, Int(secrets.unsafe_ptr()))
    var p = List[UInt8]()
    for b in [0xC0 | reserved, 0, 0, 0, 1, len(dcid)]:  # Initial, v1, a one-byte packet number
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
    for _ in range(payload_len - len(frames)):
        p.append(0)  # PADDING
    for _ in range(16):
        p.append(0)
    assert_true(keys.seal(Int(p.unsafe_ptr()), header_len, 1, pn, payload_len) > 0)
    _ = secrets^
    return p^


def _client_ping(dcid: List[UInt8], pn: Int) raises -> List[UInt8]:
    """A client's Initial carrying a PING."""
    return _client_initial(dcid, pn, [UInt8(0x01)])


def _crypto_frame(offset: Int, n: Int) -> List[UInt8]:
    """A CRYPTO frame of `n` bytes at `offset` (an eight-byte varint)."""
    var f: List[UInt8] = [UInt8(0x06), UInt8(0xC0 | (offset >> 56))]
    for i in range(1, 8):
        f.append(UInt8((offset >> (56 - 8 * i)) & 0xFF))
    f.append(UInt8(n))
    for _ in range(n):
        f.append(0x5A)
    return f^


def test_a_crypto_frame_is_kept_within_the_window_only() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var peer = List[UInt8](length=PEER_SIZE, fill=0)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, peer.copy(), 0)
    # Out of order but inside the window: kept, for when what's before it comes.
    var near = _client_initial(id, 0, _crypto_frame(CRYPTO_WINDOW - 1, 1))
    c.on_datagram(Int(near.unsafe_ptr()), len(near), Int(peer.unsafe_ptr()), 1000)
    assert_false(c.is_closed())
    assert_equal(c.close_code, 0)
    assert_equal(c.crypto_rx[QUIC_INITIAL].highest, CRYPTO_WINDOW)
    assert_equal(c.crypto_rx[QUIC_INITIAL].buf.readable(), CRYPTO_WINDOW)
    # One byte past it: nothing is reserved for it, and the connection closes.
    var d = List[UInt8](length=8, fill=2)
    var c2 = QuicConn(Int(Pointer(to=config)), d, d, d, peer.copy(), 0)
    var past = _client_initial(d, 0, _crypto_frame(CRYPTO_WINDOW, 1))
    c2.on_datagram(Int(past.unsafe_ptr()), len(past), Int(peer.unsafe_ptr()), 1000)
    assert_equal(c2.close_code, CRYPTO_BUFFER_EXCEEDED)
    assert_equal(c2.crypto_rx[QUIC_INITIAL].buf.readable(), 0)
    _ = near^
    _ = past^
    _ = peer^
    _ = config^


def test_a_crypto_frame_far_ahead_reserves_nothing() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var peer = List[UInt8](length=PEER_SIZE, fill=0)
    # One byte at 16 MiB, and one at the highest offset a frame can name: each used to
    # reserve (and zero) everything up to it.
    var n = 0
    for offset in [16 << 20, (1 << 62) - 2]:
        n += 1
        var id = List[UInt8](length=8, fill=UInt8(n))
        var c = QuicConn(Int(Pointer(to=config)), id, id, id, peer.copy(), 0)
        var far = _client_initial(id, 0, _crypto_frame(offset, 1))
        c.on_datagram(Int(far.unsafe_ptr()), len(far), Int(peer.unsafe_ptr()), 1000)
        assert_equal(c.close_code, CRYPTO_BUFFER_EXCEEDED)
        assert_equal(c.crypto_rx[QUIC_INITIAL].buf.readable(), 0)
        assert_true(c.crypto_rx[QUIC_INITIAL].have.is_empty())
        _ = far^
    _ = peer^
    _ = config^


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


def _var8(mut out: List[UInt8], v: Int):
    """`v` as an eight-byte varint."""
    out.append(UInt8(0xC0 | (v >> 56)))
    for i in range(1, 8):
        out.append(UInt8((v >> (56 - 8 * i)) & 0xFF))


def _ack_frame(pn: Int, delay: Int) -> List[UInt8]:
    """An ACK of packet `pn` alone, with `delay` as its ACK Delay field."""
    var f: List[UInt8] = [UInt8(0x02), UInt8(pn)]
    _var8(f, delay)
    f.append(0)  # no more ranges
    f.append(0)  # the first range: `pn` alone
    return f^


def _give(mut c: QuicConn, id: List[UInt8], pn: Int, frames: List[UInt8], peer: List[UInt8], now: Int) raises:
    var d = _client_initial(id, pn, frames)
    c.on_datagram(Int(d.unsafe_ptr()), len(d), Int(peer.unsafe_ptr()), now)
    _ = d^


def test_an_ack_delay_that_overflows_adds_nothing_to_the_rtt() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var peer = List[UInt8](length=PEER_SIZE, fill=0)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, peer.copy(), 0)
    _sent(c, QUIC_INITIAL, INITIAL_SPACE, 90)  # packets 0 and 1, at time 0
    _sent(c, QUIC_INITIAL, INITIAL_SPACE, 90)
    _give(c, id, 0, _ack_frame(0, 0), peer, 10 * _MS)
    assert_equal(c.recovery.smoothed_rtt, 10 * _MS)  # the first sample
    # A delay that, shifted by the exponent (3) and scaled to nanoseconds as it came,
    # wrapped to minus 2^60 ns or so: taken off the sample, 36 years were added to it.
    var y = (1 << 60) // 8000
    _give(c, id, 1, _ack_frame(1, (1 << 61) - y), peer, 20 * _MS)
    assert_equal(c.recovery.latest_rtt, 20 * _MS)
    assert_equal(c.recovery.smoothed_rtt, (7 * 10 * _MS + 20 * _MS) // 8)
    assert_true(c.recovery.rttvar <= 10 * _MS)
    # So a close is followed by a draining period of three PTOs of that estimate.
    var close: List[UInt8] = [UInt8(0x1C), UInt8(0), UInt8(0), UInt8(0)]
    _give(c, id, 2, close, peer, 30 * _MS)
    assert_equal(c.state, STATE_DRAINING)
    assert_true(c.drain_deadline > 30 * _MS)
    assert_true(c.drain_deadline <= 30 * _MS + 1000 * _MS)
    assert_equal(c.deadline(), c.drain_deadline)
    c.on_timer(c.drain_deadline)
    assert_true(c.is_closed())
    _ = peer^
    _ = config^


def test_the_largest_ack_delay_is_no_more_than_a_long_one() raises:
    # Every exponent a client may name, with the largest field there is.
    for exponent in [0, 3, 10, 20]:
        var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
        var id = List[UInt8](length=8, fill=1)
        var peer = List[UInt8](length=PEER_SIZE, fill=0)
        var c = QuicConn(Int(Pointer(to=config)), id, id, id, peer.copy(), 0)
        c.peer_params.ack_delay_exponent = exponent
        c.have_peer_params = True
        _sent(c, QUIC_INITIAL, INITIAL_SPACE, 90)
        _sent(c, QUIC_INITIAL, INITIAL_SPACE, 90)
        _give(c, id, 0, _ack_frame(0, 0), peer, 10 * _MS)
        _give(c, id, 1, _ack_frame(1, (1 << 62) - 1), peer, 20 * _MS)
        assert_equal(c.recovery.smoothed_rtt, (7 * 10 * _MS + 20 * _MS) // 8)
        _ = peer^
        _ = config^


def test_an_ack_delay_that_wraps_to_a_small_one_takes_nothing_off() raises:
    # A field whose product, shifted and scaled as it came, wraps round to a small
    # positive delay: at exponent 3, ((2^58 + 500) << 3) * 1000 is 125 * 2^64 and
    # 4 ms over. Bounded first, it is an hour: more than the sample has over the
    # minimum, so nothing is taken off the sample (4 ms would be, unbounded, and
    # the estimate would be 12 ms). The guard against a negative delay doesn't see
    # this one: only the bound in the connection does.
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var peer = List[UInt8](length=PEER_SIZE, fill=0)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, peer.copy(), 0)
    _sent(c, QUIC_INITIAL, INITIAL_SPACE, 90)  # packets 0 and 1, at time 0
    _sent(c, QUIC_INITIAL, INITIAL_SPACE, 90)
    _give(c, id, 0, _ack_frame(0, 0), peer, 10 * _MS)
    assert_equal(c.recovery.smoothed_rtt, 10 * _MS)  # the first sample, and the minimum
    _give(c, id, 1, _ack_frame(1, (1 << 58) + 500), peer, 30 * _MS)
    assert_equal(c.recovery.latest_rtt, 30 * _MS)
    assert_equal(c.recovery.smoothed_rtt, (7 * 10 * _MS + 30 * _MS) // 8)  # 12.5 ms
    _ = peer^
    _ = config^


def test_a_closed_connection_is_gone_within_the_cap() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var peer = List[UInt8](length=PEER_SIZE, fill=0)
    var cap = 3 * IDLE_TIMEOUT_MS * _MS
    var close: List[UInt8] = [UInt8(0x1C), UInt8(0), UInt8(0), UInt8(0)]
    # An estimate of an hour, however it was come by (a client may simply acknowledge
    # late), and one so large that three PTOs of it overflow.
    var n = 0
    for rtt in [3_600_000 * _MS, 1 << 61]:
        n += 1
        var id = List[UInt8](length=8, fill=UInt8(n))
        var c = QuicConn(Int(Pointer(to=config)), id, id, id, peer.copy(), 0)
        c.recovery.smoothed_rtt = rtt
        # The client's close: draining.
        _give(c, id, 0, close.copy(), peer, 1000)
        assert_equal(c.state, STATE_DRAINING)
        assert_equal(c.drain_deadline, 1000 + cap)
        assert_equal(c.deadline(), 1000 + cap)
        c.on_timer(1000 + cap)
        assert_true(c.is_closed())
        # Our own close: closing, then draining once the close is sent.
        var c2 = QuicConn(Int(Pointer(to=config)), id, id, id, peer.copy(), 0)
        c2.validated = True
        c2.recovery.smoothed_rtt = rtt
        c2.close(0x0A)
        assert_true(_drain(c2, 2000) > 0)
        assert_equal(c2.state, STATE_DRAINING)
        assert_equal(c2.drain_deadline, 2000 + cap)
    _ = peer^
    _ = config^


def _one_rtt_with(keys: PacketKeys, dcid: List[UInt8], pn: Int, frames: List[UInt8], reserved: Int = 0) -> List[UInt8]:
    """A 1-RTT packet carrying `frames` (and padding), sealed with `keys`."""
    var p = List[UInt8]()
    p.append(UInt8(0x40 | reserved))  # a short header, with a one-byte packet number
    for b in dcid:
        p.append(b)
    p.append(UInt8(pn))
    var header_len = len(p)
    for b in frames:
        p.append(b)
    for _ in range(20):
        p.append(0)  # padding: room for the header protection sample
    var payload_len = len(p) - header_len
    for _ in range(16):
        p.append(0)  # the tag
    _ = keys.seal(Int(p.unsafe_ptr()), header_len, 1, pn, payload_len)
    return p^


def _one_rtt(keys: PacketKeys, dcid: List[UInt8], pn: Int) -> List[UInt8]:
    """A 1-RTT packet carrying a PING."""
    return _one_rtt_with(keys, dcid, pn, [UInt8(0x01)])


def _take(mut c: QuicConn, packet: List[UInt8], peer: List[UInt8], now: Int):
    """Give the connection a copy of `packet` (it is opened in place)."""
    var copy = packet.copy()
    c.on_datagram(Int(copy.unsafe_ptr()), len(copy), Int(peer.unsafe_ptr()), now)
    _ = copy^


def test_reserved_bits_count_only_after_authentication() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var peer = List[UInt8](length=PEER_SIZE, fill=0)
    var secret = List[UInt8](length=32, fill=3)
    var keys = PacketKeys(TLS_AES_128_GCM_SHA256, Int(secret.unsafe_ptr()))
    for bit in [4, 8, 16]:
        var c = QuicConn(Int(Pointer(to=config)), id, id, id, peer.copy(), 0)
        var packet: List[UInt8]
        if bit == 4:
            packet = _client_initial(id, 0, [UInt8(1)], bit)
        else:
            c.rx[QUIC_APP] = PacketKeys(TLS_AES_128_GCM_SHA256, Int(secret.unsafe_ptr()))
            c.handshake_done = True
            packet = _one_rtt_with(keys, id, 0, [UInt8(1)], bit)
        # The tag lies beyond the sample in these padded packets. The
        # first copy has the same reserved bits but fails authentication.
        packet[len(packet) - 1] ^= 1
        _take(c, packet, peer, 1000)
        assert_true(c.state < STATE_CLOSING)
        packet[len(packet) - 1] ^= 1
        _take(c, packet, peer, 2000)
        assert_equal(c.state, STATE_CLOSING)
        assert_equal(c.close_code, PROTOCOL_VIOLATION)
    _ = secret^
    _ = config^


def test_a_packet_needs_at_least_one_frame() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var peer = List[UInt8](length=PEER_SIZE, fill=0)
    var secret = List[UInt8](length=32, fill=3)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, peer.copy(), 0)
    c.rx[QUIC_APP] = PacketKeys(TLS_AES_128_GCM_SHA256, Int(secret.unsafe_ptr()))
    c.handshake_done = True
    # A four-byte packet number leaves room for the sample even
    # with no payload. One PADDING frame is a valid payload.
    var keys = PacketKeys(TLS_AES_128_GCM_SHA256, Int(secret.unsafe_ptr()))
    for n in [1, 0]:
        var p = List[UInt8](length=13 + n + 16, fill=0)
        p[0] = 0x43
        for k in range(len(id)):
            p[1 + k] = id[k]
        p[12] = UInt8(1 - n)
        assert_equal(keys.seal(Int(p.unsafe_ptr()), 13, 4, 1 - n, n), len(p))
        _take(c, p, peer, 1000)
        assert_equal(c.state == STATE_CLOSING, n == 0)
    assert_equal(c.close_code, PROTOCOL_VIOLATION)
    _ = secret^
    _ = config^


def test_a_copy_of_a_packet_does_nothing() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var peer = List[UInt8](length=PEER_SIZE, fill=0)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, peer.copy(), 0)
    var secret = List[UInt8](length=32, fill=3)
    c.rx[QUIC_APP] = PacketKeys(TLS_AES_128_GCM_SHA256, Int(secret.unsafe_ptr()))
    var keys = PacketKeys(TLS_AES_128_GCM_SHA256, Int(secret.unsafe_ptr()))
    c.handshake_done = True
    # A PATH_CHALLENGE: an answer is owed, and the connection has been heard from.
    var challenge: List[UInt8] = [UInt8(0x1A)]
    for k in range(8):
        challenge.append(UInt8(0xA0 + k))
    var packet = _one_rtt_with(keys, id, 0, challenge)
    _take(c, packet, peer, 1000)
    assert_equal(len(c.path_response), 8)
    assert_equal(c.idle_deadline, 1000 + c.idle_ns)
    assert_true(c.recovery.spaces[APP_SPACE].ack_pending)
    # The answer went; the same bytes come again, and again: no answer is owed, no
    # acknowledgment, and the idle timeout runs from the packet, not from its copies.
    c.path_response.clear()
    c.recovery.spaces[APP_SPACE].ack_pending = False
    for k in range(3):
        _take(c, packet, peer, 2000 + k)
        assert_equal(len(c.path_response), 0)
        assert_equal(c.idle_deadline, 1000 + c.idle_ns)
        assert_false(c.recovery.spaces[APP_SPACE].ack_pending)
    # Forty packets later, every other one lost, the 32 ranges of numbers kept no longer
    # hold packet 0: its copy is too old to tell from a new packet, and is dropped as well.
    for k in range(1, 41):
        var ping = _one_rtt(keys, id, 2 * k)
        _take(c, ping, peer, 3000 + k)
        _ = ping^
    assert_false(c.recovery.spaces[APP_SPACE].received.contains(0))
    assert_true(c.recovery.spaces[APP_SPACE].received.contains(80))
    var heard = c.idle_deadline
    _take(c, packet, peer, 4000)
    assert_equal(len(c.path_response), 0)
    assert_equal(c.idle_deadline, heard)
    # One not seen before, among those kept, is read as ever.
    var late = _one_rtt_with(keys, id, 79, challenge)
    _take(c, late, peer, 5000)
    assert_equal(len(c.path_response), 8)
    assert_true(c.recovery.spaces[APP_SPACE].received.contains(79))
    _ = late^
    _ = packet^
    _ = peer^
    _ = secret^
    _ = config^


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
