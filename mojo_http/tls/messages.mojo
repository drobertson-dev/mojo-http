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

from mojo_http.http.buffer import ByteBuf

from .crypto import HashState, sha256

# Handshake message types (RFC 8446 4)
comptime HS_CLIENT_HELLO = 1
comptime HS_SERVER_HELLO = 2
comptime HS_NEW_SESSION_TICKET = 4
comptime HS_ENCRYPTED_EXTENSIONS = 8
comptime HS_CERTIFICATE = 11
comptime HS_CERTIFICATE_REQUEST = 13
comptime HS_CERTIFICATE_VERIFY = 15
comptime HS_FINISHED = 20
comptime HS_KEY_UPDATE = 24

# Extension types (RFC 8446 4.2, RFC 6066, RFC 7301)
comptime EXT_SERVER_NAME = 0
comptime EXT_SUPPORTED_GROUPS = 10
comptime EXT_SIGNATURE_ALGORITHMS = 13
comptime EXT_ALPN = 16
comptime EXT_PRE_SHARED_KEY = 41
comptime EXT_CERTIFICATE_AUTHORITIES = 47
comptime EXT_EARLY_DATA = 42
comptime EXT_SUPPORTED_VERSIONS = 43
comptime EXT_COOKIE = 44
comptime EXT_PSK_KEY_EXCHANGE_MODES = 45
comptime EXT_KEY_SHARE = 51
comptime EXT_PADDING = 21
comptime EXT_QUIC_TRANSPORT_PARAMETERS = 57
"""quic_transport_parameters (RFC 9001 8.2)."""

comptime TLS13 = 0x0304
comptime GROUP_X25519 = 0x001D
comptime GROUP_SECP256R1 = 0x0017
comptime GROUP_X25519MLKEM768 = 0x11EC

# Signature schemes (RFC 8446 4.2.3)
comptime SIG_ECDSA_SECP256R1_SHA256 = 0x0403
comptime SIG_ECDSA_SECP384R1_SHA384 = 0x0503
comptime SIG_RSA_PSS_RSAE_SHA256 = 0x0804
comptime SIG_RSA_PSS_RSAE_SHA384 = 0x0805
comptime SIG_RSA_PSS_RSAE_SHA512 = 0x0806

# Alerts (RFC 8446 6.2, RFC 7301)
comptime ALERT_CLOSE_NOTIFY = 0
comptime ALERT_UNEXPECTED_MESSAGE = 10
comptime ALERT_BAD_RECORD_MAC = 20
comptime ALERT_RECORD_OVERFLOW = 22
comptime ALERT_HANDSHAKE_FAILURE = 40
comptime ALERT_BAD_CERTIFICATE = 42
comptime ALERT_UNSUPPORTED_CERTIFICATE = 43
comptime ALERT_CERTIFICATE_REVOKED = 44
comptime ALERT_CERTIFICATE_EXPIRED = 45
comptime ALERT_CERTIFICATE_UNKNOWN = 46
comptime ALERT_ILLEGAL_PARAMETER = 47
comptime ALERT_UNKNOWN_CA = 48
comptime ALERT_DECODE_ERROR = 50
comptime ALERT_DECRYPT_ERROR = 51
comptime ALERT_PROTOCOL_VERSION = 70
comptime ALERT_INTERNAL_ERROR = 80
comptime ALERT_MISSING_EXTENSION = 109
comptime ALERT_UNSUPPORTED_EXTENSION = 110
comptime ALERT_CERTIFICATE_REQUIRED = 116
comptime ALERT_NO_APPLICATION_PROTOCOL = 120

comptime NEED_HELLO_RETRY = -1
"""Not an alert: the client supports a group we use but sent no key share
for it, so the server must ask again with a HelloRetryRequest (for
`Negotiated.group`)."""

comptime _X25519_SHARE = 32
comptime _X25519MLKEM768_SHARE = 1184 + 32
"""ML-KEM-768 encapsulation key and X25519 value (see kex.mojo)."""
comptime _P256_SHARE = 65
"""An uncompressed point: 0x04, x, y."""

