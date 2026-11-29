# A connection's streams (mojo_http/quic/conn.mojo): looked up by ID through a list of
# their IDs kept in step as streams come and go; retired in one pass that keeps the rest
# in order; the MAX_STREAM_DATA and RESET_STREAM frames they owe sent only while some
# are owed; and a timeout's probe carrying a response still unacknowledged.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.net.udp import PEER_SIZE
from mojo_http.quic.conn import _ITEM_STREAM_FIN, CONN_WINDOW, QuicConn
from mojo_http.quic.frames import FLOW_CONTROL_ERROR, Frame
from mojo_http.quic.recovery import APP_SPACE
from mojo_http.tls.session import TlsConfig

comptime _CERT = "tests/tls/data/test_ecdsa_cert.pem"
comptime _KEY = "tests/tls/data/test_ecdsa_key.pem"


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _open(mut c: QuicConn, id: Int) raises -> Int:
    var index = -1
    assert_equal(c._open_client_stream(id, index), 0)
    assert_true(index >= 0)
    return index


def test_retiring_keeps_the_rest_findable_and_in_order() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    # Requests (bidirectional, 0 4 8 12) and the client's unidirectional streams (2 6 10).
    for sid in [0, 2, 4, 6, 8, 10, 12]:
        _ = _open(c, sid)
    assert_equal(c.find_stream(6), 3)
    assert_equal(c.find_stream(14), -1)
    # The client ends streams 2 and 10 (theirs and one-way: over once read to the end).
    c.streams[c.find_stream(2)].reset = True
    c.streams[c.find_stream(10)].reset = True
    c.retire_done_streams()
    assert_equal(len(c.streams), 5)
    assert_equal(len(c.stream_ids), 5)
    var want = [0, 4, 6, 8, 12]
    for i in range(len(want)):
        assert_equal(c.streams[i].id, want[i])
        assert_equal(c.stream_ids[i], want[i])
        assert_equal(c.find_stream(want[i]), i)
    assert_equal(c.find_stream(2), -1)
    assert_equal(c.find_stream(10), -1)
    assert_true(c.retired_uni.contains(0) and c.retired_uni.contains(2))
    # A stream opened after: found too, and a retired one isn't opened again.
    assert_equal(_open(c, 16), 5)
    assert_equal(c.find_stream(16), 5)
    var index = -1
    assert_equal(c._open_client_stream(10, index), 0)
    assert_equal(index, -1)
    _ = config^


def test_owed_frames_go_and_stay_owed_until_they_fit() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    var i = _open(c, 0)
    assert_false(c.stream_frames_due)
    c.stream_reset(i, 7)
    assert_true(c.stream_frames_due)
    var items = List[Int]()
    var eliciting = False
    # No room in this packet: still owed.
    c._stream_frames(16, items, eliciting)
    assert_true(c.stream_frames_due)
    assert_true(c.streams[i].reset_pending)
    assert_false(eliciting)
    # Room: sent, and nothing more is owed.
    c._stream_frames(1200, items, eliciting)
    assert_false(c.stream_frames_due)
    assert_false(c.streams[i].reset_pending)
    assert_true(eliciting)
    _ = config^


def test_a_probe_carries_the_response_again() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    c.handshake_done = True
    c.recovery.handshake_confirmed = True
    var i = _open(c, 0)
    # A 1,000-byte response, sent whole in one packet and not acknowledged.
    var body = List[UInt8](length=1000, fill=65)
    c.stream_write(i, Int(body.unsafe_ptr()), len(body))
    c.streams[i].send.finish()
    var off = 0
    var n = 0
    assert_true(c.streams[i].send.next_chunk(1200, off, n))
    c.streams[i].send.sent(off, n)
    var pn = c.recovery.take_pn(APP_SPACE)
    c.recovery.on_packet_sent(APP_SPACE, pn, 0, 1100, True, [_ITEM_STREAM_FIN, 0, off, n])
    assert_false(c.streams[i].send.has_data())
    # Nothing came back: the timer's probe has the response to send again.
    c.on_timer(c.recovery.timer_deadline())
    assert_true(c.probe_ping)
    assert_true(c.streams[i].send.has_data())
    _ = body^
    _ = config^


def test_a_reset_stream_cannot_claim_more_than_flow_control_gave() raises:
    # RESET_STREAM's final size counts as received bytes (RFC 9000 4.5). It
    # is held to the stream's limit and the connection's as bytes are:
    # unchecked, three of 2^62 wrapped the connection's count negative, and
    # its limit said nothing from then on.
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    var i = _open(c, 0)
    var huge = Frame.empty()
    huge.a = 0
    huge.c = (1 << 62) - 1
    assert_equal(c._on_reset(huge), FLOW_CONTROL_ERROR)
    # Within the stream's limit it is taken, and counted.
    var j = _open(c, 4)
    var fits = Frame.empty()
    fits.a = 4
    fits.c = c.streams[j].recv_limit
    assert_equal(c._on_reset(fits), 0)
    assert_true(c.streams[j].reset)
    assert_true(c.recv_data >= fits.c and c.recv_data <= CONN_WINDOW)
    _ = i
    _ = config^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
