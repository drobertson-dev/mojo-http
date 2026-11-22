# Adapted from mojo-http 7fccec25d4ae66991206f6e208286d2d7caae266.
# Modified for strict bounded parsing, P-256 and HelloRetryRequest support.
"""TLS 1.3 handshake messages, server side: parsing the ClientHello and
choosing the connection's parameters, building the ServerHello.

The ClientHello is untrusted input. Every read goes through `_Reader`,
which never reads past the message and turns any overrun into a sticky
error, and the parser checks the rules of RFC 8446 4.1.2 and 4.2 that a
TLS 1.3-only server depends on. Parsed fields are offsets into the message
(no copies), like the HTTP parser's.

Results and failures are TLS alert codes (RFC 8446 6.2): 0 for success,
otherwise the alert to send.
"""

from .buffer import Packet

# Handshake message types (RFC 8446 4)
comptime HS_CLIENT_HELLO = 1
comptime HS_SERVER_HELLO = 2
comptime HS_NEW_SESSION_TICKET = 4
comptime HS_ENCRYPTED_EXTENSIONS = 8
comptime HS_CERTIFICATE = 11
comptime HS_CERTIFICATE_VERIFY = 15
comptime HS_FINISHED = 20
comptime HS_KEY_UPDATE = 24

# Extension types (RFC 8446 4.2, RFC 6066, RFC 7301)
comptime EXT_SERVER_NAME = 0
comptime EXT_SUPPORTED_GROUPS = 10
comptime EXT_SIGNATURE_ALGORITHMS = 13
comptime EXT_ALPN = 16
comptime EXT_PRE_SHARED_KEY = 41
comptime EXT_EARLY_DATA = 42
comptime EXT_SUPPORTED_VERSIONS = 43
comptime EXT_COOKIE = 44
comptime EXT_PSK_KEY_EXCHANGE_MODES = 45
comptime EXT_KEY_SHARE = 51

comptime TLS13 = 0x0304
comptime GROUP_X25519 = 0x001D
comptime GROUP_SECP256R1 = 0x0017
comptime GROUP_X25519MLKEM768 = 0x11EC

# Signature schemes (RFC 8446 4.2.3)
comptime SIG_ECDSA_SECP256R1_SHA256 = 0x0403
comptime SIG_RSA_PSS_RSAE_SHA256 = 0x0804

# Alerts (RFC 8446 6.2, RFC 7301)
comptime ALERT_CLOSE_NOTIFY = 0
comptime ALERT_UNEXPECTED_MESSAGE = 10
comptime ALERT_BAD_RECORD_MAC = 20
comptime ALERT_RECORD_OVERFLOW = 22
comptime ALERT_HANDSHAKE_FAILURE = 40
comptime ALERT_ILLEGAL_PARAMETER = 47
comptime ALERT_DECODE_ERROR = 50
comptime ALERT_DECRYPT_ERROR = 51
comptime ALERT_PROTOCOL_VERSION = 70
comptime ALERT_INTERNAL_ERROR = 80
comptime ALERT_MISSING_EXTENSION = 109
comptime ALERT_NO_APPLICATION_PROTOCOL = 120

comptime NEED_HELLO_RETRY = -1
"""Not an alert: the client supports a group we use but sent no key share
for it, so the server must ask again with a HelloRetryRequest (for
`Negotiated.group`)."""

comptime _X25519_SHARE = 32
comptime _X25519MLKEM768_SHARE = 1184 + 32
"""ML-KEM-768 encapsulation key and X25519 value (see kex.mojo)."""

comptime MAX_CLIENT_HELLO = 16 * 1024
"""Largest ClientHello accepted (real ones are 0.5-2 KB, about 1.5 KB with a
post-quantum key share)."""
comptime MAX_EXTENSIONS = 64

# Bits for the suites, groups and signature schemes a client offered that
# this server can use.
comptime OFFER_AES_128_GCM = 1
comptime OFFER_AES_256_GCM = 2
comptime OFFER_CHACHA20 = 4
comptime OFFER_GROUP_X25519 = 1
comptime OFFER_GROUP_SECP256R1 = 2
comptime OFFER_GROUP_X25519MLKEM768 = 4
comptime OFFER_SIG_ECDSA_P256 = 1
comptime OFFER_SIG_RSA_PSS_SHA256 = 2