comptime MAX_CLIENT_HELLO = 128 * 1024
"""Largest ClientHello accepted (OpenSSL's limit is about the same). Real
ones are 0.5-2 KB (about 1.5 KB with a post-quantum key share); conformance
suites send up to 64 KB extensions full of unknown values, which must be
skipped, not refused."""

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
comptime OFFER_SIG_RSA_PSS_SHA384 = 4
comptime OFFER_SIG_RSA_PSS_SHA512 = 8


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
        return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=self.base + i)[])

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
        return (self._byte(at) << 16 | self._byte(at + 1) << 8 | self._byte(at + 2)) if at >= 0 else 0

    def sub(mut self, len_bytes: Int) -> _Reader:
        """A reader over the next length-prefixed vector (`len_bytes` 1 or
        2); this reader moves past it. A bad length fails both."""
        var n = self.u8() if len_bytes == 1 else self.u16()
        var at = self.take(n)
        var r = _Reader(self.base, at if at >= 0 else self.pos, at + n if at >= 0 else self.pos)
        r.ok = self.ok
        return r

    def done(self) -> Bool:
        return self.ok and self.pos == self.end


struct ExtensionTypes:
    """The extension types met so far in one message, a bit each: whether
    one is repeated is known as it is met, in one pass however many
    extensions the message has."""

    var bits: Array[UInt64, 1024]
    var looked: Int
    """The lookups made: one for each type asked about, whatever came
    before it (the tests count them)."""

    def __init__(out self):
        self.bits = Array[UInt64, 1024](fill=0)
        self.looked = 0

    @always_inline
    def first(mut self, kind: Int) -> Bool:
        """Note the type `kind` (16 bits): whether this is its first time."""
        self.looked += 1
        var bit = UInt64(1) << UInt64(kind & 63)
        if (self.bits[(kind >> 6) & 1023] & bit) != 0:
            return False
        self.bits[(kind >> 6) & 1023] |= bit
        return True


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
    var hybrid_share_off: Int
    """The client's 1216-byte X25519MLKEM768 key share, or 0."""
    var p256_share_off: Int
    """The client's 65-byte P-256 key share, or 0."""
    var psk_modes: Bool
    """psk_key_exchange_modes was sent."""
    var psk_dhe: Bool
    """psk_key_exchange_modes offered psk_dhe_ke (resumption with a fresh
    key exchange; the only mode this server accepts)."""
    var psk_identities_off: Int
    var psk_identities_len: Int
    """The PskIdentity list of pre_shared_key, if offered."""
    var psk_binders_off: Int
    """Where the binders list (with its length) starts: the ClientHello is
    hashed up to here for the binders (RFC 8446 4.2.11.2)."""
    var psk_binders_len: Int
    var early_data: Bool
    """early_data offered: 0-RTT data may follow, to be skipped."""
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
    var quic_params_off: Int
    var quic_params_len: Int
    """The body of quic_transport_parameters, if sent (`saw_quic_params`)."""
    var saw_quic_params: Bool

    @staticmethod
    def empty() -> Self:
        return Self(
            0, 0, 0, 0, 0, 0, 0, 0, False, False, 0, 0, 0, 0, False, 0, 0, 0, 0, False, False, False, False, 0, 0, False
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
    if id == SIG_RSA_PSS_RSAE_SHA384:
        return OFFER_SIG_RSA_PSS_SHA384
    if id == SIG_RSA_PSS_RSAE_SHA512:
        return OFFER_SIG_RSA_PSS_SHA512
    return 0


def parse_client_hello(msg: Int, msg_len: Int, mut ch: ClientHello) -> Int:
    """Parse the handshake message at `msg` (type, 24-bit length, body).
    0, or the alert to send."""
    ch = ClientHello.empty()
    if msg_len > MAX_CLIENT_HELLO:
        return ALERT_DECODE_ERROR
    var r = _Reader(msg, 0, msg_len)
    if r.u8() != HS_CLIENT_HELLO or r.u24() != msg_len - 4:
        return ALERT_DECODE_ERROR
    # legacy_version: 1.3 negotiates through supported_versions, but SSL 3.0
    # and below must be refused (RFC 8446 D.5).
    if r.u16() < 0x0301:
        return ALERT_PROTOCOL_VERSION
    _ = r.take(32)  # random
    var sid = r.sub(1)
    ch.session_id_off = sid.pos
    ch.session_id_len = sid.end - sid.pos
    if ch.session_id_len > 32:
        return ALERT_DECODE_ERROR  # legacy_session_id<0..32>
    var suites = r.sub(2)
    if not suites.ok or (suites.end - suites.pos) % 2 != 0 or suites.end == suites.pos:
        return ALERT_DECODE_ERROR
    while suites.ok and suites.pos < suites.end:
        ch.suites |= _suite_bit(suites.u16())
    var comp = r.sub(1)
    if r.ok and r.pos == r.end:
        return ALERT_PROTOCOL_VERSION  # no extensions, so no TLS 1.3
    var exts = r.sub(2)
    if not r.done() or not exts.ok:
        return ALERT_DECODE_ERROR
    # TLS 1.3: exactly one compression method, "null".
    if comp.end - comp.pos != 1 or comp.u8() != 0:
        return ALERT_ILLEGAL_PARAMETER
    var seen = ExtensionTypes()
    var groups_ext = _Reader(msg, 0, 0)
    var shares_ext = _Reader(msg, 0, 0)
    while exts.ok and exts.pos < exts.end:
        var ext_type = exts.u16()
        var body = exts.sub(2)
        if not body.ok:
            return ALERT_DECODE_ERROR
        if not seen.first(ext_type):
            return ALERT_DECODE_ERROR  # each type at most once (as BoringSSL answers)
        if ext_type == EXT_PRE_SHARED_KEY and exts.pos != exts.end:
            return ALERT_ILLEGAL_PARAMETER  # must be the last extension
        if ext_type == EXT_SUPPORTED_GROUPS:
            groups_ext = body
        elif ext_type == EXT_KEY_SHARE:
            shares_ext = body
        elif ext_type == EXT_QUIC_TRANSPORT_PARAMETERS:
            ch.quic_params_off = body.pos
            ch.quic_params_len = body.end - body.pos
            ch.saw_quic_params = True
        var code = _parse_extension(ext_type, body, ch)
        if code != 0:
            return code
    if not exts.ok:
        return ALERT_DECODE_ERROR
    if ch.saw_key_share and ch.saw_groups and not _shares_match_groups(shares_ext, groups_ext):
        return ALERT_ILLEGAL_PARAMETER
    if not ch.tls13:
        return ALERT_PROTOCOL_VERSION  # no TLS 1.3 offered; 1.2 isn't supported
    if not ch.saw_sigs:
        return ALERT_MISSING_EXTENSION
    if ch.saw_key_share != ch.saw_groups:
        return ALERT_MISSING_EXTENSION  # each requires the other (RFC 8446 9.2)
    if not ch.saw_key_share:
        return ALERT_MISSING_EXTENSION  # no pre-shared keys: (EC)DHE is required
    if ch.psk_identities_len > 0 and not ch.psk_modes:
        return ALERT_MISSING_EXTENSION  # a PSK needs psk_key_exchange_modes (RFC 8446 4.2.9)
    return 0


def hello_retry_digest(msg: Int, msg_len: Int, dst: Int) -> Bool:
    """SHA-256 of what a ClientHello must keep after a HelloRetryRequest
    (RFC 8446 4.1.2): everything but the key shares, early_data, cookie,
    pre_shared_key and padding, which may change. For an already parsed
    hello; 32 bytes into `dst`."""
    var r = _Reader(msg, 4, msg_len)
    _ = r.u16()
    _ = r.take(32)
    _ = r.sub(1)
    _ = r.sub(2)
    _ = r.sub(1)
    var fixed_end = r.pos
    var h = HashState()
    var ok = h.start(sha256()) and h.update(msg + 4, fixed_end - 4)
    var exts = r.sub(2)
    while ok and exts.ok and exts.pos < exts.end:
        var start = exts.pos
        var ext_type = exts.u16()
        _ = exts.sub(2)
        if ext_type == EXT_KEY_SHARE:
            ok = h.update(msg + start, 2)  # its place stays; the shares change
        elif ext_type != EXT_EARLY_DATA and ext_type != EXT_COOKIE and ext_type != EXT_PRE_SHARED_KEY and ext_type != EXT_PADDING:
            ok = h.update(msg + start, exts.pos - start)
    return ok and h.current(dst) == 32


def _shares_match_groups(shares_ext: _Reader, groups_ext: _Reader) -> Bool:
    """Each key share is for a group in supported_groups, at most one per
    group (RFC 8446 4.2.8). One bit per group: linear in the lists' sizes.
    Both extensions were validated already."""
    var shares = shares_ext
    var groups = groups_ext
    var offered = Array[UInt64, 1024](fill=0)
    var g = groups.sub(2)
    while g.ok and g.pos < g.end:
        var id = g.u16()
        offered[id >> 6] |= UInt64(1) << UInt64(id & 63)
    var list = shares.sub(2)
    while list.ok and list.pos < list.end:
        var id = list.u16()
        _ = list.sub(2)
        var bit = UInt64(1) << UInt64(id & 63)
        if (offered[id >> 6] & bit) == 0:
            return False  # not offered, or a second share for it
        offered[id >> 6] &= ~bit
    return True


def _parse_extension(ext_type: Int, extension: _Reader, mut ch: ClientHello) -> Int:
    # A local copy, not a `var` argument: with optimization on, a second
    # `sub` on a mutated `var` argument here read a stale copy (probes/p19).
    var body = extension
    if ext_type == EXT_SUPPORTED_VERSIONS:
        var v = body.sub(1)
        if not v.ok or not body.done() or (v.end - v.pos) % 2 != 0 or v.end == v.pos:
            return ALERT_DECODE_ERROR
        while v.pos < v.end:
            if v.u16() == TLS13:
                ch.tls13 = True
    elif ext_type == EXT_SUPPORTED_GROUPS:
        var g = body.sub(2)
        if not g.ok or not body.done() or (g.end - g.pos) % 2 != 0 or g.end == g.pos:
            return ALERT_DECODE_ERROR
        ch.saw_groups = True
        while g.pos < g.end:
            ch.groups |= _group_bit(g.u16())
    elif ext_type == EXT_SIGNATURE_ALGORITHMS:
        var s = body.sub(2)
        if not s.ok or not body.done() or (s.end - s.pos) % 2 != 0 or s.end == s.pos:
            return ALERT_DECODE_ERROR
        ch.saw_sigs = True
        while s.pos < s.end:
            ch.sigs |= _sig_bit(s.u16())
    elif ext_type == EXT_KEY_SHARE:
        var shares = body.sub(2)
        if not shares.ok or not body.done():
            return ALERT_DECODE_ERROR
        ch.saw_key_share = True
        while shares.ok and shares.pos < shares.end:
            var group = shares.u16()
            var key = shares.sub(2)
            if not key.ok:
                return ALERT_DECODE_ERROR
            if key.end == key.pos:
                return ALERT_ILLEGAL_PARAMETER  # no key: wrong size for any group
            # (A second share for one group is refused with the groups check.)
            if group == GROUP_X25519:
                if key.end - key.pos != _X25519_SHARE:
                    return ALERT_ILLEGAL_PARAMETER
                ch.x25519_share_off = key.pos
            elif group == GROUP_X25519MLKEM768:
                if key.end - key.pos != _X25519MLKEM768_SHARE:
                    return ALERT_ILLEGAL_PARAMETER
                ch.hybrid_share_off = key.pos
            elif group == GROUP_SECP256R1:
                if key.end - key.pos != _P256_SHARE:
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
        if not names.ok:
            return ALERT_DECODE_ERROR
    elif ext_type == EXT_EARLY_DATA:
        if not body.done():
            return ALERT_DECODE_ERROR  # empty in a ClientHello
        ch.early_data = True
    elif ext_type == EXT_PSK_KEY_EXCHANGE_MODES:
        var modes = body.sub(1)
        if not modes.ok or not body.done() or modes.end == modes.pos:
            return ALERT_DECODE_ERROR
        ch.psk_modes = True
        while modes.pos < modes.end:
            if modes.u8() == 1:  # psk_dhe_ke
                ch.psk_dhe = True
    elif ext_type == EXT_PRE_SHARED_KEY:
        var ids = body.sub(2)
        if not ids.ok or ids.end == ids.pos:
            return ALERT_DECODE_ERROR
        ch.psk_identities_off = ids.pos
        ch.psk_identities_len = ids.end - ids.pos
        var n_ids = 0
        while ids.ok and ids.pos < ids.end:
            var identity = ids.sub(2)
            _ = ids.take(4)  # obfuscated_ticket_age
            if not identity.ok or identity.end == identity.pos:
                return ALERT_DECODE_ERROR
            n_ids += 1
        if not ids.ok:
            return ALERT_DECODE_ERROR
        ch.psk_binders_off = body.pos
        var binders = body.sub(2)
        if not binders.ok or not body.done():
            return ALERT_DECODE_ERROR
        var n_binders = 0
        while binders.ok and binders.pos < binders.end:
            var b = binders.sub(1)
            if not b.ok or b.end == b.pos:
                return ALERT_DECODE_ERROR
            n_binders += 1  # (a wrong length fails the binder check: decrypt_error)
        if not binders.ok or n_binders == 0:
            return ALERT_DECODE_ERROR
        if n_binders != n_ids:
            return ALERT_ILLEGAL_PARAMETER  # one binder per identity
        ch.psk_binders_len = binders.end - ch.psk_binders_off
    # Everything else (GREASE, cookies, ...) is ignored: unknown extensions
    # must be skipped.
    return 0


@fieldwise_init
struct GroupPrefs(ImplicitlyCopyable, TrivialRegisterPassable):
    """The server's key exchange groups, most preferred first (0 = none)."""

    var first: Int
    var second: Int
    var third: Int

    @staticmethod
    def default() -> Self:
        return Self(GROUP_X25519MLKEM768, GROUP_X25519, GROUP_SECP256R1)

    def at(self, i: Int) -> Int:
        if i == 0:
            return self.first
        return self.second if i == 1 else self.third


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
    groups: GroupPrefs = GroupPrefs.default(),
    sig_mask: Int = -1,
) -> Int:
    """Choose the suite (AES-128-GCM, then ChaCha20-Poly1305, then
    AES-256-GCM), the key exchange (the first of `groups` the client sent a
    share for; with none, a HelloRetryRequest for the first of them it
    supports), the certificate's signature scheme (among the OFFER_SIG bits
    in `sig_mask`) and an
    ALPN protocol from `alpn_preference` (a ProtocolNameList in wire format,
    most preferred first). 0, NEED_HELLO_RETRY, or the alert to send."""
    chosen = Negotiated(0, 0, 0, 0, 0, 0, 0)
    if ch.suites & OFFER_AES_128_GCM:
        chosen.suite = 0x1301
    elif ch.suites & OFFER_CHACHA20:
        chosen.suite = 0x1303
    elif ch.suites & OFFER_AES_256_GCM:
        chosen.suite = 0x1302
    else:
        return ALERT_HANDSHAKE_FAILURE
    var sigs = ch.sigs & sig_mask
    if cert_sig_scheme == SIG_RSA_PSS_RSAE_SHA256:
        # An RSA key signs RSA-PSS with SHA-256, -384 or -512: the first of
        # those the client takes.
        if sigs & OFFER_SIG_RSA_PSS_SHA256:
            chosen.sig_scheme = SIG_RSA_PSS_RSAE_SHA256
        elif sigs & OFFER_SIG_RSA_PSS_SHA384:
            chosen.sig_scheme = SIG_RSA_PSS_RSAE_SHA384
        elif sigs & OFFER_SIG_RSA_PSS_SHA512:
            chosen.sig_scheme = SIG_RSA_PSS_RSAE_SHA512
        else:
            return ALERT_HANDSHAKE_FAILURE
    elif _sig_bit(cert_sig_scheme) == 0 or (sigs & _sig_bit(cert_sig_scheme)) == 0:
        return ALERT_HANDSHAKE_FAILURE
    else:
        chosen.sig_scheme = cert_sig_scheme
    if ch.alpn_len > 0 and alpn_preference.byte_length() > 0:
        # A server without ALPN ignores the client's list.
        var found = _choose_alpn(msg, ch, alpn_preference, chosen)
        if not found:
            return ALERT_NO_APPLICATION_PROTOCOL
    for i in range(3):
        var g = groups.at(i)
        var off = _share_off(ch, g)
        if off != 0:
            chosen.group = g
            chosen.share_off = off
            chosen.share_len = _share_len(g)
            return 0
    for i in range(3):
        var g = groups.at(i)
        if g != 0 and (ch.groups & _group_bit(g)) != 0:
            chosen.group = g
            return NEED_HELLO_RETRY
    return ALERT_HANDSHAKE_FAILURE


