"""Session tickets (RFC 8446 4.6.1): a resumption PSK and what it was for,
sealed so that only this process can read it back.

    ticket = nonce (24) || XChaCha20-Poly1305(version, suite, issued, PSK,
                                              [client certificate]) || tag (16)

The key is random, made with the TlsConfig and shared by all its workers
(AWS-LC allows that for this AEAD); a restart invalidates every ticket.
Random 24-byte nonces never realistically repeat, however many tickets are
issued. `issued` is monotonic seconds, checked against TICKET_LIFETIME.
Resumption always runs a fresh key exchange (psk_dhe_ke), so a ticket only
authenticates: anyone who could read a ticket could also read the
certificate's private key, which sits in the same memory.

A session whose client authenticated with a certificate (mutual TLS) gets
a ticket carrying that certificate (its DER, after the PSK), so a session
resumed from it has the same identity; a ticket without one can't stand in
for it (session.mojo decides). The AEAD covers the length, so what follows
the PSK is the certificate, whole.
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
"""The largest ticket without a client certificate."""
comptime TICKET_CERT_MAX = 8192
"""The largest client certificate (DER) a ticket carries; a session with
a larger one gets no ticket."""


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

    def seal(self, suite_id: Int, issued: Int, psk: Int, psk_len: Int, dst: Int, cert: Int = 0, cert_len: Int = 0) -> Int:
        """A ticket for `psk` (resumption with `suite_id`, issued at
        `issued` seconds) and the client certificate at `cert` (`cert_len`
        bytes, 0 for none) into `dst`, which has room for TICKET_MAX +
        `cert_len`: its length, or -1."""
        if psk_len <= 0 or psk_len > MAX_HASH or cert_len < 0 or cert_len > TICKET_CERT_MAX:
            return -1
        var n = 8 + psk_len + cert_len
        var plain = List[UInt8](length=n, fill=0)  # as long as the certificate it carries
        plain[0] = _VERSION
        plain[1] = UInt8((suite_id >> 8) & 0xFF)
        plain[2] = UInt8(suite_id & 0xFF)
        for i in range(4):
            plain[3 + i] = UInt8((issued >> (24 - 8 * i)) & 0xFF)
        plain[7] = UInt8(psk_len)
        var src = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=psk)
        for i in range(psk_len):
            plain[8 + i] = src[unsafe_offset=i]
        if cert_len > 0:  # (no certificate comes as address 0, which is no pointer)
            var c = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=cert)
            for i in range(cert_len):
                plain[8 + psk_len + i] = c[unsafe_offset=i]
        var p = Int(plain.unsafe_ptr())
        var sealed = -1
        if random_bytes(dst, TICKET_NONCE):
            sealed = aead_seal(self._ctx, dst + TICKET_NONCE, n + AEAD_TAG_LEN, dst, TICKET_NONCE, p, n, 0, 0)
        wipe(p, n)
        _ = plain^
        return TICKET_NONCE + sealed if sealed == n + AEAD_TAG_LEN else -1

    def open(self, ticket: Int, ticket_len: Int, now: Int, mut suite_id: Int, psk_dst: Int) -> Int:
        """Read back a ticket this key sealed: the PSK into `psk_dst` (room
        for MAX_HASH) and its suite into `suite_id`. The PSK's length, or
        -1 if the ticket isn't ours, is damaged or has expired."""
        var cert = List[UInt8]()
        return self.open(ticket, ticket_len, now, suite_id, psk_dst, cert)

    def open(self, ticket: Int, ticket_len: Int, now: Int, mut suite_id: Int, psk_dst: Int, mut cert: List[UInt8]) -> Int:
        """As above, with the client certificate the ticket carries into
        `cert` (empty if none)."""
        cert.clear()
        if ticket_len < TICKET_NONCE + 9 + AEAD_TAG_LEN or ticket_len > TICKET_MAX + TICKET_CERT_MAX:
            return -1
        var room = ticket_len - TICKET_NONCE
        var plain = List[UInt8](length=room, fill=0)
        var p = Int(plain.unsafe_ptr())
        var n = aead_open(self._ctx, p, room, ticket, TICKET_NONCE, ticket + TICKET_NONCE, room, 0, 0)
        var psk_len = -1
        var k = Int(plain[7]) if n >= 8 else 0
        if n >= 9 and Int(plain[0]) == _VERSION and 0 < k <= MAX_HASH and n >= 8 + k:
            var issued = 0
            for i in range(4):
                issued = issued << 8 | Int(plain[3 + i])
            var age = now - issued
            if age >= 0 and age <= TICKET_LIFETIME:
                suite_id = Int(plain[1]) << 8 | Int(plain[2])
                psk_len = k
                var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=psk_dst)
                for i in range(psk_len):
                    dst[unsafe_offset=i] = plain[8 + i]
                for i in range(8 + k, n):
                    cert.append(plain[i])
        wipe(p, room)
        _ = plain^
        return psk_len
