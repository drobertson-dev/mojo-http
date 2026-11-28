# What an ACK says of our ECN marks (RFC 9000 13.4.2.1, in mojo_http/quic/conn.mojo): counts
# that fall short or go down mean something on the path is clearing them, but an ACK that
# arrives after a newer one isn't that, and must not turn ECN off.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.net.udp import PEER_SIZE
from mojo_http.quic.conn import _ECN_CAPABLE, _ECN_FAILED, _ECN_TESTING, QuicConn
from mojo_http.quic.frames import ACK_ECN
from mojo_http.quic.packet import ONE_RTT
from mojo_http.quic.recovery import APP_SPACE
from mojo_http.tls.session import QUIC_APP, TlsConfig

comptime _CERT = "tests/tls/data/test_ecdsa_cert.pem"
comptime _KEY = "tests/tls/data/test_ecdsa_key.pem"


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _ack(mut c: QuicConn, largest: Int, ect0: Int) raises:
    """An ACK_ECN frame for everything up to `largest` (below 64: a byte each)."""
    var frame = List[UInt8]()
    for v in [ACK_ECN, largest, 0, 0, largest, ect0, 0, 0]:
        frame.append(UInt8(v))
    var eliciting = False
    var moving = False
    var code = c._frames(Int(frame.unsafe_ptr()), len(frame), ONE_RTT, QUIC_APP, 1_000_000, eliciting, moving)
    assert_equal(code, 0)
    _ = frame^


def test_counts_reordering_and_a_real_failure() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    for _ in range(30):
        var pn = c.recovery.take_pn(APP_SPACE)
        c.recovery.on_packet_sent(APP_SPACE, pn, 0, 1200, True, List[Int](), marked=True)
    assert_equal(c.ecn, _ECN_TESTING)
    _ack(c, 20, 21)
    assert_equal(c.ecn, _ECN_CAPABLE)
    # Older, overtaken on the way: it acknowledges nothing new, with smaller counts.
    _ack(c, 10, 11)
    assert_equal(c.ecn, _ECN_CAPABLE)
    # Newer, and counting fewer than it had: that is a failure.
    _ack(c, 25, 11)
    assert_equal(c.ecn, _ECN_FAILED)
    _ = config^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
