# The rest of the server's first flight (mojo_http/tls/messages.mojo) and
# the key, certificate and signature bindings (mojo_http/tls/crypto.mojo).
# The test certificates in tests/tls/data were made with the pixi
# environment's openssl (self-signed, example.test; test use only), and
# their DER encodings saved by `openssl x509 -outform DER`.

from std.ffi import c_int, c_uint, external_call
from std.testing import assert_equal, assert_true, assert_false, TestSuite
from std.time import monotonic

from mojo_http.http.buffer import ByteBuf
from mojo_http.tls.crypto import (
    KEY_EC,
    KEY_RSA,
    MAX_SIGNATURE,
    PrivateKey,
    PublicKey,
    certificate_chain_der,
    sha256,
)
from mojo_http.tls.messages import (
    SIG_ECDSA_SECP256R1_SHA256,
    SIG_RSA_PSS_RSAE_SHA256,
    build_certificate,
    build_certificate_verify,
    build_encrypted_extensions,
    build_finished,
    certificate_verify_input,
)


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


def hex(b: List[UInt8]) -> String:
    var digits = "0123456789abcdef"
    var out = String()
    for x in b:
        out += digits[byte = Int(x) // 16]
        out += digits[byte = Int(x) % 16]
    return out^


def bytes_in(b: ByteBuf) -> List[UInt8]:
    """A copy of a buffer's bytes while `b` is borrowed (runtime R3)."""
    var out = List[UInt8]()
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b.read_ptr())
    for i in range(b.readable()):
        out.append(p[unsafe_offset=i])
    return out^


def read_text(name: StringSpan) raises -> String:
    with open(String("tests/tls/data/", name), "r") as f:
        return f.read()


def test_load_keys() raises:
    var ec = PrivateKey(read_text("test_ecdsa_key.pem"))
    assert_equal(ec.kind(), KEY_EC)
    assert_equal(ec.bits(), 256)
    var rsa = PrivateKey(read_text("test_rsa_key.pem"))
    assert_equal(rsa.kind(), KEY_RSA)
    assert_equal(rsa.bits(), 2048)
    var failed = False
    try:
        _ = PrivateKey("not a key")
    except:
        failed = True
    assert_true(failed)


