# QUIC packet protection (`mojo_http/quic/protection.mojo`) against RFC
# 9001's Appendix A: the Initial secrets and keys for the client's
# Destination Connection ID 0x8394c8f03e515708, the client's and the
# server's Initial packets byte for byte both ways, the Retry integrity
# tag, and the ChaCha20-Poly1305 short-header packet; and RFC 9000 A.3's
# packet number example.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.quic.packet import QUIC_V2
from mojo_http.quic.protection import (
    INITIAL_SECRET_LEN,
    TAG_LEN,
    PacketKeys,
    decode_packet_number,
    initial_secrets,
    next_secret,
    retry_tag,
)
from mojo_http.tls.keys import TLS_AES_128_GCM_SHA256, TLS_CHACHA20_POLY1305_SHA256

comptime DCID = "8394c8f03e515708"
comptime CLIENT_SECRET = "c00cf151ca5be075ed0ebfb5c80323c42d6b7db67881289af4008f1f6c357aea"
comptime SERVER_SECRET = "3c199828fd139efd216c155ad844cc81fb82fa8d7446fa7d78be803acdda951b"

comptime CLIENT_CRYPTO = (
    "060040f1010000ed0303ebf8fa56f12939b9584a3896472ec40bb863cfd3e868"
    "04fe3a47f06a2b69484c000004130113 02010000c000000010000e00000b6578"
    "616d706c652e636f6dff01000100000a00080006001d00170018001000070005"
    "04616c706e0005000501000000000033 00260024001d00209370b2c9caa47fba"
    "baf4559fedba753de171fa71f50f1ce15d43e994ec74d748002b000302030400"
    "0d0010000e0403050306030203080408050806002d00020101001c0002400100"
    "3900320408ffffffffffffffff05048000ffff07048000ffff08011001048000"
    "75300901100f088394c8f03e51570806048000ffff"
)
comptime CLIENT_HEADER = "c300000001088394c8f03e5157080000449e00000002"
comptime CLIENT_PACKET = (
    "c000000001088394c8f03e5157080000449e7b9aec34d1b1c98dd7689fb8ec11"
    "d242b123dc9bd8bab936b47d92ec356c0bab7df5976d27cd449f63300099f399"
    "1c260ec4c60d17b31f8429157bb35a1282a643a8d2262cad67500cadb8e7378c"
    "8eb7539ec4d4905fed1bee1fc8aafba17c750e2c7ace01e6005f80fcb7df6212"
    "30c83711b39343fa028cea7f7fb5ff89eac2308249a02252155e2347b63d58c5"
    "457afd84d05dfffdb20392844ae812154682e9cf012f9021a6f0be17ddd0c208"
    "4dce25ff9b06cde535d0f920a2db1bf362c23e596d11a4f5a6cf3948838a3aec"
    "4e15daf8500a6ef69ec4e3feb6b1d98e610ac8b7ec3faf6ad760b7bad1db4ba3"
    "485e8a94dc250ae3fdb41ed15fb6a8e5eba0fc3dd60bc8e30c5c4287e53805db"
    "059ae0648db2f64264ed5e39be2e20d82df566da8dd5998ccabdae053060ae6c"
    "7b4378e846d29f37ed7b4ea9ec5d82e7961b7f25a9323851f681d582363aa5f8"
    "9937f5a67258bf63ad6f1a0b1d96dbd4faddfcefc5266ba6611722395c906556"
    "be52afe3f565636ad1b17d508b73d8743eeb524be22b3dcbc2c7468d54119c74"
    "68449a13d8e3b95811a198f3491de3e7fe942b330407abf82a4ed7c1b311663a"
    "c69890f4157015853d91e923037c227a33cdd5ec281ca3f79c44546b9d90ca00"
    "f064c99e3dd97911d39fe9c5d0b23a229a234cb36186c4819e8b9c5927726632"
    "291d6a418211cc2962e20fe47feb3edf330f2c603a9d48c0fcb5699dbfe58964"
    "25c5bac4aee82e57a85aaf4e2513e4f05796b07ba2ee47d80506f8d2c25e50fd"
    "14de71e6c418559302f939b0e1abd576f279c4b2e0feb85c1f28ff18f58891ff"
    "ef132eef2fa09346aee33c28eb130ff28f5b766953334113211996d20011a198"
    "e3fc433f9f2541010ae17c1bf202580f6047472fb36857fe843b19f5984009dd"
    "c324044e847a4f4a0ab34f719595de37252d6235365e9b84392b061085349d73"
    "203a4a13e96f5432ec0fd4a1ee65accdd5e3904df54c1da510b0ff20dcc0c77f"
    "cb2c0e0eb605cb0504db87632cf3d8b4dae6e705769d1de354270123cb11450e"
    "fc60ac47683d7b8d0f811365565fd98c4c8eb936bcab8d069fc33bd801b03ade"
    "a2e1fbc5aa463d08ca19896d2bf59a071b851e6c239052172f296bfb5e724047"
    "90a2181014f3b94a4e97d117b438130368cc39dbb2d198065ae3986547926cd2"
    "162f40a29f0c3c8745c0f50fba3852e566d44575c29d39a03f0cda721984b6f4"
    "40591f355e12d439ff150aab7613499dbd49adabc8676eef023b15b65bfc5ca0"
    "6948109f23f350db82123535eb8a7433bdabcb909271a6ecbcb58b936a88cd4e"
    "8f2e6ff5800175f113253d8fa9ca8885c2f552e657dc603f252e1a8e308f76f0"
    "be79e2fb8f5d5fbbe2e30ecadd220723c8c0aea8078cdfcb3868263ff8f09400"
    "54da48781893a7e49ad5aff4af300cd804a6b6279ab3ff3afb64491c85194aab"
    "760d58a606654f9f4400e8b38591356fbf6425aca26dc85244259ff2b19c41b9"
    "f96f3ca9ec1dde434da7d2d392b905ddf3d1f9af93d1af5950bd493f5aa731b4"
    "056df31bd267b6b90a079831aaf579be0a39013137aac6d404f518cfd4684064"
    "7e78bfe706ca4cf5e9c5453e9f7cfd2b8b4c8d169a44e55c88d4a9a7f9474241"
    "e221af44860018ab0856972e194cd934"
)

