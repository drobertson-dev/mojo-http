# TLS 1.3 record protection (mojo_http/tls/record.mojo): sealing with one
# side's keys and opening with the peer's (same traffic secret), sequence
# numbers in the nonce, and refusal of tampered, replayed or oversized
# records. Interop with real clients is scripts/tls-interop.sh.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.http.buffer import ByteBuf
from mojo_http.tls.keys import TLS_AES_128_GCM_SHA256, TLS_AES_256_GCM_SHA384, TLS_CHACHA20_POLY1305_SHA256, suite
from mojo_http.tls.record import (
    CT_APPLICATION_DATA,
    CT_HANDSHAKE,
    HEADER_LEN,
    MAX_PLAINTEXT,
    RecordKeys,
    sealed_len,
)


def secret() -> List[UInt8]:
    """48 bytes: a SHA-384 suite's secret is that long (the others read 32)."""
    var s = List[UInt8]()
    for i in range(48):
        s.append(UInt8(i + 1))
    return s^


def keys_for(suite_id: Int) -> RecordKeys:
    """One direction's keys for a fixed traffic secret: a sealing side and
    an opening side made this way match."""
    var key = secret()
    var k = RecordKeys()
    _ = k.set(suite(suite_id), Int(key.unsafe_ptr()))
    _ = key^
    return k^


def test_seal_then_open() raises:
    for id in [TLS_AES_128_GCM_SHA256, TLS_CHACHA20_POLY1305_SHA256]:
        var w = keys_for(id)
        var r = keys_for(id)
        var buf = ByteBuf(256)
        var msg = "hello, record"
        assert_true(w.seal(buf, CT_APPLICATION_DATA, Int(msg.unsafe_ptr()), msg.byte_length()))
        assert_equal(buf.readable(), HEADER_LEN + msg.byte_length() + 1 + 16)
        var ct = 0
        var n = r.open(buf.read_ptr(), buf.readable() - HEADER_LEN, ct)
        assert_equal(n, msg.byte_length())
        assert_equal(ct, CT_APPLICATION_DATA)
        var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=buf.read_ptr() + HEADER_LEN)
        var got = String()
        for i in range(n):
            got += chr(Int(p[unsafe_offset=i]))
        assert_equal(got, msg)
        _ = buf^
        _ = msg^


def test_seal_to_matches_seal() raises:
    # Sealing in place (straight from the content, its type sealed from a
    # byte of its own) writes the same record as sealing through a buffer,
    # for every suite, at the edges of the content length, and both advance
    # the sequence number alike.
    for id in [TLS_AES_128_GCM_SHA256, TLS_AES_256_GCM_SHA384, TLS_CHACHA20_POLY1305_SHA256]:
        var a = keys_for(id)
        var b = keys_for(id)
        var content = List[UInt8](length=MAX_PLAINTEXT, fill=0)
        for i in range(MAX_PLAINTEXT):
            content[i] = UInt8((i * 7 + 3) & 0xFF)
        for n in [0, 1, 15, 16, 17, 1000, MAX_PLAINTEXT - 1, MAX_PLAINTEXT]:
            for ct in [CT_APPLICATION_DATA, CT_HANDSHAKE]:
                var buf = ByteBuf(64)
                assert_true(a.seal(buf, ct, Int(content.unsafe_ptr()), n))
                var out = List[UInt8](length=sealed_len(n) + 8, fill=0xEE)
                assert_true(b.seal_to(Int(out.unsafe_ptr()), ct, Int(content.unsafe_ptr()), n))
                assert_equal(buf.readable(), sealed_len(n))
                var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=buf.read_ptr())
                var same = True
                for i in range(sealed_len(n)):
                    if p[unsafe_offset=i] != out[i]:
                        same = False
                assert_true(same)
                for i in range(sealed_len(n), sealed_len(n) + 8):
                    assert_equal(out[i], UInt8(0xEE))  # nothing past the record
                _ = buf^
                _ = out^
        assert_equal(a.seq, b.seq)
        var too_big = List[UInt8](length=sealed_len(MAX_PLAINTEXT + 1), fill=0)
        assert_true(not b.seal_to(Int(too_big.unsafe_ptr()), CT_APPLICATION_DATA, Int(content.unsafe_ptr()), MAX_PLAINTEXT + 1))
        _ = too_big^
        _ = content^


