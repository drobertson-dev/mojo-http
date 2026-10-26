"""Session tickets (RFC 8446 4.6.1): a resumption PSK and what it was for,
sealed so that only this process can read it back.

    ticket = nonce (24) || XChaCha20-Poly1305(version, suite, issued, PSK) || tag (16)

The key is random, made with the TlsConfig and shared by all its workers
(AWS-LC allows that for this AEAD); a restart invalidates every ticket.
Random 24-byte nonces never realistically repeat, however many tickets are
issued. `issued` is monotonic seconds, checked against TICKET_LIFETIME.
Resumption always runs a fresh key exchange (psk_dhe_ke), so a ticket only
authenticates: anyone who could read a ticket could also read the
certificate's private key, which sits in the same memory.
"""

from mojo_http.platform.clock import monotonic_ns

from .crypto import AEAD_TAG_LEN, aead_free, aead_new, aead_open, aead_seal, aead_xchacha20_poly1305, random_bytes, wipe
from .keys import MAX_HASH

comptime TICKET_LIFETIME = 7200
"""Seconds a ticket is valid (RFC 8446 allows up to 7 days)."""
comptime TICKET_NONCE = 24
comptime _VERSION = 1
comptime _PLAIN = 8 + MAX_HASH
"""version (1), suite (2), issued (4), PSK length (1), PSK."""
comptime TICKET_MAX = TICKET_NONCE + _PLAIN + AEAD_TAG_LEN


def now_seconds() -> Int:
    return monotonic_ns() // 1_000_000_000


struct TicketKey(Movable):
    var _ctx: Int

    def __init__(out self) raises:
        var key = Array[UInt8, 32](fill=0)
        var k = Int(key.unsafe_ptr())
        self._ctx = aead_new(aead_xchacha20_poly1305(), k, 32) if random_bytes(k, 32) else 0
        wipe(k, 32)
        _ = key^
        if self._ctx == 0:
            raise Error("session ticket key setup failed")

    def __deinit__(deinit self):
        aead_free(self._ctx)

    def seal(self, suite_id: Int, issued: Int, psk: Int, psk_len: Int, dst: Int) -> Int:
        """A ticket for `psk` (resumption with `suite_id`, issued at
        `issued` seconds) into `dst`, which has room for TICKET_MAX: its
        length, or -1."""
        if psk_len <= 0 or psk_len > MAX_HASH:
            return -1
        var plain = Array[UInt8, _PLAIN](fill=0)
        plain[0] = _VERSION
        plain[1] = UInt8((suite_id >> 8) & 0xFF)
        plain[2] = UInt8(suite_id & 0xFF)
        for i in range(4):
            plain[3 + i] = UInt8((issued >> (24 - 8 * i)) & 0xFF)
        plain[7] = UInt8(psk_len)
        var src = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=psk)
        for i in range(psk_len):
            plain[8 + i] = src[unsafe_offset=i]
        var n = 8 + psk_len
        var p = Int(plain.unsafe_ptr())
        var sealed = -1
        if random_bytes(dst, TICKET_NONCE):
            sealed = aead_seal(self._ctx, dst + TICKET_NONCE, n + AEAD_TAG_LEN, dst, TICKET_NONCE, p, n, 0, 0)
        wipe(p, _PLAIN)
        _ = plain^
        return TICKET_NONCE + sealed if sealed == n + AEAD_TAG_LEN else -1

    def open(self, ticket: Int, ticket_len: Int, now: Int, mut suite_id: Int, psk_dst: Int) -> Int:
        """Read back a ticket this key sealed: the PSK into `psk_dst` (room
        for MAX_HASH) and its suite into `suite_id`. The PSK's length, or
        -1 if the ticket isn't ours, is damaged or has expired."""
        if ticket_len < TICKET_NONCE + 9 + AEAD_TAG_LEN or ticket_len > TICKET_MAX:
            return -1
        var plain = Array[UInt8, _PLAIN + AEAD_TAG_LEN](fill=0)
        var p = Int(plain.unsafe_ptr())
        var n = aead_open(
            self._ctx,
            p,
            _PLAIN + AEAD_TAG_LEN,
            ticket,
            TICKET_NONCE,
            ticket + TICKET_NONCE,
            ticket_len - TICKET_NONCE,
            0,
            0,
        )
        var psk_len = -1
        if n >= 9 and Int(plain[0]) == _VERSION and n == 8 + Int(plain[7]):
            var issued = 0
            for i in range(4):
                issued = issued << 8 | Int(plain[3 + i])
            var age = now - issued
            if age >= 0 and age <= TICKET_LIFETIME:
                suite_id = Int(plain[1]) << 8 | Int(plain[2])
                psk_len = Int(plain[7])
                var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=psk_dst)
                for i in range(psk_len):
                    dst[unsafe_offset=i] = plain[8 + i]
        wipe(p, _PLAIN + AEAD_TAG_LEN)
        _ = plain^
        return psk_len