struct _Reader(ImplicitlyCopyable, TrivialRegisterPassable):
    """Bounds-checked big-endian reads over [pos, end) of a message. Any
    read past the end returns 0 and leaves `ok` False for good."""

    var base: Int
    var pos: Int
    var end: Int
    var ok: Bool

    def __init__(out self, base: Int, pos: Int, end: Int):
        self.base = base
        self.pos = pos
        self.end = end
        self.ok = True

    @always_inline
    def _byte(self, i: Int) -> Int:
        return Int(
            Pointer[UInt8, ImmUntrackedOrigin](
                unsafe_from_address=self.base + i
            )[]
        )

    def take(mut self, n: Int) -> Int:
        """Skip `n` bytes; their offset, or -1 past the end."""
        if not self.ok or n < 0 or self.end - self.pos < n:
            self.ok = False
            return -1
        var at = self.pos
        self.pos += n
        return at

    def u8(mut self) -> Int:
        var at = self.take(1)
        return self._byte(at) if at >= 0 else 0

    def u16(mut self) -> Int:
        var at = self.take(2)
        return (self._byte(at) << 8 | self._byte(at + 1)) if at >= 0 else 0

    def u24(mut self) -> Int:
        var at = self.take(3)
        return (
            self._byte(at) << 16 | self._byte(at + 1) << 8 | self._byte(at + 2)
        ) if at >= 0 else 0

    def sub(mut self, len_bytes: Int) -> _Reader:
        """A reader over the next length-prefixed vector (`len_bytes` 1 or
        2); this reader moves past it. A bad length fails both."""
        var n = self.u8() if len_bytes == 1 else self.u16()
        var at = self.take(n)
        var r = _Reader(
            self.base,
            at if at >= 0 else self.pos,
            at + n if at >= 0 else self.pos,
        )
        r.ok = self.ok
        return r

    def done(self) -> Bool:
        return self.ok and self.pos == self.end


@fieldwise_init
struct ClientHello(ImplicitlyCopyable, TrivialRegisterPassable):
    """What the server needs from a ClientHello. Offsets are from the start
    of the handshake message; lengths 0 mean absent."""

    var session_id_off: Int
    var session_id_len: Int
    var suites: Int
    """OFFER_* suite bits."""
    var groups: Int
    """OFFER_GROUP_* bits from supported_groups."""
    var sigs: Int
    """OFFER_SIG_* bits from signature_algorithms."""
    var x25519_share_off: Int
    """The client's 32-byte X25519 key share, or 0."""
    var p256_share_off: Int
    """The client's 65-byte uncompressed P-256 key share, or 0."""
    var groups_off: Int
    var groups_len: Int
    var shares_off: Int
    var shares_len: Int
    var fixed_end: Int
    """End of the fixed hello fields, before the extensions length."""
    var alpn_off: Int
    var alpn_len: Int
    """The ProtocolNameList, if ALPN was offered."""
    var sni_off: Int
    var sni_len: Int
    """The host_name, if SNI was sent."""
    var tls13: Bool
    var saw_key_share: Bool
    var saw_groups: Bool
    var saw_sigs: Bool
    var saw_psk: Bool
    var saw_psk_modes: Bool
    var saw_early_data: Bool
    var quic_params_off: Int
    var quic_params_len: Int
    var saw_quic_params: Bool

    @staticmethod
    def empty() -> Self:
        return Self(
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            False,
            False,
            False,
            False,
            False,
            False,
            False,
            0,
            0,
            False,
        )


def _suite_bit(id: Int) -> Int:
    if id == 0x1301:
        return OFFER_AES_128_GCM
    if id == 0x1302:
        return OFFER_AES_256_GCM
    if id == 0x1303:
        return OFFER_CHACHA20
    return 0