comptime SERVER_PAYLOAD = (
    "02000000000600405a020000560303eefce7f7b37ba1d1632e96677825ddf739"
    "88cfc79825df566dc5430b9a045a1200130100002e00330024001d00209d3c94"
    "0d89690b84d08a60993c144eca684d1081287c834d5311bcf32bb9da1a002b00"
    "020304"
)
comptime SERVER_HEADER = "c1000000010008f067a5502a4262b50040750001"
comptime SERVER_PACKET = (
    "cf000000010008f067a5502a4262b5004075c0d95a482cd0991cd25b0aac406a"
    "5816b6394100f37a1c69797554780bb38cc5a99f5ede4cf73c3ec2493a1839b3"
    "dbcba3f6ea46c5b7684df3548e7ddeb9c3bf9c73cc3f3bded74b562bfb19fb84"
    "022f8ef4cdd93795d77d06edbb7aaf2f58891850abbdca3d20398c276456cbc4"
    "2158407dd074ee"
)


def unhex(text: StringSpan) -> List[UInt8]:
    """Bytes from hex, spaces ignored."""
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


def hex(b: List[UInt8], start: Int = 0, end: Int = -1) -> String:
    var stop = len(b) if end < 0 else end
    var s = String()
    comptime DIGITS = "0123456789abcdef"
    for i in range(start, stop):
        s += DIGITS[byte = Int(b[i]) >> 4]
        s += DIGITS[byte = Int(b[i]) & 15]
    return s^


def addr(b: List[UInt8]) -> Int:
    """By reference: `b` lives while its address is used (runtime finding R3)."""
    return Int(b.unsafe_ptr())


def secrets() -> List[UInt8]:
    """Client then server Initial secret."""
    var dcid = unhex(DCID)
    var out = List[UInt8](length=2 * INITIAL_SECRET_LEN, fill=0)
    var ok = initial_secrets(addr(dcid), len(dcid), addr(out), addr(out) + INITIAL_SECRET_LEN)
    _ = dcid^
    if not ok:
        return List[UInt8]()
    return out^


