# ClientHello parsing, negotiation and ServerHello building
# (mojo_http/tls/messages.mojo). The two real ClientHellos in tests/tls/data
# were captured from OpenSSL 3.6.4 and AWS-LC's bssl; the expected fields
# come from an independent Python decoder. Hand-built hellos cover each rule;
# the truncation and corruption loops check that hostile bytes only ever
# produce an alert (under ASAN in the sanitizer lane).

from std.testing import assert_equal, assert_true, assert_false, TestSuite

from mojo_http.http.buffer import ByteBuf
from mojo_http.tls.messages import (
    build_hello_retry_request,
    ALERT_DECODE_ERROR,
    ALERT_HANDSHAKE_FAILURE,
    ALERT_ILLEGAL_PARAMETER,
    ALERT_MISSING_EXTENSION,
    ALERT_NO_APPLICATION_PROTOCOL,
    ALERT_PROTOCOL_VERSION,
    NEED_HELLO_RETRY,
    OFFER_AES_128_GCM,
    OFFER_AES_256_GCM,
    OFFER_CHACHA20,
    OFFER_GROUP_SECP256R1,
    OFFER_GROUP_X25519,
    OFFER_GROUP_X25519MLKEM768,
    OFFER_SIG_ECDSA_P256,
    OFFER_SIG_RSA_PSS_SHA256,
    SIG_ECDSA_SECP256R1_SHA256,
    ClientHello,
    Negotiated,
    build_server_hello,
    negotiate,
    parse_client_hello,
)

comptime HTTP11 = "\x08http/1.1"
comptime H2_THEN_HTTP11 = "\x02h2\x08http/1.1"


# ------------------------------------------------------------ helpers

def unhex(s: StringSpan) -> List[UInt8]:
    var out = List[UInt8]()
    var b = s.as_bytes()
    var i = 0
    while i + 1 < len(b):
        out.append(UInt8(_nibble(b[i]) * 16 + _nibble(b[i + 1])))
        i += 2
    return out^


def _nibble(c: UInt8) -> Int:
    var v = Int(c)
    return v - ord("a") + 10 if v >= ord("a") else v - ord("0")


def hex_at(b: List[UInt8], off: Int, n: Int) -> String:
    var digits = "0123456789abcdef"
    var out = String()
    for i in range(n):
        out += digits[byte = Int(b[off + i]) // 16]
        out += digits[byte = Int(b[off + i]) % 16]
    return out^


def text_at(b: List[UInt8], off: Int, n: Int) -> String:
    var out = String()
    for i in range(n):
        out += chr(Int(b[off + i]))
    return out^


def bytes_in(b: ByteBuf) -> List[UInt8]:
    """A copy of a buffer's readable bytes, made while `b` is certainly
    alive (it's borrowed for the call): reading through `read_ptr()` after
    the buffer's last use would read freed memory (runtime finding R3)."""
    var out = List[UInt8]()
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b.read_ptr())
    for i in range(b.readable()):
        out.append(p[unsafe_offset=i])
    return out^


def load(name: StringSpan) raises -> List[UInt8]:
    with open(String("tests/tls/data/", name), "r") as f:
        return unhex(f.read().strip())


def parse(msg: List[UInt8], mut ch: ClientHello) -> Int:
    return parse_client_hello(Int(msg.unsafe_ptr()), len(msg), ch)


def parse_code(msg: List[UInt8]) -> Int:
    var ch = ClientHello.empty()
    return parse(msg, ch)


def negotiate_code(msg: List[UInt8], preference: StringSpan, mut chosen: Negotiated) -> Int:
    var ch = ClientHello.empty()
    var code = parse(msg, ch)
    if code != 0:
        return 1000 + code
    return negotiate(Int(msg.unsafe_ptr()), ch, SIG_ECDSA_SECP256R1_SHA256, preference, chosen)


def put16(mut b: List[UInt8], v: Int):
    b.append(UInt8((v >> 8) & 0xFF))
    b.append(UInt8(v & 0xFF))


def ext(mut exts: List[UInt8], kind: Int, data: List[UInt8]):
    put16(exts, kind)
    put16(exts, len(data))
    for x in data:
        exts.append(x)


def vec16(items: List[Int]) -> List[UInt8]:
    var out = List[UInt8]()
    put16(out, 2 * len(items))
    for v in items:
        put16(out, v)
    return out^


def bytes_of(s: StringSpan) -> List[UInt8]:
    var out = List[UInt8]()
    for c in s.as_bytes():
        out.append(c)
    return out^


def versions_13() -> List[UInt8]:
    var d = List[UInt8]()
    d.append(2)
    put16(d, 0x0304)
    return d^


