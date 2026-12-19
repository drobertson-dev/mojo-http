"""TLS 1.3 records (RFC 8446 section 5).

Every record is a 5-byte header (content type, legacy version 0x0303,
length) and a payload. Before keys exist the payload is plaintext; after,
it is an AEAD ciphertext of `content || real content type || zero padding`
with outer type application_data, the header as additional data, and the
nonce `IV XOR sequence number`. Records are sealed and opened in place in
the connection's own buffers.
"""

from std.bit import byte_swap
from std.memory import alloc, dealloc, Layout, ThinAllocation, unsafe_memcpy

from mojo_http.http.buffer import ByteBuf
from mojo_http.http.parser import load4, load8

from .crypto import (
    AEAD_TAG_LEN,
    aead_free,
    aead_new,
    aead_open,
    aead_seal,
    aead_seal_scatter,
    cipher_aes_128_gcm,
    cipher_aes_256_gcm,
    cipher_chacha20_poly1305,
    cipher_ctx_finish,
    cipher_ctx_free,
    cipher_ctx_new,
    cipher_ctx_nonce,
    cipher_ctx_update,
    wipe,
)
from .keys import (
    IV_LEN,
    MAX_HASH,
    Suite,
    TLS_AES_128_GCM_SHA256,
    TLS_AES_256_GCM_SHA384,
    TLS_CHACHA20_POLY1305_SHA256,
    suite,
    traffic_key_iv,
)

comptime CT_CHANGE_CIPHER_SPEC = 20
comptime CT_ALERT = 21
comptime CT_HANDSHAKE = 22
comptime CT_APPLICATION_DATA = 23

comptime HEADER_LEN = 5
comptime MAX_PLAINTEXT = 16384
"""Largest record content (2^14)."""
comptime MAX_CIPHERTEXT = MAX_PLAINTEXT + 256
"""Largest protected payload a peer may send (RFC 8446 5.2)."""
comptime _KEY_ROOM = 32
"""A record key's memory: the longest key's length."""


def append_header(mut buf: ByteBuf, content_type: Int, length: Int):
    buf.append_byte(UInt8(content_type))
    buf.append_byte(0x03)
    buf.append_byte(0x03)
    buf.append_byte(UInt8((length >> 8) & 0xFF))
    buf.append_byte(UInt8(length & 0xFF))


@always_inline
def _write_header(dst: Int, length: Int):
    """The header of a protected record (application data on the wire) with
    `length` bytes after it, at `dst`."""
    var h = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst)
    h[unsafe_offset=0] = UInt8(CT_APPLICATION_DATA)
    h[unsafe_offset=1] = 0x03
    h[unsafe_offset=2] = 0x03
    h[unsafe_offset=3] = UInt8((length >> 8) & 0xFF)
    h[unsafe_offset=4] = UInt8(length & 0xFF)


def append_plaintext(mut buf: ByteBuf, content_type: Int, data: Int, n: Int, max_fragment: Int = MAX_PLAINTEXT):
    """Plaintext records (before keys), split at `max_fragment`."""
    var done = 0
    while done < n:
        var k = min(n - done, max_fragment)
        append_header(buf, content_type, k)
        buf.append(data + done, k)
        done += k


@always_inline
def sealed_len(n: Int) -> Int:
    """The size of a protected record of `n` content bytes."""
    return HEADER_LEN + n + 1 + AEAD_TAG_LEN