def _share_off(ch: ClientHello, group: Int) -> Int:
    if group == GROUP_X25519MLKEM768:
        return ch.hybrid_share_off
    if group == GROUP_X25519:
        return ch.x25519_share_off
    return ch.p256_share_off if group == GROUP_SECP256R1 else 0


def _share_len(group: Int) -> Int:
    if group == GROUP_X25519MLKEM768:
        return _X25519MLKEM768_SHARE
    return _X25519_SHARE if group == GROUP_X25519 else _P256_SHARE


def sig_bit(scheme: Int) -> Int:
    """The OFFER_SIG bit of a signature scheme (0 if not one of ours)."""
    return _sig_bit(scheme)


def group_bit(group: Int) -> Int:
    """The OFFER_GROUP bit of a group (0 if not one of ours)."""
    return _group_bit(group)


def _choose_alpn(msg: Int, ch: ClientHello, preference: StringSpan, mut chosen: Negotiated) -> Bool:
    """The first protocol in our preference that the client also offered.
    Both lists were validated (the client's by the parser)."""
    var pref = preference.as_bytes()
    var p = 0
    while p < len(pref):
        var plen = Int(pref[p])
        var c = ch.alpn_off
        while c < ch.alpn_off + ch.alpn_len:
            var clen = Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=msg + c)[])
            if clen == plen:
                var same = True
                for i in range(plen):
                    var cb = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=msg + c + 1 + i)[]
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
    mut buf: ByteBuf,
    random: Int,
    session_id: Int,
    session_id_len: Int,
    suite: Int,
    group: Int,
    share: Int,
    share_len: Int,
    psk_identity: Int = -1,
):
    """Append a ServerHello (RFC 8446 4.1.3) selecting TLS 1.3, `suite` and
    `group` with the server's key share, echoing the client's legacy session
    id; and the client's pre-shared key number `psk_identity` when
    resuming (>= 0)."""
    var key_share_len = 4 + share_len
    var psk_ext = 4 + 2 if psk_identity >= 0 else 0
    var body_len = 2 + 32 + 1 + session_id_len + 2 + 1 + 2 + (4 + key_share_len) + (4 + 2) + psk_ext
    buf.append_byte(UInt8(HS_SERVER_HELLO))
    _append_u24(buf, body_len)
    _append_u16(buf, 0x0303)  # legacy_version
    buf.append(random, 32)
    buf.append_byte(UInt8(session_id_len))
    buf.append(session_id, session_id_len)
    _append_u16(buf, suite)
    buf.append_byte(0)  # legacy_compression_method
    _append_u16(buf, (4 + key_share_len) + (4 + 2) + psk_ext)
    _append_u16(buf, EXT_KEY_SHARE)
    _append_u16(buf, key_share_len)
    _append_u16(buf, group)
    _append_u16(buf, share_len)
    buf.append(share, share_len)
    _append_u16(buf, EXT_SUPPORTED_VERSIONS)
    _append_u16(buf, 2)
    _append_u16(buf, TLS13)
    if psk_identity >= 0:
        _append_u16(buf, EXT_PRE_SHARED_KEY)
        _append_u16(buf, 2)
        _append_u16(buf, psk_identity)  # selected_identity