def x25519_share(key_len: Int = 32) -> List[UInt8]:
    var d = List[UInt8]()
    put16(d, 4 + key_len)
    put16(d, 0x001D)
    put16(d, key_len)
    for i in range(key_len):
        d.append(UInt8(i))
    return d^


def alpn(protocols: StringSpan) -> List[UInt8]:
    var d = List[UInt8]()
    put16(d, protocols.byte_length())
    for c in protocols.as_bytes():
        d.append(c)
    return d^


def standard_exts() -> List[UInt8]:
    """supported_versions, supported_groups, signature_algorithms, key_share
    and ALPN http/1.1: the minimum a TLS 1.3 client sends, plus ALPN."""
    var e = List[UInt8]()
    ext(e, 43, versions_13())
    var groups = List[Int]()
    groups.append(0x001D)
    ext(e, 10, vec16(groups))
    var sigs = List[Int]()
    sigs.append(0x0403)
    ext(e, 13, vec16(sigs))
    ext(e, 51, x25519_share())
    ext(e, 16, alpn(HTTP11))
    return e^


def hello(suites: List[Int], exts: List[UInt8], compression: List[UInt8] = [UInt8(0)]) -> List[UInt8]:
    var body = List[UInt8]()
    put16(body, 0x0303)
    for i in range(32):
        body.append(UInt8(0x10 + i))  # random
    body.append(0)  # legacy_session_id: empty
    var s = vec16(suites)
    for x in s:
        body.append(x)
    body.append(UInt8(len(compression)))
    for x in compression:
        body.append(x)
    put16(body, len(exts))
    for x in exts:
        body.append(x)
    var msg = List[UInt8]()
    msg.append(1)
    msg.append(UInt8((len(body) >> 16) & 0xFF))
    put16(msg, len(body) & 0xFFFF)
    for x in body:
        msg.append(x)
    return msg^


def aes128() -> List[Int]:
    var s = List[Int]()
    s.append(0x1301)
    return s^


# ------------------------------------------------------------ real clients

def test_openssl_client_hello() raises:
    var msg = load("clienthello_openssl.hex")
    assert_equal(len(msg), 1483)
    var ch = ClientHello.empty()
    assert_equal(parse(msg, ch), 0)
    assert_true(ch.tls13)
    assert_equal(ch.session_id_len, 32)
    assert_equal(ch.suites, OFFER_AES_128_GCM | OFFER_AES_256_GCM | OFFER_CHACHA20)
    assert_equal(ch.groups, OFFER_GROUP_X25519 | OFFER_GROUP_SECP256R1 | OFFER_GROUP_X25519MLKEM768)
    assert_equal(ch.sigs, OFFER_SIG_ECDSA_P256 | OFFER_SIG_RSA_PSS_SHA256)
    assert_equal(
        hex_at(msg, ch.x25519_share_off, 32),
        "3ce554ea3f595ca777174393c45ac53769c728f03c3c87f730a447dc660cf04c",
    )
    assert_equal(text_at(msg, ch.sni_off, ch.sni_len), "example.test")
    assert_equal(text_at(msg, ch.alpn_off, ch.alpn_len), H2_THEN_HTTP11)
    var chosen = Negotiated(0, 0, 0, 0, 0, 0, 0)
    assert_equal(negotiate(Int(msg.unsafe_ptr()), ch, SIG_ECDSA_SECP256R1_SHA256, HTTP11, chosen), 0)
    assert_equal(chosen.suite, 0x1301)
    assert_equal(chosen.group, 0x11EC)  # post-quantum hybrid, offered first
    assert_equal(chosen.share_len, 1216)
    assert_true(chosen.share_off == ch.hybrid_share_off and ch.hybrid_share_off != 0)
    assert_equal(text_at(msg, chosen.alpn_off, chosen.alpn_len), "http/1.1")
    assert_equal(negotiate(Int(msg.unsafe_ptr()), ch, SIG_ECDSA_SECP256R1_SHA256, H2_THEN_HTTP11, chosen), 0)
    assert_equal(text_at(msg, chosen.alpn_off, chosen.alpn_len), "h2")


def test_bssl_client_hello() raises:
    var msg = load("clienthello_bssl.hex")
    assert_equal(len(msg), 1506)
    var ch = ClientHello.empty()
    assert_equal(parse(msg, ch), 0)
    assert_true(ch.tls13)
    assert_equal(ch.suites, OFFER_AES_128_GCM | OFFER_AES_256_GCM | OFFER_CHACHA20)
    assert_equal(ch.sigs, OFFER_SIG_ECDSA_P256 | OFFER_SIG_RSA_PSS_SHA256)
    assert_equal(
        hex_at(msg, ch.x25519_share_off, 32),
        "bbcbf094e8398f14e8b902c2b60669afe6fa88e31dc4b6dd99a5649390dbb261",
    )
    assert_equal(text_at(msg, ch.sni_off, ch.sni_len), "example.test")