def _group_bit(id: Int) -> Int:
    if id == GROUP_X25519:
        return OFFER_GROUP_X25519
    if id == GROUP_SECP256R1:
        return OFFER_GROUP_SECP256R1
    if id == GROUP_X25519MLKEM768:
        return OFFER_GROUP_X25519MLKEM768
    return 0


def _sig_bit(id: Int) -> Int:
    if id == SIG_ECDSA_SECP256R1_SHA256:
        return OFFER_SIG_ECDSA_P256
    if id == SIG_RSA_PSS_RSAE_SHA256:
        return OFFER_SIG_RSA_PSS_SHA256
    return 0


def parse_client_hello(msg: Int, msg_len: Int, mut ch: ClientHello) -> Int:
    """Parse the handshake message at `msg` (type, 24-bit length, body).
    0, or the alert to send."""
    ch = ClientHello.empty()
    if msg == 0 or msg_len < 4 or msg_len > MAX_CLIENT_HELLO:
        return ALERT_DECODE_ERROR
    var r = _Reader(msg, 0, msg_len)
    if r.u8() != HS_CLIENT_HELLO or r.u24() != msg_len - 4:
        return ALERT_DECODE_ERROR
    if r.u16() != 0x0303:
        return ALERT_ILLEGAL_PARAMETER
    _ = r.take(32)  # random
    var sid = r.sub(1)
    ch.session_id_off = sid.pos
    ch.session_id_len = sid.end - sid.pos
    if ch.session_id_len > 32:
        return ALERT_ILLEGAL_PARAMETER
    var suites = r.sub(2)
    if (
        not suites.ok
        or (suites.end - suites.pos) % 2 != 0
        or suites.end == suites.pos
    ):
        return ALERT_DECODE_ERROR
    while suites.ok and suites.pos < suites.end:
        ch.suites |= _suite_bit(suites.u16())
    var comp = r.sub(1)
    ch.fixed_end = r.pos
    var exts = r.sub(2)
    if not r.done() or not exts.ok:
        return ALERT_DECODE_ERROR
    # TLS 1.3: exactly one compression method, "null".
    if comp.end - comp.pos != 1 or comp.u8() != 0:
        return ALERT_ILLEGAL_PARAMETER
    var seen = Array[Int, MAX_EXTENSIONS](fill=0)
    var count = 0
    while exts.ok and exts.pos < exts.end:
        var ext_type = exts.u16()
        var body = exts.sub(2)
        if not body.ok:
            return ALERT_DECODE_ERROR
        if count == MAX_EXTENSIONS:
            return ALERT_DECODE_ERROR
        for i in range(count):
            if seen[i] == ext_type:
                return ALERT_ILLEGAL_PARAMETER  # each type at most once
        seen[count] = ext_type
        count += 1
        if ext_type == EXT_PRE_SHARED_KEY and exts.pos != exts.end:
            return ALERT_ILLEGAL_PARAMETER  # must be the last extension
        var code = _parse_extension(ext_type, body, ch)
        if code != 0:
            return code
    if not exts.ok:
        return ALERT_DECODE_ERROR
    if not ch.tls13:
        return ALERT_PROTOCOL_VERSION  # no TLS 1.3 offered; 1.2 isn't supported
    if not ch.saw_sigs:
        return ALERT_MISSING_EXTENSION
    if ch.saw_key_share != ch.saw_groups:
        return ALERT_MISSING_EXTENSION  # each requires the other (RFC 8446 9.2)
    if not ch.saw_key_share:
        return (
            ALERT_MISSING_EXTENSION  # no pre-shared keys: (EC)DHE is required
        )
    if ch.saw_psk and not ch.saw_psk_modes:
        return ALERT_MISSING_EXTENSION
    if ch.saw_early_data and not ch.saw_psk:
        return ALERT_ILLEGAL_PARAMETER
    # Every key_share group must occur in supported_groups, including unknown
    # groups; retaining offsets keeps parsing bounded without another allocation.
    var shares = _Reader(msg, ch.shares_off, ch.shares_off + ch.shares_len)
    while shares.pos < shares.end:
        var group = shares.u16()
        _ = shares.sub(2)
        var groups = _Reader(msg, ch.groups_off, ch.groups_off + ch.groups_len)
        var found = False
        while groups.pos < groups.end:
            found = (groups.u16() == group) or found
        if not found:
            return ALERT_ILLEGAL_PARAMETER
    return 0