def _append_u16(mut buf: ByteBuf, v: Int):
    buf.append_byte(UInt8((v >> 8) & 0xFF))
    buf.append_byte(UInt8(v & 0xFF))


def _append_u24(mut buf: ByteBuf, v: Int):
    buf.append_byte(UInt8((v >> 16) & 0xFF))
    _append_u16(buf, v & 0xFFFF)


# --------------------------------------------------------------------------
# The rest of the server's first flight (sent encrypted)
# --------------------------------------------------------------------------


def build_encrypted_extensions(
    mut buf: ByteBuf, alpn: Int, alpn_len: Int, sni_ack: Bool = False, quic_params: Int = 0, quic_params_len: Int = -1
):
    """EncryptedExtensions (RFC 8446 4.3.1), carrying the chosen ALPN
    protocol when there is one (`alpn_len` > 0), with `sni_ack` an empty
    server_name, acknowledging the client's (RFC 6066 3), and over QUIC
    (`quic_params_len` >= 0) the server's transport parameters."""
    var exts_len = (0 if alpn_len == 0 else 4 + 2 + 1 + alpn_len) + (4 if sni_ack else 0)
    if quic_params_len >= 0:
        exts_len += 4 + quic_params_len
    buf.append_byte(UInt8(HS_ENCRYPTED_EXTENSIONS))
    _append_u24(buf, 2 + exts_len)
    _append_u16(buf, exts_len)
    if sni_ack:
        _append_u16(buf, EXT_SERVER_NAME)
        _append_u16(buf, 0)
    if alpn_len > 0:
        _append_u16(buf, EXT_ALPN)
        _append_u16(buf, 2 + 1 + alpn_len)
        _append_u16(buf, 1 + alpn_len)
        buf.append_byte(UInt8(alpn_len))
        buf.append(alpn, alpn_len)
    if quic_params_len >= 0:
        _append_u16(buf, EXT_QUIC_TRANSPORT_PARAMETERS)
        _append_u16(buf, quic_params_len)
        buf.append(quic_params, quic_params_len)