# ------------------------------------------------------------ hostile bytes

def test_every_truncation_is_an_alert() raises:
    # Cut the message at every length, with its declared length rewritten
    # to match, so the parser runs into each inner length instead of
    # stopping at the header.
    var full = load("clienthello_openssl.hex")
    for n in range(len(full)):
        var cut = List[UInt8]()
        for i in range(n):
            cut.append(full[i])
        if n >= 4:
            cut[1] = UInt8(((n - 4) >> 16) & 0xFF)
            cut[2] = UInt8(((n - 4) >> 8) & 0xFF)
            cut[3] = UInt8((n - 4) & 0xFF)
        assert_true(parse_code(cut) != 0, String("accepted a truncation to ", n, " bytes"))


def test_corrupted_bytes_never_crash() raises:
    # Overwrite each byte with 0xff: lengths become huge, types unknown.
    # The result may be an alert or (in random/key bytes) a valid hello.
    var full = load("clienthello_bssl.hex")
    var accepted = 0
    for i in range(len(full)):
        var m = full.copy()
        m[i] = 0xFF
        if parse_code(m) == 0:
            accepted += 1
    assert_true(accepted > 0 and accepted < len(full))


# ------------------------------------------------------------ rules

def test_minimal_hello_and_negotiation() raises:
    var msg = hello(aes128(), standard_exts())
    var chosen = Negotiated(0, 0, 0, 0, 0, 0, 0)
    assert_equal(negotiate_code(msg, HTTP11, chosen), 0)
    assert_equal(chosen.suite, 0x1301)
    assert_equal(chosen.sig_scheme, 0x0403)


def test_tls12_only_client_rejected() raises:
    var e = List[UInt8]()
    var groups = List[Int]()
    groups.append(0x001D)
    ext(e, 10, vec16(groups))
    var sigs = List[Int]()
    sigs.append(0x0403)
    ext(e, 13, vec16(sigs))
    ext(e, 51, x25519_share())
    assert_equal(parse_code(hello(aes128(), e)), ALERT_PROTOCOL_VERSION)


def test_compression_must_be_null() raises:
    var comp = List[UInt8]()
    comp.append(1)
    comp.append(0)
    assert_equal(parse_code(hello(aes128(), standard_exts(), comp)), ALERT_ILLEGAL_PARAMETER)


def test_duplicate_extension_rejected() raises:
    var e = standard_exts()
    ext(e, 43, versions_13())
    assert_equal(parse_code(hello(aes128(), e)), ALERT_ILLEGAL_PARAMETER)


def test_bad_x25519_share_rejected() raises:
    var e = List[UInt8]()
    ext(e, 43, versions_13())
    var groups = List[Int]()
    groups.append(0x001D)
    ext(e, 10, vec16(groups))
    var sigs = List[Int]()
    sigs.append(0x0403)
    ext(e, 13, vec16(sigs))
    ext(e, 51, x25519_share(31))
    assert_equal(parse_code(hello(aes128(), e)), ALERT_ILLEGAL_PARAMETER)


def test_bad_hybrid_share_rejected() raises:
    var e = List[UInt8]()
    ext(e, 43, versions_13())
    var groups = List[Int]()
    groups.append(0x11EC)
    ext(e, 10, vec16(groups))
    var sigs = List[Int]()
    sigs.append(0x0403)
    ext(e, 13, vec16(sigs))
    var share = List[UInt8]()  # one byte short of 1184 + 32
    put16(share, 4 + 1215)
    put16(share, 0x11EC)
    put16(share, 1215)
    for _ in range(1215):
        share.append(7)
    ext(e, 51, share)
    assert_equal(parse_code(hello(aes128(), e)), ALERT_ILLEGAL_PARAMETER)


def test_pre_shared_key_must_be_last() raises:
    var e = List[UInt8]()
    var psk = List[UInt8]()
    psk.append(0)
    ext(e, 41, psk)
    for x in standard_exts():
        e.append(x)
    assert_equal(parse_code(hello(aes128(), e)), ALERT_ILLEGAL_PARAMETER)


def test_grease_is_ignored() raises:
    # RFC 8701 values in suites, groups and extensions must be ignored.
    var suites = List[Int]()
    suites.append(0x0A0A)
    suites.append(0x1301)
    var e = List[UInt8]()
    var junk = List[UInt8]()
    junk.append(0)
    ext(e, 0x1A1A, junk)
    for x in standard_exts():
        e.append(x)
    var msg = hello(suites, e)
    var chosen = Negotiated(0, 0, 0, 0, 0, 0, 0)
    assert_equal(negotiate_code(msg, HTTP11, chosen), 0)
    assert_equal(chosen.suite, 0x1301)