def _parse_extension(
    ext_type: Int, var body: _Reader, mut ch: ClientHello
) -> Int:
    if ext_type == 0x39:  # quic_transport_parameters (RFC 9001 8.2)
        ch.saw_quic_params = True
        ch.quic_params_off = body.pos
        ch.quic_params_len = body.end - body.pos
        if ch.quic_params_len > 4096:
            return ALERT_DECODE_ERROR
    elif ext_type == EXT_SUPPORTED_VERSIONS:
        var v = body.sub(1)
        if (
            not v.ok
            or not body.done()
            or (v.end - v.pos) % 2 != 0
            or v.end == v.pos
        ):
            return ALERT_DECODE_ERROR
        while v.pos < v.end:
            if v.u16() == TLS13:
                ch.tls13 = True
    elif ext_type == EXT_SUPPORTED_GROUPS:
        var g = body.sub(2)
        if (
            not g.ok
            or not body.done()
            or (g.end - g.pos) % 2 != 0
            or g.end == g.pos
        ):
            return ALERT_DECODE_ERROR
        if g.end - g.pos > 128:
            return ALERT_DECODE_ERROR
        ch.saw_groups = True
        ch.groups_off = g.pos
        ch.groups_len = g.end - g.pos
        while g.pos < g.end:
            ch.groups |= _group_bit(g.u16())
    elif ext_type == EXT_SIGNATURE_ALGORITHMS:
        var s = body.sub(2)
        if (
            not s.ok
            or not body.done()
            or (s.end - s.pos) % 2 != 0
            or s.end == s.pos
        ):
            return ALERT_DECODE_ERROR
        ch.saw_sigs = True
        while s.pos < s.end:
            ch.sigs |= _sig_bit(s.u16())
    elif ext_type == EXT_KEY_SHARE:
        var shares = body.sub(2)
        if not shares.ok or not body.done():
            return ALERT_DECODE_ERROR
        ch.saw_key_share = True
        ch.shares_off = shares.pos
        ch.shares_len = shares.end - shares.pos
        var seen_groups = Array[Int, 16](fill=0)
        var n = 0
        while shares.ok and shares.pos < shares.end:
            var group = shares.u16()
            var key = shares.sub(2)
            if not key.ok or key.end == key.pos:
                return ALERT_DECODE_ERROR
            for i in range(n):
                if seen_groups[i] == group:
                    return ALERT_ILLEGAL_PARAMETER  # one share per group
            if n == 16:
                return ALERT_DECODE_ERROR
            seen_groups[n] = group
            n += 1
            if group == GROUP_X25519:
                if key.end - key.pos != _X25519_SHARE:
                    return ALERT_ILLEGAL_PARAMETER
                ch.x25519_share_off = key.pos
            elif group == GROUP_SECP256R1:
                if key.end - key.pos != 65 or key._byte(key.pos) != 4:
                    return ALERT_ILLEGAL_PARAMETER
                ch.p256_share_off = key.pos
        if not shares.ok:
            return ALERT_DECODE_ERROR
    elif ext_type == EXT_ALPN:
        var list = body.sub(2)
        if not list.ok or not body.done() or list.end == list.pos:
            return ALERT_DECODE_ERROR
        ch.alpn_off = list.pos
        ch.alpn_len = list.end - list.pos
        while list.ok and list.pos < list.end:
            var name = list.sub(1)
            if not name.ok or name.end == name.pos:
                return ALERT_DECODE_ERROR
        if not list.ok:
            return ALERT_DECODE_ERROR
    elif ext_type == EXT_SERVER_NAME:
        var names = body.sub(2)
        if not names.ok or not body.done() or names.end == names.pos:
            return ALERT_DECODE_ERROR
        while names.ok and names.pos < names.end:
            var kind = names.u8()
            var host = names.sub(2)
            if not host.ok or host.end == host.pos:
                return ALERT_DECODE_ERROR
            if kind == 0:  # host_name; at most one (RFC 6066 3)
                if ch.sni_len != 0:
                    return ALERT_ILLEGAL_PARAMETER
                ch.sni_off = host.pos
                ch.sni_len = host.end - host.pos
                if not valid_hostname(body.base + ch.sni_off, ch.sni_len):
                    return ALERT_ILLEGAL_PARAMETER
            else:
                return (
                    ALERT_ILLEGAL_PARAMETER  # this profile only knows host_name
                )
        if not names.ok:
            return ALERT_DECODE_ERROR
    elif ext_type == EXT_PRE_SHARED_KEY:
        ch.saw_psk = True
        var identities = body.sub(2)
        if not identities.ok or identities.pos == identities.end:
            return ALERT_DECODE_ERROR
        var count = 0
        while identities.ok and identities.pos < identities.end:
            var identity = identities.sub(2)
            _ = identities.take(4)  # obfuscated_ticket_age
            count += 1
            if not identities.ok or identity.pos == identity.end or count > 16:
                return ALERT_DECODE_ERROR
        var binders = body.sub(2)
        if not binders.ok or not body.done():
            return ALERT_DECODE_ERROR
        var binder_count = 0
        while binders.ok and binders.pos < binders.end:
            var binder = binders.sub(1)
            binder_count += 1
            if (
                not binder.ok
                or binder.end - binder.pos < 32
                or binder_count > count
            ):
                return ALERT_DECODE_ERROR
        if not binders.ok or binder_count != count:
            return ALERT_ILLEGAL_PARAMETER
    elif ext_type == EXT_PSK_KEY_EXCHANGE_MODES:
        ch.saw_psk_modes = True
        var modes = body.sub(1)
        if not modes.ok or not body.done() or modes.pos == modes.end:
            return ALERT_DECODE_ERROR
    elif ext_type == EXT_EARLY_DATA:
        ch.saw_early_data = True
        # No early data is accepted. Validate its empty offer here; the session
        # may discard only the bounded pre-handshake encrypted records allowed
        # when falling back from a PSK offer to a full handshake.
        if not body.done():
            return ALERT_DECODE_ERROR
    elif ext_type == EXT_COOKIE:
        # This server never issues cookies, so an unsolicited one is invalid.
        return ALERT_ILLEGAL_PARAMETER
    # Unknown extensions are ignored. PSKs are never selected, and early data
    # is never exposed to the application.
    return 0


