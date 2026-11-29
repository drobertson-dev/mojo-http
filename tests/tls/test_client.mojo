# The TLS 1.3 client session (mojo_http/tls/client.mojo) on its own: its
# ClientHello, read back by this server's parser (the profile offered, SNI
# for names only, fresh randomness each time); then a server's first
# record, as the client takes it or refuses it. The ServerHellos are built
# here, each varying one thing. The full handshake, certificates and
# records run against real servers in tests/client (this server, Python's
# ssl, OpenSSL).

from std.memory import unsafe_memcpy
from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.http.buffer import ByteBuf
from mojo_http.tls.client import (
    ERR_TLS_CLIENT,
    tls_client_free,
    tls_client_new,
    tls_code,
    tls_open,
    tls_out,
    tls_out_len,
    tls_received,
    tls_room,
    tls_room_len,
    tls_why,
)
from mojo_http.tls.crypto import x25519_public
from mojo_http.tls.messages import (
    OFFER_AES_128_GCM,
    OFFER_CHACHA20,
    OFFER_GROUP_X25519,
    OFFER_SIG_ECDSA_P256,
    OFFER_SIG_RSA_PSS_SHA256,
    OFFER_SIG_RSA_PSS_SHA384,
    ClientHello,
    parse_client_hello,
)


def _sent(t: Int) -> List[UInt8]:
    var out = List[UInt8](length=tls_out_len(t), fill=0)
    unsafe_memcpy(
        dest=out.unsafe_ptr(), src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=tls_out(t)), count=len(out)
    )
    return out^


def _text(b: List[UInt8], at: Int, n: Int) -> String:
    return String(StringSlice(unsafe_from_utf8=Span(b)[at : at + n]))


def test_client_hello() raises:
    var t = tls_client_new(0, "example.test", List[UInt8]())
    assert_equal(tls_code(t), 0)
    var rec = _sent(t)
    tls_client_free(t)
    assert_equal(Int(rec[0]), 22)  # handshake
    assert_equal(len(rec), 5 + (Int(rec[3]) << 8 | Int(rec[4])))
    var msg = List[UInt8](Span(rec)[5:])
    var ch = ClientHello.empty()
    assert_equal(parse_client_hello(Int(msg.unsafe_ptr()), len(msg), ch), 0)
    assert_true(ch.tls13)
    assert_equal(ch.suites, OFFER_AES_128_GCM | OFFER_CHACHA20)
    assert_equal(ch.groups, OFFER_GROUP_X25519)
    assert_equal(ch.sigs, OFFER_SIG_ECDSA_P256 | OFFER_SIG_RSA_PSS_SHA256 | OFFER_SIG_RSA_PSS_SHA384)
    assert_true(ch.x25519_share_off > 0 and ch.hybrid_share_off == 0 and ch.p256_share_off == 0)
    assert_equal(ch.session_id_len, 32)
    assert_false(ch.psk_modes or ch.early_data or ch.psk_identities_len > 0)
    assert_equal(_text(msg, ch.alpn_off, ch.alpn_len), "\x08http/1.1")
    assert_equal(_text(msg, ch.sni_off, ch.sni_len), "example.test")


def test_hello_by_address() raises:
    var ip = List[UInt8]()
    for b in [127, 0, 0, 1]:
        ip.append(UInt8(b))
    var t = tls_client_new(0, "127.0.0.1", ip^)
    var rec = _sent(t)
    tls_client_free(t)
    var msg = List[UInt8](Span(rec)[5:])
    var ch = ClientHello.empty()
    assert_equal(parse_client_hello(Int(msg.unsafe_ptr()), len(msg), ch), 0)
    _ = msg^  # alive until parsed (its address was passed)
    assert_equal(ch.sni_len, 0)  # no SNI for an address (RFC 6066 3)


def test_hellos_are_fresh() raises:
    var a = tls_client_new(0, "example.test", List[UInt8]())
    var b = tls_client_new(0, "example.test", List[UInt8]())
    var ra = _sent(a)
    var rb = _sent(b)
    tls_client_free(a)
    tls_client_free(b)
    assert_equal(len(ra), len(rb))
    var same = 0
    for i in range(len(ra)):
        same += Int(ra[i] == rb[i])
    assert_true(same < len(ra) - 64)  # random, session id and key share differ


# ------------------------------------------------------------ the server's turn