def keys_for(cipher: Int, secret: List[UInt8]) raises -> PacketKeys:
    return PacketKeys(cipher, addr(secret))


def mask_of(keys: PacketKeys, sample_hex: StringSpan) -> String:
    var sample = unhex(sample_hex)
    var m = List[UInt8](length=5, fill=0)
    keys.mask(addr(sample), addr(m))
    _ = sample^
    return hex(m)


def iv_of(keys: PacketKeys) -> String:
    var b = List[UInt8]()
    for i in range(12):
        b.append(keys.iv[i])
    return hex(b)


def test_initial_secrets_and_keys() raises:
    var s = secrets()
    assert_equal(hex(s, 0, 32), CLIENT_SECRET)
    assert_equal(hex(s, 32, 64), SERVER_SECRET)
    var client = keys_for(TLS_AES_128_GCM_SHA256, unhex(CLIENT_SECRET))
    var server = keys_for(TLS_AES_128_GCM_SHA256, unhex(SERVER_SECRET))
    assert_equal(iv_of(client), "fa044b2f42a3fd3b46fb255c")
    assert_equal(iv_of(server), "0ac1493ca1905853b0bba03e")
    assert_equal(mask_of(client, "d1b1c98dd7689fb8ec11d242b123dc9b"), "437b9aec36")
    assert_equal(mask_of(server, "2cd0991cd25b0aac406a5816b6394100"), "2ec0d8356a")


def seal_packet(keys: PacketKeys, mut packet: List[UInt8], header_len: Int, pn_len: Int, pn: Int, payload_len: Int) -> Int:
    return keys.seal(addr(packet), header_len, pn_len, pn, payload_len)


def open_packet(keys: PacketKeys, mut packet: List[UInt8], pn_offset: Int, largest: Int, mut pn: Int, mut header_len: Int) -> Int:
    return keys.open(addr(packet), len(packet), pn_offset, largest, pn, header_len)


def test_client_initial() raises:
    """The client's Initial: 22 bytes of header (packet number 2 in four
    bytes), the CRYPTO frame padded to 1162 bytes, the tag: 1200 bytes."""
    var keys = keys_for(TLS_AES_128_GCM_SHA256, unhex(CLIENT_SECRET))
    var packet = unhex(CLIENT_HEADER)
    var frames = unhex(CLIENT_CRYPTO)
    for b in frames:
        packet.append(b)
    while len(packet) < 22 + 1162 + TAG_LEN:
        packet.append(0)
    var plain = packet.copy()
    assert_equal(seal_packet(keys, packet, 22, 4, 2, 1162), 1200)
    assert_equal(hex(packet), String(CLIENT_PACKET))
    var pn = -1
    var header_len = 0
    assert_equal(open_packet(keys, packet, 18, -1, pn, header_len), 1162)
    assert_equal(pn, 2)
    assert_equal(header_len, 22)
    assert_equal(hex(packet, 0, 22 + 1162), hex(plain, 0, 22 + 1162))


def test_server_initial() raises:
    """The server's: a two-byte packet number (1), an ACK and a CRYPTO
    frame, no padding."""
    var keys = keys_for(TLS_AES_128_GCM_SHA256, unhex(SERVER_SECRET))
    var packet = unhex(SERVER_HEADER)
    var payload = unhex(SERVER_PAYLOAD)
    assert_equal(len(payload), 99)
    for b in payload:
        packet.append(b)
    for _ in range(TAG_LEN):
        packet.append(0)
    assert_equal(seal_packet(keys, packet, 20, 2, 1, 99), 135)
    assert_equal(hex(packet), String(SERVER_PACKET))
    var pn = -1
    var header_len = 0
    assert_equal(open_packet(keys, packet, 18, -1, pn, header_len), 99)
    assert_equal(pn, 1)
    assert_equal(hex(packet, 20, 20 + 99), String(SERVER_PAYLOAD))