struct RecordKeys(Movable):
    """One direction's record protection: the AEAD context, its IV and
    the record sequence number.

    Whole numbers only, and few of them. Mojo 1.2 hands a struct to
    a method that changes it one field at a time, and takes it back the same
    way, an array's elements each as a field: with the IV and the key kept
    here as arrays of bytes, a record sealed or opened was some fifty
    arguments in and fifty back, on both sides of the call
    (bench/README.md)."""

    var _ctx: Int
    """The AEAD context for the key, or 0: before `set`, and while `park` has it
    put away (`_suite` says which: `active`)."""
    var _iv_head: UInt32
    """The IV's first four bytes, as they lie."""
    var _iv_tail: UInt64
    """Its last eight as a number, most significant first: what the record's
    sequence number is XORed into (RFC 8446 5.3)."""
    var seq: UInt64
    var _cctx: Int
    """The streaming context `seal_gather` uses, made at its first call
    (0 until then: most connections never need it)."""
    var _key: Int
    """The key's 32 bytes, in memory of their own (0 before `set`): for
    `seal_gather`'s context, when one is made."""
    var _suite: Int
    """The suite the keys are for; 0 until `set` has succeeded, and after one
    that failed. Not `_ctx`: that is 0 as well while the keys are parked."""

    def __init__(out self):
        self._ctx = 0
        self._iv_head = 0
        self._iv_tail = 0
        self.seq = 0
        self._cctx = 0
        self._key = 0
        self._suite = 0

    def __deinit__(deinit self):
        aead_free(self._ctx)
        cipher_ctx_free(self._cctx)
        if self._key != 0:
            wipe(self._key, _KEY_ROOM)
            var k = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=self._key)
            dealloc(ThinAllocation(unsafe_owned_ptr=k).unsafe_with_layout(Layout[UInt8](length=_KEY_ROOM)))

    def active(self) -> Bool:
        """Whether keys are set, so that every record from here on is protected.
        It stays true while their context is put away (`park`): a record that
        comes then is opened with the context made again, never taken as
        plaintext."""
        return self._suite != 0

    def park(mut self, opens_only: Bool):
        """Free what can be made again from the key, for a connection that is
        waiting: `seal_gather`'s context, and the AEAD context if making it
        again mid-stream is sound. The key, the IV and the sequence number
        stay, and the next record sealed or opened makes what it needs.

        `opens_only` says these keys only ever open records (a session's
        read side). The AES-GCM contexts used here are AWS-LC's TLS 1.3 ones,
        which keep the nonces they seal in order: one made at a sequence
        number other than 0 takes that nonce for its base and refuses later
        ones as out of order. Opening has no such state, and ChaCha20-Poly1305
        has none either way. So a sealing AES-GCM context is kept."""
        if self._suite == 0:
            return
        cipher_ctx_free(self._cctx)
        self._cctx = 0
        if opens_only or self._suite == TLS_CHACHA20_POLY1305_SHA256:
            aead_free(self._ctx)
            self._ctx = 0

    @no_inline
    def _wake(mut self) -> Bool:
        """The AEAD context that `park` freed, made again from the key. False
        without keys, or if it can't be made: the caller then fails its
        record."""
        if self._suite == 0 or self._key == 0:
            return False
        var s = suite(self._suite)
        if s.id == 0:
            return False
        self._ctx = aead_new(s.aead, self._key, s.key_len)
        return self._ctx != 0

    def set(mut self, s: Suite, traffic_secret: Int) -> Bool:
        """Switch to the keys for a traffic secret; the sequence restarts."""
        if self._key == 0:
            self._key = Int(alloc(Layout[UInt8](length=_KEY_ROOM)).unsafe_leak())
        var k = self._key
        var iv = Array[UInt8, IV_LEN](fill=0)
        var ivp = Int(iv.unsafe_ptr())
        var ok = traffic_key_iv(s, traffic_secret, k, ivp)
        self._iv_head = load4(ivp)
        self._iv_tail = byte_swap(load8(ivp + 4))
        wipe(ivp, IV_LEN)
        _ = iv^
        aead_free(self._ctx)
        self._ctx = aead_new(s.aead, k, s.key_len) if ok else 0
        cipher_ctx_free(self._cctx)  # the old key's
        self._cctx = 0
        self._suite = s.id if self._ctx != 0 else 0
        self.seq = 0
        return self._ctx != 0

    @always_inline
    def _nonce(self, dst: Int):
        """This record's nonce at `dst`: the IV, the sequence number XORed
        into its last eight bytes."""
        var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst)
        var head = self._iv_head
        for i in range(4):
            p[unsafe_offset=i] = UInt8((head >> UInt32(8 * i)) & 0xFF)
        var tail = self._iv_tail ^ self.seq
        for i in range(8):
            p[unsafe_offset=IV_LEN - 1 - i] = UInt8((tail >> UInt64(8 * i)) & 0xFF)

    def seal(mut self, mut buf: ByteBuf, content_type: Int, data: Int, n: Int) -> Bool:
        """Append one protected record of `n` bytes (at most MAX_PLAINTEXT;
        `data` must not point into `buf`)."""
        if n > MAX_PLAINTEXT or self.seq == ~UInt64(0):
            return False
        if self._ctx == 0 and not self._wake():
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

    def seal_to(mut self, dst: Int, content_type: Int, data: Int, n: Int) -> Bool:
        """One protected record of `n` bytes (at most MAX_PLAINTEXT) written
        at `dst`, which has room for `sealed_len(n)` bytes and doesn't
        overlap `data`: encrypted straight from `data`, the content type
        sealed after it from its own byte (`seal` copies the content into
        the record first). False if the AEAD can't (nothing is consumed)."""
        if n > MAX_PLAINTEXT or self.seq == ~UInt64(0):
            return False
        if self._ctx == 0 and not self._wake():
            return False
        var length = n + 1 + AEAD_TAG_LEN
        _write_header(dst, length)
        var nonce = Array[UInt8, IV_LEN + 1](fill=0)
        self._nonce(Int(nonce.unsafe_ptr()))
        nonce[IV_LEN] = UInt8(content_type)  # the extra plaintext byte
        var body = dst + HEADER_LEN
        var tag_len = aead_seal_scatter(
            self._ctx,
            body,
            body + n,
            1 + AEAD_TAG_LEN,
            Int(nonce.unsafe_ptr()),
            IV_LEN,
            data,
            n,
            Int(nonce.unsafe_ptr()) + IV_LEN,
            1,
            dst,
            HEADER_LEN,
        )
        _ = nonce^
        if tag_len != 1 + AEAD_TAG_LEN:
            return False
        self.seq += 1
        return True

    def seal_gather(mut self, dst: Int, content_type: Int, pieces: Int, count: Int, n: Int) -> Bool:
        """One protected record at `dst` (room for `sealed_len(n)`) whose
        content is `count` pieces, (address, length) Int pairs at `pieces`,
        `n` bytes in all (at most MAX_PLAINTEXT): sealed from where they are
        in one pass (a frame's header from one buffer, its payload from a
        cached file), as `seal` would seal them copied together. False if it
        can't (nothing is consumed)."""
        if n > MAX_PLAINTEXT or self.seq == ~UInt64(0) or self._suite == 0:
            return False
        if self.seq == 0:
            return self._seal_first(dst, content_type, pieces, count, n)
        if self._cctx == 0:
            var cipher: Int
            if self._suite == TLS_AES_128_GCM_SHA256:
                cipher = cipher_aes_128_gcm()
            elif self._suite == TLS_AES_256_GCM_SHA384:
                cipher = cipher_aes_256_gcm()
            elif self._suite == TLS_CHACHA20_POLY1305_SHA256:
                cipher = cipher_chacha20_poly1305()
            else:
                return False
            self._cctx = cipher_ctx_new(cipher, self._key)
            if self._cctx == 0:
                return False
        var length = n + 1 + AEAD_TAG_LEN
        _write_header(dst, length)
        var nonce = Array[UInt8, IV_LEN + 1](fill=0)
        self._nonce(Int(nonce.unsafe_ptr()))
        nonce[IV_LEN] = UInt8(content_type)
        var ok = cipher_ctx_nonce(self._cctx, Int(nonce.unsafe_ptr()))
        ok = ok and cipher_ctx_update(self._cctx, 0, dst, HEADER_LEN) >= 0
        var w = dst + HEADER_LEN
        var p = Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=pieces)
        var total = 0
        for k in range(count):
            if not ok:
                break
            var m = p[unsafe_offset=2 * k + 1]
            var got = cipher_ctx_update(self._cctx, w, p[unsafe_offset=2 * k], m)
            ok = got == m
            w += m
            total += m
        if ok:
            ok = total == n and cipher_ctx_update(self._cctx, w, Int(nonce.unsafe_ptr()) + IV_LEN, 1) == 1
            w += 1
        if ok:
            ok = cipher_ctx_finish(self._cctx, w) == AEAD_TAG_LEN
        _ = nonce^
        if not ok:
            return False
        self.seq += 1
        return True

    @no_inline
    def _seal_first(mut self, dst: Int, content_type: Int, pieces: Int, count: Int, n: Int) -> Bool:
        """`seal_gather` for the first record under these keys: its pieces copied
        together at `dst` and sealed there by the AEAD context, as `seal` would.

        The AEAD context has to seal the first record whichever way it is
        sealed. AWS-LC's TLS 1.3 AES-GCM context takes the first nonce it is
        given for sequence number 0 and holds later ones to that order; were
        its first record a later one, because the stream began with records
        sealed here by the other context, it would refuse the third record it
        was given. One copy, once a key."""
        if self._ctx == 0 and not self._wake():
            return False
        var inner = n + 1
        var length = inner + AEAD_TAG_LEN
        _write_header(dst, length)
        var body = dst + HEADER_LEN
        var p = Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=pieces)
        var total = 0
        for k in range(count):
            var m = p[unsafe_offset=2 * k + 1]
            if m < 0 or total + m > n:
                return False
            unsafe_memcpy(
                dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=body + total),
                src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p[unsafe_offset=2 * k]),
                count=m,
            )
            total += m
        if total != n:
            return False
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=body + n)[] = UInt8(content_type)
        var nonce = Array[UInt8, IV_LEN](fill=0)
        self._nonce(Int(nonce.unsafe_ptr()))
        var out_len = aead_seal(self._ctx, body, length, Int(nonce.unsafe_ptr()), IV_LEN, body, inner, dst, HEADER_LEN)
        _ = nonce^
        if out_len != length:
            return False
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
        if self._ctx == 0 and not self._wake():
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