def build_certificate(mut buf: ByteBuf, chain: List[List[UInt8]]):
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
comptime _CLIENT_VERIFY_CONTEXT = "TLS 1.3, client CertificateVerify"


def certificate_verify_input(dst: Int, transcript_hash: Int, hash_len: Int, client: Bool = False) -> Int:
    """What the server signs (RFC 8446 4.4.3), or with `client` what the
    client does: 64 spaces, the context string, a zero byte, the
    transcript hash. Its length (at most 64 + 33 + 1 + 48 = 146 bytes) in
    `dst`."""
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst)
    for i in range(64):
        p[unsafe_offset=i] = 0x20
    var ctx = _CLIENT_VERIFY_CONTEXT.as_bytes() if client else _SERVER_VERIFY_CONTEXT.as_bytes()
    for i in range(len(ctx)):
        p[unsafe_offset=64 + i] = ctx[i]
    p[unsafe_offset=64 + len(ctx)] = 0
    var h = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=transcript_hash)
    for i in range(hash_len):
        p[unsafe_offset=65 + len(ctx) + i] = h[unsafe_offset=i]
    return 65 + len(ctx) + hash_len


def build_certificate_verify(mut buf: ByteBuf, scheme: Int, sig: Int, sig_len: Int):
    """CertificateVerify (RFC 8446 4.4.3)."""
    buf.append_byte(UInt8(HS_CERTIFICATE_VERIFY))
    _append_u24(buf, 2 + 2 + sig_len)
    _append_u16(buf, scheme)
    _append_u16(buf, sig_len)
    buf.append(sig, sig_len)