def test_tampered_packet_is_refused() raises:
    var keys = keys_for(TLS_AES_128_GCM_SHA256, unhex(SERVER_SECRET))
    var packet = unhex(SERVER_PACKET)
    packet[60] ^= 1
    var pn = -1
    var header_len = 0
    assert_equal(open_packet(keys, packet, 18, -1, pn, header_len), -1)
    var short = unhex("cf000000010008f067a5502a4262b5004075c0d95a482cd0")
    assert_equal(open_packet(keys, short, 18, -1, pn, header_len), -1)


def tag_of(odcid: List[UInt8], retry: List[UInt8]) -> String:
    var tag = List[UInt8](length=16, fill=0)
    if not retry_tag(addr(odcid), len(odcid), addr(retry), len(retry), addr(tag)):
        return "FAILED"
    return hex(tag)


def test_retry_integrity_tag() raises:
    var retry = unhex("ff000000010008f067a5502a4262b5746f6b656e")
    assert_equal(tag_of(unhex(DCID), retry), "04a265ba2eff4d829058fb3f0f2496ba")


comptime V2_CLIENT_SECRET = "14ec9d6eb9fd7af83bf5a668bc17a7e283766aade7ecd0891f70f9ff7f4bf47b"
comptime V2_SERVER_SECRET = "0263db1782731bf4588e7e4d93b7463907cb8cd8200b5da55a8bd488eafc37c1"
comptime V2_SERVER_HEADER = "d16b3343cf0008f067a5502a4262b50040750001"
comptime V2_SERVER_PAYLOAD = (
    "02000000000600405a020000560303eefce7f7b37ba1d1632e96677825ddf739"
    "88cfc79825df566dc5430b9a045a1200130100002e00330024001d00209d3c94"
    "0d89690b84d08a60993c144eca684d1081287c834d5311bcf32bb9da1a002b00"
    "020304"
)
comptime V2_SERVER_PACKET = (
    "dc6b3343cf0008f067a5502a4262b5004075d92faaf16f05d8a4398c47089698"
    "baeea26b91eb761d9b89237bbf87263017915358230035f7fd3945d88965cf17"
    "f9af6e16886c61bfc703106fbaf3cb4cfa52382dd16a393e42757507698075b2"
    "c984c707f0a0812d8cd5a6881eaf21ceda98f4bd23f6fe1a3e2c43edd9ce7ca8"
    "4bed8521e2e140"
)


def test_v2_initial_keys() raises:
    """RFC 9369's Appendix A."""
    var dcid = unhex(DCID)
    var out = List[UInt8](length=2 * INITIAL_SECRET_LEN, fill=0)
    assert_true(initial_secrets(addr(dcid), len(dcid), addr(out), addr(out) + INITIAL_SECRET_LEN, QUIC_V2))
    _ = dcid^
    assert_equal(hex(out, 0, 32), V2_CLIENT_SECRET)
    assert_equal(hex(out, 32, 64), V2_SERVER_SECRET)
    var c = unhex(V2_CLIENT_SECRET)
    var client = PacketKeys(TLS_AES_128_GCM_SHA256, addr(c), QUIC_V2)
    var v = unhex(V2_SERVER_SECRET)
    var server = PacketKeys(TLS_AES_128_GCM_SHA256, addr(v), QUIC_V2)
    assert_equal(iv_of(client), "91f73e2351d8fa91660e909f")
    assert_equal(iv_of(server), "dd13c276499c0249d3310652")
    assert_equal(mask_of(client, "ffe67b6abcdb4298b485dd04de806071"), "94a0c95e80")
    assert_equal(mask_of(server, "6f05d8a4398c47089698baeea26b91eb"), "4dd92e91ea")
    var packet = unhex(V2_SERVER_HEADER)
    var payload = unhex(V2_SERVER_PAYLOAD)
    for b in payload:
        packet.append(b)
    for _ in range(TAG_LEN):
        packet.append(0)
    assert_equal(seal_packet(server, packet, 20, 2, 1, len(payload)), len(packet))
    assert_equal(hex(packet), String(V2_SERVER_PACKET))
    _ = c^
    _ = v^


def test_v2_retry_integrity_tag() raises:
    var odcid = unhex(DCID)
    var retry = unhex("cf6b3343cf0008f067a5502a4262b5746f6b656e")
    var tag = List[UInt8](length=16, fill=0)
    assert_true(retry_tag(addr(odcid), len(odcid), addr(retry), len(retry), addr(tag), QUIC_V2))
    assert_equal(hex(tag), "c8646ce8bfe33952d955543665dcc7b6")
    _ = odcid^
    _ = retry^


