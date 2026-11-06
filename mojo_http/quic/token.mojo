"""Address validation tokens (RFC 9000 8.1): what a Retry carries, and what
NEW_TOKEN gives a client for its next connection.

A token is this endpoint's own, sealed with a key the process makes at
start (every worker's endpoint has the same one, so a token works on any
of them) and bound to the client's address:

    kind (1, in clear) | nonce (12) | sealed: issued (8) | ODCID len (1)
    | ODCID | Retry SCID len (1) | Retry SCID | tag (16)

The kind and the address (with the port for a Retry's, which answers this
very datagram; without it for NEW_TOKEN's, which a later connection
presents from another port) are the AEAD's associated data, so a token
moved to another address, or from one kind to the other, doesn't open.

    var key = TokenKey(key_bytes)
    var t = List[UInt8]()
    _ = make_token(key, TOKEN_RETRY, peer, now, odcid, rscid, t)
    var kind = open_token(key, data + h.token, h.token_len, peer, now, odcid, rscid)

A Retry's lasts RETRY_TOKEN_NS, NEW_TOKEN's NEW_TOKEN_NS; neither outlives
the process (its key).
"""

from mojo_http.platform.socket import AF_INET6, SockAddrIn6
from mojo_http.tls.crypto import aead_aes_128_gcm, aead_free, aead_new, aead_open, aead_seal, random_bytes

comptime TOKEN_KEY_LEN = 16
comptime TOKEN_RETRY = 0
"""A Retry's: the client's original Destination Connection ID inside."""
comptime TOKEN_NEW = 1
"""NEW_TOKEN's: the address alone."""
comptime TOKEN_NONE = -1
"""Not one of ours (another server's, or expired, or for elsewhere): as if
the client had sent none."""
comptime TOKEN_BAD_RETRY = -2
"""Says it's a Retry's but doesn't open: the client won't take another
Retry, so the Initial is dropped (RFC 9000 8.1.2 allows it)."""

comptime RETRY_TOKEN_NS = 10_000_000_000
comptime NEW_TOKEN_NS = 24 * 3600 * 1_000_000_000

comptime _NONCE = 12
comptime _TAG = 16
comptime _MAX_CID = 20
comptime _MAX_TOKEN = 1 + _NONCE + 8 + 1 + _MAX_CID + 1 + _MAX_CID + _TAG


@always_inline
def _byte(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


struct TokenKey(Movable):
    """The sealing key's AEAD context (AES-128-GCM)."""

    var ctx: Int

    def __init__(out self, key: Int):
        """From TOKEN_KEY_LEN bytes at `key` (copied in)."""
        self.ctx = aead_new(aead_aes_128_gcm(), key, TOKEN_KEY_LEN)

    def __deinit__(deinit self):
        aead_free(self.ctx)


def _address(kind: Int, peer: Int, mut out: List[UInt8]):
    """The associated data: the kind, the family, the address (and for a
    Retry's the port), from the peer's sockaddr."""
    out.clear()
    out.append(UInt8(kind))
    var sa = Pointer[SockAddrIn6, ImmUntrackedOrigin](unsafe_from_address=peer)
    var six = sa[].family() == Int(AF_INET6)
    out.append(UInt8(6 if six else 4))
    if kind == TOKEN_RETRY:
        out.append(UInt8(_byte(peer + 2)))
        out.append(UInt8(_byte(peer + 3)))
    var at = 8 if six else 4
    var n = 16 if six else 4
    for i in range(n):
        out.append(UInt8(_byte(peer + at + i)))


def make_token(
    key: TokenKey, kind: Int, peer: Int, now: Int, odcid: List[UInt8], rscid: List[UInt8], mut out: List[UInt8]
) -> Bool:
    """A token of `kind` for the client at `peer` into `out`; for a Retry's
    the client's original Destination Connection ID and the Retry's Source
    Connection ID (empty for NEW_TOKEN's)."""
    out.clear()
    if key.ctx == 0 or len(odcid) > _MAX_CID or len(rscid) > _MAX_CID:
        return False
    var plain = List[UInt8](capacity=10 + len(odcid) + len(rscid))
    for i in range(8):
        plain.append(UInt8((now >> (8 * i)) & 0xFF))
    plain.append(UInt8(len(odcid)))
    for i in range(len(odcid)):
        plain.append(odcid[i])
    plain.append(UInt8(len(rscid)))
    for i in range(len(rscid)):
        plain.append(rscid[i])
    var ad = List[UInt8](capacity=20)
    _address(kind, peer, ad)
    out.resize(1 + _NONCE + len(plain) + _TAG, 0)
    out[0] = UInt8(kind)
    var base = Int(out.unsafe_ptr())
    if not random_bytes(base + 1, _NONCE):
        out.clear()
        return False
    var n = aead_seal(
        key.ctx,
        base + 1 + _NONCE,
        len(plain) + _TAG,
        base + 1,
        _NONCE,
        Int(plain.unsafe_ptr()),
        len(plain),
        Int(ad.unsafe_ptr()),
        len(ad),
    )
    _ = plain^
    _ = ad^
    if n != len(out) - 1 - _NONCE:
        out.clear()
        return False
    return True


def open_token(
    key: TokenKey, token: Int, n: Int, peer: Int, now: Int, mut odcid: List[UInt8], mut rscid: List[UInt8]
) -> Int:
    """The kind of the token at `token` (`n` bytes) if it's ours, for this
    address and still good (a Retry's: its two connection IDs into `odcid`
    and `rscid`); TOKEN_NONE or TOKEN_BAD_RETRY if not."""
    odcid.clear()
    rscid.clear()
    if n < 1:
        return TOKEN_NONE
    var kind = _byte(token)
    var bad = TOKEN_BAD_RETRY if kind == TOKEN_RETRY else TOKEN_NONE
    if (kind != TOKEN_RETRY and kind != TOKEN_NEW) or key.ctx == 0:
        return TOKEN_NONE
    if n < 1 + _NONCE + 10 + _TAG or n > _MAX_TOKEN:
        return bad
    var ad = List[UInt8](capacity=20)
    _address(kind, peer, ad)
    var sealed = n - 1 - _NONCE
    var plain = List[UInt8](length=sealed, fill=0)
    var got = aead_open(
        key.ctx,
        Int(plain.unsafe_ptr()),
        sealed,
        token + 1,
        _NONCE,
        token + 1 + _NONCE,
        sealed,
        Int(ad.unsafe_ptr()),
        len(ad),
    )
    _ = ad^
    if got < 10:
        return bad
    var issued = 0
    for i in range(8):
        issued |= Int(plain[i]) << (8 * i)
    var life = RETRY_TOKEN_NS if kind == TOKEN_RETRY else NEW_TOKEN_NS
    if now < issued or now - issued > life:
        return bad
    var at = 8
    var a = Int(plain[at])
    at += 1
    if at + a + 1 > got:
        return bad
    for i in range(a):
        odcid.append(plain[at + i])
    at += a
    var b = Int(plain[at])
    at += 1
    if at + b != got:
        return bad
    for i in range(b):
        rscid.append(plain[at + i])
    if kind == TOKEN_RETRY and (len(odcid) == 0 or len(rscid) == 0):
        return bad
    return kind