comptime CLIENT_SIG_SCHEMES = "\x04\x03\x05\x03\x08\x04\x08\x05\x08\x06"
"""The signature schemes a client's CertificateVerify may use, as a
CertificateRequest lists them: ECDSA P-256 with SHA-256 and P-384 with
SHA-384, RSA-PSS with SHA-256, -384 and -512."""


def build_certificate_request(mut buf: ByteBuf, ca_names: List[UInt8]):
    """CertificateRequest (RFC 8446 4.3.2) in the main handshake: an empty
    context, signature_algorithms (CLIENT_SIG_SCHEMES) and, when
    `ca_names` isn't empty, certificate_authorities with that list body (a
    DistinguishedName for each root, without the list's length)."""
    var sigs = CLIENT_SIG_SCHEMES.byte_length()
    var exts_len = 4 + 2 + sigs
    if len(ca_names) > 0:
        exts_len += 4 + 2 + len(ca_names)
    buf.append_byte(UInt8(HS_CERTIFICATE_REQUEST))
    _append_u24(buf, 1 + 2 + exts_len)
    buf.append_byte(0)  # certificate_request_context
    _append_u16(buf, exts_len)
    _append_u16(buf, EXT_SIGNATURE_ALGORITHMS)
    _append_u16(buf, 2 + sigs)
    _append_u16(buf, sigs)
    buf.append_str(CLIENT_SIG_SCHEMES)
    if len(ca_names) > 0:
        _append_u16(buf, EXT_CERTIFICATE_AUTHORITIES)
        _append_u16(buf, 2 + len(ca_names))
        _append_u16(buf, len(ca_names))
        buf.append(Int(ca_names.unsafe_ptr()), len(ca_names))


