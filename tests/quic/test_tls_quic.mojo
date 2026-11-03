# TLS 1.3 over QUIC (`quic_session` in mojo_http/tls/session.mojo): RFC
# 9001 A.2's ClientHello, handed in at the Initial level, gets a
# ServerHello at that level and the encrypted flight at the Handshake one,
# as handshake messages (no records), with our transport parameters in
# EncryptedExtensions and the secrets for both levels' packet keys; and
# what RFC 9001 refuses.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.quic.params import TransportParams, read_params, write_params
from mojo_http.tls.keys import MAX_HASH
from mojo_http.tls.messages import (
    ALERT_ILLEGAL_PARAMETER,
    ALERT_MISSING_EXTENSION,
    ALERT_NO_APPLICATION_PROTOCOL,
    ALERT_UNEXPECTED_MESSAGE,
    HS_CERTIFICATE,
    HS_CERTIFICATE_VERIFY,
    HS_ENCRYPTED_EXTENSIONS,
    HS_FINISHED,
    HS_SERVER_HELLO,
)
from mojo_http.tls.session import (
    QUIC_APP,
    QUIC_HANDSHAKE,
    QUIC_INITIAL,
    TlsConfig,
    quic_cipher,
    quic_crypto,
    quic_free,
    quic_handshake_done,
    quic_output,
    quic_peer_params,
    quic_secrets,
    quic_session,
    tls_alpn,
)

# RFC 9001 A.2's CRYPTO frame body: the client's ClientHello (241 bytes).
comptime CLIENT_HELLO = (
    "010000ed0303ebf8fa56f12939b9584a3896472ec40bb863cfd3e86804fe3a47"
    "f06a2b69484c00000413011302010000c000000010000e00000b6578616d706c"
    "652e636f6dff01000100000a00080006001d0017001800100007000504616c70"
    "6e000500050100000000003300260024001d00209370b2c9caa47fbabaf4559f"
    "edba753de171fa71f50f1ce15d43e994ec74d748002b0003020304000d001000"
    "0e0403050306030203080408050806002d00020101001c000240010039003204"
    "08ffffffffffffffff05048000ffff07048000ffff0801100104800075300901"
    "100f088394c8f03e51570806048000ffff"
)


