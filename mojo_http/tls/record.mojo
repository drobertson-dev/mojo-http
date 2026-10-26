"""TLS 1.3 records (RFC 8446 section 5).

Every record is a 5-byte header (content type, legacy version 0x0303,
length) and a payload. Before keys exist the payload is plaintext; after,
it is an AEAD ciphertext of `content || real content type || zero padding`
with outer type application_data, the header as additional data, and the
nonce `IV XOR sequence number`. Records are sealed and opened in place in
the connection's own buffers.
"""

from mojo_http.http.buffer import ByteBuf

from .crypto import AEAD_TAG_LEN, aead_free, aead_new, aead_open, aead_seal, wipe
from .keys import IV_LEN, MAX_HASH, Suite, traffic_key_iv

comptime CT_CHANGE_CIPHER_SPEC = 20
comptime CT_ALERT = 21
comptime CT_HANDSHAKE = 22
comptime CT_APPLICATION_DATA = 23

comptime HEADER_LEN = 5
comptime MAX_PLAINTEXT = 16384
"""Largest record content (2^14)."""
comptime MAX_CIPHERTEXT = MAX_PLAINTEXT + 256
"""Largest protected payload a peer may send (RFC 8446 5.2)."""


def append_header(mut buf: ByteBuf, content_type: Int, length: Int):
    buf.append_byte(UInt8(content_type))
    buf.append_byte(0x03)
    buf.append_byte(0x03)
    buf.append_byte(UInt8((length >> 8) & 0xFF))
    buf.append_byte(UInt8(length & 0xFF))


def append_plaintext(mut buf: ByteBuf, content_type: Int, data: Int, n: Int, max_fragment: Int = MAX_PLAINTEXT):
    """Plaintext records (before keys), split at `max_fragment`."""
    var done = 0
    while done < n:
        var k = min(n - done, max_fragment)
        append_header(buf, content_type, k)
        buf.append(data + done, k)
        done += k


struct RecordKeys(Movable):
    """One direction's record protection: the AEAD context, its IV and
    the record sequence number."""

    var _ctx: Int
    var iv: Array[UInt8, IV_LEN]
    var seq: UInt64

    def __init__(out self):
        self._ctx = 0
        self.iv = Array[UInt8, IV_LEN](fill=0)
        self.seq = 0

    def __deinit__(deinit self):
        aead_free(self._ctx)
        wipe(Int(self.iv.unsafe_ptr()), IV_LEN)

    def active(self) -> Bool:
        return self._ctx != 0

    def set(mut self, s: Suite, traffic_secret: Int) -> Bool:
        """Switch to the keys for a traffic secret; the sequence restarts."""
        var key = Array[UInt8, 32](fill=0)
        var k = Int(key.unsafe_ptr())
        var ok = traffic_key_iv(s, traffic_secret, k, Int(self.iv.unsafe_ptr()))
        aead_free(self._ctx)
        self._ctx = aead_new(s.aead, k, s.key_len) if ok else 0
        wipe(k, 32)
        _ = key^
        self.seq = 0
        return self._ctx != 0

    @always_inline
    def _nonce(self, dst: Int):
        var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst)
        for i in range(IV_LEN):
            p[unsafe_offset=i] = self.iv[i]
        for i in range(8):
            p[unsafe_offset=IV_LEN - 1 - i] ^= UInt8((self.seq >> UInt64(8 * i)) & 0xFF)

    def seal(mut self, mut buf: ByteBuf, content_type: Int, data: Int, n: Int) -> Bool:
        """Append one protected record of `n` bytes (at most MAX_PLAINTEXT;
        `data` must not point into `buf`)."""
        if n > MAX_PLAINTEXT or self.seq == ~UInt64(0):
            return False
        var inner = n + 1
        var length = inner + AEAD_TAG_LEN
        buf.reserve(HEADER_LEN + length)
        var header = buf.write_ptr()
        append_header(buf, CT_APPLICATION_DATA, length)
        var body = buf.write_ptr()
        buf.append(data, n)
        buf.append_byte(UInt8(content_type))
        var nonce = Array[UInt8, IV_LEN](fill=0)
        self._nonce(Int(nonce.unsafe_ptr()))
        var out_len = aead_seal(
            self._ctx, body, length, Int(nonce.unsafe_ptr()), IV_LEN, body, inner, header, HEADER_LEN
        )
        _ = nonce^
        if out_len != length:
            return False
        buf.commit(AEAD_TAG_LEN)
        self.seq += 1
        return True

    def open(mut self, record: Int, length: Int, mut content_type: Int) -> Int:
        """Decrypt the record at `record` (header, then `length` payload
        bytes) in place: the content length at `record + HEADER_LEN`, with
        its real type in `content_type`. -1 if it doesn't authenticate
        (bad_record_mac), -2 if the plaintext with its type and padding is
        over 2^14 + 1 bytes (record_overflow), -3 if it is all zeros, with no
        content type (unexpected_message; RFC 8446 5.4)."""
        if length < AEAD_TAG_LEN + 1 or self.seq == ~UInt64(0):
            return -1
        var nonce = Array[UInt8, IV_LEN](fill=0)
        self._nonce(Int(nonce.unsafe_ptr()))
        var body = record + HEADER_LEN
        var n = aead_open(self._ctx, body, length, Int(nonce.unsafe_ptr()), IV_LEN, body, length, record, HEADER_LEN)
        _ = nonce^
        if n < 0:
            return -1
        self.seq += 1
        if n > MAX_PLAINTEXT + 1:
            return -2
        # Strip the zero padding; the last non-zero byte is the real type.
        var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=body)
        var i = n - 1
        while i >= 0 and p[unsafe_offset=i] == 0:
            i -= 1
        if i < 0:
            return -3
        content_type = Int(p[unsafe_offset=i])
        return i