def build_finished(mut buf: ByteBuf, verify_data: Int, n: Int):
    """Finished (RFC 8446 4.4.4)."""
    buf.append_byte(UInt8(HS_FINISHED))
    _append_u24(buf, n)
    buf.append(verify_data, n)


def _append_hrr_random(mut buf: ByteBuf):
    """SHA-256("HelloRetryRequest"): the random value that marks a
    ServerHello as a HelloRetryRequest (RFC 8446 4.1.3)."""
    for b in [0xCF, 0x21, 0xAD, 0x74, 0xE5, 0x9A, 0x61, 0x11, 0xBE, 0x1D, 0x8C, 0x02, 0x1E, 0x65, 0xB8, 0x91, 0xC2, 0xA2, 0x11, 0x16, 0x7A, 0xBB, 0x8C, 0x5E, 0x07, 0x9E, 0x09, 0xE2, 0xC8, 0xA8, 0x33, 0x9C]:
        buf.append_byte(UInt8(b))


def build_hello_retry_request(mut buf: ByteBuf, session_id: Int, session_id_len: Int, suite: Int, group: Int):
    """A HelloRetryRequest (RFC 8446 4.1.4) asking for a key share for
    `group`, with the cipher suite already chosen."""
    var body_len = 2 + 32 + 1 + session_id_len + 2 + 1 + 2 + (4 + 2) + (4 + 2)
    buf.append_byte(UInt8(HS_SERVER_HELLO))
    _append_u24(buf, body_len)
    _append_u16(buf, 0x0303)
    _append_hrr_random(buf)
    buf.append_byte(UInt8(session_id_len))
    buf.append(session_id, session_id_len)
    _append_u16(buf, suite)
    buf.append_byte(0)
    _append_u16(buf, (4 + 2) + (4 + 2))
    _append_u16(buf, EXT_KEY_SHARE)
    _append_u16(buf, 2)
    _append_u16(buf, group)  # selected_group
    _append_u16(buf, EXT_SUPPORTED_VERSIONS)
    _append_u16(buf, 2)
    _append_u16(buf, TLS13)