def test_hello_retry_needed_without_x25519_share() raises:
    var e = List[UInt8]()
    ext(e, 43, versions_13())
    var groups = List[Int]()
    groups.append(0x0017)
    groups.append(0x001D)
    ext(e, 10, vec16(groups))
    var sigs = List[Int]()
    sigs.append(0x0403)
    ext(e, 13, vec16(sigs))
    var share = List[UInt8]()  # a P-256 share only
    put16(share, 4 + 65)
    put16(share, 0x0017)
    put16(share, 65)
    for _ in range(65):
        share.append(4)
    ext(e, 51, share)
    var chosen = Negotiated(0, 0, 0, 0, 0, 0, 0)
    assert_equal(negotiate_code(hello(aes128(), e), HTTP11, chosen), NEED_HELLO_RETRY)


def test_alpn_without_common_protocol() raises:
    var e = List[UInt8]()
    for x in standard_exts():
        e.append(x)
    var msg = hello(aes128(), e)
    var chosen = Negotiated(0, 0, 0, 0, 0, 0, 0)
    assert_equal(negotiate_code(msg, "\x02h3", chosen), ALERT_NO_APPLICATION_PROTOCOL)


def test_no_common_suite_or_signature() raises:
    var ccm = List[Int]()
    ccm.append(0x1304)  # TLS_AES_128_CCM_SHA256: not supported
    var chosen = Negotiated(0, 0, 0, 0, 0, 0, 0)
    assert_equal(negotiate_code(hello(ccm, standard_exts()), HTTP11, chosen), ALERT_HANDSHAKE_FAILURE)
    var e = List[UInt8]()
    ext(e, 43, versions_13())
    var groups = List[Int]()
    groups.append(0x001D)
    ext(e, 10, vec16(groups))
    var sigs = List[Int]()
    sigs.append(0x0804)  # RSA-PSS only; the certificate is ECDSA
    ext(e, 13, vec16(sigs))
    ext(e, 51, x25519_share())
    assert_equal(negotiate_code(hello(aes128(), e), HTTP11, chosen), ALERT_HANDSHAKE_FAILURE)


def test_missing_signature_algorithms() raises:
    var e = List[UInt8]()
    ext(e, 43, versions_13())
    var groups = List[Int]()
    groups.append(0x001D)
    ext(e, 10, vec16(groups))
    ext(e, 51, x25519_share())
    assert_equal(parse_code(hello(aes128(), e)), ALERT_MISSING_EXTENSION)


# ------------------------------------------------------------ ServerHello

def test_server_hello_bytes() raises:
    var random = List[UInt8]()
    var sid = List[UInt8]()
    var key = List[UInt8]()
    for i in range(32):
        random.append(UInt8(i))
        sid.append(0xAA)
        key.append(UInt8(0x40 + i))
    var out = ByteBuf(256)
    build_server_hello(
        out, Int(random.unsafe_ptr()), Int(sid.unsafe_ptr()), 32, 0x1301, 0x001D, Int(key.unsafe_ptr()), 32
    )
    var got = bytes_in(out)
    # RFC 8446 4.1.3: type 2, length 118; legacy_version 0303; random;
    # session id echo (32 bytes); suite 1301; compression 00; extensions
    # (46 bytes): key_share X25519 + 32-byte key, supported_versions 0304.
    var want = (
        String("02000076")
        + "0303"
        + "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
        + "20"
        + "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        + "1301"
        + "00"
        + "002e"
        + "00330024001d0020"
        + "404142434445464748494a4b4c4d4e4f505152535455565758595a5b5c5d5e5f"
        + "002b00020304"
    )
    assert_equal(hex_at(got, 0, len(got)), want)
    _ = random^
    _ = sid^
    _ = key^


def test_hello_retry_request_bytes() raises:
    var sid = List[UInt8](length=32, fill=0x5A)
    var out = ByteBuf(128)
    build_hello_retry_request(out, Int(sid.unsafe_ptr()), 32, 0x1301, 0x001D)
    var want = (
        String("02000054")
        + "0303"
        + "cf21ad74e59a6111be1d8c021e65b891c2a211167abb8c5e079e09e2c8a8339c"  # SHA-256("HelloRetryRequest")
        + "20"
        + "5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a"
        + "1301"
        + "00"
        + "000c"
        + "00330002001d"  # key_share: selected_group X25519
        + "002b00020304"  # supported_versions: TLS 1.3
    )
    var got = bytes_in(out)
    assert_equal(hex_at(got, 0, len(got)), want)
    _ = sid^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