def _feed(t: Int, b: List[UInt8]) raises -> Int:
    """`b` arriving from the server; the session's code after."""
    var room = tls_room(t)
    assert_true(len(b) <= tls_room_len(t))
    unsafe_memcpy(
        dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=room), src=b.unsafe_ptr(), count=len(b)
    )
    var dest = List[UInt8]()
    var filled = 0
    var code = tls_received(t, len(b), dest, filled)
    assert_equal(filled, 0)
    return code


def _u16(mut b: List[UInt8], v: Int):
    b.append(UInt8(v >> 8))
    b.append(UInt8(v & 0xFF))


def _server_hello(
    t: Int,
    random: UInt8 = 0x42,
    echo: Bool = True,
    cipher: Int = 0x1301,
    version: Int = 0x0304,
    group: Int = 0x001D,
    zero_share: Bool = False,
    extra: Bool = False,
    after: Bool = False,
) -> List[UInt8]:
    """A ServerHello record answering session `t`'s ClientHello."""
    var hello = _sent(t)
    var body = List[UInt8]()
    _u16(body, 0x0303)
    for _ in range(32):
        body.append(random)
    if random == 0xCF:  # the HelloRetryRequest marker
        var hrr = "\xcf\x21\xad\x74\xe5\x9a\x61\x11\xbe\x1d\x8c\x02\x1e\x65\xb8\x91\xc2\xa2\x11\x16\x7a\xbb\x8c\x5e\x07\x9e\x09\xe2\xc8\xa8\x33\x9c".as_bytes()
        for i in range(32):
            body[2 + i] = hrr[i]
    body.append(32)
    for i in range(32):
        body.append(hello[44 + i] if echo else UInt8(0))  # the ClientHello's session id
    _u16(body, cipher)
    body.append(0)
    var exts = List[UInt8]()
    if version != 0:
        for b in [0x00, 0x2B, 0x00, 0x02]:
            exts.append(UInt8(b))
        _u16(exts, version)
    for b in [0x00, 0x33, 0x00, 0x24]:
        exts.append(UInt8(b))
    _u16(exts, group)
    _u16(exts, 32)
    var priv = List[UInt8](length=32, fill=7)
    var share = List[UInt8](length=32, fill=0)
    if not zero_share:
        x25519_public(Int(share.unsafe_ptr()), Int(priv.unsafe_ptr()))
    _ = priv^  # alive until the key is read
    exts.extend(share^)
    if extra:
        for b in [0x00, 0x29, 0x00, 0x02, 0x00, 0x00]:  # pre_shared_key, never offered
            exts.append(UInt8(b))
    _u16(body, len(exts))
    body.extend(exts^)
    var msg = List[UInt8]()
    msg.append(2)
    msg.append(0)
    _u16(msg, len(body))
    msg.extend(body^)
    if after:
        for b in [8, 0, 0, 2, 0, 0]:  # EncryptedExtensions in the same record
            msg.append(UInt8(b))
    var rec = List[UInt8]()
    for b in [22, 3, 3]:
        rec.append(UInt8(b))
    _u16(rec, len(msg))
    rec.extend(msg^)
    return rec^


def _new() -> Int:
    return tls_client_new(0, "example.test", List[UInt8]())


def _refusal(t: Int, b: List[UInt8]) raises -> String:
    var code = _feed(t, b)
    var why = String(code, ": ", tls_why(t))
    tls_client_free(t)
    return why^