def updated(secret: List[UInt8]) -> String:
    """By reference, so `secret` lives through the call (runtime finding R3)."""
    var ku = List[UInt8](length=32, fill=0)
    if not next_secret(TLS_CHACHA20_POLY1305_SHA256, addr(secret), addr(ku)):
        return "FAILED"
    return hex(ku)


def test_chacha20_short_header() raises:
    """The smallest packet: a PING in a short header with an empty
    connection ID, packet number 654360564 in three bytes."""
    var secret = unhex("9ac312a7f877468ebe69422748ad00a15443f18203a07d6060f688f30f21632b")
    var keys = keys_for(TLS_CHACHA20_POLY1305_SHA256, secret)
    assert_equal(iv_of(keys), "e0459b3474bdd0e44a41c144")
    assert_equal(mask_of(keys, "5e5cd55c41f69080575d7999c25a5bfb"), "aefefe7d03")
    assert_equal(updated(secret), "1223504755036d556342ee9361d253421a826c9ecdf3c7148684b36b714881f9")
    var packet = unhex("4200bff401")
    for _ in range(TAG_LEN):
        packet.append(0)
    assert_equal(seal_packet(keys, packet, 4, 3, 654360564, 1), 21)
    assert_equal(hex(packet), "4cfe4189655e5cd55c41f69080575d7999c25a5bfb")
    var pn = -1
    var header_len = 0
    assert_equal(open_packet(keys, packet, 1, 654360563, pn, header_len), 1)
    assert_equal(pn, 654360564)
    assert_equal(header_len, 4)
    assert_equal(Int(packet[4]), 1)


def test_key_update() raises:
    """The next key phase's keys (`updated`, RFC 9001 6): the AEAD key and
    IV from the next secret (A.5's "ku"), the header protection key kept;
    a packet sealed under them opens under them, not under the old ones,
    and its header comes off with either (`open_header`)."""
    var secret = unhex("9ac312a7f877468ebe69422748ad00a15443f18203a07d6060f688f30f21632b")
    var ku = unhex("1223504755036d556342ee9361d253421a826c9ecdf3c7148684b36b714881f9")
    var keys = keys_for(TLS_CHACHA20_POLY1305_SHA256, secret)
    var next = keys.updated(TLS_CHACHA20_POLY1305_SHA256, addr(ku))
    assert_equal(iv_of(next), iv_of(keys_for(TLS_CHACHA20_POLY1305_SHA256, ku)))
    assert_true(iv_of(next) != iv_of(keys))
    assert_equal(mask_of(next, "5e5cd55c41f69080575d7999c25a5bfb"), "aefefe7d03")
    var packet = unhex("4600bff4010203")  # key phase 1, a PING and PADDING
    for _ in range(TAG_LEN):
        packet.append(0)
    var sealed = len(packet)
    assert_equal(seal_packet(next, packet, 4, 3, 654360564, 3), sealed)
    var copy = packet.copy()
    var pn = -1
    var header_len = 0
    assert_true(keys.open_header(addr(copy), len(copy), 1, 654360563, pn, header_len))
    assert_equal(pn, 654360564)
    assert_equal((Int(copy[0]) >> 2) & 1, 1)  # the key phase, readable
    assert_equal(keys.open_payload(addr(copy), len(copy), header_len, pn), -1)  # the old keys refuse it
    assert_equal(open_packet(next, packet, 1, 654360563, pn, header_len), 3)
    assert_equal(Int(packet[4]), 1)
    _ = ku^
    _ = copy^


def test_packet_number_decoding() raises:
    # RFC 9000 A.3: 0x9b32 after 0xa82f30ea is 0xa82f9b32.
    assert_equal(decode_packet_number(0xA82F30EA, 0x9B32, 2), 0xA82F9B32)
    assert_equal(decode_packet_number(-1, 0, 1), 0)
    assert_equal(decode_packet_number(254, 0, 1), 256)
    assert_equal(decode_packet_number(256, 0xFF, 1), 255)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
