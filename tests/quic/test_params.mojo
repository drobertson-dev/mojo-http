# QUIC transport parameters (`mojo_http/quic/params.mojo`): RFC 9001
# A.2's client parameters decoded, ours encoded and read back, and what
# RFC 9000 18.2 forbids refused.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.quic.frames import TRANSPORT_PARAMETER_ERROR
from mojo_http.quic.params import TransportParams, read_params, write_params

comptime CLIENT_PARAMS = (
    "0408ffffffffffffffff05048000ffff07048000ffff0801100104800075300901100f088394c8f03e51570806048000ffff"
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


def read(b: List[UInt8], from_client: Bool, mut p: TransportParams) -> Int:
    """By reference, so `b` lives through the call (runtime finding R3)."""
    return read_params(Int(b.unsafe_ptr()), len(b), from_client, p)


def test_client_params_from_rfc_9001() raises:
    var p = TransportParams()
    assert_equal(read(unhex(CLIENT_PARAMS), True, p), 0)
    assert_equal(p.initial_max_data, (1 << 62) - 1)
    assert_equal(p.initial_max_stream_data_bidi_local, 65535)
    assert_equal(p.initial_max_stream_data_bidi_remote, 65535)
    assert_equal(p.initial_max_stream_data_uni, 65535)
    assert_equal(p.initial_max_streams_bidi, 16)
    assert_equal(p.initial_max_streams_uni, 16)
    assert_equal(p.max_idle_timeout_ms, 30000)
    assert_true(p.has_initial_scid and len(p.initial_scid) == 8 and Int(p.initial_scid[0]) == 0x83)
    # The defaults for what it left out.
    assert_equal(p.ack_delay_exponent, 3)
    assert_equal(p.max_ack_delay_ms, 25)
    assert_equal(p.active_connection_id_limit, 2)
    assert_equal(p.max_udp_payload_size, 65527)


def test_ours_round_trip() raises:
    var ours = TransportParams()
    ours.original_dcid = unhex("8394c8f03e515708")
    ours.has_original_dcid = True
    ours.initial_scid = unhex("f067a5502a4262b5")
    ours.has_initial_scid = True
    ours.reset_token = unhex("00112233445566778899aabbccddeeff")
    ours.max_idle_timeout_ms = 30000
    ours.max_udp_payload_size = 1472
    ours.initial_max_data = 1 << 20
    ours.initial_max_stream_data_bidi_remote = 256 * 1024
    ours.initial_max_streams_bidi = 100
    ours.initial_max_streams_uni = 3
    ours.disable_active_migration = True
    ours.active_connection_id_limit = 4
    var wire = List[UInt8]()
    write_params(ours, wire)
    var back = TransportParams()
    assert_equal(read(wire, False, back), 0)
    assert_true(back.has_original_dcid and Int(back.original_dcid[7]) == 0x08)
    assert_true(back.has_initial_scid and Int(back.initial_scid[0]) == 0xF0)
    assert_equal(len(back.reset_token), 16)
    assert_equal(back.max_idle_timeout_ms, 30000)
    assert_equal(back.max_udp_payload_size, 1472)
    assert_equal(back.initial_max_data, 1 << 20)
    assert_equal(back.initial_max_stream_data_bidi_remote, 256 * 1024)
    assert_equal(back.initial_max_streams_bidi, 100)
    assert_equal(back.initial_max_streams_uni, 3)
    assert_true(back.disable_active_migration)
    assert_equal(back.active_connection_id_limit, 4)
    # A client may not send the server's parameters.
    assert_equal(read(wire, True, back), TRANSPORT_PARAMETER_ERROR)


def test_refused() raises:
    var p = TransportParams()
    var scid = "0f088394c8f03e515708"
    assert_equal(read(unhex(scid), True, p), 0)
    assert_equal(read(unhex(""), True, p), TRANSPORT_PARAMETER_ERROR)  # no initial_source_connection_id
    assert_equal(read(unhex(String(scid, scid)), True, p), TRANSPORT_PARAMETER_ERROR)  # repeated
    assert_equal(read(unhex(String("03024400", scid)), True, p), TRANSPORT_PARAMETER_ERROR)  # 1024 < 1200
    assert_equal(read(unhex(String("0a0115", scid)), True, p), TRANSPORT_PARAMETER_ERROR)  # exponent 21
    assert_equal(read(unhex(String("0b028000", scid)), True, p), TRANSPORT_PARAMETER_ERROR)  # cut-short value
    assert_equal(read(unhex(String("0e0101", scid)), True, p), TRANSPORT_PARAMETER_ERROR)  # limit 1
    assert_equal(read(unhex(String("0c0100", scid)), True, p), TRANSPORT_PARAMETER_ERROR)  # migration flag with a value
    assert_equal(read(unhex(String("0f08aabb")), True, p), TRANSPORT_PARAMETER_ERROR)  # past the end
    # Unknown parameters, grease among them (31 * N + 27), are skipped.
    assert_equal(read(unhex(String("1b03aabbcc", scid, "40ff00")), True, p), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