@fieldwise_init
struct Negotiated(ImplicitlyCopyable, TrivialRegisterPassable):
    """The parameters the server chose for a connection."""

    var suite: Int
    """IANA code of the cipher suite."""
    var group: Int
    """The key exchange group (also the one to ask for on NEED_HELLO_RETRY)."""
    var share_off: Int
    var share_len: Int
    """The client's key share for `group`, offset into the message."""
    var sig_scheme: Int
    var alpn_off: Int
    var alpn_len: Int
    """The chosen protocol name, or length 0 when the client sent no ALPN."""


def negotiate(
    msg: Int,
    ch: ClientHello,
    cert_sig_scheme: Int,
    alpn_preference: StringSpan,
    mut chosen: Negotiated,
) -> Int:
    """Choose the suite (AES-128-GCM, then ChaCha20-Poly1305, then
    AES-256-GCM), the key exchange (an offered X25519 share, then P-256), the certificate's signature scheme and an
    ALPN protocol from `alpn_preference` (a ProtocolNameList in wire format,
    most preferred first). 0, NEED_HELLO_RETRY, or the alert to send."""
    chosen = Negotiated(0, 0, 0, 0, 0, 0, 0)
    if not valid_alpn_preference(alpn_preference):
        return ALERT_INTERNAL_ERROR
    if ch.suites & OFFER_AES_128_GCM:
        chosen.suite = 0x1301
    elif ch.suites & OFFER_CHACHA20:
        chosen.suite = 0x1303
    elif ch.suites & OFFER_AES_256_GCM:
        chosen.suite = 0x1302
    else:
        return ALERT_HANDSHAKE_FAILURE
    if (
        _sig_bit(cert_sig_scheme) == 0
        or (ch.sigs & _sig_bit(cert_sig_scheme)) == 0
    ):
        return ALERT_HANDSHAKE_FAILURE
    chosen.sig_scheme = cert_sig_scheme
    if ch.alpn_len > 0:
        var found = _choose_alpn(msg, ch, alpn_preference, chosen)
        if not found:
            return ALERT_NO_APPLICATION_PROTOCOL
    if ch.x25519_share_off != 0:
        chosen.group = GROUP_X25519
        chosen.share_off = ch.x25519_share_off
        chosen.share_len = _X25519_SHARE
        return 0
    if ch.p256_share_off != 0:
        chosen.group = GROUP_SECP256R1
        chosen.share_off = ch.p256_share_off
        chosen.share_len = 65
        return 0
    if ch.groups & OFFER_GROUP_X25519:
        chosen.group = GROUP_X25519
        return NEED_HELLO_RETRY
    if ch.groups & OFFER_GROUP_SECP256R1:
        chosen.group = GROUP_SECP256R1
        return NEED_HELLO_RETRY
    return ALERT_HANDSHAKE_FAILURE


