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


def opens_as(mut r: RecordKeys, mut record: ByteBuf, want: StringSpan) -> Bool:
    """Whether `r` opens the one record in `record` to `want`."""
    var ct = 0
    var n = r.open(record.read_ptr(), record.readable() - HEADER_LEN, ct)
    if n != want.byte_length() or ct != CT_APPLICATION_DATA:
        return False
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=record.read_ptr() + HEADER_LEN)
    var w = want.unsafe_ptr()
    for i in range(n):
        if p[unsafe_offset=i] != w[unsafe_offset=i]:
            return False
    return True


def test_parked_keys_open_what_follows() raises:
    # A waiting session's read keys have their context freed (`park`) and make
    # it again at the next record. Wherever in the stream that happens, and
    # however often, each record opens as it would have: the sequence number
    # and the IV are the keys' own, not the context's. And the keys count as
    # set throughout, which is what keeps a record that arrives meanwhile from
    # being taken as plaintext.
    for id in [TLS_AES_128_GCM_SHA256, TLS_AES_256_GCM_SHA384, TLS_CHACHA20_POLY1305_SHA256]:
        var w = keys_for(id)
        var r = keys_for(id)
        assert_true(r.active())
        for i in range(40):
            if i in [0, 1, 2, 5, 6, 7, 8, 16, 17, 31, 32, 33, 39]:
                r.park(True)
                assert_true(r.active(), "parked keys are still set")
            if i == 6:
                r.park(True)  # twice over is once
            var msg = String("record ", i, " of the stream")
            var buf = ByteBuf(128)
            assert_true(w.seal(buf, CT_APPLICATION_DATA, Int(msg.unsafe_ptr()), msg.byte_length()))
            assert_true(opens_as(r, buf, msg), String("suite ", id, " record ", i))
            _ = buf^
            _ = msg^
        assert_equal(Int(r.seq), 40)
        # What parking must not do: accept a record again, or one out of turn.
        var msg = "the forty-first"
        var first = ByteBuf(128)
        var second = ByteBuf(128)
        assert_true(w.seal(first, CT_APPLICATION_DATA, Int(msg.unsafe_ptr()), msg.byte_length()))
        assert_true(w.seal(second, CT_APPLICATION_DATA, Int(msg.unsafe_ptr()), msg.byte_length()))
        var keep = ByteBuf(128)
        keep.append(first.read_ptr(), first.readable())
        r.park(True)
        var ct = 0
        assert_equal(r.open(second.read_ptr(), second.readable() - HEADER_LEN, ct), -1)  # out of turn
        assert_true(opens_as(r, first, msg))
        r.park(True)
        assert_equal(r.open(keep.read_ptr(), keep.readable() - HEADER_LEN, ct), -1)  # a replay
        _ = first^
        _ = second^
        _ = keep^
        _ = msg^


def test_parked_keys_seal_what_follows() raises:
    # The write keys of a waiting session are parked too. Every record sealed
    # afterwards, by each of the three ways of sealing in turn, opens for a
    # peer that never parked; and for AES-GCM the sealing context is the
    # one the stream began with (AWS-LC's keeps its nonces in order: one made
    # mid-stream would refuse later records), so sealing never fails here.
    # Parked often, and parked now and then with runs of records between: a
    # sealing context made again at record 3 seals records 3 and 4 and refuses
    # record 6, so it is the runs that show one.
    for which in [TLS_AES_128_GCM_SHA256, TLS_AES_256_GCM_SHA384, TLS_CHACHA20_POLY1305_SHA256, -TLS_AES_128_GCM_SHA256, -TLS_AES_256_GCM_SHA384, -TLS_CHACHA20_POLY1305_SHA256]:
        var often = which > 0
        var id = which if often else -which
        var w = keys_for(id)
        var r = keys_for(id)
        for i in range(60):
            if (often and (i % 4 == 0 or i in [1, 2, 3, 9, 10, 11])) or (not often and i in [3, 13, 27, 41]):
                w.park(False)
                assert_true(w.active())
            var msg = String("sealed record ", i)
            var n = msg.byte_length()
            var buf = ByteBuf(128)
            if i % 3 == 0:
                assert_true(w.seal(buf, CT_APPLICATION_DATA, Int(msg.unsafe_ptr()), n), String("seal, suite ", id, " record ", i))
            elif i % 3 == 1:
                buf.reserve(sealed_len(n))
                assert_true(w.seal_to(buf.write_ptr(), CT_APPLICATION_DATA, Int(msg.unsafe_ptr()), n), String("seal_to, suite ", id, " record ", i))
                buf.commit(sealed_len(n))
            else:
                var cut = n // 2
                var pieces = List[Int]()
                pieces.append(Int(msg.unsafe_ptr()))
                pieces.append(cut)
                pieces.append(Int(msg.unsafe_ptr()) + cut)
                pieces.append(n - cut)
                buf.reserve(sealed_len(n))
                assert_true(
                    w.seal_gather(buf.write_ptr(), CT_APPLICATION_DATA, Int(pieces.unsafe_ptr()), 2, n),
                    String("seal_gather, suite ", id, " record ", i),
                )
                buf.commit(sealed_len(n))
                _ = pieces^
            assert_true(opens_as(r, buf, msg), String("suite ", id, " record ", i))
            _ = buf^
            _ = msg^
        assert_equal(Int(w.seq), 60)
        assert_equal(Int(r.seq), 60)


