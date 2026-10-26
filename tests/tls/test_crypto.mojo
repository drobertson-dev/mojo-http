# Known-answer tests for the AWS-LC bindings (mojo_http/tls/crypto.mojo),
# using the published test vectors: the GCM specification's test cases 2
# and 4 (McGrew and Viega), RFC 8439 2.8.2 (ChaCha20-Poly1305), RFC 7748
# 5.2 and 6.1 (X25519), RFC 5869 test case 1 (HKDF-SHA256; the SHA-384
# values were computed with Python's hmac module for the same inputs).

from std.testing import assert_equal, assert_true, assert_false, TestSuite

from mojo_http.tls.crypto import (
    AEAD_TAG_LEN,
    Aead,
    X25519_LEN,
    aead_aes_128_gcm,
    aead_chacha20_poly1305,
    ct_equal,
    hkdf_expand,
    hkdf_extract,
    random_bytes,
    sha256,
    sha384,
    x25519,
    x25519_public,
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
    if v >= ord("a"):
        return v - ord("a") + 10
    if v >= ord("A"):
        return v - ord("A") + 10
    return v - ord("0")


def hex(b: List[UInt8], n: Int) -> String:
    var digits = "0123456789abcdef"
    var out = String()
    for i in range(n):
        out += digits[byte = Int(b[i]) // 16]
        out += digits[byte = Int(b[i]) % 16]
    return out^


def addr(b: List[UInt8]) -> Int:
    return Int(b.unsafe_ptr())


def bytes_of(s: StringSpan) -> List[UInt8]:
    var out = List[UInt8]()
    for c in s.as_bytes():
        out.append(c)
    return out^


def seal_hex(alg: Int, key: StringSpan, nonce: StringSpan, plain: List[UInt8], ad: StringSpan) raises -> String:
    var k = unhex(key)
    var iv = unhex(nonce)
    var a = unhex(ad)
    var aead = Aead(alg, addr(k), len(k))
    var out = List[UInt8](length=len(plain) + AEAD_TAG_LEN, fill=0)
    var n = aead.seal(addr(out), len(out), addr(iv), len(iv), addr(plain), len(plain), addr(a), len(a))
    var result = hex(out, n) if n >= 0 else String("SEAL-FAILED")
    _ = k^
    _ = iv^
    _ = a^
    return result^


def open_hex(alg: Int, key: StringSpan, nonce: StringSpan, sealed: StringSpan, ad: StringSpan) raises -> String:
    """The plaintext as hex, or OPEN-FAILED."""
    var k = unhex(key)
    var iv = unhex(nonce)
    var c = unhex(sealed)
    var a = unhex(ad)
    var aead = Aead(alg, addr(k), len(k))
    var out = List[UInt8](length=len(c), fill=0)
    var n = aead.open(addr(out), len(out), addr(iv), len(iv), addr(c), len(c), addr(a), len(a))
    var result = hex(out, n) if n >= 0 else String("OPEN-FAILED")
    _ = k^
    _ = iv^
    _ = c^
    _ = a^
    return result^


comptime GCM4_KEY = "feffe9928665731c6d6a8f9467308308"
comptime GCM4_IV = "cafebabefacedbaddecaf888"
comptime GCM4_AD = "feedfacedeadbeeffeedfacedeadbeefabaddad2"
comptime GCM4_PLAIN = "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a721c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39"
comptime GCM4_SEALED = "42831ec2217774244b7221b784d0d49ce3aa212f2c02a4e035c17e2329aca12e21d514b25466931c7d8f6a5aac84aa051ba30b396a0aac973d58e0915bc94fbc3221a5db94fae95ae7121a47"


def test_aes_128_gcm_known_answers() raises:
    # Test case 2: all-zero key, IV and one block of plaintext.
    var zero_block = List[UInt8](length=16, fill=0)
    assert_equal(
        seal_hex(aead_aes_128_gcm(), "00000000000000000000000000000000", "000000000000000000000000", zero_block, ""),
        "0388dace60b6a392f328c2b971b2fe78ab6e47d42cec13bdf53a67b21257bddf",
    )
    # Test case 4: with additional data.
    assert_equal(seal_hex(aead_aes_128_gcm(), GCM4_KEY, GCM4_IV, unhex(GCM4_PLAIN), GCM4_AD), GCM4_SEALED)
    assert_equal(open_hex(aead_aes_128_gcm(), GCM4_KEY, GCM4_IV, GCM4_SEALED, GCM4_AD), GCM4_PLAIN)


def test_aead_rejects_tampering() raises:
    var bad_tag = String(GCM4_SEALED[byte = 0 : GCM4_SEALED.byte_length() - 1]) + "6"  # last digit 7 -> 6
    assert_equal(open_hex(aead_aes_128_gcm(), GCM4_KEY, GCM4_IV, bad_tag, GCM4_AD), "OPEN-FAILED")
    assert_equal(open_hex(aead_aes_128_gcm(), GCM4_KEY, GCM4_IV, GCM4_SEALED, "feedface"), "OPEN-FAILED")


comptime CHACHA_KEY = "808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f"
comptime CHACHA_NONCE = "070000004041424344454647"
comptime CHACHA_AD = "50515253c0c1c2c3c4c5c6c7"
comptime CHACHA_PLAIN = "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it."
comptime CHACHA_SEALED = "d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d63dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b3692ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc3ff4def08e4b7a9de576d26586cec64b61161ae10b594f09e26a7e902ecbd0600691"


def test_chacha20_poly1305_rfc8439() raises:
    var plain = bytes_of(CHACHA_PLAIN)
    assert_equal(seal_hex(aead_chacha20_poly1305(), CHACHA_KEY, CHACHA_NONCE, plain, CHACHA_AD), CHACHA_SEALED)
    assert_equal(
        open_hex(aead_chacha20_poly1305(), CHACHA_KEY, CHACHA_NONCE, CHACHA_SEALED, CHACHA_AD),
        hex(plain, len(plain)),
    )


def x25519_hex(scalar: StringSpan, peer: StringSpan) -> String:
    var k = unhex(scalar)
    var u = unhex(peer)
    var out = List[UInt8](length=X25519_LEN, fill=0)
    var ok = x25519(addr(out), addr(k), addr(u))
    var result = hex(out, X25519_LEN) if ok else String("REJECTED")
    _ = k^
    _ = u^
    return result^


def public_hex(scalar: StringSpan) -> String:
    var k = unhex(scalar)
    var out = List[UInt8](length=X25519_LEN, fill=0)
    x25519_public(addr(out), addr(k))
    var result = hex(out, X25519_LEN)
    _ = k^
    return result^


comptime ALICE = "77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a"
comptime ALICE_PUB = "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a"
comptime BOB = "5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb"
comptime BOB_PUB = "de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f"
comptime SHARED = "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742"


def test_x25519_rfc7748() raises:
    assert_equal(
        x25519_hex(
            "a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4",
            "e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c",
        ),
        "c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552",
    )
    assert_equal(public_hex(ALICE), ALICE_PUB)
    assert_equal(public_hex(BOB), BOB_PUB)
    assert_equal(x25519_hex(ALICE, BOB_PUB), SHARED)
    assert_equal(x25519_hex(BOB, ALICE_PUB), SHARED)
    # A peer value of zero gives an all-zero secret, which must be refused.
    assert_equal(x25519_hex(ALICE, "0000000000000000000000000000000000000000000000000000000000000000"), "REJECTED")


def hkdf_hex(digest: Int, digest_len: Int, out_len: Int) -> String:
    """RFC 5869 test case 1 inputs; PRK and OKM as hex, space-separated."""
    var ikm = List[UInt8](length=22, fill=0x0B)
    var salt = List[UInt8]()
    for i in range(13):
        salt.append(UInt8(i))
    var info = List[UInt8]()
    for i in range(10):
        info.append(UInt8(0xF0 + i))
    var prk = List[UInt8](length=digest_len, fill=0)
    var n = hkdf_extract(addr(prk), digest, addr(ikm), len(ikm), addr(salt), len(salt))
    var okm = List[UInt8](length=out_len, fill=0)
    var ok = hkdf_expand(addr(okm), out_len, digest, addr(prk), n, addr(info), len(info))
    var result = hex(prk, n) + " " + (hex(okm, out_len) if ok else String("EXPAND-FAILED"))
    _ = ikm^
    _ = salt^
    _ = info^
    return result^


def test_hkdf_sha256_and_sha384() raises:
    assert_equal(
        hkdf_hex(sha256(), 32, 42),
        "077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5"
        + " 3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865",
    )
    assert_equal(
        hkdf_hex(sha384(), 48, 48),
        "704b39990779ce1dc548052c7dc39f303570dd13fb39f7acc564680bef80e8dec70ee9a7e1f3e293ef68eceb072a5ade"
        + " 9b5097a86038b805309076a44b3a9f38063e25b516dcbf369f394cfab43685f748b6457763e4f0204fc5d95d1da3e625",
    )


def test_random_and_constant_time_compare() raises:
    var a = List[UInt8](length=32, fill=0)
    var b = List[UInt8](length=32, fill=0)
    assert_true(random_bytes(addr(a), 32))
    assert_true(random_bytes(addr(b), 32))
    assert_false(ct_equal(addr(a), addr(b), 32))  # 2^-256 to collide
    assert_true(ct_equal(addr(a), addr(a), 32))
    assert_true(hex(a, 32) != hex(b, 32))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