def _choose_alpn(
    msg: Int, ch: ClientHello, preference: StringSpan, mut chosen: Negotiated
) -> Bool:
    """The first protocol in our preference that the client also offered.
    Both lists were validated (the client's by the parser)."""
    var pref = preference.as_bytes()
    var p = 0
    while p < len(pref):
        var plen = Int(pref[p])
        var c = ch.alpn_off
        while c < ch.alpn_off + ch.alpn_len:
            var clen = Int(
                Pointer[UInt8, ImmUntrackedOrigin](
                    unsafe_from_address=msg + c
                )[]
            )
            if clen == plen:
                var same = True
                for i in range(plen):
                    var cb = Pointer[UInt8, ImmUntrackedOrigin](
                        unsafe_from_address=msg + c + 1 + i
                    )[]
                    if cb != pref[p + 1 + i]:
                        same = False
                if same:
                    chosen.alpn_off = c + 1
                    chosen.alpn_len = clen
                    return True
            c += 1 + clen
        p += 1 + plen
    return False


def build_server_hello(
    mut buf: Packet,
    random: Int,
    session_id: Int,
    session_id_len: Int,
    suite: Int,
    group: Int,
    share: Int,
    share_len: Int,
):
    """Append a ServerHello (RFC 8446 4.1.3) selecting TLS 1.3, `suite` and
    `group` with the server's key share, echoing the client's legacy session
    id."""
    var key_share_len = 4 + share_len
    var body_len = (
        2 + 32 + 1 + session_id_len + 2 + 1 + 2 + (4 + key_share_len) + (4 + 2)
    )
    buf.append_byte(UInt8(HS_SERVER_HELLO))
    _append_u24(buf, body_len)
    _append_u16(buf, 0x0303)  # legacy_version
    buf.append(random, 32)
    buf.append_byte(UInt8(session_id_len))
    buf.append(session_id, session_id_len)
    _append_u16(buf, suite)
    buf.append_byte(0)  # legacy_compression_method
    _append_u16(buf, (4 + key_share_len) + (4 + 2))
    _append_u16(buf, EXT_KEY_SHARE)
    _append_u16(buf, key_share_len)
    _append_u16(buf, group)
    _append_u16(buf, share_len)
    buf.append(share, share_len)
    _append_u16(buf, EXT_SUPPORTED_VERSIONS)
    _append_u16(buf, 2)
    _append_u16(buf, TLS13)


def _append_u16(mut buf: Packet, v: Int):
    buf.append_byte(UInt8((v >> 8) & 0xFF))
    buf.append_byte(UInt8(v & 0xFF))


def _append_u24(mut buf: Packet, v: Int):
    buf.append_byte(UInt8((v >> 16) & 0xFF))
    _append_u16(buf, v & 0xFFFF)


# --------------------------------------------------------------------------
# The rest of the server's first flight (sent encrypted)
# --------------------------------------------------------------------------