def test_the_first_record_under_a_key_may_be_sealed_from_pieces() raises:
    # AWS-LC's TLS 1.3 AES-GCM context takes the first nonce it seals for
    # sequence number 0. `seal_gather` seals with a context of its own, so a
    # stream whose first record came from pieces (a file's answer on a session
    # that sent no ticket, or the first record after a KeyUpdate) left the
    # AEAD context to start at a later record, and it then refused the third
    # record it was given. The first record under a key goes through the AEAD
    # context whichever way it is sealed.
    for id in [TLS_AES_128_GCM_SHA256, TLS_AES_256_GCM_SHA384, TLS_CHACHA20_POLY1305_SHA256]:
        for first_gathered in [1, 2, 5]:
            var w = keys_for(id)
            var r = keys_for(id)
            for i in range(24):
                var msg = String("record ", i, " in its turn")
                var n = msg.byte_length()
                var buf = ByteBuf(128)
                if i < first_gathered or i % 5 == 4:
                    var cut = n // 3
                    var pieces = List[Int]()
                    pieces.append(Int(msg.unsafe_ptr()))
                    pieces.append(cut)
                    pieces.append(Int(msg.unsafe_ptr()) + cut)
                    pieces.append(0)
                    pieces.append(Int(msg.unsafe_ptr()) + cut)
                    pieces.append(n - cut)
                    buf.reserve(sealed_len(n))
                    assert_true(
                        w.seal_gather(buf.write_ptr(), CT_APPLICATION_DATA, Int(pieces.unsafe_ptr()), 3, n),
                        String("seal_gather, suite ", id, " record ", i),
                    )
                    buf.commit(sealed_len(n))
                    _ = pieces^
                elif i % 2 == 0:
                    assert_true(w.seal(buf, CT_APPLICATION_DATA, Int(msg.unsafe_ptr()), n), String("seal, suite ", id, " record ", i, " after ", first_gathered, " from pieces"))
                else:
                    buf.reserve(sealed_len(n))
                    assert_true(w.seal_to(buf.write_ptr(), CT_APPLICATION_DATA, Int(msg.unsafe_ptr()), n), String("seal_to, suite ", id, " record ", i, " after ", first_gathered, " from pieces"))
                    buf.commit(sealed_len(n))
                assert_true(opens_as(r, buf, msg), String("suite ", id, " record ", i))
                _ = buf^
                _ = msg^
            assert_equal(Int(w.seq), 24)


def test_keys_not_set_stay_unset_through_park() raises:
    # Before a traffic secret there are no keys: parking changes nothing, and
    # neither sealing nor opening does anything but refuse. After new keys
    # (a KeyUpdate) on parked ones, the stream goes on from sequence number 0.
    var none = RecordKeys()
    assert_true(not none.active())
    none.park(True)
    none.park(False)
    assert_true(not none.active())
    var msg = "nothing to seal with"
    var buf = ByteBuf(128)
    assert_true(not none.seal(buf, CT_APPLICATION_DATA, Int(msg.unsafe_ptr()), msg.byte_length()))
    var out = List[UInt8](length=sealed_len(msg.byte_length()), fill=0)
    assert_true(not none.seal_to(Int(out.unsafe_ptr()), CT_APPLICATION_DATA, Int(msg.unsafe_ptr()), msg.byte_length()))
    var pieces = List[Int]()
    pieces.append(Int(msg.unsafe_ptr()))
    pieces.append(msg.byte_length())
    assert_true(not none.seal_gather(Int(out.unsafe_ptr()), CT_APPLICATION_DATA, Int(pieces.unsafe_ptr()), 1, msg.byte_length()))
    var junk = List[UInt8](length=64, fill=0x17)
    var ct = 0
    assert_equal(none.open(Int(junk.unsafe_ptr()), 64 - HEADER_LEN, ct), -1)
    _ = buf^
    _ = out^
    _ = pieces^
    _ = junk^

    for id in [TLS_AES_128_GCM_SHA256, TLS_CHACHA20_POLY1305_SHA256]:
        var w = keys_for(id)
        var r = keys_for(id)
        var one = ByteBuf(128)
        assert_true(w.seal(one, CT_APPLICATION_DATA, Int(msg.unsafe_ptr()), msg.byte_length()))
        assert_true(opens_as(r, one, msg))
        r.park(True)
        w.park(False)
        var next = List[UInt8]()
        for i in range(48):
            next.append(UInt8(200 - i))
        assert_true(w.set(suite(id), Int(next.unsafe_ptr())))
        assert_true(r.set(suite(id), Int(next.unsafe_ptr())))
        assert_equal(Int(w.seq), 0)
        for i in range(8):
            if i == 3:
                r.park(True)
                w.park(False)
            var two = ByteBuf(128)
            assert_true(w.seal(two, CT_APPLICATION_DATA, Int(msg.unsafe_ptr()), msg.byte_length()))
            assert_true(opens_as(r, two, msg), String("after new keys, suite ", id, " record ", i))
            _ = two^
        _ = one^
        _ = next^
    _ = msg^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