# --------------------------------------------------------------------------
# Resumption
# --------------------------------------------------------------------------


@fieldwise_init
struct PskOffer(ImplicitlyCopyable, TrivialRegisterPassable):
    """One identity of a ClientHello's pre_shared_key, with its binder
    (offsets from the start of the message)."""

    var identity_off: Int
    var identity_len: Int
    var obfuscated_age: Int
    var binder_off: Int
    var binder_len: Int


def psk_offer(msg: Int, ch: ClientHello, index: Int, mut offer: PskOffer) -> Bool:
    """The `index`th identity and binder; False past the last. The lists
    were validated by the parser."""
    var ids = _Reader(msg, ch.psk_identities_off, ch.psk_identities_off + ch.psk_identities_len)
    var binders = _Reader(msg, ch.psk_binders_off + 2, ch.psk_binders_off + ch.psk_binders_len)
    var i = 0
    while ids.pos < ids.end and binders.pos < binders.end:
        var identity = ids.sub(2)
        var age = ids.u16() << 16 | ids.u16()
        var binder = binders.sub(1)
        if i == index:
            offer = PskOffer(identity.pos, identity.end - identity.pos, age, binder.pos, binder.end - binder.pos)
            return ids.ok and binders.ok
        i += 1
    return False


def build_new_session_ticket(
    mut buf: ByteBuf,
    lifetime: Int,
    age_add: Int,
    nonce: Int,
    nonce_len: Int,
    ticket: Int,
    ticket_len: Int,
    grease: Int = 0,
):
    """NewSessionTicket (RFC 8446 4.6.1). No early_data (no 0-RTT); with
    `grease` (an RFC 8701 value), one empty extension of that type, so
    clients keep ignoring extensions they don't know."""
    var ext_len = 4 if grease != 0 else 0
    buf.append_byte(UInt8(HS_NEW_SESSION_TICKET))
    _append_u24(buf, 4 + 4 + 1 + nonce_len + 2 + ticket_len + 2 + ext_len)
    _append_u16(buf, (lifetime >> 16) & 0xFFFF)
    _append_u16(buf, lifetime & 0xFFFF)
    _append_u16(buf, (age_add >> 16) & 0xFFFF)
    _append_u16(buf, age_add & 0xFFFF)
    buf.append_byte(UInt8(nonce_len))
    buf.append(nonce, nonce_len)
    _append_u16(buf, ticket_len)
    buf.append(ticket, ticket_len)
    _append_u16(buf, ext_len)
    if grease != 0:
        _append_u16(buf, grease)
        _append_u16(buf, 0)