def test_server_hello_taken() raises:
    var t = _new()
    var sh = _server_hello(t)
    # In two pieces: nothing happens until the record is whole.
    assert_equal(_feed(t, List[UInt8](Span(sh)[:20])), 0)
    assert_equal(_feed(t, List[UInt8](Span(sh)[20:])), 0)
    assert_false(tls_open(t))
    # The handshake keys are in use: an unprotected record is refused now.
    var plain: List[UInt8] = [22, 3, 3, 0, 6, 8, 0, 0, 2, 0, 0]
    assert_equal(_feed(t, plain), ERR_TLS_CLIENT)
    assert_equal(tls_why(t), "an unprotected TLS record after the ServerHello")
    tls_client_free(t)
    # Dummy ChangeCipherSpecs are dropped, however many, before the
    # ServerHello, after it, and inside a fragmented handshake message
    # (RFC 8446 5). A record's legacy version is ignored (5.1).
    var u = _new()
    var ccs: List[UInt8] = [20, 3, 3, 0, 1, 1]
    assert_equal(_feed(u, ccs), 0)
    var sh2 = _server_hello(u)
    sh2[1] = 3
    sh2[2] = 1
    var head = List[UInt8](Span(sh2)[:5])
    var first = head.copy()
    first[4] = 20
    first.extend(Span(sh2)[5:25])
    var rest = head.copy()
    var k = len(sh2) - 25
    rest[3] = UInt8(k >> 8)
    rest[4] = UInt8(k & 0xFF)
    rest.extend(Span(sh2)[25:])
    first[3] = 0
    assert_equal(_feed(u, first), 0)
    assert_equal(_feed(u, ccs), 0)  # between the two pieces
    assert_equal(_feed(u, ccs), 0)
    assert_equal(_feed(u, rest), 0)
    assert_equal(_feed(u, ccs), 0)
    assert_equal(_feed(u, ccs), 0)
    assert_equal(_feed(u, ccs), 0)
    var bad_ccs: List[UInt8] = [20, 3, 3, 0, 1, 2]
    assert_equal(_feed(u, bad_ccs), ERR_TLS_CLIENT)
    tls_client_free(u)


def test_server_hello_refused() raises:
    var cases = List[Tuple[String, String]]()
    var t = _new()
    cases.append((_refusal(t, _server_hello(t, random=0xCF)), "HelloRetryRequest"))
    t = _new()
    cases.append((_refusal(t, _server_hello(t, version=0)), "doesn't speak TLS 1.3"))
    t = _new()
    cases.append((_refusal(t, _server_hello(t, version=0x0303)), "doesn't speak TLS 1.3"))
    t = _new()
    cases.append((_refusal(t, _server_hello(t, echo=False)), "session id"))
    t = _new()
    cases.append((_refusal(t, _server_hello(t, cipher=0x1302)), "cipher suite"))
    t = _new()
    cases.append((_refusal(t, _server_hello(t, extra=True)), "extension this client didn't offer"))
    t = _new()
    cases.append((_refusal(t, _server_hello(t, group=0x0017)), "key exchange"))
    t = _new()
    cases.append((_refusal(t, _server_hello(t, zero_share=True)), "unusable"))
    t = _new()
    cases.append((_refusal(t, _server_hello(t, after=True)), "key change in the middle"))
    t = _new()
    var alert: List[UInt8] = [21, 3, 3, 0, 2, 2, 40]
    cases.append((_refusal(t, alert), "refused the TLS handshake (alert 40)"))
    t = _new()
    cases.append((_refusal(t, List[UInt8]("HTTP/1.1 400 Bad Request\r\n\r\n".as_bytes())), "isn't TLS"))
    t = _new()
    var ccs2: List[UInt8] = [20, 3, 3, 0, 2, 1, 1]
    cases.append((_refusal(t, ccs2), "unexpected ChangeCipherSpec"))
    t = _new()
    var big: List[UInt8] = [22, 3, 3, 0x40, 0x01]
    cases.append((_refusal(t, big), "over the size limit"))
    t = _new()
    var app: List[UInt8] = [23, 3, 3, 0, 1, 0]
    cases.append((_refusal(t, app), "before the ServerHello"))
    for c in cases:
        assert_true(c[0].startswith(String(ERR_TLS_CLIENT, ": ")) and c[1] in c[0], String(c[0], " / ", c[1]))


def test_server_hello_corrupted() raises:
    """Every byte of a ServerHello changed in turn, and every truncation:
    taken or refused, never more (ASAN checks the reads)."""
    var t = _new()
    var good = _server_hello(t)
    tls_client_free(t)
    for i in range(len(good)):
        for x in [0x01, 0x80, 0xFF]:
            var u = _new()
            var bad = _server_hello(u)
            bad[i] ^= UInt8(x)
            var code = _feed(u, bad)
            assert_true(code == 0 or code == ERR_TLS_CLIENT)
            tls_client_free(u)
    for n in range(len(good)):
        var u = _new()
        var sh = _server_hello(u)
        sh[3] = UInt8((n - 5) >> 8) if n >= 5 else sh[3]
        sh[4] = UInt8((n - 5) & 0xFF) if n >= 5 else sh[4]
        var code = _feed(u, List[UInt8](Span(sh)[:n]))
        assert_true(code == 0 or code == ERR_TLS_CLIENT)
        tls_client_free(u)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
