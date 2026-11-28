"""QUIC packet protection (RFC 9001, section 5), on AWS-LC's primitives.

Every packet but a Retry is protected twice, in place:
- its payload with the AEAD of the TLS cipher suite in use, under a nonce
  that is the packet's number XORed into an IV, with the header (up to and
  including the packet number) as associated data;
- then its header: five bytes of a mask, made from 16 bytes of ciphertext
  (AES-ECB for the AES suites, ChaCha20 for ChaCha20-Poly1305), cover the
  first byte's low bits and the packet number.

`PacketKeys` holds one direction's keys at one encryption level, expanded
from a TLS traffic secret (or an Initial secret: `initial_secrets`, from
the client's first Destination Connection ID). A Retry carries an
integrity tag instead (`retry_tag`).

The AEADs are AWS-LC's plain ones, not its `tls13` variants: those check
TLS's record nonce sequence, and QUIC's nonces come from packet numbers.
Buffers are passed as addresses (as in mojo_http.tls); the caller keeps
them alive across each call.
"""

from mojo_http.tls.crypto import (
    AEAD_TAG_LEN,
    AES_KEY_SIZE,
    aead_aes_128_gcm,
    aead_aes_256_gcm,
    aead_chacha20_poly1305,
    aead_free,
    aead_new,
    aead_open,
    aead_seal,
    aes_encrypt_block,
    aes_set_encrypt_key,
    chacha20,
    hkdf_extract,
    sha256,
    wipe,
)
from .packet import QUIC_V2
from mojo_http.tls.keys import (
    IV_LEN,
    MAX_HASH,
    TLS_AES_128_GCM_SHA256,
    TLS_AES_256_GCM_SHA384,
    TLS_CHACHA20_POLY1305_SHA256,
    hkdf_expand_label,
    suite,
)

comptime QUIC_V1 = 0x00000001
comptime TAG_LEN = AEAD_TAG_LEN
comptime SAMPLE_LEN = 16
"""Ciphertext bytes a header protection mask is made from."""
comptime MASK_LEN = 5
comptime INITIAL_SECRET_LEN = 32
"""Initial secrets are SHA-256 ones (the Initial suite is
TLS_AES_128_GCM_SHA256)."""

comptime _INITIAL_SALT_V1 = "38762cf7f55934b34d179ae6a4c80cadccbb7f0a"
comptime _RETRY_KEY_V1 = "be0c690b9f66575a1d766b54e368c84e"
comptime _RETRY_NONCE_V1 = "461599d35d632bf2239825bb"
comptime _INITIAL_SALT_V2 = "0dede3def700a6db819381be6e269dcbf9bd2ed9"
comptime _RETRY_KEY_V2 = "8fb4b01b56ac48e260fbcbcead7ccc92"
comptime _RETRY_NONCE_V2 = "d86969bc2d7c6d9990efb04a"


@always_inline
def _byte(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


@always_inline
def _set(addr: Int, v: Int):
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=addr)[] = UInt8(v & 0xFF)


def _nibble(c: UInt8) -> Int:
    var v = Int(c)
    if v >= 48 and v <= 57:
        return v - 48
    return (v | 32) - 87