def build_encrypted_extensions(
    mut buf: Packet,
    alpn: Int,
    alpn_len: Int,
    sni_accepted: Bool = False,
    quic_params: Int = 0,
    quic_params_len: Int = -1,
):
    """EncryptedExtensions (RFC 8446 4.3.1), carrying the chosen ALPN
    protocol when there is one (`alpn_len` > 0)."""
    var exts_len = (0 if alpn_len == 0 else 4 + 2 + 1 + alpn_len) + (
        4 if sni_accepted else 0
    )
    if quic_params_len >= 0:
        exts_len += 4 + quic_params_len
    buf.append_byte(UInt8(HS_ENCRYPTED_EXTENSIONS))
    _append_u24(buf, 2 + exts_len)
    _append_u16(buf, exts_len)
    if sni_accepted:
        _append_u16(buf, EXT_SERVER_NAME)
        _append_u16(buf, 0)
    if alpn_len > 0:
        _append_u16(buf, EXT_ALPN)
        _append_u16(buf, 2 + 1 + alpn_len)
        _append_u16(buf, 1 + alpn_len)
        buf.append_byte(UInt8(alpn_len))
        buf.append(alpn, alpn_len)

    if quic_params_len >= 0:
        _append_u16(buf, 0x39)
        _append_u16(buf, quic_params_len)
        buf.append(quic_params, quic_params_len)


def build_certificate(mut buf: Packet, chain: List[List[UInt8]]):
    """Certificate (RFC 8446 4.4.2): an empty request context, then each
    DER certificate (leaf first) with no per-certificate extensions."""
    var list_len = 0
    for cert in chain:
        list_len += 3 + len(cert) + 2
    buf.append_byte(UInt8(HS_CERTIFICATE))
    _append_u24(buf, 1 + 3 + list_len)
    buf.append_byte(0)  # certificate_request_context
    _append_u24(buf, list_len)
    for cert in chain:
        _append_u24(buf, len(cert))
        buf.append(Int(cert.unsafe_ptr()), len(cert))
        _append_u16(buf, 0)  # extensions


comptime _SERVER_VERIFY_CONTEXT = "TLS 1.3, server CertificateVerify"


def certificate_verify_input(
    dst: Int, transcript_hash: Int, hash_len: Int
) -> Int:
    """What the server signs (RFC 8446 4.4.3): 64 spaces, the context
    string, a zero byte, the transcript hash. Its length (at most
    64 + 33 + 1 + 48 = 146 bytes) in `dst`."""
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst)
    for i in range(64):
        p[unsafe_offset=i] = 0x20
    var ctx = _SERVER_VERIFY_CONTEXT.as_bytes()
    for i in range(len(ctx)):
        p[unsafe_offset=64 + i] = ctx[i]
    p[unsafe_offset=64 + len(ctx)] = 0
    var h = Pointer[UInt8, ImmUntrackedOrigin](
        unsafe_from_address=transcript_hash
    )
    for i in range(hash_len):
        p[unsafe_offset=65 + len(ctx) + i] = h[unsafe_offset=i]
    return 65 + len(ctx) + hash_len


def build_certificate_verify(
    mut buf: Packet, scheme: Int, sig: Int, sig_len: Int
):
    """CertificateVerify (RFC 8446 4.4.3)."""
    buf.append_byte(UInt8(HS_CERTIFICATE_VERIFY))
    _append_u24(buf, 2 + 2 + sig_len)
    _append_u16(buf, scheme)
    _append_u16(buf, sig_len)
    buf.append(sig, sig_len)


def build_finished(mut buf: Packet, verify_data: Int, n: Int):
    """Finished (RFC 8446 4.4.4)."""
    buf.append_byte(UInt8(HS_FINISHED))
    _append_u24(buf, n)
    buf.append(verify_data, n)


comptime ALERT_UNRECOGNIZED_NAME = 112
comptime EXT_PADDING = 21
comptime HS_MESSAGE_HASH = 254
comptime HELLO_RETRY_RANDOM_HEX = (
    "cf21ad74e59a6111be1d8c021e65b891c2a211167abb8c5e079e09e2c8a8339c"
)