def test_sequence_numbers_advance() raises:
    # The same content sealed twice gives different records, and they open
    # only in order.
    var w = keys_for(TLS_AES_128_GCM_SHA256)
    var r = keys_for(TLS_AES_128_GCM_SHA256)
    var a = ByteBuf(64)
    var b = ByteBuf(64)
    var msg = "same"
    assert_true(w.seal(a, CT_HANDSHAKE, Int(msg.unsafe_ptr()), 4))
    assert_true(w.seal(b, CT_HANDSHAKE, Int(msg.unsafe_ptr()), 4))
    var pa = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=a.read_ptr())
    var pb = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b.read_ptr())
    var differ = False
    for i in range(a.readable()):
        if pa[unsafe_offset=i] != pb[unsafe_offset=i]:
            differ = True
    assert_true(differ)
    var ct = 0
    assert_equal(r.open(b.read_ptr(), b.readable() - HEADER_LEN, ct), -1)  # out of order
    assert_equal(r.open(a.read_ptr(), a.readable() - HEADER_LEN, ct), 4)
    _ = a^
    _ = b^
    _ = msg^


def test_tampering_rejected() raises:
    var w = keys_for(TLS_AES_128_GCM_SHA256)
    var r = keys_for(TLS_AES_128_GCM_SHA256)
    var buf = ByteBuf(64)
    var msg = "payload"
    assert_true(w.seal(buf, CT_APPLICATION_DATA, Int(msg.unsafe_ptr()), 7))
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=buf.read_ptr())
    p[unsafe_offset=HEADER_LEN + 2] ^= 0x01
    var ct = 0
    assert_equal(r.open(buf.read_ptr(), buf.readable() - HEADER_LEN, ct), -1)
    _ = buf^
    _ = msg^


def test_header_is_authenticated() raises:
    var w = keys_for(TLS_AES_128_GCM_SHA256)
    var r = keys_for(TLS_AES_128_GCM_SHA256)
    var buf = ByteBuf(64)
    var msg = "payload"
    assert_true(w.seal(buf, CT_APPLICATION_DATA, Int(msg.unsafe_ptr()), 7))
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=buf.read_ptr())
    p[unsafe_offset=2] = 0x01  # legacy version 0303 -> 0301
    var ct = 0
    assert_equal(r.open(buf.read_ptr(), buf.readable() - HEADER_LEN, ct), -1)
    _ = buf^
    _ = msg^


def test_oversized_content_refused() raises:
    var w = keys_for(TLS_AES_128_GCM_SHA256)
    var r = keys_for(TLS_AES_128_GCM_SHA256)
    var big = List[UInt8](length=MAX_PLAINTEXT + 1, fill=0x61)
    var buf = ByteBuf(64)
    assert_true(not w.seal(buf, CT_APPLICATION_DATA, Int(big.unsafe_ptr()), len(big)))
    assert_true(w.seal(buf, CT_APPLICATION_DATA, Int(big.unsafe_ptr()), MAX_PLAINTEXT))
    _ = big^
    _ = buf^


def test_record_without_content_type() raises:
    # All zeros inside: no content type, which RFC 8446 5.4 makes an
    # unexpected_message (-3), not a bad MAC.
    var w = keys_for(TLS_AES_128_GCM_SHA256)
    var r = keys_for(TLS_AES_128_GCM_SHA256)
    var zeros = List[UInt8](length=5, fill=0)
    var buf = ByteBuf(64)
    assert_true(w.seal(buf, 0, Int(zeros.unsafe_ptr()), 5))
    var ct = 0
    assert_equal(r.open(buf.read_ptr(), buf.readable() - HEADER_LEN, ct), -3)
    _ = zeros^
    _ = buf^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
