"""The TLS 1.3 key schedule (RFC 8446, sections 7.1 to 7.3).

    Early Secret     = HKDF-Extract(0, 0)                       (no PSK)
    Handshake Secret = HKDF-Extract(Derive-Secret(Early, "derived", ""), ECDHE)
    Master Secret    = HKDF-Extract(Derive-Secret(Handshake, "derived", ""), 0)

with the handshake and application traffic secrets derived from the last
two over transcript hashes, and record keys, IVs and Finished keys expanded
from those. Everything here is synchronous and runs on the cryptographic
primitives in `crypto.mojo`; secrets live in fixed `Array`s sized for the
largest hash (SHA-384). Buffers are passed as addresses.
"""

from .crypto import (
    HashState,
    aead_aes_128_gcm_tls13,
    aead_aes_256_gcm_tls13,
    aead_chacha20_poly1305,
    hkdf_expand,
    hkdf_extract,
    hmac,
    sha256,
    sha384,
    wipe,
)

comptime MAX_HASH = 48
"""The largest transcript hash and secret length (SHA-384)."""
comptime IV_LEN = 12
"""Record nonce length of every TLS 1.3 AEAD."""

comptime TLS_AES_128_GCM_SHA256 = 0x1301
comptime TLS_AES_256_GCM_SHA384 = 0x1302
comptime TLS_CHACHA20_POLY1305_SHA256 = 0x1303


@fieldwise_init
struct Suite(ImplicitlyCopyable, TrivialRegisterPassable):
    """A TLS 1.3 cipher suite: its hash and its record AEAD."""

    var id: Int
    """IANA code, or 0 for a suite we don't support."""
    var digest: Int
    var hash_len: Int
    var aead: Int
    var key_len: Int


def suite(id: Int) -> Suite:
    """The suite with this IANA code; `id` 0 if unsupported."""
    if id == TLS_AES_128_GCM_SHA256:
        return Suite(id, sha256(), 32, aead_aes_128_gcm_tls13(), 16)
    if id == TLS_AES_256_GCM_SHA384:
        return Suite(id, sha384(), 48, aead_aes_256_gcm_tls13(), 32)
    if id == TLS_CHACHA20_POLY1305_SHA256:
        return Suite(id, sha256(), 32, aead_chacha20_poly1305(), 32)
    return Suite(0, 0, 0, 0, 0)


def hkdf_expand_label(
    dst: Int,
    length: Int,
    s: Suite,
    secret: Int,
    label: StringSpan,
    context: Int,
    context_len: Int,
) -> Bool:
    """HKDF-Expand-Label(secret, label, context, length) (RFC 8446 7.1):
    HKDF-Expand over the HkdfLabel structure
    `uint16 length; opaque label<7..255> = "tls13 " + label;
    opaque context<0..255>`."""
    var label_len = 6 + label.byte_length()
    if label_len > 255 or context_len > 255 or length > 0xFFFF:
        return False
    var info = Array[UInt8, 2 + 1 + 255 + 1 + 255](fill=0)
    var p = info.unsafe_ptr()
    p[unsafe_offset=0] = UInt8(length >> 8)
    p[unsafe_offset=1] = UInt8(length & 0xFF)
    p[unsafe_offset=2] = UInt8(label_len)
    var prefix = "tls13 ".as_bytes()
    for i in range(6):
        p[unsafe_offset=3 + i] = prefix[i]
    var lb = label.as_bytes()
    for i in range(label.byte_length()):
        p[unsafe_offset=9 + i] = lb[i]
    p[unsafe_offset=3 + label_len] = UInt8(context_len)
    if context_len > 0:  # (no context comes as address 0, which is no pointer)
        var ctx = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=context)
        for i in range(context_len):
            p[unsafe_offset=4 + label_len + i] = ctx[unsafe_offset=i]
    var ok = hkdf_expand(dst, length, s.digest, secret, s.hash_len, Int(p), 4 + label_len + context_len)
    _ = info^  # keep alive: the Int address does not extend its lifetime
    return ok


def derive_secret(dst: Int, s: Suite, secret: Int, label: StringSpan, transcript_hash: Int) -> Bool:
    """Derive-Secret(secret, label, messages), given the messages' transcript
    hash: a hash-length secret into `dst`."""
    return hkdf_expand_label(dst, s.hash_len, s, secret, label, transcript_hash, s.hash_len)


comptime _ZEROS = "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"
"""MAX_HASH zero bytes, in static memory: the key schedule's zero inputs."""