def valid_alpn_preference(preference: StringSpan) -> Bool:
    var b = preference.as_bytes()
    if len(b) > 1024:
        return False
    var at = 0
    while at < len(b):
        var n = Int(b[at])
        if n == 0 or n > len(b) - at - 1:
            return False
        for i in range(n):
            if not (33 <= Int(b[at + 1 + i]) <= 126):
                return False  # local HTTP protocol names use visible ASCII
        var earlier = 0
        while earlier < at:
            var count = Int(b[earlier])
            if count == n:
                var same = True
                for i in range(n):
                    same = same and b[earlier + 1 + i] == b[at + 1 + i]
                if same:
                    return False
            earlier += count + 1
        at += n + 1
    return at == len(b)


def valid_hostname(address: Int, count: Int) -> Bool:
    if count < 1 or count > 253 or address == 0:
        return False
    var bytes = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=address)
    var label = 0
    var previous = 0
    for i in range(count):
        var c = Int(bytes[unsafe_offset=i])
        if c == 46:
            if label == 0 or previous == 45:
                return False
            label = 0
        else:
            if not (
                65 <= c <= 90 or 97 <= c <= 122 or 48 <= c <= 57 or c == 45
            ):
                return False
            if label == 0 and c == 45:
                return False
            label += 1
            if label > 63:
                return False
        previous = c
    return label > 0 and previous != 45


def hostname_matches(address: Int, count: Int, expected: StringSpan) -> Bool:
    if count != expected.byte_length():
        return False
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=address)
    var b = expected.as_bytes()
    for i in range(count):
        var x = Int(p[unsafe_offset=i])
        var y = Int(b[i])
        if 65 <= x <= 90:
            x += 32
        if 65 <= y <= 90:
            y += 32
        if x != y:
            return False
    return True


def build_hello_retry(
    mut buf: Packet, session: Int, session_len: Int, suite: Int, group: Int
):
    buf.append_byte(UInt8(HS_SERVER_HELLO))
    _append_u24(buf, 2 + 32 + 1 + session_len + 2 + 1 + 2 + 6 + 6)
    _append_u16(buf, 0x0303)
    # String escape code points are UTF-8 encoded; append the RFC bytes.
    var random = HELLO_RETRY_RANDOM_HEX.as_bytes()
    for i in range(32):
        var a = Int(random[i * 2])
        var b = Int(random[i * 2 + 1])
        var hi = a - 48 if a <= 57 else a - 87
        var lo = b - 48 if b <= 57 else b - 87
        buf.append_byte(UInt8(hi * 16 + lo))
    buf.append_byte(UInt8(session_len))
    buf.append(session, session_len)
    _append_u16(buf, suite)
    buf.append_byte(0)
    _append_u16(buf, 12)
    _append_u16(buf, EXT_SUPPORTED_VERSIONS)
    _append_u16(buf, 2)
    _append_u16(buf, TLS13)
    _append_u16(buf, EXT_KEY_SHARE)
    _append_u16(buf, 2)
    _append_u16(buf, group)


def hello_invariant(msg: Int, ch: ClientHello, mut out: Packet):
    """Serialize fields which a retry must preserve (RFC 8446 4.1.2).

    PSKs are ignored because this profile never selects one. The session
    separately requires exactly the requested share and no second early_data.
    """
    out.clear()
    out.append(msg + 4, ch.fixed_end - 4)
    # The input has already passed parse_client_hello. Patch 0021 preserves
    # the reader's storage across the partial end-field update below.
    var exts = _Reader(msg, ch.fixed_end, MAX_CLIENT_HELLO)
    var n = exts.u16()
    exts.end = exts.pos + n
    while exts.pos < exts.end:
        var start = exts.pos
        var kind = exts.u16()
        _ = exts.sub(2)
        if kind == EXT_KEY_SHARE:
            # Retry replaces the share contents, not its extension position.
            out.append(msg + start, 2)
        elif kind not in (
            EXT_PRE_SHARED_KEY,
            EXT_EARLY_DATA,
            EXT_PADDING,
        ):
            out.append(msg + start, exts.pos - start)
