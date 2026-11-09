# A connection's streams (mojo_http/quic/conn.mojo): looked up by ID through a list of
# their IDs kept in step as streams come and go; retired in one pass that keeps the rest
# in order; and the MAX_STREAM_DATA and RESET_STREAM frames they owe sent only while some
# are owed.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.net.udp import PEER_SIZE
from mojo_http.quic.conn import QuicConn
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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
