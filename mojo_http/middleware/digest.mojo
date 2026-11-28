"""SHA-256, HMAC-SHA-256 and base64url, in Mojo: what `Sessions` signs
with. (The TLS code uses AWS-LC's; these are here so that an application
with signed cookies and no TLS of its own links nothing more.) Checked
against the vectors of FIPS 180-4 and RFC 4231 (tests/http/test_sessions.mojo).
"""

def _k() -> List[UInt32]:
    return [
        0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5, 0x3956C25B, 0x59F111F1, 0x923F82A4, 0xAB1C5ED5,
        0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3, 0x72BE5D74, 0x80DEB1FE, 0x9BDC06A7, 0xC19BF174,
        0xE49B69C1, 0xEFBE4786, 0x0FC19DC6, 0x240CA1CC, 0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA,
        0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7, 0xC6E00BF3, 0xD5A79147, 0x06CA6351, 0x14292967,
        0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13, 0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85,
        0xA2BFE8A1, 0xA81A664B, 0xC24B8B70, 0xC76C51A3, 0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070,
        0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5, 0x391C0CB3, 0x4ED8AA4A, 0x5B9CCA4F, 0x682E6FF3,
        0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208, 0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2,
    ]


@always_inline
def _rotr(x: UInt32, n: UInt32) -> UInt32:
    return (x >> n) | (x << (32 - n))


def sha256(data: Span[UInt8, _]) -> List[UInt8]:
    """SHA-256 (FIPS 180-4): 32 bytes."""
    var n = len(data)
    var m = List[UInt8](capacity=n + 72)
    for b in data:
        m.append(b)
    m.append(0x80)
    while len(m) % 64 != 56:
        m.append(0)
    var bits = n * 8
    for i in range(8):
        m.append(UInt8((bits >> (56 - 8 * i)) & 0xFF))
    var h: List[UInt32] = [0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19]
    var k = _k()
    var w = List[UInt32](length=64, fill=0)
    var block = 0
    while block < len(m):
        for i in range(16):
            var j = block + 4 * i
            w[i] = (UInt32(m[j]) << 24) | (UInt32(m[j + 1]) << 16) | (UInt32(m[j + 2]) << 8) | UInt32(m[j + 3])
        for i in range(16, 64):
            var s0 = _rotr(w[i - 15], 7) ^ _rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
            var s1 = _rotr(w[i - 2], 17) ^ _rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
            w[i] = w[i - 16] + s0 + w[i - 7] + s1
        var a = h[0]
        var b = h[1]
        var c = h[2]
        var d = h[3]
        var e = h[4]
        var f = h[5]
        var g = h[6]
        var hh = h[7]
        for i in range(64):
            var s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25)
            var ch = (e & f) ^ (~e & g)
            var t1 = hh + s1 + ch + k[i] + w[i]
            var s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22)
            var maj = (a & b) ^ (a & c) ^ (b & c)
            var t2 = s0 + maj
            hh = g
            g = f
            f = e
            e = d + t1
            d = c
            c = b
            b = a
            a = t1 + t2
        h[0] += a
        h[1] += b
        h[2] += c
        h[3] += d
        h[4] += e
        h[5] += f
        h[6] += g
        h[7] += hh
        block += 64
    var out = List[UInt8](capacity=32)
    for v in h:
        out.append(UInt8((v >> 24) & 0xFF))
        out.append(UInt8((v >> 16) & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8(v & 0xFF))
    return out^


def hmac_sha256(key: Span[UInt8, _], data: Span[UInt8, _]) -> List[UInt8]:
    """HMAC (RFC 2104) with SHA-256: 32 bytes."""
    var k = List[UInt8](capacity=64)
    if len(key) > 64:
        var short = sha256(key)
        for b in short:
            k.append(b)
    else:
        for b in key:
            k.append(b)
    while len(k) < 64:
        k.append(0)
    var inner = List[UInt8](capacity=64 + len(data))
    for b in k:
        inner.append(b ^ 0x36)
    for b in data:
        inner.append(b)
    var first = sha256(Span(inner))
    var outer = List[UInt8](capacity=96)
    for b in k:
        outer.append(b ^ 0x5C)
    for b in first:
        outer.append(b)
    return sha256(Span(outer))


def same_bytes(a: Span[UInt8, _], b: Span[UInt8, _]) -> Bool:
    """Whether the two are equal, in a time that depends on their lengths
    only, not on where they first differ (for comparing a signature)."""
    if len(a) != len(b):
        return False
    var diff: UInt8 = 0
    for i in range(len(a)):
        diff |= a[i] ^ b[i]
    return diff == 0


comptime _ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"


def base64url(data: Span[UInt8, _]) -> String:
    """base64url (RFC 4648 section 5), without padding."""
    var letters = _ALPHABET.as_bytes()
    var out = List[UInt8](capacity=(len(data) * 4 + 2) // 3)
    var i = 0
    while i + 2 < len(data):
        var v = (Int(data[i]) << 16) | (Int(data[i + 1]) << 8) | Int(data[i + 2])
        out.append(letters[(v >> 18) & 63])
        out.append(letters[(v >> 12) & 63])
        out.append(letters[(v >> 6) & 63])
        out.append(letters[v & 63])
        i += 3
    if len(data) - i == 1:
        var v = Int(data[i]) << 16
        out.append(letters[(v >> 18) & 63])
        out.append(letters[(v >> 12) & 63])
    elif len(data) - i == 2:
        var v = (Int(data[i]) << 16) | (Int(data[i + 1]) << 8)
        out.append(letters[(v >> 18) & 63])
        out.append(letters[(v >> 12) & 63])
        out.append(letters[(v >> 6) & 63])
    return String(StringSlice(unsafe_from_utf8=Span(out)))


def base64url_decode(text: Span[UInt8, _], mut out: List[UInt8]) -> Bool:
    """`text` (base64url without padding) decoded onto `out`. False, with
    `out` as it was, if it is not base64url, or not the one way to write
    its bytes: the bits its last character has to spare must be zero, so
    that a signature has a single spelling."""
    var n = len(text)
    if n % 4 == 1:
        return False
    var start = len(out)
    var acc = 0
    var have = 0
    for c in text:
        var v: Int
        if c >= 65 and c <= 90:
            v = Int(c) - 65
        elif c >= 97 and c <= 122:
            v = Int(c) - 71
        elif c >= 48 and c <= 57:
            v = Int(c) + 4
        elif c == 45:
            v = 62
        elif c == 95:
            v = 63
        else:
            out.resize(start, 0)
            return False
        acc = (acc << 6) | v
        have += 6
        if have >= 8:
            have -= 8
            out.append(UInt8((acc >> have) & 0xFF))
    if (acc & ((1 << have) - 1)) != 0:
        out.resize(start, 0)
        return False
    return True