@always_inline
def _unhex(hex: StringSpan, dst: Int):
    """Write the bytes a (well-formed, constant) hex string spells."""
    var b = hex.as_bytes()
    for i in range(len(b) // 2):
        _set(dst + i, _nibble(b[2 * i]) * 16 + _nibble(b[2 * i + 1]))


def initial_secrets(dcid: Int, dcid_len: Int, client_dst: Int, server_dst: Int, version: Int = QUIC_V1) -> Bool:
    """The client's and the server's Initial secrets (32 bytes each), from
    the Destination Connection ID of the client's first Initial (RFC 9001
    5.2): HKDF-Extract with the version's salt, then "client in" and "server
    in"."""
    var salt = Array[UInt8, 20](fill=0)
    var initial = List[UInt8](length=INITIAL_SECRET_LEN, fill=0)  # heap, not stack (probes/p31)
    _unhex(_INITIAL_SALT_V2 if version == QUIC_V2 else _INITIAL_SALT_V1, Int(salt.unsafe_ptr()))
    var ok = hkdf_extract(Int(initial.unsafe_ptr()), sha256(), dcid, dcid_len, Int(salt.unsafe_ptr()), 20) == 32
    var s = suite(TLS_AES_128_GCM_SHA256)
    ok = ok and hkdf_expand_label(client_dst, 32, s, Int(initial.unsafe_ptr()), "client in", 0, 0)
    ok = ok and hkdf_expand_label(server_dst, 32, s, Int(initial.unsafe_ptr()), "server in", 0, 0)
    wipe(Int(initial.unsafe_ptr()), INITIAL_SECRET_LEN)
    _ = salt^  # keep alive: the Int addresses don't extend their lifetimes
    _ = initial^
    return ok


def next_secret(cipher: Int, secret: Int, dst: Int, version: Int = QUIC_V1) -> Bool:
    """The secret after a key update (RFC 9001 6.1): "quic ku", or v2's "quicv2 ku"."""
    var s = suite(cipher)
    return s.id != 0 and hkdf_expand_label(dst, s.hash_len, s, secret, "quicv2 ku" if version == QUIC_V2 else "quic ku", 0, 0)


def decode_packet_number(largest: Int, truncated: Int, pn_len: Int) -> Int:
    """A packet number from its `pn_len` low bytes, as the one closest to
    the largest received so far plus one (RFC 9000 A.3); `largest` is -1
    before any."""
    var expected = largest + 1
    var win = 1 << (8 * pn_len)
    var hwin = win // 2
    var candidate = (expected & ~(win - 1)) | truncated
    if candidate <= expected - hwin and candidate < (1 << 62) - win:
        return candidate + win
    if candidate > expected + hwin and candidate >= win:
        return candidate - win
    return candidate


struct PacketKeys(Movable):
    """One direction's keys at one encryption level: the AEAD and its IV,
    and the header protection key."""

    var aead: Int
    """A keyed `EVP_AEAD_CTX`, or 0 when there are no keys."""
    var iv: Array[UInt8, IV_LEN]
    var hp_aes: Array[UInt32, AES_KEY_SIZE // 4]
    """The AES suites' header protection key, expanded (`AES_KEY`)."""
    var hp_chacha: Array[UInt8, 32]
    var chacha: Bool

    def __init__(out self):
        self.aead = 0
        self.iv = Array[UInt8, IV_LEN](fill=0)
        self.hp_aes = Array[UInt32, AES_KEY_SIZE // 4](fill=0)
        self.hp_chacha = Array[UInt8, 32](fill=0)
        self.chacha = False

    def __init__(out self, cipher: Int, secret: Int, version: Int = QUIC_V1) raises:
        """Expand "quic key", "quic iv" and "quic hp" (v2: "quicv2 key" and so on) from
        a traffic secret of the TLS cipher suite `cipher` (its hash's length)."""
        self = PacketKeys()
        var s = suite(cipher)
        var algorithm: Int
        if cipher == TLS_AES_128_GCM_SHA256:
            algorithm = aead_aes_128_gcm()
        elif cipher == TLS_AES_256_GCM_SHA384:
            algorithm = aead_aes_256_gcm()
        elif cipher == TLS_CHACHA20_POLY1305_SHA256:
            algorithm = aead_chacha20_poly1305()
        else:
            raise Error("QUIC: unsupported cipher suite")
        var key = List[UInt8](length=32, fill=0)  # heap, not stack (probes/p31)
        var hp = List[UInt8](length=32, fill=0)
        var two = version == QUIC_V2
        var ok = hkdf_expand_label(Int(key.unsafe_ptr()), s.key_len, s, secret, "quicv2 key" if two else "quic key", 0, 0)
        ok = ok and hkdf_expand_label(Int(self.iv.unsafe_ptr()), IV_LEN, s, secret, "quicv2 iv" if two else "quic iv", 0, 0)
        ok = ok and hkdf_expand_label(Int(hp.unsafe_ptr()), s.key_len, s, secret, "quicv2 hp" if two else "quic hp", 0, 0)
        if ok:
            self.aead = aead_new(algorithm, Int(key.unsafe_ptr()), s.key_len)
            self.chacha = cipher == TLS_CHACHA20_POLY1305_SHA256
            if self.chacha:
                for i in range(32):
                    self.hp_chacha[i] = hp[i]
            else:
                ok = aes_set_encrypt_key(Int(hp.unsafe_ptr()), s.key_len, Int(self.hp_aes.unsafe_ptr()))
        wipe(Int(key.unsafe_ptr()), 32)
        wipe(Int(hp.unsafe_ptr()), 32)
        _ = key^
        _ = hp^
        if not ok or self.aead == 0:
            raise Error("QUIC: key derivation failed")

    def updated(self, cipher: Int, secret: Int, version: Int = QUIC_V1) raises -> PacketKeys:
        """The next key phase's keys (RFC 9001 6): the AEAD key and IV from
        `secret` (`next_secret` of this phase's), the header protection key
        kept, as a key update keeps it."""
        var k = PacketKeys(cipher, secret, version)
        k.hp_aes = self.hp_aes.copy()
        k.hp_chacha = self.hp_chacha.copy()
        return k^

    def __deinit__(deinit self):
        aead_free(self.aead)
        wipe(Int(self.hp_aes.unsafe_ptr()), AES_KEY_SIZE)
        wipe(Int(self.hp_chacha.unsafe_ptr()), 32)

    def ready(self) -> Bool:
        return self.aead != 0

    @always_inline
    def mask(self, sample: Int, dst: Int):
        """The five-byte header protection mask for a 16-byte sample
        (RFC 9001 5.4.3 and 5.4.4)."""
        if self.chacha:
            # The sample's first four bytes are the block counter (little
            # endian), the rest the nonce; the mask encrypts five zeros.
            var counter = UInt32(_byte(sample)) | (UInt32(_byte(sample + 1)) << 8) | (
                UInt32(_byte(sample + 2)) << 16
            ) | (UInt32(_byte(sample + 3)) << 24)
            var zeros = Array[UInt8, MASK_LEN](fill=0)
            chacha20(dst, Int(zeros.unsafe_ptr()), MASK_LEN, Int(self.hp_chacha.unsafe_ptr()), sample + 4, counter)
            _ = zeros^
        else:
            var block = Array[UInt8, 16](fill=0)
            aes_encrypt_block(Int(self.hp_aes.unsafe_ptr()), sample, Int(block.unsafe_ptr()))
            for i in range(MASK_LEN):
                _set(dst + i, Int(block[i]))
            _ = block^

    @always_inline
    def _nonce(self, pn: Int, dst: Int):
        for i in range(IV_LEN):
            _set(dst + i, Int(self.iv[i]))
        for i in range(8):
            var at = dst + IV_LEN - 1 - i
            _set(at, _byte(at) ^ ((pn >> (8 * i)) & 0xFF))

    def seal(self, packet: Int, header_len: Int, pn_len: Int, pn: Int, payload_len: Int) -> Int:
        """Protect, in place, a packet whose header (ending in its `pn_len`
        packet number bytes) is followed by `payload_len` bytes and room
        for the tag. The payload must be at least `4 - pn_len` bytes, so
        that there is a sample. The packet's length, or -1."""
        var pn_offset = header_len - pn_len
        if payload_len + pn_len < 4:
            return -1
        var nonce = Array[UInt8, IV_LEN](fill=0)
        self._nonce(pn, Int(nonce.unsafe_ptr()))
        var body = packet + header_len
        var n = aead_seal(self.aead, body, payload_len + TAG_LEN, Int(nonce.unsafe_ptr()), IV_LEN, body, payload_len, packet, header_len)
        _ = nonce^
        if n != payload_len + TAG_LEN:
            return -1
        var m = Array[UInt8, MASK_LEN](fill=0)
        self.mask(packet + pn_offset + 4, Int(m.unsafe_ptr()))
        var low = 0x0F if (_byte(packet) & 0x80) != 0 else 0x1F
        _set(packet, _byte(packet) ^ (Int(m[0]) & low))
        for i in range(pn_len):
            _set(packet + pn_offset + i, _byte(packet + pn_offset + i) ^ Int(m[1 + i]))
        _ = m^
        return header_len + n

    def open(self, packet: Int, end: Int, pn_offset: Int, largest: Int, mut pn: Int, mut header_len: Int) -> Int:
        """Remove protection, in place, from the packet at `packet` whose
        packet number starts at `pn_offset` and which ends at `packet +
        end`: its packet number (decoded against `largest`, the largest
        received at this level, or -1) into `pn`, its header's length into
        `header_len`, and the payload's length returned, or -1 if it isn't
        authentic (or is too short to be)."""
        if not self.open_header(packet, end, pn_offset, largest, pn, header_len):
            return -1
        return self.open_payload(packet, end, header_len, pn)

    def open_header(self, packet: Int, end: Int, pn_offset: Int, largest: Int, mut pn: Int, mut header_len: Int) -> Bool:
        """`open`'s first half: header protection removed, in place (the
        first byte's key phase bit readable then), the packet number into
        `pn` and the header's length into `header_len`. False if too short."""
        if end < pn_offset + 4 + SAMPLE_LEN:
            return False
        var m = Array[UInt8, MASK_LEN](fill=0)
        self.mask(packet + pn_offset + 4, Int(m.unsafe_ptr()))
        var low = 0x0F if (_byte(packet) & 0x80) != 0 else 0x1F
        var first = _byte(packet) ^ (Int(m[0]) & low)
        _set(packet, first)
        var pn_len = (first & 0x03) + 1
        var truncated = 0
        for i in range(pn_len):
            var b = _byte(packet + pn_offset + i) ^ Int(m[1 + i])
            _set(packet + pn_offset + i, b)
            truncated = (truncated << 8) | b
        _ = m^
        header_len = pn_offset + pn_len
        if end - header_len < TAG_LEN:
            return False
        pn = decode_packet_number(largest, truncated, pn_len)
        return True

    def open_payload(self, packet: Int, end: Int, header_len: Int, pn: Int) -> Int:
        """`open`'s second half: the payload decrypted in place, its length,
        or -1 if it isn't authentic under these keys (the bytes are then
        spoiled: one try a packet)."""
        var nonce = Array[UInt8, IV_LEN](fill=0)
        self._nonce(pn, Int(nonce.unsafe_ptr()))
        var body = packet + header_len
        var n = aead_open(self.aead, body, end - header_len, Int(nonce.unsafe_ptr()), IV_LEN, body, end - header_len, packet, header_len)
        _ = nonce^
        return n


def retry_tag(odcid: Int, odcid_len: Int, retry: Int, retry_len: Int, dst: Int, version: Int = QUIC_V1) -> Bool:
    """The 16-byte Retry Integrity Tag (RFC 9001 5.8) for the Retry packet
    at `retry` (`retry_len` bytes, without its tag), answering a client
    whose first Destination Connection ID was `odcid`."""
    var pseudo = List[UInt8](capacity=1 + odcid_len + retry_len)
    pseudo.append(UInt8(odcid_len))
    for i in range(odcid_len):
        pseudo.append(UInt8(_byte(odcid + i)))
    for i in range(retry_len):
        pseudo.append(UInt8(_byte(retry + i)))
    var key = Array[UInt8, 16](fill=0)
    var nonce = Array[UInt8, IV_LEN](fill=0)
    _unhex(_RETRY_KEY_V2 if version == QUIC_V2 else _RETRY_KEY_V1, Int(key.unsafe_ptr()))
    _unhex(_RETRY_NONCE_V2 if version == QUIC_V2 else _RETRY_NONCE_V1, Int(nonce.unsafe_ptr()))
    var ctx = aead_new(aead_aes_128_gcm(), Int(key.unsafe_ptr()), 16)
    var n = -1
    if ctx != 0:
        n = aead_seal(ctx, dst, TAG_LEN, Int(nonce.unsafe_ptr()), IV_LEN, dst, 0, Int(pseudo.unsafe_ptr()), len(pseudo))
        aead_free(ctx)
    _ = pseudo^
    _ = key^
    _ = nonce^
    return n == TAG_LEN
