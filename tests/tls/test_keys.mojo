# The TLS 1.3 key schedule (mojo_http/tls/keys.mojo) against RFC 8448's
# "Simple 1-RTT Handshake" (section 3): every secret, key, IV and Finished
# value of that trace, from its ECDHE shared secret and transcript hashes.
# The RFC values were read from the RFC and checked with an independent
# Python implementation of RFC 8446 7.1 (hmac/hashlib), which also caught
# three transcription errors. That implementation also gave the SHA-384 and
# KeyUpdate values, which the trace doesn't cover.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.tls.crypto import HashState, sha256, sha384
from mojo_http.tls.keys import (
    IV_LEN,
    MAX_HASH,
    KeySchedule,
    TLS_AES_128_GCM_SHA256,
    TLS_AES_256_GCM_SHA384,
    finished_key,
    finished_mac,
    next_traffic_secret,
    suite,
    traffic_key_iv,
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


def buf(n: Int = MAX_HASH) -> List[UInt8]:
    return List[UInt8](length=n, fill=0)


def schedule_secret(ks: KeySchedule) -> String:
    var out = String()
    for i in range(ks.s.hash_len):
        var v = Int(ks.secret[i])
        out += "0123456789abcdef"[byte = v // 16]
        out += "0123456789abcdef"[byte = v % 16]
    return out^


# RFC 8448 section 3
comptime SHARED = "8bd4054fb55b9d63fdfbacf9f04b9f0d35e6d63f537563efd46272900f89492d"
comptime HELLO_HASH = "860c06edc07858ee8e78f0e7428c58edd6b43f2ca3e6e95f02ed063cf0e1cad8"
comptime SERVER_FINISHED_HASH = "9608102a0f1ccc6db6250b7b7e417b1a000eaada3daae4777a7686c9ff83df13"
comptime CLIENT_FINISHED_HASH = "209145a96ee8e2a122ff810047cc952684658d6049e86429426db87c54ad143d"


def derive_hex(ks: KeySchedule, label: StringSpan, transcript: StringSpan) -> String:
    var h = unhex(transcript)
    var out = buf()
    var ok = ks.derive(addr(out), label, addr(h))
    _ = h^
    return hex(out, ks.s.hash_len) if ok else String("DERIVE-FAILED")


def key_iv_hex(traffic_secret: StringSpan, suite_id: Int) -> String:
    var s = suite(suite_id)
    var t = unhex(traffic_secret)
    var key = buf(s.key_len)
    var iv = buf(IV_LEN)
    var ok = traffic_key_iv(s, addr(t), addr(key), addr(iv))
    _ = t^
    return (hex(key, s.key_len) + " " + hex(iv, IV_LEN)) if ok else String("EXPAND-FAILED")


def test_rfc8448_handshake_secrets() raises:
    var ks = KeySchedule(suite(TLS_AES_128_GCM_SHA256))
    assert_equal(schedule_secret(ks), "33ad0a1c607ec03b09e6cd9893680ce210adf300aa1f2660e1b22e10f170f92a")
    var shared = unhex(SHARED)
    assert_true(ks.to_handshake(addr(shared), len(shared)))
    _ = shared^
    assert_equal(schedule_secret(ks), "1dc826e93606aa6fdc0aadc12f741b01046aa6b99f691ed221a9f0ca043fbeac")
    assert_equal(
        derive_hex(ks, "c hs traffic", HELLO_HASH),
        "b3eddb126e067f35a780b3abf45e2d8f3b1a950738f52e9600746a0e27a55a21",
    )
    assert_equal(
        derive_hex(ks, "s hs traffic", HELLO_HASH),
        "b67b7d690cc16c4e75e54213cb2d37b4e9c912bcded9105d42befd59d391ad38",
    )
    assert_true(ks.to_master())
    assert_equal(schedule_secret(ks), "18df06843d13a08bf2a449844c5f8a478001bc4d4c627984d5a41da8d0402919")
    assert_equal(
        derive_hex(ks, "c ap traffic", SERVER_FINISHED_HASH),
        "9e40646ce79a7f9dc05af8889bce6552875afa0b06df0087f792ebb7c17504a5",
    )
    assert_equal(
        derive_hex(ks, "s ap traffic", SERVER_FINISHED_HASH),
        "a11af9f05531f856ad47116b45a950328204b4f44bfb6b3a4b4f1f3fcb631643",
    )
    assert_equal(
        derive_hex(ks, "exp master", SERVER_FINISHED_HASH),
        "fe22f881176eda18eb8f44529e6792c50c9a3f89452f68d8ae311b4309d3cf50",
    )
    assert_equal(
        derive_hex(ks, "res master", CLIENT_FINISHED_HASH),
        "7df235f2031d2a051287d02b0241b0bfdaf86cc856231f2d5aba46c434ec196c",
    )


def test_rfc8448_record_keys() raises:
    var id = TLS_AES_128_GCM_SHA256
    # server and client handshake traffic, then application traffic
    assert_equal(
        key_iv_hex("b67b7d690cc16c4e75e54213cb2d37b4e9c912bcded9105d42befd59d391ad38", id),
        "3fce516009c21727d0f2e4e86ee403bc 5d313eb2671276ee13000b30",
    )
    assert_equal(
        key_iv_hex("b3eddb126e067f35a780b3abf45e2d8f3b1a950738f52e9600746a0e27a55a21", id),
        "dbfaa693d1762c5b666af5d950258d01 5bd3c71b836e0b76bb73265f",
    )
    assert_equal(
        key_iv_hex("a11af9f05531f856ad47116b45a950328204b4f44bfb6b3a4b4f1f3fcb631643", id),
        "9f02283b6c9c07efc26bb9f2ac92e356 cf782b88dd83549aadf1e984",
    )
    assert_equal(
        key_iv_hex("9e40646ce79a7f9dc05af8889bce6552875afa0b06df0087f792ebb7c17504a5", id),
        "17422dda596ed5d9acd890e3c63f5051 5b78923dee08579033e523d9",
    )


def test_rfc8448_finished() raises:
    var s = suite(TLS_AES_128_GCM_SHA256)
    var server_hs = unhex("b67b7d690cc16c4e75e54213cb2d37b4e9c912bcded9105d42befd59d391ad38")
    var client_hs = unhex("b3eddb126e067f35a780b3abf45e2d8f3b1a950738f52e9600746a0e27a55a21")
    var sk = buf()
    var ck = buf()
    assert_true(finished_key(s, addr(server_hs), addr(sk)))
    assert_true(finished_key(s, addr(client_hs), addr(ck)))
    assert_equal(hex(sk, 32), "008d3b66f816ea559f96b537e885c31fc068bf492c652f01f288a1d8cdc19fc8")
    assert_equal(hex(ck, 32), "b80ad01015fb2f0bd65ff7d4da5d6bf83f84821d1f87fdc7d3c75b5a7b42d9c4")
    # The client's Finished covers the transcript through the server's.
    var h = unhex(SERVER_FINISHED_HASH)
    var mac = buf()
    assert_true(finished_mac(s, addr(ck), addr(h), addr(mac)))
    assert_equal(hex(mac, 32), "a8ec436d677634ae525ac1fcebe11a039ec17694fac6e98527b642f2edd5ce61")
    # Keep every buffer read through an address alive past the calls
    # (runtime finding R3: a local ends at its last typed use).
    _ = server_hs^
    _ = client_hs^
    _ = ck^
    _ = h^


def test_key_update() raises:
    var s = suite(TLS_AES_128_GCM_SHA256)
    var sap = unhex("a11af9f05531f856ad47116b45a950328204b4f44bfb6b3a4b4f1f3fcb631643")
    var next = buf()
    assert_true(next_traffic_secret(s, addr(sap), addr(next)))
    assert_equal(hex(next, 32), "51921b8aa3001976eb401d0a4319a8516416a6c56001a357e5d162031e84f916")
    _ = sap^


def test_sha384_suite_schedule() raises:
    var ks = KeySchedule(suite(TLS_AES_256_GCM_SHA384))
    assert_equal(
        schedule_secret(ks),
        "7ee8206f5570023e6dc7519eb1073bc4e791ad37b5c382aa10ba18e2357e716971f9362f2c2fe2a76bfd78dfec4ea9b5",
    )
    var shared = unhex(SHARED)
    assert_true(ks.to_handshake(addr(shared), len(shared)))
    _ = shared^
    assert_equal(
        schedule_secret(ks),
        "984e65f4ea6ac0dece14762ac3752b71867a045c60d3fe7808b31949d2ce27d3142e6da6d92a68437f77c26509ce0b2b",
    )
    var shs = derive_hex(
        ks,
        "s hs traffic",
        "e94a18164a89580fac0e9c07e7eaabda3051821c924560cf2b529f09bf032dbfad69d346f3e3a7af21ff2632c89eaf62",
    )
    assert_equal(
        shs,
        "8db6e82eda69e9902f773e7268e81bb2224da2f0557f085398243a3bac32416e30ff991bc45ad0c92ce2d39ddd5319e5",
    )
    assert_equal(
        key_iv_hex(shs, TLS_AES_256_GCM_SHA384),
        "2b5ca3a0ae904254048eaa8034829441dc269bd4830a32737a550fb7602ac9b5 8aeddc2f7adf2e22590a8b51",
    )
    assert_true(ks.to_master())
    assert_equal(
        schedule_secret(ks),
        "2915f95014de3957dad1c2764430fa490ffbe027a09be69e4da30a27969b40081308dbd17cb65a35332215cfc8cf4a2f",
    )


def test_transcript_snapshots() raises:
    # A running hash reports its value mid-stream and keeps going.
    var h = HashState(sha256())
    var out = buf()
    assert_equal(h.current(addr(out)), 32)
    assert_equal(hex(out, 32), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    var abc = "abc"
    assert_true(h.update(Int(abc.unsafe_ptr()), 1))
    assert_equal(h.current(addr(out)), 32)
    assert_equal(hex(out, 32), "ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb")
    assert_true(h.update(Int(abc.unsafe_ptr()) + 1, 2))
    assert_equal(h.current(addr(out)), 32)
    assert_equal(hex(out, 32), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    var h384 = HashState(sha384())
    assert_true(h384.update(Int(abc.unsafe_ptr()), 3))
    assert_equal(h384.current(addr(out)), 48)
    assert_equal(
        hex(out, 48),
        "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7",
    )
    _ = abc^


def test_unsupported_suite() raises:
    assert_equal(suite(0x1304).id, 0)  # TLS_AES_128_CCM_SHA256: not offered


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