def unhex(text: StringSpan) -> List[UInt8]:
    var digits = List[Int]()
    for c in text.as_bytes():
        var v = Int(c)
        if v >= 48 and v <= 57:
            digits.append(v - 48)
        elif v >= 97 and v <= 102:
            digits.append(v - 87)
    var out = List[UInt8](capacity=len(digits) // 2)
    for i in range(len(digits) // 2):
        out.append(UInt8(digits[2 * i] * 16 + digits[2 * i + 1]))
    return out^


def read_text(name: StringSpan) raises -> String:
    with open(String("tests/tls/data/", name), "r") as f:
        return f.read()


def config(alpn: StringSpan) raises -> TlsConfig:
    return TlsConfig(read_text("test_ecdsa_cert.pem"), read_text("test_ecdsa_key.pem"), alpn)


def our_params() -> List[UInt8]:
    var p = TransportParams()
    p.original_dcid = unhex("8394c8f03e515708")
    p.has_original_dcid = True
    p.initial_scid = unhex("f067a5502a4262b5")
    p.has_initial_scid = True
    p.initial_max_data = 1 << 20
    p.initial_max_streams_bidi = 100
    var out = List[UInt8]()
    write_params(p, out)
    return out^


def session(cfg: TlsConfig, params: List[UInt8]) -> Int:
    """By reference: both live through the call (runtime finding R3)."""
    return quic_session(Int(Pointer(to=cfg)), Int(params.unsafe_ptr()), len(params))


def feed(state: Int, level: Int, data: List[UInt8]) -> Int:
    return quic_crypto(state, level, Int(data.unsafe_ptr()), len(data))


def output(state: Int, level: Int) -> List[UInt8]:
    var b = quic_output(state, level)
    var out = List[UInt8](capacity=b[].readable())
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b[].read_ptr())
    for i in range(b[].readable()):
        out.append(p[unsafe_offset=i])
    b[].consume(b[].readable())
    return out^


def message_types(b: List[UInt8]) -> List[Int]:
    """The handshake message types in `b`, in order."""
    var kinds = List[Int]()
    var at = 0
    while at + 4 <= len(b):
        kinds.append(Int(b[at]))
        at += 4 + (Int(b[at + 1]) << 16 | Int(b[at + 2]) << 8 | Int(b[at + 3]))
    return kinds^


def find(b: List[UInt8], needle: List[UInt8]) -> Int:
    for i in range(len(b) - len(needle) + 1):
        var same = True
        for j in range(len(needle)):
            if b[i + j] != needle[j]:
                same = False
                break
        if same:
            return i
    return -1


def test_handshake_flight_over_quic() raises:
    var cfg = config("\x04alpn")
    var params = our_params()
    var state = session(cfg, params)
    assert_true(state != 0)
    assert_equal(feed(state, QUIC_INITIAL, unhex(CLIENT_HELLO)), 0)
    var initial = output(state, QUIC_INITIAL)
    var hs = output(state, QUIC_HANDSHAKE)
    var kinds = message_types(initial)
    assert_true(len(kinds) == 1 and kinds[0] == HS_SERVER_HELLO, "Initial: a ServerHello alone")
    assert_equal(Int(initial[4 + 2 + 32]), 0)  # an empty legacy_session_id_echo
    kinds = message_types(hs)
    assert_equal(len(kinds), 4)
    assert_true(kinds[0] == HS_ENCRYPTED_EXTENSIONS and kinds[1] == HS_CERTIFICATE)
    assert_true(kinds[2] == HS_CERTIFICATE_VERIFY and kinds[3] == HS_FINISHED)
    # Our transport parameters, whole, in quic_transport_parameters.
    var ext = List[UInt8]()
    ext.append(0)
    ext.append(0x39)
    ext.append(UInt8(len(params) >> 8))
    ext.append(UInt8(len(params) & 0xFF))
    for b in params:
        ext.append(b)
    assert_true(find(hs, ext) > 0, "EncryptedExtensions without our parameters")
    assert_equal(tls_alpn(state), "alpn")
    var cipher = quic_cipher(state)
    assert_true(cipher == 0x1301 or cipher == 0x1302 or cipher == 0x1303)
    var client = List[UInt8](length=MAX_HASH, fill=0)
    var server = List[UInt8](length=MAX_HASH, fill=0)
    var n = quic_secrets(state, QUIC_HANDSHAKE, Int(client.unsafe_ptr()), Int(server.unsafe_ptr()))
    assert_true(n == 32 or n == 48)
    assert_equal(quic_secrets(state, QUIC_APP, Int(client.unsafe_ptr()), Int(server.unsafe_ptr())), n)
    assert_equal(quic_secrets(state, QUIC_INITIAL, Int(client.unsafe_ptr()), Int(server.unsafe_ptr())), 0)
    assert_true(not quic_handshake_done(state))
    var peer = TransportParams()
    var peer_bytes = quic_peer_params(state)
    assert_equal(read_params(Int(peer_bytes.unsafe_ptr()), len(peer_bytes), True, peer), 0)
    assert_equal(peer.initial_max_streams_bidi, 16)
    assert_equal(len(peer.initial_scid), 8)
    # More Initial data after the ClientHello: the wrong level now.
    assert_equal(feed(state, QUIC_INITIAL, unhex("14000020")), ALERT_UNEXPECTED_MESSAGE)
    quic_free(state)
    _ = client^
    _ = server^
    _ = peer_bytes^
    _ = params^
    _ = cfg^


def refused(alpn: StringSpan, hello: List[UInt8], level: Int) raises -> Int:
    var cfg = config(alpn)
    var params = our_params()
    var state = session(cfg, params)
    var code = feed(state, level, hello)
    quic_free(state)
    _ = params^
    _ = cfg^
    return code


def test_what_rfc_9001_refuses() raises:
    # No ALPN in common (8.1).
    assert_equal(refused("\x02h3", unhex(CLIENT_HELLO), QUIC_INITIAL), ALERT_NO_APPLICATION_PROTOCOL)
    # No quic_transport_parameters (8.2): its type turned into a grease one.
    var no_params = unhex(CLIENT_HELLO)
    var at = find(no_params, unhex("00390032"))
    assert_true(at > 0)
    no_params[at] = 0x0A
    no_params[at + 1] = 0x0A
    assert_equal(refused("\x04alpn", no_params, QUIC_INITIAL), ALERT_MISSING_EXTENSION)
    # A ClientHello at the Handshake level (4.1.3).
    assert_equal(refused("\x04alpn", unhex(CLIENT_HELLO), QUIC_HANDSHAKE), ALERT_UNEXPECTED_MESSAGE)
    # A legacy_session_id (8.4): OpenSSL's TCP ClientHello has one.
    var openssl = unhex(read_text("clienthello_openssl.hex"))
    assert_equal(refused("\x08http/1.1", openssl, QUIC_INITIAL), ALERT_ILLEGAL_PARAMETER)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
