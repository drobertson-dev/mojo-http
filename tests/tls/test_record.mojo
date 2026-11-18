# TLS 1.3 record protection (mojo_http/tls/record.mojo): sealing with one
# side's keys and opening with the peer's (same traffic secret), sequence
# numbers in the nonce, and refusal of tampered, replayed or oversized
# records. Interop with real clients is scripts/tls-interop.sh.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.http.buffer import ByteBuf
from mojo_http.tls.crypto import aead_free, aead_new, aead_seal
from mojo_http.tls.keys import (
    IV_LEN,
    TLS_AES_128_GCM_SHA256,
    TLS_AES_256_GCM_SHA384,
    TLS_CHACHA20_POLY1305_SHA256,
    suite,
    traffic_key_iv,
)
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


def test_seal_gather_matches_seal() raises:
    # A record sealed from pieces in one pass (EVP_CIPHER, streaming) is the
    # record `seal` makes from the same bytes copied together: every suite,
    # pieces split anywhere (empty ones too), and the sequence numbers
    # advance alike, so the two can follow each other on one connection.
    for id in [TLS_AES_128_GCM_SHA256, TLS_AES_256_GCM_SHA384, TLS_CHACHA20_POLY1305_SHA256]:
        var a = keys_for(id)
        var b = keys_for(id)
        var content = List[UInt8](length=MAX_PLAINTEXT, fill=0)
        for i in range(MAX_PLAINTEXT):
            content[i] = UInt8((i * 13 + 5) & 0xFF)
        var base = Int(content.unsafe_ptr())
        for n in [0, 1, 9, 100, 16393 - 9, MAX_PLAINTEXT]:
            for cut in [0, 1, 9, n // 2, n]:
                var c1 = min(cut, n)
                var pieces = List[Int]()
                pieces.append(base)
                pieces.append(c1)
                pieces.append(base + c1)
                pieces.append(0)  # an empty piece
                pieces.append(base + c1)
                pieces.append(n - c1)
                var buf = ByteBuf(64)
                assert_true(a.seal(buf, CT_APPLICATION_DATA, base, n))
                var out = List[UInt8](length=sealed_len(n) + 4, fill=0xEE)
                assert_true(b.seal_gather(Int(out.unsafe_ptr()), CT_APPLICATION_DATA, Int(pieces.unsafe_ptr()), 3, n))
                var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=buf.read_ptr())
                var same = buf.readable() == sealed_len(n)
                for i in range(sealed_len(n)):
                    if p[unsafe_offset=i] != out[i]:
                        same = False
                assert_true(same, String("suite ", id, " n ", n, " cut ", cut))
                assert_equal(out[sealed_len(n)], UInt8(0xEE))
                # And a one-shot seal after it, on the same keys, still matches.
                var buf2 = ByteBuf(64)
                var out2 = List[UInt8](length=sealed_len(5), fill=0)
                assert_true(a.seal(buf2, CT_HANDSHAKE, base, 5))
                assert_true(b.seal_to(Int(out2.unsafe_ptr()), CT_HANDSHAKE, base, 5))
                var q = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=buf2.read_ptr())
                for i in range(sealed_len(5)):
                    assert_equal(q[unsafe_offset=i], out2[i])
                _ = buf^
                _ = buf2^
                _ = out^
                _ = out2^
                _ = pieces^
        assert_equal(a.seq, b.seq)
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


def test_the_nonce_is_the_iv_with_the_sequence_number_in_its_last_bytes() raises:
    # A record as RFC 8446 5.3 spells it, made here from the key and IV the
    # traffic secret gives and a nonce worked out a byte at a time, is what
    # `seal` writes: at a sequence number whose eight bytes all differ, for
    # every suite.
    for id in [TLS_AES_128_GCM_SHA256, TLS_AES_256_GCM_SHA384, TLS_CHACHA20_POLY1305_SHA256]:
        var s = suite(id)
        var sec = secret()
        var key = List[UInt8](length=32, fill=0)
        var iv = List[UInt8](length=IV_LEN, fill=0)
        assert_true(traffic_key_iv(s, Int(sec.unsafe_ptr()), Int(key.unsafe_ptr()), Int(iv.unsafe_ptr())))
        var seq = UInt64(0x0102030405060708)
        var nonce = List[UInt8](length=IV_LEN, fill=0)
        for i in range(IV_LEN):
            nonce[i] = iv[i]
        for i in range(8):
            nonce[IV_LEN - 1 - i] ^= UInt8((seq >> UInt64(8 * i)) & 0xFF)
        var msg = "known answer"
        var n = msg.byte_length()
        var want = List[UInt8](length=HEADER_LEN + n + 1 + 16, fill=0)
        var wp = Int(want.unsafe_ptr())
        want[0] = UInt8(CT_APPLICATION_DATA)
        want[1] = 0x03
        want[2] = 0x03
        want[3] = UInt8(((n + 17) >> 8) & 0xFF)
        want[4] = UInt8((n + 17) & 0xFF)
        var plain = List[UInt8](length=n + 1, fill=0)
        for i in range(n):
            plain[i] = msg.as_bytes()[i]
        plain[n] = UInt8(CT_HANDSHAKE)
        var ctx = aead_new(s.aead, Int(key.unsafe_ptr()), s.key_len)
        assert_true(ctx != 0)
        assert_equal(
            aead_seal(ctx, wp + HEADER_LEN, n + 17, Int(nonce.unsafe_ptr()), IV_LEN, Int(plain.unsafe_ptr()), n + 1, wp, HEADER_LEN),
            n + 17,
        )
        aead_free(ctx)
        var k = RecordKeys()
        assert_true(k.set(s, Int(sec.unsafe_ptr())))
        k.seq = seq
        var buf = ByteBuf(64)
        assert_true(k.seal(buf, CT_HANDSHAKE, Int(msg.unsafe_ptr()), n))
        assert_equal(buf.readable(), len(want))
        var got = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=buf.read_ptr())
        var same = True
        for i in range(len(want)):
            if got[unsafe_offset=i] != want[i]:
                same = False
        assert_true(same)
        _ = buf^
        _ = msg^
        _ = sec^
        _ = key^
        _ = iv^
        _ = nonce^
        _ = plain^
        _ = want^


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