def test_encrypted_key_is_refused_without_asking() raises:
    """With no passphrase given, the library asks for one, on the terminal
    or by reading standard input, and waits for as long as that stays
    open: a test run with an empty input never saw it, and one whose input
    was a pipe sat at `Enter PEM pass phrase:` (found 2026-11-22). Here
    standard input is a pipe nobody writes to while the key is loaded: a
    loader that asks waits on it until the alarm interrupts the read (the
    library takes that for no passphrase, and refuses the key then): so
    the refusal has to come at once. (This is the process's first
    encrypted key: once the library's read of standard input has met its
    end, it does not read again.)"""
    var pem = read_text("test_ecdsa_key_encrypted.pem")
    var ends = List[c_int](length=2, fill=0)
    assert_equal(Int(external_call["pipe", c_int](Int(ends.unsafe_ptr()))), 0)
    var saved = external_call["dup", c_int](c_int(0))
    _ = external_call["dup2", c_int](ends[0], c_int(0))
    _ = external_call["alarm", c_uint](c_uint(5))
    var began = monotonic()
    var failed = False
    var why = String()
    try:
        _ = PrivateKey(pem)
    except e:
        failed = True
        why = String(e)
    var took = monotonic() - began
    _ = external_call["alarm", c_uint](c_uint(0))
    _ = external_call["dup2", c_int](saved, c_int(0))
    _ = external_call["close", c_int](saved)
    _ = external_call["close", c_int](ends[0])
    _ = external_call["close", c_int](ends[1])
    assert_true(failed)
    assert_true(took < 1_000_000_000, String("the key loader waited ", took // 1_000_000, " ms: it asked for a passphrase"))
    assert_true(why.find("encrypted") != -1, why)


def test_certificate_der_matches_openssl() raises:
    for kind in ["ecdsa", "rsa"]:
        var chain = certificate_chain_der(read_text(String("test_", kind, "_cert.pem")))
        assert_equal(len(chain), 1)
        assert_equal(hex(chain[0]), read_text(String("test_", kind, "_cert_der.hex")).strip())


def test_certificate_message() raises:
    var chain = certificate_chain_der(read_text("test_ecdsa_cert.pem"))
    var der = chain[0].copy()
    var buf = ByteBuf(1024)
    build_certificate(buf, chain)
    var got = bytes_in(buf)
    var n = len(der)
    # type 0b; length; empty context; list length; cert length; DER; no extensions
    var head = List[UInt8]()
    for v in [0x0B, (1 + 3 + 3 + n + 2) >> 16, ((1 + 3 + 3 + n + 2) >> 8) & 0xFF, (1 + 3 + 3 + n + 2) & 0xFF, 0x00,
              (3 + n + 2) >> 16, ((3 + n + 2) >> 8) & 0xFF, (3 + n + 2) & 0xFF, n >> 16, (n >> 8) & 0xFF, n & 0xFF]:
        head.append(UInt8(v))
    assert_equal(hex(got), hex(head) + hex(der) + "0000")


def sign_and_verify(key_file: StringSpan, cert_file: StringSpan, rsa_pss: Bool) raises -> String:
    """Sign a CertificateVerify input and check it with the certificate's
    public key, then check that a changed input fails. "ok" or a reason."""
    var key = PrivateKey(read_text(key_file))
    var cert = PublicKey(read_text(cert_file))
    var transcript = List[UInt8]()
    for i in range(32):
        transcript.append(UInt8(i * 7))
    var content = List[UInt8](length=146, fill=0)
    var n = certificate_verify_input(Int(content.unsafe_ptr()), Int(transcript.unsafe_ptr()), 32)
    var sig = List[UInt8](length=MAX_SIGNATURE, fill=0)
    var sig_len = key.sign(sha256(), rsa_pss, Int(content.unsafe_ptr()), n, Int(sig.unsafe_ptr()), len(sig))
    if sig_len <= 0:
        return "signing failed"
    if not cert.verify(sha256(), rsa_pss, Int(content.unsafe_ptr()), n, Int(sig.unsafe_ptr()), sig_len):
        return "valid signature rejected"
    content[70] ^= 1
    if cert.verify(sha256(), rsa_pss, Int(content.unsafe_ptr()), n, Int(sig.unsafe_ptr()), sig_len):
        return "changed input accepted"
    _ = transcript^
    _ = content^
    _ = sig^
    return "ok"


def test_certificate_verify_signatures() raises:
    assert_equal(sign_and_verify("test_ecdsa_key.pem", "test_ecdsa_cert.pem", False), "ok")
    assert_equal(sign_and_verify("test_rsa_key.pem", "test_rsa_cert.pem", True), "ok")


def test_certificate_verify_input() raises:
    var transcript = List[UInt8](length=32, fill=0xAB)
    var content = List[UInt8](length=146, fill=0)
    var n = certificate_verify_input(Int(content.unsafe_ptr()), Int(transcript.unsafe_ptr()), 32)
    assert_equal(n, 64 + 33 + 1 + 32)
    var want = String()
    for _ in range(64):
        want += "20"
    want += hex(List[UInt8](String("TLS 1.3, server CertificateVerify").as_bytes())) + "00"
    for _ in range(32):
        want += "ab"
    var got = List[UInt8]()
    for i in range(n):
        got.append(content[i])
    assert_equal(hex(got), want)
    _ = transcript^


def test_flight_message_bytes() raises:
    var buf = ByteBuf(256)
    var alpn = "http/1.1"
    build_encrypted_extensions(buf, Int(alpn.unsafe_ptr()), alpn.byte_length())
    assert_equal(hex(bytes_in(buf)), "08000011000f0010000b000908687474702f312e31")
    _ = alpn^
    var none = ByteBuf(16)
    build_encrypted_extensions(none, 0, 0)
    assert_equal(hex(bytes_in(none)), "080000020000")
    var sig = List[UInt8](length=3, fill=0x55)
    var cv = ByteBuf(64)
    build_certificate_verify(cv, SIG_ECDSA_SECP256R1_SHA256, Int(sig.unsafe_ptr()), 3)
    assert_equal(hex(bytes_in(cv)), "0f00000704030003555555")
    _ = sig^
    var vd = List[UInt8](length=32, fill=0x11)
    var fin = ByteBuf(64)
    build_finished(fin, Int(vd.unsafe_ptr()), 32)
    var want = String("14000020")
    for _ in range(32):
        want += "11"
    assert_equal(hex(bytes_in(fin)), want)
    _ = vd^
    _ = SIG_RSA_PSS_RSAE_SHA256


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