struct KeySchedule(Movable):
    """The chain Early -> Handshake -> Master Secret for one connection."""

    var s: Suite
    var secret: Array[UInt8, MAX_HASH]
    """The current stage's secret (`s.hash_len` bytes used)."""
    var _empty_hash: Array[UInt8, MAX_HASH]

    def __init__(out self, s: Suite) raises:
        """Start at the Early Secret, without a pre-shared key."""
        self = Self()
        self.start(s)

    def __init__(out self):
        """A schedule to `start` once the suite is chosen."""
        self.s = Suite(0, 0, 0, 0, 0)
        self.secret = Array[UInt8, MAX_HASH](fill=0)
        self._empty_hash = Array[UInt8, MAX_HASH](fill=0)

    def start(mut self, s: Suite) raises:
        """Begin at the Early Secret for suite `s`, without a pre-shared key."""
        self.start_psk(s, Int(_ZEROS.ptr()), s.hash_len)

    def start_psk(mut self, s: Suite, psk: Int, psk_len: Int) raises:
        """Begin at the Early Secret HKDF-Extract(0, PSK) of a resumption."""
        self.s = s
        var h = HashState(s.digest)
        if h.current(Int(self._empty_hash.unsafe_ptr())) != s.hash_len:
            raise Error("hash of the empty transcript failed")
        if hkdf_extract(self._secret(), s.digest, psk, psk_len, Int(_ZEROS.ptr()), s.hash_len) != s.hash_len:
            raise Error("HKDF-Extract failed")

    def binder(self, transcript_hash: Int, dst: Int) -> Bool:
        """At the Early Secret of a resumption: the PSK binder for
        `transcript_hash` (of the messages up to the ClientHello's binders),
        a Finished MAC under the key from Derive-Secret(., "res binder", "")
        (RFC 8446 4.2.11.2)."""
        var binder_key = Array[UInt8, MAX_HASH](fill=0)
        var key = Array[UInt8, MAX_HASH](fill=0)
        var bk = Int(binder_key.unsafe_ptr())
        var k = Int(key.unsafe_ptr())
        var ok = derive_secret(bk, self.s, self._secret(), "res binder", Int(self._empty_hash.unsafe_ptr()))
        ok = ok and finished_key(self.s, bk, k) and finished_mac(self.s, k, transcript_hash, dst)
        wipe(bk, MAX_HASH)
        wipe(k, MAX_HASH)
        _ = binder_key^
        _ = key^
        return ok

    def wipe(mut self):
        """Forget the current secret."""
        for i in range(MAX_HASH):
            self.secret[i] = 0

    @always_inline
    def _secret(self) -> Int:
        return Int(self.secret.unsafe_ptr())

    def _advance(mut self, ikm: Int, ikm_len: Int) -> Bool:
        """Next stage: HKDF-Extract(Derive-Secret(current, "derived", ""),
        ikm)."""
        var derived = Array[UInt8, MAX_HASH](fill=0)
        var d = Int(derived.unsafe_ptr())
        var ok = derive_secret(d, self.s, self._secret(), "derived", Int(self._empty_hash.unsafe_ptr()))
        if ok:
            ok = hkdf_extract(self._secret(), self.s.digest, ikm, ikm_len, d, self.s.hash_len) == self.s.hash_len
        _ = derived^
        return ok

    def to_handshake(mut self, shared_secret: Int, shared_len: Int) -> Bool:
        """Early -> Handshake Secret, with the (EC)DHE shared secret."""
        return self._advance(shared_secret, shared_len)

    def to_master(mut self) -> Bool:
        """Handshake -> Master Secret."""
        return self._advance(Int(_ZEROS.ptr()), self.s.hash_len)

    def derive(self, dst: Int, label: StringSpan, transcript_hash: Int) -> Bool:
        """Derive-Secret from the current stage: "c hs traffic" and
        "s hs traffic" at the Handshake Secret; "c ap traffic", "s ap
        traffic", "exp master" and "res master" at the Master Secret."""
        return derive_secret(dst, self.s, self._secret(), label, transcript_hash)


def traffic_key_iv(s: Suite, traffic_secret: Int, key_dst: Int, iv_dst: Int) -> Bool:
    """The record key (`s.key_len` bytes) and IV (12) for a traffic secret
    (RFC 8446 7.3)."""
    return hkdf_expand_label(key_dst, s.key_len, s, traffic_secret, "key", 0, 0) and hkdf_expand_label(
        iv_dst, IV_LEN, s, traffic_secret, "iv", 0, 0
    )


def finished_key(s: Suite, traffic_secret: Int, dst: Int) -> Bool:
    """The Finished MAC key for a handshake traffic secret (RFC 8446 4.4.4)."""
    return hkdf_expand_label(dst, s.hash_len, s, traffic_secret, "finished", 0, 0)


def finished_mac(s: Suite, key: Int, transcript_hash: Int, dst: Int) -> Bool:
    """verify_data = HMAC(finished key, transcript hash)."""
    return hmac(dst, s.digest, key, s.hash_len, transcript_hash, s.hash_len) == s.hash_len


def next_traffic_secret(s: Suite, traffic_secret: Int, dst: Int) -> Bool:
    """application_traffic_secret_N+1, for KeyUpdate (RFC 8446 7.2)."""
    return hkdf_expand_label(dst, s.hash_len, s, traffic_secret, "traffic upd", 0, 0)
