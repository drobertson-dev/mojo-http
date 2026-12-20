"""TLS 1.3 server sessions: the handshake state machine, and `TlsTransport`,
which carries a connection's bytes over TLS (see mojo_http/net/transport.mojo).

A session reads records from the socket into `rx`, reassembles handshake
messages in `hs`, leaves opened application data at the front of `rx` until the
connection takes it, and queues records for the socket in `tx`:

    ClientHello  ->  ServerHello, [ChangeCipherSpec], {EncryptedExtensions,
                     Certificate, CertificateVerify, Finished}
    {Finished}   ->  application data both ways (KeyUpdate handled)

`send` reports bytes as taken only once their record has been written to
the socket; after WANT_WRITE the caller sends the same bytes again (the
connection's send loop does). So when a response counts as sent, it is in
the kernel, closes included. Records the session makes itself (a ticket, a
KeyUpdate) wait in `tx` for the next response, or are written before
`recv` waits for input, so they rarely cost a write of their own.

A client whose key shares are all for groups we don't use gets a
HelloRetryRequest for X25519MLKEM768 or X25519 (RFC 8446 4.1.4).

After the client's Finished the server sends one NewSessionTicket (see
ticket.mojo). A client offering a ticket of ours resumes: the PSK's binder
is checked, the key exchange is still fresh (psk_dhe_ke only), and the
certificate and its signature are skipped. No 0-RTT, so no replay
protection is needed.

Client certificates (mutual TLS, `TlsConfig.set_client_auth`): a full
handshake's flight has a CertificateRequest after EncryptedExtensions, and
the client answers with its own encrypted flight:

    {Certificate, [CertificateVerify], Finished}

Its chain is verified against the client roots (x509.mojo), its
CertificateVerify against the chain's key; an empty Certificate is taken
when they are optional and refused (certificate_required) when they are
required. The client's Finished, and so the resumption secret, cover its
flight. A ticket carries the client's certificate (ticket.mojo); one
without a certificate isn't taken when certificates are required (the
client gets a full handshake instead), nor is one whose certificate has
expired since.

The certificate and key are swappable while the server runs
(`TlsConfig.install`, for a rotation): each handshake takes a reference to
the current `TlsCert` at its first ClientHello and lets it go once its
flight is signed, so connections keep the certificate they started with
and an old one is freed by the last handshake using it.

Not yet: 0-RTT.

Over QUIC (RFC 9001; `quic_session`) the same handshake runs without the
record layer: QUIC hands in the client's CRYPTO bytes at each encryption
level (`quic_crypto`), takes ours from three buffers (Initial: the
ServerHello or HelloRetryRequest; Handshake: the encrypted flight; 1-RTT:
the ticket) and the secrets for its packet keys (`quic_secrets`). There is
no ChangeCipherSpec and no KeyUpdate (QUIC updates its own keys); ALPN is
required, and so is the client's quic_transport_parameters, whose bytes
are kept for QUIC (`quic_peer_params`) while ours go in
EncryptedExtensions. A ClientHello with a legacy_session_id is refused
(RFC 9001 8.4: no middlebox compatibility mode).
"""

from std.atomic import Atomic, Ordering
from std.memory import alloc, dealloc, Layout, ThinAllocation, unsafe_memcpy

from mojo_http.http.buffer import ByteBuf, copy_bytes
from mojo_http.net.tcp import TcpStream
from mojo_http.net.transport import (
    PROTO_H2,
    PROTO_HTTP11,
    PROTO_UNKNOWN,
    WANT_READ,
    WANT_WRITE,
    TcpTransport,
    Transport,
)
from mojo_http.runtime.executor import exec_at
from mojo_http.runtime.io import ERR_TLS, src_at

from .crypto import (
    KEY_EC,
    KEY_RSA,
    MAX_SIGNATURE,
    NID_P256,
    NID_P384,
    HashState,
    PrivateKey,
    PublicKey,
    certificate_chain_der,
    certificate_matches_key,
    ct_equal,
    random_bytes,
    sha256,
    sha384,
    sha512,
    wipe,
)
from .kex import MAX_SERVER_SHARE, MAX_SHARED, server_key_exchange, shared_secret_len
from .keys import (
    MAX_HASH,
    KeySchedule,
    Suite,
    finished_key,
    finished_mac,
    hkdf_expand_label,
    next_traffic_secret,
    suite,
)
from .identity import CLIENT_AUTH_NONE, CLIENT_AUTH_OPTIONAL, CLIENT_AUTH_REQUIRED, ClientCertificate
from .messages import (
    ALERT_BAD_CERTIFICATE,
    ALERT_BAD_RECORD_MAC,
    ALERT_CERTIFICATE_EXPIRED,
    ALERT_CERTIFICATE_REQUIRED,
    ALERT_CERTIFICATE_REVOKED,
    ALERT_CLOSE_NOTIFY,
    ALERT_DECODE_ERROR,
    ALERT_DECRYPT_ERROR,
    ALERT_HANDSHAKE_FAILURE,
    ALERT_ILLEGAL_PARAMETER,
    ALERT_INTERNAL_ERROR,
    ALERT_MISSING_EXTENSION,
    ALERT_NO_APPLICATION_PROTOCOL,
    ALERT_RECORD_OVERFLOW,
    ALERT_UNEXPECTED_MESSAGE,
    ALERT_UNKNOWN_CA,
    ALERT_UNSUPPORTED_CERTIFICATE,
    ALERT_UNSUPPORTED_EXTENSION,
    HS_CERTIFICATE,
    HS_CERTIFICATE_VERIFY,
    HS_CLIENT_HELLO,
    HS_FINISHED,
    HS_KEY_UPDATE,
    MAX_CLIENT_HELLO,
    NEED_HELLO_RETRY,
    SIG_ECDSA_SECP256R1_SHA256,
    SIG_ECDSA_SECP384R1_SHA384,
    SIG_RSA_PSS_RSAE_SHA256,
    SIG_RSA_PSS_RSAE_SHA384,
    SIG_RSA_PSS_RSAE_SHA512,
    ClientHello,
    Negotiated,
    _Reader,
    build_certificate,
    build_certificate_request,
    build_certificate_verify,
    build_encrypted_extensions,
    build_finished,
    build_hello_retry_request,
    build_new_session_ticket,
    build_server_hello,
    certificate_verify_input,
    GroupPrefs,
    hello_retry_digest,
    negotiate,
    parse_client_hello,
    psk_offer,
    PskOffer,
    OFFER_AES_128_GCM,
    OFFER_AES_256_GCM,
    OFFER_CHACHA20,
)
from .ticket import TICKET_CERT_MAX, TICKET_LIFETIME, TICKET_MAX, TicketKey, now_seconds
from .x509 import (
    X509_CERT_HAS_EXPIRED,
    X509_CERT_REVOKED,
    X509_CERT_SIGNATURE_FAILURE,
    X509_CERT_UNTRUSTED,
    X509_DEPTH_ZERO_SELF_SIGNED_CERT,
    X509_INVALID_CA,
    X509_INVALID_PURPOSE,
    X509_SELF_SIGNED_CERT_IN_CHAIN,
    X509_UNABLE_TO_GET_ISSUER_CERT,
    X509_UNABLE_TO_GET_ISSUER_CERT_LOCALLY,
    X509_UNABLE_TO_VERIFY_LEAF_SIGNATURE,
    TrustStore,
    certificate_authorities,
    certificate_current,
    client_certificate_from_der,
    verify_client_chain,
)
from .record import (
    CT_ALERT,
    CT_APPLICATION_DATA,
    CT_CHANGE_CIPHER_SPEC,
    CT_HANDSHAKE,
    HEADER_LEN,
    MAX_CIPHERTEXT,
    MAX_PLAINTEXT,
    RecordKeys,
    append_plaintext,
    sealed_len,
)

comptime HTTP11_ALPN = "\x08http/1.1"
comptime H2_ALPN = "\x02h2\x08http/1.1"
comptime H2_ONLY_ALPN = "\x02h2"
"""HTTP/2 preferred, HTTP/1.1 offered too (the server's order decides)."""
comptime H3_ALPN = "\x02h3"
"""HTTP/3's, for a QUIC listener's configuration (RFC 9114 3.1)."""


struct TlsCert(Movable):
    """A certificate chain and its private key, as a server presents them:
    on the heap, shared by its TlsConfigs and the handshakes using it, and
    freed by the last of them to let go (`tls_cert_release`)."""

    var refs: Atomic[Int]
    var chain: List[List[UInt8]]
    var key: PrivateKey
    var sig_scheme: Int
    var rsa_pss: Bool

    def __init__(out self, cert_pem: StringSpan, key_pem: StringSpan) raises:
        """`cert_pem`: the leaf certificate, then any intermediates."""
        self.refs = Atomic[Int](1)
        self.chain = certificate_chain_der(cert_pem)
        self.key = PrivateKey(key_pem)
        if not certificate_matches_key(cert_pem, self.key):
            raise Error("the private key doesn't match the (first) certificate")
        var kind = self.key.kind()
        if kind == KEY_EC and self.key.bits() == 256:
            self.sig_scheme = SIG_ECDSA_SECP256R1_SHA256
            self.rsa_pss = False
        elif kind == KEY_RSA and 2048 <= self.key.bits() <= 8192:
            self.sig_scheme = SIG_RSA_PSS_RSAE_SHA256
            self.rsa_pss = True
        else:
            raise Error("unsupported key: use ECDSA P-256 or RSA of 2048 to 8192 bits")


comptime CertPtr = Pointer[TlsCert, MutUntrackedOrigin]


def tls_cert_new(cert_pem: StringSpan, key_pem: StringSpan) raises -> Int:
    """A TlsCert on the heap, with one reference (the caller's): its
    address. Raises if the pair is unusable (see TlsCert)."""
    var mem = alloc(Layout[TlsCert].single())
    try:
        mem.unsafe_ptr().unsafe_write(TlsCert(cert_pem, key_pem))
    except e:
        dealloc(mem^)
        raise e^
    return Int(mem^.unsafe_leak())


def tls_cert_retain(addr: Int):
    _ = CertPtr(unsafe_from_address=addr)[].refs.fetch_add[ordering=Ordering.acquire_release](1)


def tls_cert_release(addr: Int):
    """Drop a reference; the last one frees the certificate."""
    if addr == 0:
        return
    var c = CertPtr(unsafe_from_address=addr)
    if c[].refs.fetch_sub[ordering=Ordering.acquire_release](1) == 1:
        c.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[TlsCert].single()))


@always_inline
def _lock(mut a: Atomic[Int]):
    while True:
        var expected = 0
        if a.compare_exchange[success_ordering=Ordering.acquire, failure_ordering=Ordering.relaxed](expected, 1):
            return


@always_inline
def _unlock(mut a: Atomic[Int]):
    a.store[ordering=Ordering.release](0)


struct TlsConfig(Movable):
    """A listener's certificate chain, private key and settings, shared by
    its connections. The defaults are the recommended ones; the other
    fields can be changed before the listener starts. The certificate can
    be replaced while it runs (`reload`, `install`); nothing else can."""

    var cert: Int
    """The current TlsCert (its address), swapped under `lock`; this
    config holds a reference to it."""
    var lock: Atomic[Int]
    var client_auth: Int
    """CLIENT_AUTH_NONE (the default), _OPTIONAL or _REQUIRED
    (`set_client_auth`)."""
    var client_roots: Int
    """The X509_STORE clients are verified against (0 without client
    certificates)."""
    var client_ca_names: List[UInt8]
    """certificate_authorities' list for the CertificateRequest (empty: not
    sent)."""
    var alpn: String
    """ProtocolNameList in wire format, most preferred first; empty: no
    ALPN (a client's list is ignored)."""
    var tickets: TicketKey
    var groups: GroupPrefs
    """Key exchange groups, most preferred first."""
    var sig_mask: Int
    """OFFER_SIG bits of the signature schemes the key may sign with."""
    var issue_tickets: Bool
    var max_fragment: Int
    """Largest application data record sent."""
    var rekey_after: Int
    """Records sent under one key before a KeyUpdate replaces it. RFC 8446
    5.5 allows AES-GCM about 2^24.5 records per key."""

    def __init__(out self, cert_pem: StringSpan, key_pem: StringSpan, alpn: StringSpan = HTTP11_ALPN) raises:
        """`cert_pem`: the leaf certificate, then any intermediates."""
        self.cert = tls_cert_new(cert_pem, key_pem)
        self.lock = Atomic[Int](0)
        self.client_auth = CLIENT_AUTH_NONE
        self.client_roots = 0
        self.client_ca_names = List[UInt8]()
        self.alpn = String(alpn)
        self.tickets = TicketKey()
        self.groups = GroupPrefs.default()
        self.sig_mask = -1
        self.issue_tickets = True
        self.max_fragment = MAX_PLAINTEXT
        self.rekey_after = _REKEY_AFTER

    def __deinit__(deinit self):
        tls_cert_release(self.cert)
        if self.client_roots != 0:
            _ = TrustStore(adopt=self.client_roots)  # frees it

    def set_client_auth(mut self, mode: Int, ca_pem: StringSpan, name_roots: Bool = True) raises:
        """Ask clients for certificates (before the listener starts):
        `mode` CLIENT_AUTH_OPTIONAL or _REQUIRED, verified against the
        roots in `ca_pem`, which the CertificateRequest names (unless
        `name_roots` is False). CLIENT_AUTH_NONE turns it off."""
        if mode != CLIENT_AUTH_NONE and mode != CLIENT_AUTH_OPTIONAL and mode != CLIENT_AUTH_REQUIRED:
            raise Error("client_auth: CLIENT_AUTH_NONE, _OPTIONAL or _REQUIRED")
        if self.client_roots != 0:
            _ = TrustStore(adopt=self.client_roots)
            self.client_roots = 0
        self.client_ca_names.clear()
        self.client_auth = CLIENT_AUTH_NONE
        if mode == CLIENT_AUTH_NONE:
            return
        var store = TrustStore(pem=ca_pem)
        self.client_roots = store.retained()
        if name_roots:
            self.client_ca_names = certificate_authorities(ca_pem)
        self.client_auth = mode

    def acquire(mut self) -> Int:
        """The current TlsCert, with a reference for the caller (a
        handshake) to release."""
        _lock(self.lock)
        var c = self.cert
        tls_cert_retain(c)
        _unlock(self.lock)
        return c

    def install(mut self, cert: Int):
        """Use the TlsCert at `cert` for new handshakes from now on (this
        config takes its own reference). Handshakes under way keep theirs;
        the previous certificate is freed once the last of them is done.
        Safe while workers use the config."""
        tls_cert_retain(cert)
        _lock(self.lock)
        var old = self.cert
        self.cert = cert
        _unlock(self.lock)
        tls_cert_release(old)

    def reload(mut self, cert_pem: StringSpan, key_pem: StringSpan) raises:
        """`install` a new certificate chain and key; raises, changing
        nothing, if they don't make a usable pair."""
        var c = tls_cert_new(cert_pem, key_pem)
        self.install(c)
        tls_cert_release(c)


comptime TlsConfigPtr = Pointer[TlsConfig, MutUntrackedOrigin]


def tls_reload(configs: List[Int], cert_pem: StringSpan, key_pem: StringSpan) raises:
    """Give every TlsConfig at `configs` (addresses; 0s skipped) the same
    new certificate and key, or raise, changing none, if the pair is
    unusable."""
    var c = tls_cert_new(cert_pem, key_pem)
    for addr in configs:
        if addr != 0:
            TlsConfigPtr(unsafe_from_address=addr)[].install(c)
    tls_cert_release(c)

comptime _WAIT_HELLO = 0
comptime _WAIT_FINISHED = 1
comptime _OPEN = 2
comptime _PEER_CLOSED = 3
comptime _FAILED = 4
comptime _WAIT_HELLO2 = 5
"""After a HelloRetryRequest: waiting for the second ClientHello."""
comptime _WAIT_CERT = 6
"""After a CertificateRequest: waiting for the client's Certificate."""
comptime _WAIT_CERT_VERIFY = 7
"""After a client's (non-empty) Certificate: its CertificateVerify."""
comptime _MAX_CLIENT_CHAIN = 16
"""Certificates in a client's chain, at most."""

comptime _TICKET_NONCE = "\x00"
"""Each connection gets one ticket, so its ticket_nonce is a constant."""
comptime _MAX_EARLY_SKIP = 1 << 14
"""Bytes of rejected 0-RTT records skipped at most (RFC 8446 4.2.10); more
is refused. BoringSSL's limit too."""
comptime _REKEY_AFTER = 1 << 24
comptime _MAX_DRAIN = (1 << 24) + (1 << 16)
"""Bytes read and dropped after a fatal alert, at most (see `_drain`):
enough for the largest handshake message a peer may be sending (2^24),
within the connection's deadline."""
comptime _MAX_IDLE_RECORDS = 32
"""Records in a row that carry no application data and don't move the
handshake on, taken at most: dummy ChangeCipherSpecs, empty application
data, KeyUpdates. The 33rd is refused, so a peer can't keep a worker busy
with them (CVE-2020-25648's CCS flood). BoringSSL's bound too, and
tlsfuzzer sends 32 KeyUpdates in a row."""
comptime _MAX_PSK_TRIED = 4
"""Identities of a pre_shared_key looked at (clients send one)."""

comptime _PARK_AFTER_NS = 1_000_000_000
"""A session that waits for its peer this long after it last did so puts its
record keys' contexts away (`_rest`)."""

comptime _CCS_RECORD = "\x14\x03\x03\x00\x01\x01"
"""The dummy ChangeCipherSpec of middlebox compatibility mode (RFC 8446 D.4)."""


struct _QuicSide(Movable):
    """What a session over QUIC keeps that one over TCP has no use for
    (`TlsConn.q`), for as long as the session."""

    var out: List[ByteBuf]
    """Our handshake bytes for each level not yet taken: Initial, Handshake,
    1-RTT (QUIC_INITIAL...)."""
    var params: List[UInt8]
    """Our transport parameters (EncryptedExtensions)."""
    var params_hook: def(Int, Int, Int, Int) thin -> None
    """Called with the client's transport parameters and ours once the former
    are known and before the latter are sent (the address and length of each),
    for what ours say that depends on theirs."""
    var peer_params: List[UInt8]
    """The client's transport parameters, as sent."""
    var server_hs: Array[UInt8, MAX_HASH]
    """The server's handshake traffic secret."""

    def __init__(out self, hook: def(Int, Int, Int, Int) thin -> None):
        self.out = List[ByteBuf]()
        self.params = List[UInt8]()
        self.params_hook = hook
        self.peer_params = List[UInt8]()
        self.server_hs = Array[UInt8, MAX_HASH](fill=0)

    def __deinit__(deinit self):
        wipe(Int(self.server_hs.unsafe_ptr()), MAX_HASH)


comptime _QuicPtr = Pointer[_QuicSide, MutUntrackedOrigin]


struct TlsConn(Movable):
    # A connection holds one of these for as long as it lives, so what only some
    # sessions have (a protocol chosen, a server name, a client's certificate) is
    # a list without storage until there is one, not room set aside in each.
    var config: Int
    var state: Int
    var rx: ByteBuf
    var hs: ByteBuf
    var plain_left: Int
    """Already opened bytes at the front of `rx`, ready for the reader."""
    var plain_tail: Int
    """Bytes to skip at the end of that record before the next header."""
    var tx: ByteBuf
    var pending: Int
    """Application bytes in the record now in `tx` (see `TlsTransport.send`)."""

    # Flags, in one place (a Bool between two Ints takes eight bytes).
    var send_waits: Bool
    """The last send was told to wait for room (WANT_WRITE): what is in
    `tx` is that send's to write when it is called again."""
    var answer_waits: Bool
    """Our answer to a KeyUpdate is in `tx`, unsent: a request that arrives
    meanwhile is answered by it too."""
    var ccs_sent: Bool
    var hello1_psk: Bool
    """The first ClientHello offered a PSK (so must the second)."""
    var retried: Bool
    """A HelloRetryRequest was sent."""
    var sent_close: Bool
    var send_ticket: Bool
    """The client can use our tickets (psk_dhe_ke, or no modes listed)."""
    var draining: Bool
    var resumed: Bool
    var quic: Bool
    """Over QUIC: handshake messages in and out by level, no records."""
    var cert_requested: Bool
    """A CertificateRequest was sent: the client's flight has a
    Certificate, and its Finished covers it."""

    var read: RecordKeys
    var write: RecordKeys
    var s: Suite
    var ks: KeySchedule
    var transcript: HashState
    var client_secret: Array[UInt8, MAX_HASH]
    """The client's current traffic secret (handshake, then application)."""
    var server_secret: Array[UInt8, MAX_HASH]
    """The server's application traffic secret (for KeyUpdate)."""
    var client_app: Array[UInt8, MAX_HASH]
    """The client's application secret, until its Finished arrives."""
    var expected_finished: Array[UInt8, MAX_HASH]
    var alpn: List[UInt8]
    """The ALPN protocol chosen; empty without one."""
    var retry_suite: Int
    var retry_group: Int
    """What a HelloRetryRequest committed to."""
    var hello1: Array[UInt8, 32]
    """hello_retry_digest of the first ClientHello, which the second must
    match."""
    var idle: Int
    """Records in a row that made no progress (see `_no_progress`)."""
    var group: Int
    """The key exchange group used."""
    var sni: List[UInt8]
    """The host name the client asked for (server_name), if it sent one of at
    most 255 bytes; else empty."""
    var exporter: Array[UInt8, MAX_HASH]
    """exporter_master_secret (RFC 8446 7.5)."""
    var early_skip: Int
    """While > 0: how much more rejected 0-RTT data may be skipped."""
    var drained: Int
    var ticket_psk: Array[UInt8, MAX_HASH]
    """The PSK for the ticket sent once the client's Finished arrives."""
    var q: Int
    """Over QUIC (`quic`), what such a session keeps besides (`_QuicSide`, made by
    `quic_session` and freed with this); 0 otherwise."""
    var cert: Int
    """The TlsCert this handshake presents, held from the first ClientHello
    until the flight is signed (then 0)."""
    var peer_key: Int
    """The client certificate's key (`EVP_PKEY`), from its Certificate to
    its CertificateVerify."""
    var peer_der: List[UInt8]
    """The client's (verified) certificate, DER, or from the ticket a
    resumed session came from; empty without one."""
    var peer: List[ClientCertificate]
    """What `peer_der` says, once it has been asked for (`tls_client_certificate`):
    one entry, or none before that."""
    var rested: Int
    """When the session last waited for its peer with nothing in hand (the
    worker's clock, ns; 0 before the first time): see `_rest`."""

    def __init__(out self, config: Int):
        self.config = config
        self.state = _WAIT_HELLO
        self.rx = ByteBuf(0)
        self.hs = ByteBuf(2048)
        self.plain_left = 0
        self.plain_tail = 0
        self.tx = ByteBuf(0)
        self.pending = 0
        self.send_waits = False
        self.answer_waits = False
        self.read = RecordKeys()
        self.write = RecordKeys()
        self.s = Suite(0, 0, 0, 0, 0)
        self.ks = KeySchedule()
        self.transcript = HashState()
        self.client_secret = Array[UInt8, MAX_HASH](fill=0)
        self.server_secret = Array[UInt8, MAX_HASH](fill=0)
        self.client_app = Array[UInt8, MAX_HASH](fill=0)
        self.expected_finished = Array[UInt8, MAX_HASH](fill=0)
        self.alpn = List[UInt8]()
        self.retry_suite = 0
        self.retry_group = 0
        self.hello1 = Array[UInt8, 32](fill=0)
        self.ccs_sent = False
        self.idle = 0
        self.hello1_psk = False
        self.send_ticket = False
        self.group = 0
        self.retried = False
        self.sni = List[UInt8]()
        self.exporter = Array[UInt8, MAX_HASH](fill=0)
        self.sent_close = False
        self.early_skip = 0
        self.draining = False
        self.drained = 0
        self.resumed = False
        self.ticket_psk = Array[UInt8, MAX_HASH](fill=0)
        self.quic = False
        self.q = 0
        self.cert = 0
        self.cert_requested = False
        self.peer_key = 0
        self.peer_der = List[UInt8]()
        self.peer = List[ClientCertificate]()
        self.rested = 0

    @always_inline
    def reserve_record(mut self):
        """Compact a partial record if needed. Its prefix already counts
        toward the space for one complete record."""
        self.rx.reserve(HEADER_LEN + MAX_CIPHERTEXT - self.rx.readable())

    @always_inline
    def consume_plain(mut self, n: Int):
        """Take `n` bytes of an application record. Only after its last
        byte can we advance to the following record."""
        self.plain_left -= n
        if self.plain_left == 0:
            self.rx.consume(n + self.plain_tail)
            self.plain_tail = 0
        else:
            self.rx.consume(n)

    def __deinit__(deinit self):
        tls_cert_release(self.cert)
        if self.peer_key != 0:
            _ = PublicKey(owned_pkey=self.peer_key)  # frees it
        wipe(Int(self.client_secret.unsafe_ptr()), MAX_HASH)
        wipe(Int(self.server_secret.unsafe_ptr()), MAX_HASH)
        wipe(Int(self.client_app.unsafe_ptr()), MAX_HASH)
        wipe(Int(self.ticket_psk.unsafe_ptr()), MAX_HASH)
        wipe(Int(self.exporter.unsafe_ptr()), MAX_HASH)
        if self.q != 0:
            var side = _QuicPtr(unsafe_from_address=self.q)
            side.unsafe_deinit_pointee()  # wipes its secret
            dealloc(ThinAllocation(unsafe_owned_ptr=side).unsafe_with_layout(Layout[_QuicSide].single()))
        self.ks.wipe()


comptime TlsPtr = Pointer[TlsConn, MutUntrackedOrigin]


@always_inline
def _q(t: TlsPtr) -> _QuicPtr:
    """A QUIC session's side record. Only where `t[].quic` holds: there is none
    otherwise."""
    return _QuicPtr(unsafe_from_address=t[].q)


struct _Scratch(Movable):
    """The handshake's temporary buffers, for the length of a ClientHello's
    handling (`_handle_client_hello` keeps them)."""

    var share: Array[UInt8, MAX_SERVER_SHARE]
    var secret: Array[UInt8, MAX_SHARED]
    var random: Array[UInt8, 32]
    var digest: Array[UInt8, 32]
    var content: Array[UInt8, 160]
    var h: Array[UInt8, MAX_HASH]
    var server_hs: Array[UInt8, MAX_HASH]
    var fkey: Array[UInt8, MAX_HASH]
    var mac: Array[UInt8, MAX_HASH]
    var psk: Array[UInt8, MAX_HASH]

    def __init__(out self):
        self.share = Array[UInt8, MAX_SERVER_SHARE](fill=0)
        self.secret = Array[UInt8, MAX_SHARED](fill=0)
        self.random = Array[UInt8, 32](fill=0)
        self.digest = Array[UInt8, 32](fill=0)
        self.content = Array[UInt8, 160](fill=0)
        self.h = Array[UInt8, MAX_HASH](fill=0)
        self.server_hs = Array[UInt8, MAX_HASH](fill=0)
        self.fkey = Array[UInt8, MAX_HASH](fill=0)
        self.mac = Array[UInt8, MAX_HASH](fill=0)
        self.psk = Array[UInt8, MAX_HASH](fill=0)

    def __deinit__(deinit self):
        wipe(Int(self.secret.unsafe_ptr()), MAX_SHARED)
        wipe(Int(self.server_hs.unsafe_ptr()), MAX_HASH)
        wipe(Int(self.fkey.unsafe_ptr()), MAX_HASH)
        wipe(Int(self.psk.unsafe_ptr()), MAX_HASH)


comptime ScratchPtr = Pointer[_Scratch, MutUntrackedOrigin]


@always_inline
def _tls(addr: Int) -> TlsPtr:
    return TlsPtr(unsafe_from_address=addr)


@always_inline
def _byte(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


@always_inline
def _arr(a: Array[UInt8, MAX_HASH]) -> Int:
    return Int(a.unsafe_ptr())


# --------------------------------------------------------------------------
# Handshake
# --------------------------------------------------------------------------


def _transcript_add(t: TlsPtr, buf: ByteBuf, start: Int):
    """Add the messages appended to `buf` since `start` to the transcript."""
    _ = t[].transcript.update(buf.ptr() + start, buf.end - start)


def _send_hello_retry(t: TlsPtr, msg: Int, msg_len: Int, ch: ClientHello, chosen: Negotiated, sc: ScratchPtr) -> Int:
    """Ask for a key share for `chosen.group`. The transcript continues from
    message_hash(ClientHello1) and the HelloRetryRequest (RFC 8446 4.4.1)."""
    t[].s = suite(chosen.suite)
    var s = t[].s
    var h1 = _arr(sc[].h)
    try:
        var first = HashState(s.digest)
        if not first.update(msg, msg_len) or first.current(h1) != s.hash_len:
            return ALERT_INTERNAL_ERROR
    except:
        return ALERT_INTERNAL_ERROR
    var message_hash = ByteBuf(64)
    message_hash.append_byte(254)  # message_hash
    message_hash.append_byte(0)
    message_hash.append_byte(0)
    message_hash.append_byte(UInt8(s.hash_len))
    message_hash.append(h1, s.hash_len)
    if not t[].transcript.start(s.digest):
        return ALERT_INTERNAL_ERROR
    _transcript_add(t, message_hash, 0)
    _ = message_hash^
    var hrr = ByteBuf(128)
    build_hello_retry_request(hrr, msg + ch.session_id_off, ch.session_id_len, chosen.suite, chosen.group)
    _transcript_add(t, hrr, 0)
    if t[].quic:
        _q(t)[].out[QUIC_INITIAL].append(hrr.read_ptr(), hrr.readable())
    else:
        append_plaintext(t[].tx, CT_HANDSHAKE, hrr.read_ptr(), hrr.readable())
        t[].tx.append_str(_CCS_RECORD)
        t[].ccs_sent = True
    _ = hrr^  # keep alive past the copy (envelope rule 8)
    t[].hello1_psk = ch.psk_identities_len > 0
    if not hello_retry_digest(msg, msg_len, Int(t[].hello1.unsafe_ptr())):
        return ALERT_INTERNAL_ERROR
    t[].retry_suite = chosen.suite
    t[].retry_group = chosen.group
    t[].early_skip = _MAX_EARLY_SKIP if ch.early_data else 0
    t[].retried = True
    t[].state = _WAIT_HELLO2
    return 0


def _signature_digest(scheme: Int) -> Int:
    if scheme == SIG_RSA_PSS_RSAE_SHA384:
        return sha384()
    if scheme == SIG_RSA_PSS_RSAE_SHA512:
        return sha512()
    return sha256()


def _offered(ch: ClientHello, suite_id: Int) -> Bool:
    if suite_id == 0x1301:
        return (ch.suites & OFFER_AES_128_GCM) != 0
    if suite_id == 0x1302:
        return (ch.suites & OFFER_AES_256_GCM) != 0
    if suite_id == 0x1303:
        return (ch.suites & OFFER_CHACHA20) != 0
    return False


def _find_ticket(
    cfg: TlsConfigPtr,
    msg: Int,
    ch: ClientHello,
    need_suite: Int,
    psk_dst: Int,
    mut psk_len: Int,
    mut suite_id: Int,
    mut offer: PskOffer,
    mut client_cert: List[UInt8],
) -> Int:
    """The first offered ticket we can resume: one of ours, unexpired, for a
    suite the client offers (`need_suite` after a HelloRetryRequest), and
    when client certificates are required, carrying one that is still
    valid. Its index, with its PSK, suite, binder and client certificate;
    or -1."""
    if not ch.psk_dhe or ch.psk_identities_len == 0:
        return -1
    var now = now_seconds()
    var i = 0
    while i < _MAX_PSK_TRIED and psk_offer(msg, ch, i, offer):
        var id = 0
        var n = cfg[].tickets.open(msg + offer.identity_off, offer.identity_len, now, id, psk_dst, client_cert)
        var ok = n > 0 and _offered(ch, id) and (need_suite == 0 or id == need_suite) and n == suite(id).hash_len
        if ok and len(client_cert) == 0:
            ok = cfg[].client_auth != CLIENT_AUTH_REQUIRED  # it can't stand in for a certificate
        elif ok:
            ok = certificate_current(client_cert)  # not one that has expired since
        if ok:
            psk_len = n
            suite_id = id
            return i
        wipe(psk_dst, MAX_HASH)
        i += 1
    client_cert.clear()
    return -1


def _binder_ok(t: TlsPtr, msg: Int, ch: ClientHello, offer: PskOffer, sc: ScratchPtr) -> Int:
    """Check the chosen PSK's binder, over the transcript up to and
    including the ClientHello without its binders (RFC 8446 4.2.11.2). 0,
    or the alert."""
    var s = t[].s
    if offer.binder_len != s.hash_len:
        return ALERT_DECRYPT_ERROR
    var h = _arr(sc[].h)
    var mac = _arr(sc[].mac)
    var ok = t[].transcript.current_with(msg, ch.psk_binders_off, h) == s.hash_len
    ok = ok and t[].ks.binder(h, mac)
    var same = ok and ct_equal(msg + offer.binder_off, mac, s.hash_len)
    if not ok:
        return ALERT_INTERNAL_ERROR
    return 0 if same else ALERT_DECRYPT_ERROR


def _handle_client_hello(t: TlsPtr, msg: Int, msg_len: Int) -> Int:
    var scratch = _Scratch()
    var code = _client_hello(t, msg, msg_len, ScratchPtr(unsafe_from_address=Int(Pointer(to=scratch))))
    _ = scratch^  # kept until the call is over; its secrets are wiped here
    return code


def _client_hello(t: TlsPtr, msg: Int, msg_len: Int, sc: ScratchPtr) -> Int:
    var cfg = TlsConfigPtr(unsafe_from_address=t[].config)
    if t[].cert == 0:
        t[].cert = cfg[].acquire()  # kept across a HelloRetryRequest
    var crt = CertPtr(unsafe_from_address=t[].cert)
    var second = t[].state == _WAIT_HELLO2
    var ch = ClientHello.empty()
    var code = parse_client_hello(msg, msg_len, ch)
    if code != 0:
        return code
    if t[].quic:
        if ch.session_id_len > 0:
            return ALERT_ILLEGAL_PARAMETER  # no compatibility mode (RFC 9001 8.4)
        if not ch.saw_quic_params:
            return ALERT_MISSING_EXTENSION  # RFC 9001 8.2
    if second:
        # Only the key shares, early_data, cookie, PSK and padding may
        # change after a HelloRetryRequest (RFC 8446 4.1.2).
        var d = Int(sc[].digest.unsafe_ptr())
        var same = hello_retry_digest(msg, msg_len, d) and ct_equal(d, Int(t[].hello1.unsafe_ptr()), 32)
        if not same:
            return ALERT_ILLEGAL_PARAMETER
        # The PSK may be updated, not dropped or added.
        if t[].hello1_psk and ch.psk_identities_len == 0:
            return ALERT_MISSING_EXTENSION
        if not t[].hello1_psk and ch.psk_identities_len > 0:
            return ALERT_ILLEGAL_PARAMETER
    var chosen = Negotiated(0, 0, 0, 0, 0, 0, 0)
    code = negotiate(msg, ch, crt[].sig_scheme, cfg[].alpn, chosen, cfg[].groups, cfg[].sig_mask)
    if code != 0 and code != NEED_HELLO_RETRY:
        return code
    if t[].quic and chosen.alpn_len == 0:
        return ALERT_NO_APPLICATION_PROTOCOL  # QUIC requires ALPN (RFC 9001 8.1)
    if second:
        # The retry keeps the suite the HelloRetryRequest named.
        if not _offered(ch, t[].retry_suite):
            return ALERT_ILLEGAL_PARAMETER
        chosen.suite = t[].retry_suite
    # A ticket we can resume decides the suite: its PSK's hash must match.
    var psk_len = 0
    var ticket_suite = 0
    var offer = PskOffer(0, 0, 0, 0, 0)
    var ticket_cert = List[UInt8]()
    var psk_index = _find_ticket(
        cfg, msg, ch, chosen.suite if second else 0, _arr(sc[].psk), psk_len, ticket_suite, offer, ticket_cert
    )
    if psk_index >= 0:
        chosen.suite = ticket_suite
    if code == NEED_HELLO_RETRY:
        wipe(_arr(sc[].psk), MAX_HASH)
        if second:
            return ALERT_ILLEGAL_PARAMETER  # still no share for the group we asked for
        return _send_hello_retry(t, msg, msg_len, ch, chosen, sc)
    if second and chosen.group != t[].retry_group:
        wipe(_arr(sc[].psk), MAX_HASH)
        return ALERT_ILLEGAL_PARAMETER
    if not second:
        t[].s = suite(chosen.suite)
        if not t[].transcript.start(t[].s.digest):
            return ALERT_INTERNAL_ERROR
    # 0-RTT is never accepted; if offered, its records get skipped.
    t[].early_skip = _MAX_EARLY_SKIP if ch.early_data and not second else 0
    # No ticket for a client that listed key exchange modes without
    # psk_dhe_ke: it couldn't use one (RFC 8446 4.2.9).
    t[].send_ticket = ch.psk_dhe or not ch.psk_modes
    var s = t[].s
    try:
        if psk_index >= 0:
            t[].ks.start_psk(s, _arr(sc[].psk), psk_len)
        else:
            t[].ks.start(s)
    except:
        return ALERT_INTERNAL_ERROR
    wipe(_arr(sc[].psk), MAX_HASH)
    if psk_index >= 0:
        code = _binder_ok(t, msg, ch, offer, sc)
        if code != 0:
            return code
        t[].resumed = True
        t[].peer_der = ticket_cert^  # the identity the ticket's session had
    if not t[].transcript.update(msg, msg_len):
        return ALERT_INTERNAL_ERROR
    t[].alpn.clear()
    if chosen.alpn_len > 0:
        t[].alpn.reserve(chosen.alpn_len)
        for i in range(chosen.alpn_len):
            t[].alpn.append(UInt8(_byte(msg + chosen.alpn_off + i)))
    t[].sni.clear()
    if ch.sni_len > 0 and ch.sni_len <= 255:
        t[].sni.reserve(ch.sni_len)
        for i in range(ch.sni_len):
            t[].sni.append(UInt8(_byte(msg + ch.sni_off + i)))
    t[].group = chosen.group
    if t[].quic:
        var side = _q(t)
        side[].peer_params.clear()
        for i in range(ch.quic_params_len):
            side[].peer_params.append(UInt8(_byte(msg + ch.quic_params_off + i)))
        side[].params_hook(
            Int(side[].peer_params.unsafe_ptr()), len(side[].peer_params), Int(side[].params.unsafe_ptr()), len(side[].params)
        )

    # Key exchange and ServerHello (plaintext, then compatibility CCS).
    var share = Int(sc[].share.unsafe_ptr())
    var secret = Int(sc[].secret.unsafe_ptr())
    var share_len = server_key_exchange(chosen.group, msg + chosen.share_off, chosen.share_len, share, secret)
    if share_len < 0:
        return ALERT_ILLEGAL_PARAMETER
    var random = Int(sc[].random.unsafe_ptr())
    if not random_bytes(random, 32):
        return ALERT_INTERNAL_ERROR
    var sh = ByteBuf(256 + share_len)
    build_server_hello(
        sh,
        random,
        msg + ch.session_id_off,
        ch.session_id_len,
        chosen.suite,
        chosen.group,
        share,
        share_len,
        psk_index,
    )
    _transcript_add(t, sh, 0)
    if t[].quic:
        _q(t)[].out[QUIC_INITIAL].append(sh.read_ptr(), sh.readable())
    else:
        append_plaintext(t[].tx, CT_HANDSHAKE, sh.read_ptr(), sh.readable(), cfg[].max_fragment)
    _ = sh^  # keep alive: `sh.readable()` would otherwise end it before the copy (envelope rule 8)
    if not t[].ccs_sent and not t[].quic:
        # Always, as BoringSSL does: every TLS 1.3 client must drop it
        # (RFC 8446 5), and middleboxes expect it.
        t[].tx.append_str(_CCS_RECORD)
        t[].ccs_sent = True

    # Handshake traffic secrets.
    var ok = t[].ks.to_handshake(secret, shared_secret_len(chosen.group))
    wipe(secret, MAX_SHARED)
    var h = _arr(sc[].h)
    var server_hs = _arr(sc[].server_hs)
    ok = ok and t[].transcript.current(h) == s.hash_len
    ok = ok and t[].ks.derive(server_hs, "s hs traffic", h)
    ok = ok and t[].ks.derive(_arr(t[].client_secret), "c hs traffic", h)
    if t[].quic:
        for i in range(MAX_HASH):
            _q(t)[].server_hs[i] = sc[].server_hs[i]
    else:
        ok = ok and t[].write.set(s, server_hs) and t[].read.set(s, _arr(t[].client_secret))
    if not ok:
        return ALERT_INTERNAL_ERROR

    # The encrypted flight; a resumption skips the certificate.
    var flight = ByteBuf(4096)
    # Acknowledge SNI, except when resuming (RFC 6066 3).
    var ours = 0
    var ours_len = -1
    if t[].quic:
        ours = Int(_q(t)[].params.unsafe_ptr())
        ours_len = len(_q(t)[].params)
    build_encrypted_extensions(
        flight, Int(t[].alpn.unsafe_ptr()), len(t[].alpn), ch.sni_len > 0 and not t[].resumed, ours, ours_len
    )
    _transcript_add(t, flight, 0)
    var mark = flight.end
    if not t[].resumed and cfg[].client_auth != CLIENT_AUTH_NONE:
        # Not when resuming (RFC 8446 4.3.2): the ticket has the identity.
        build_certificate_request(flight, cfg[].client_ca_names)
        _transcript_add(t, flight, mark)
        t[].cert_requested = True
        mark = flight.end
    if not t[].resumed:
        build_certificate(flight, crt[].chain)
        _transcript_add(t, flight, mark)
        _ = t[].transcript.current(h)
        var content = Int(sc[].content.unsafe_ptr())
        var n = certificate_verify_input(content, h, s.hash_len)
        var sig = List[UInt8](length=MAX_SIGNATURE, fill=0)
        var sig_len = crt[].key.sign(
            _signature_digest(chosen.sig_scheme),
            crt[].rsa_pss,
            content,
            n,
            Int(sig.unsafe_ptr()),
            len(sig),
        )
        if sig_len <= 0:
            return ALERT_INTERNAL_ERROR
        mark = flight.end
        build_certificate_verify(flight, chosen.sig_scheme, Int(sig.unsafe_ptr()), sig_len)
        _ = sig^
        _transcript_add(t, flight, mark)
    # The certificate is done with: a reload's old one can go once the
    # handshakes that took it have got here.
    tls_cert_release(t[].cert)
    t[].cert = 0
    var fkey = _arr(sc[].fkey)
    var mac = _arr(sc[].mac)
    _ = t[].transcript.current(h)
    ok = finished_key(s, server_hs, fkey) and finished_mac(s, fkey, h, mac)
    if not ok:
        return ALERT_INTERNAL_ERROR
    mark = flight.end
    build_finished(flight, mac, s.hash_len)
    _transcript_add(t, flight, mark)
    if t[].quic:
        _q(t)[].out[QUIC_HANDSHAKE].append(flight.read_ptr(), flight.readable())
    var done = 0
    while done < flight.readable() and not t[].quic:
        var k = min(flight.readable() - done, cfg[].max_fragment)
        if not t[].write.seal(t[].tx, CT_HANDSHAKE, flight.read_ptr() + done, k):
            return ALERT_INTERNAL_ERROR
        done += k
    _ = flight^

    # Application secrets, and the Finished we expect from the client.
    ok = t[].ks.to_master() and t[].transcript.current(h) == s.hash_len
    ok = ok and t[].ks.derive(_arr(t[].client_app), "c ap traffic", h)
    ok = ok and t[].ks.derive(_arr(t[].server_secret), "s ap traffic", h)
    ok = ok and t[].ks.derive(_arr(t[].exporter), "exp master", h)
    ok = ok and (t[].quic or t[].write.set(s, _arr(t[].server_secret)))
    if not ok:
        return ALERT_INTERNAL_ERROR
    if t[].cert_requested:
        # The client's Finished will cover its Certificate and
        # CertificateVerify: it and the resumption secret wait for them
        # (`_expect_finished`), and so does the master secret.
        t[].state = _WAIT_CERT
        return 0
    # Without client certificates the client's Finished is known now, so the
    # resumption secret is too (RFC 8446 4.6.1); the ticket waits for it.
    return _expect_finished(t)


def _expect_finished(t: TlsPtr) -> Int:
    """The client's Finished over the transcript so far, into
    `expected_finished`, and the resumption PSK of the session it ends,
    into `ticket_psk` (RFC 8446 4.4.4, 4.6.1); then the master secret goes,
    and the Finished is next. 0, or the alert."""
    var s = t[].s
    var hash = Array[UInt8, MAX_HASH](fill=0)
    var buf = Array[UInt8, MAX_HASH](fill=0)
    var h = _arr(hash)
    var tmp = _arr(buf)
    var ok = t[].transcript.current(h) == s.hash_len
    ok = ok and finished_key(s, _arr(t[].client_secret), tmp)
    ok = ok and finished_mac(s, tmp, h, _arr(t[].expected_finished))
    var fin = ByteBuf(4 + MAX_HASH)
    build_finished(fin, _arr(t[].expected_finished), s.hash_len)
    ok = ok and t[].transcript.current_with(fin.read_ptr(), fin.readable(), h) == s.hash_len
    _ = fin^
    ok = ok and t[].ks.derive(tmp, "res master", h)
    ok = ok and hkdf_expand_label(_arr(t[].ticket_psk), s.hash_len, s, tmp, "resumption", Int(_TICKET_NONCE.ptr()), 1)
    wipe(tmp, MAX_HASH)
    wipe(h, MAX_HASH)
    _ = hash^
    _ = buf^
    t[].ks.wipe()
    if not ok:
        return ALERT_INTERNAL_ERROR
    t[].state = _WAIT_FINISHED
    return 0


def _x509_alert(code: Int) -> Int:
    """The alert for a client chain that didn't verify (as OpenSSL and
    BoringSSL choose them)."""
    if (
        code == X509_UNABLE_TO_GET_ISSUER_CERT
        or code == X509_UNABLE_TO_GET_ISSUER_CERT_LOCALLY
        or code == X509_DEPTH_ZERO_SELF_SIGNED_CERT
        or code == X509_SELF_SIGNED_CERT_IN_CHAIN
        or code == X509_UNABLE_TO_VERIFY_LEAF_SIGNATURE
        or code == X509_INVALID_CA
        or code == X509_CERT_UNTRUSTED
    ):
        return ALERT_UNKNOWN_CA
    if code == X509_CERT_HAS_EXPIRED:
        return ALERT_CERTIFICATE_EXPIRED
    if code == X509_CERT_REVOKED:
        return ALERT_CERTIFICATE_REVOKED
    if code == X509_INVALID_PURPOSE:
        return ALERT_UNSUPPORTED_CERTIFICATE
    if code == X509_CERT_SIGNATURE_FAILURE:
        return ALERT_DECRYPT_ERROR
    return ALERT_BAD_CERTIFICATE  # not yet valid, malformed, and the rest


def _handle_client_certificate(t: TlsPtr, msg: Int, msg_len: Int) -> Int:
    """The client's Certificate (RFC 8446 4.4.2): our (empty) request
    context, then its chain, each entry without extensions (ours asked for
    none). Empty: taken if certificates are optional, else
    certificate_required. Otherwise verified against the client roots."""
    var cfg = TlsConfigPtr(unsafe_from_address=t[].config)
    var r = _Reader(msg, 4, msg_len)
    var context = r.sub(1)
    var list_len = r.u24()
    var at = r.take(list_len)
    if not r.done():
        return ALERT_DECODE_ERROR
    if context.end != context.pos:
        return ALERT_ILLEGAL_PARAMETER  # not the request's context
    var entries = _Reader(msg, at, at + list_len)
    var chain = List[List[UInt8]]()
    while entries.ok and entries.pos < entries.end:
        var k = entries.u24()
        var der = entries.take(k)
        var ext = entries.sub(2)
        if not entries.ok or k == 0:
            return ALERT_DECODE_ERROR
        if ext.end != ext.pos:
            return ALERT_UNSUPPORTED_EXTENSION  # none were requested
        if len(chain) == _MAX_CLIENT_CHAIN:
            return ALERT_BAD_CERTIFICATE
        var cert = List[UInt8](length=k, fill=0)
        unsafe_memcpy(
            dest=cert.unsafe_ptr(),
            src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=msg + der),
            count=k,
        )
        chain.append(cert^)
    if not entries.ok:
        return ALERT_DECODE_ERROR
    if len(chain) == 0:
        if cfg[].client_auth == CLIENT_AUTH_REQUIRED:
            return ALERT_CERTIFICATE_REQUIRED
        if not t[].transcript.update(msg, msg_len):
            return ALERT_INTERNAL_ERROR
        return _expect_finished(t)  # no CertificateVerify then
    var why = 0
    var key = verify_client_chain(cfg[].client_roots, chain, why)
    if key == 0:
        return _x509_alert(why)
    t[].peer_key = key
    t[].peer_der = chain[0].copy()
    if not t[].transcript.update(msg, msg_len):
        return ALERT_INTERNAL_ERROR
    t[].state = _WAIT_CERT_VERIFY
    return 0


def _handle_client_verify(t: TlsPtr, msg: Int, msg_len: Int) -> Int:
    """The client's CertificateVerify (RFC 8446 4.4.3): its certificate's
    key signed the transcript so far, with a scheme the CertificateRequest
    listed and that fits the key."""
    var r = _Reader(msg, 4, msg_len)
    var scheme = r.u16()
    var sig = r.sub(2)
    if not r.done():
        return ALERT_DECODE_ERROR
    var key = PublicKey(owned_pkey=t[].peer_key)
    t[].peer_key = 0
    var rsa = scheme == SIG_RSA_PSS_RSAE_SHA256 or scheme == SIG_RSA_PSS_RSAE_SHA384 or scheme == SIG_RSA_PSS_RSAE_SHA512
    var fits: Bool
    if scheme == SIG_ECDSA_SECP256R1_SHA256:
        fits = key.kind() == KEY_EC and key.curve() == NID_P256
    elif scheme == SIG_ECDSA_SECP384R1_SHA384:
        fits = key.kind() == KEY_EC and key.curve() == NID_P384
    elif rsa:
        fits = key.kind() == KEY_RSA
    else:
        return ALERT_ILLEGAL_PARAMETER  # not a scheme we asked for
    if not fits:
        return ALERT_ILLEGAL_PARAMETER  # the scheme doesn't fit the key
    if rsa and key.bits() < 2048:
        return ALERT_BAD_CERTIFICATE
    var hash = Array[UInt8, MAX_HASH](fill=0)
    var h = _arr(hash)
    if t[].transcript.current(h) != t[].s.hash_len:
        return ALERT_INTERNAL_ERROR
    var content = Array[UInt8, 160](fill=0)
    var n = certificate_verify_input(Int(content.unsafe_ptr()), h, t[].s.hash_len, client=True)
    _ = hash^
    var digest = _signature_digest(scheme) if rsa else (sha384() if scheme == SIG_ECDSA_SECP384R1_SHA384 else sha256())
    var good = key.verify(digest, rsa, Int(content.unsafe_ptr()), n, msg + sig.pos, sig.end - sig.pos)
    _ = content^
    if not good:
        return ALERT_DECRYPT_ERROR
    if not t[].transcript.update(msg, msg_len):
        return ALERT_INTERNAL_ERROR
    return _expect_finished(t)


def _send_ticket(t: TlsPtr) -> Bool:
    """Queue a NewSessionTicket for the PSK in `ticket_psk`, carrying the
    client's certificate if it sent one. None if that certificate is too
    large for a ticket: resuming without it would lose the identity."""
    var cfg = TlsConfigPtr(unsafe_from_address=t[].config)
    var cert_len = len(t[].peer_der)
    if cert_len > TICKET_CERT_MAX:
        wipe(_arr(t[].ticket_psk), MAX_HASH)
        return True
    var ticket = List[UInt8](length=TICKET_MAX + cert_len, fill=0)  # as long as the certificate it carries
    var n = cfg[].tickets.seal(
        t[].s.id,
        now_seconds(),
        _arr(t[].ticket_psk),
        t[].s.hash_len,
        Int(ticket.unsafe_ptr()),
        Int(t[].peer_der.unsafe_ptr()),
        cert_len,
    )
    wipe(_arr(t[].ticket_psk), MAX_HASH)
    var rnd = Array[UInt8, 5](fill=0)
    var ok = n > 0 and random_bytes(Int(rnd.unsafe_ptr()), 5)
    if ok:
        var add = Int(rnd[0]) << 24 | Int(rnd[1]) << 16 | Int(rnd[2]) << 8 | Int(rnd[3])
        var grease = 0x0A0A + 0x1010 * (Int(rnd[4]) & 15)  # RFC 8701
        var nst = ByteBuf(TICKET_MAX + cert_len + 32)
        build_new_session_ticket(
            nst, TICKET_LIFETIME, add, Int(_TICKET_NONCE.ptr()), 1, Int(ticket.unsafe_ptr()), n, grease
        )
        if t[].quic:
            _q(t)[].out[QUIC_APP].append(nst.read_ptr(), nst.readable())
        else:
            ok = t[].write.seal(t[].tx, CT_HANDSHAKE, nst.read_ptr(), nst.readable())
        _ = nst^
    _ = ticket^
    _ = rnd^
    return ok


def _handle_finished(t: TlsPtr, msg: Int, msg_len: Int) -> Int:
    var n = t[].s.hash_len
    if msg_len != 4 + n:
        return ALERT_DECODE_ERROR
    if not ct_equal(msg + 4, _arr(t[].expected_finished), n):
        return ALERT_DECRYPT_ERROR
    for i in range(MAX_HASH):
        t[].client_secret[i] = t[].client_app[i]
    wipe(_arr(t[].client_app), MAX_HASH)
    if not t[].quic and not t[].read.set(t[].s, _arr(t[].client_secret)):
        return ALERT_INTERNAL_ERROR
    var cfg = TlsConfigPtr(unsafe_from_address=t[].config)
    if cfg[].issue_tickets and t[].send_ticket and not _send_ticket(t):
        return ALERT_INTERNAL_ERROR
    # The transcript is complete: nothing after the handshake is hashed into it
    # (a KeyUpdate is the one message taken from here on), so its state isn't
    # held for the connection's life.
    t[].transcript.end()
    t[].state = _OPEN
    return 0


comptime _CLOSE_NOTIFY = "\x01\x00"
"""A warning-level close_notify alert."""
comptime _KEY_UPDATE_NOT_REQUESTED = "\x18\x00\x00\x01\x00"
comptime _KEY_UPDATE_REQUESTED = "\x18\x00\x00\x01\x01"


def _handle_key_update(t: TlsPtr, msg: Int, msg_len: Int) -> Int:
    """The client's keys move on; if it asks, ours do too (RFC 8446 4.6.3)."""
    if msg_len != 5:
        return ALERT_DECODE_ERROR
    var request = _byte(msg + 4)
    if request > 1:
        return ALERT_ILLEGAL_PARAMETER
    var secret = Array[UInt8, MAX_HASH](fill=0)
    var next = _arr(secret)
    var ok = next_traffic_secret(t[].s, _arr(t[].client_secret), next)
    for i in range(MAX_HASH):
        t[].client_secret[i] = secret[i]
    ok = ok and t[].read.set(t[].s, _arr(t[].client_secret))
    # One answer waits at a time: a client that asks again before it has
    # read the answer is answered by that one (the next record is under a
    # key newer than every request), so a client that doesn't read can't
    # make answers pile up behind what it isn't reading.
    if ok and request == 1 and not t[].answer_waits:
        t[].answer_waits = True
        ok = t[].write.seal(t[].tx, CT_HANDSHAKE, Int(_KEY_UPDATE_NOT_REQUESTED.ptr()), 5)
        ok = ok and next_traffic_secret(t[].s, _arr(t[].server_secret), next)
        for i in range(MAX_HASH):
            t[].server_secret[i] = secret[i]
        ok = ok and t[].write.set(t[].s, _arr(t[].server_secret))
    wipe(next, MAX_HASH)
    _ = secret^
    return 0 if ok else ALERT_INTERNAL_ERROR


def _client_auth(t: TlsPtr) -> Int:
    return TlsConfigPtr(unsafe_from_address=t[].config)[].client_auth


@always_inline
def _client_flight(t: TlsPtr) -> Bool:
    """Waiting for the client's second flight (its Finished, and its
    certificate before that if asked)."""
    var st = t[].state
    return st == _WAIT_FINISHED or st == _WAIT_CERT or st == _WAIT_CERT_VERIFY


def _handle_handshake(t: TlsPtr, msg: Int, msg_len: Int) -> Int:
    var kind = _byte(msg)
    if (t[].state == _WAIT_HELLO or t[].state == _WAIT_HELLO2) and kind == HS_CLIENT_HELLO:
        return _handle_client_hello(t, msg, msg_len)
    if t[].state == _WAIT_FINISHED and kind == HS_FINISHED:
        return _handle_finished(t, msg, msg_len)
    if t[].state == _WAIT_CERT and kind == HS_CERTIFICATE:
        return _handle_client_certificate(t, msg, msg_len)
    if t[].state == _WAIT_CERT_VERIFY and kind == HS_CERTIFICATE_VERIFY:
        return _handle_client_verify(t, msg, msg_len)
    if t[].state == _WAIT_CERT and kind == HS_FINISHED:
        return ALERT_CERTIFICATE_REQUIRED if _client_auth(t) == CLIENT_AUTH_REQUIRED else ALERT_UNEXPECTED_MESSAGE
    if t[].state == _OPEN and kind == HS_KEY_UPDATE and not t[].quic:
        return _handle_key_update(t, msg, msg_len)  # QUIC has its own (RFC 9001 6)
    return ALERT_UNEXPECTED_MESSAGE


def _handshake_bytes(t: TlsPtr, data: Int, n: Int) -> Int:
    """Reassemble handshake messages and handle each complete one: 0, or
    the alert to send."""
    t[].hs.append(data, n)
    while t[].hs.readable() >= 4:
        var p = t[].hs.read_ptr()
        var msg_len = 4 + (_byte(p + 1) << 16 | _byte(p + 2) << 8 | _byte(p + 3))
        if msg_len > MAX_CLIENT_HELLO:
            return ALERT_DECODE_ERROR
        if t[].hs.readable() < msg_len:
            break
        var before = t[].state
        var kind = _byte(p)
        if kind == HS_KEY_UPDATE and not _no_progress(t):
            return ALERT_UNEXPECTED_MESSAGE
        var code = _handle_handshake(t, p, msg_len)
        if code != 0:
            return code
        t[].hs.consume(msg_len)
        if t[].state != before:
            t[].idle = 0  # the handshake moved on
        # The messages a key change follows end their record (a client's
        # Certificate and CertificateVerify don't).
        var key_change = kind == HS_CLIENT_HELLO or kind == HS_FINISHED or kind == HS_KEY_UPDATE
        if key_change and t[].hs.readable() > 0:
            return ALERT_UNEXPECTED_MESSAGE  # a key change ends its record (RFC 8446 5.1)
    if t[].state == _OPEN and t[].hs.readable() == 0:
        t[].hs = ByteBuf(0)  # the handshake's over; a KeyUpdate (rare) grows it again
    return 0


def _no_progress(t: TlsPtr) -> Bool:
    """Count a record (or KeyUpdate) that made no progress: False once
    there have been too many in a row (`_MAX_IDLE_RECORDS`)."""
    t[].idle += 1
    return t[].idle <= _MAX_IDLE_RECORDS


def _skip_early(t: TlsPtr, length: Int) -> Int:
    """Drop a record of rejected 0-RTT data (RFC 8446 4.2.10)."""
    if length > t[].early_skip:
        return -ALERT_UNEXPECTED_MESSAGE  # more than we skip
    t[].early_skip -= length
    t[].rx.consume(HEADER_LEN + length)
    return 1


def _process_record(t: TlsPtr) -> Int:
    """Handle one complete record from `rx`: 1 if one was handled, 0 if
    more input is needed or the reader still has data, or -alert."""
    if t[].plain_left:
        return 0
    var avail = t[].rx.readable()
    if avail < HEADER_LEN:
        return 0
    var p = t[].rx.read_ptr()
    var outer = _byte(p)
    var length = _byte(p + 3) << 8 | _byte(p + 4)
    if outer < CT_CHANGE_CIPHER_SPEC or outer > CT_APPLICATION_DATA:
        return -ALERT_UNEXPECTED_MESSAGE  # not a TLS record (an SSL 2.0 hello, say)
    if length > MAX_CIPHERTEXT or (outer != CT_APPLICATION_DATA and length > MAX_PLAINTEXT):
        return -ALERT_RECORD_OVERFLOW
    if avail < HEADER_LEN + length:
        return 0
    var content = p + HEADER_LEN
    var content_type = outer
    var content_len = length
    if outer == CT_CHANGE_CIPHER_SPEC:
        # Compatibility mode's dummy, one byte 0x01: dropped from the first
        # complete ClientHello to the client's Finished, however many and
        # even inside a fragmented handshake message (RFC 8446 5); a long
        # run of them is refused (`_no_progress`).
        var expected = _client_flight(t) or t[].state == _WAIT_HELLO2
        if not expected or length != 1 or _byte(content) != 1 or not _no_progress(t):
            return -ALERT_UNEXPECTED_MESSAGE
        t[].rx.consume(HEADER_LEN + length)
        return 1
    if outer == CT_APPLICATION_DATA and t[].early_skip > 0 and t[].state == _WAIT_HELLO2:
        return _skip_early(t, length)  # 0-RTT data after a HelloRetryRequest
    if outer == CT_ALERT and (not t[].read.active() or _client_flight(t)):
        # A plaintext alert: a client that can't (or won't) use our keys
        # aborts this way during the handshake.
        content_type = CT_ALERT
    elif t[].read.active():
        if outer != CT_APPLICATION_DATA:
            return -ALERT_UNEXPECTED_MESSAGE
        var ct = 0
        content_len = t[].read.open(p, length, ct)
        if content_len == -1 and t[].early_skip > 0:
            return _skip_early(t, length)  # 0-RTT data we didn't accept
        t[].early_skip = 0
        if content_len == -2:
            return -ALERT_RECORD_OVERFLOW
        if content_len == -3:
            return -ALERT_UNEXPECTED_MESSAGE  # no content type
        if content_len < 0:
            return -ALERT_BAD_RECORD_MAC
        content_type = ct
    elif outer != CT_HANDSHAKE or length == 0:
        return -ALERT_UNEXPECTED_MESSAGE  # only the ClientHello comes unprotected
    if t[].hs.readable() > 0 and content_type != CT_HANDSHAKE:
        return -ALERT_UNEXPECTED_MESSAGE  # inside a fragmented handshake message (RFC 8446 5.1)
    var code = 0
    if content_type == CT_HANDSHAKE:
        if content_len == 0:
            return -ALERT_UNEXPECTED_MESSAGE
        code = _handshake_bytes(t, content, content_len)
    elif content_type == CT_APPLICATION_DATA:
        if t[].state != _OPEN:
            return -ALERT_UNEXPECTED_MESSAGE
        if content_len == 0 and not _no_progress(t):
            return -ALERT_UNEXPECTED_MESSAGE
        if content_len > 0:
            t[].idle = 0
            # An application record opens in place, even when the
            # socket read more than one. Drain this one before reading
            # the next header or making room for another socket read.
            t[].rx.consume(HEADER_LEN)
            t[].plain_left = content_len
            t[].plain_tail = length - content_len
            return 1
    elif content_type == CT_ALERT:
        if content_len == 0:
            return -ALERT_UNEXPECTED_MESSAGE
        if content_len != 2:
            return -ALERT_DECODE_ERROR
        if _byte(content + 1) == ALERT_CLOSE_NOTIFY and t[].state == _OPEN:
            t[].state = _PEER_CLOSED
        else:
            t[].state = _FAILED  # the peer's error; nothing to answer
            t[].tx.clear()
    else:
        return -ALERT_UNEXPECTED_MESSAGE
    if code != 0:
        return -code
    t[].rx.consume(HEADER_LEN + length)
    return 1


def _fail(t: TlsPtr, alert: Int):
    """Queue a fatal alert (protected once we have keys) and stop."""
    var record = Array[UInt8, 2](fill=0)
    record[0] = 2  # fatal
    record[1] = UInt8(alert)
    if t[].write.active():
        _ = t[].write.seal(t[].tx, CT_ALERT, Int(record.unsafe_ptr()), 2)
    else:
        append_plaintext(t[].tx, CT_ALERT, Int(record.unsafe_ptr()), 2)
    _ = record^
    t[].state = _FAILED


def _rest(t: TlsPtr, now: Int):
    """An open session waits for its peer, with nothing read and unhandled. If
    that is how it was a second ago or more too, its requests don't follow one
    another, and what its keys can be made again from is freed until the next
    record (`RecordKeys.park`): a held connection keeps 600 bytes less of AEAD
    context for each one freed. A session whose requests come one after another
    never gets here with a second behind it, and pays nothing; one that does pays
    for a context made again (under a tenth of a microsecond) at its next record.
    The first wait after the handshake counts as one after a long time."""
    if now - t[].rested >= _PARK_AFTER_NS:
        t[].read.park(True)
        t[].write.park(False)
    t[].rested = now


def _drain(src: Int, gen: Int, t: TlsPtr) -> Int:
    """After a fatal alert: half-close, then read and drop whatever the peer
    still sends until it closes (a lingering close). Closing with its data
    unread would reset the connection, and a reset can destroy the alert
    before the peer reads it. WANT_READ while waiting; ERR_TLS when done."""
    if not t[].draining:
        t[].draining = True
        t[].plain_left = 0
        t[].plain_tail = 0
        TcpStream(src, gen).shutdown_write()
    while t[].drained < _MAX_DRAIN:
        t[].rx.clear()
        t[].rx.reserve(MAX_PLAINTEXT)
        var n = TcpTransport.recv(src, gen, 0, t[].rx.write_ptr(), t[].rx.writable())
        if n == WANT_READ:
            return WANT_READ
        if n <= 0:
            break
        t[].drained += n
    return ERR_TLS


def _flush(src: Int, gen: Int, t: TlsPtr) -> Int:
    """Write `tx` to the socket: 1 when it's empty, WANT_* or an error."""
    while t[].tx.readable() > 0:
        var k = TcpTransport.send(src, gen, 0, t[].tx.read_ptr(), t[].tx.readable())
        if k < 0:
            return k
        t[].tx.consume(k)
    t[].answer_waits = False
    return 1


comptime _SEND_NOW = 0
"""`_send_ready`: a new record may be sealed."""


@always_inline
def _send_ready(src: Int, gen: Int, state: Int, t: TlsPtr) -> Int:
    """Whether a send may seal a new record: `_SEND_NOW`, or what the send
    returns instead: how many bytes the record already waiting in `tx` carried
    (its send is now done), WANT_READ (the handshake isn't done; reading drives
    it), WANT_WRITE, or an error."""
    if t[].state == _FAILED:
        return ERR_TLS
    if t[].pending > 0:
        var r = _flush(src, gen, t)
        if r != 1:
            return r
        var k = t[].pending
        t[].pending = 0
        return k
    if t[].state != _OPEN and t[].state != _PEER_CLOSED:
        return WANT_READ
    if t[].sent_close:
        return ERR_TLS
    var cfg = TlsConfigPtr(unsafe_from_address=t[].config)
    if t[].write.seq >= UInt64(cfg[].rekey_after) and not tls_key_update(state, False):
        return ERR_TLS  # a fresh key before this one is used up
    return _SEND_NOW


# --------------------------------------------------------------------------
# The transport
# --------------------------------------------------------------------------


struct TlsTransport(Transport):
    """TLS 1.3 (server side) over `TcpTransport`; `config` is a TlsConfig's
    address."""

    @staticmethod
    def open(src: Int, gen: Int, config: Int) -> Int:
        if config == 0:
            return -1
        var mem = alloc(Layout[TlsConn].single())
        mem.unsafe_ptr().unsafe_write(TlsConn(config))
        return Int(mem^.unsafe_leak())

    @staticmethod
    def queued(src: Int, gen: Int, state: Int) -> Int:
        var t = _tls(state)
        if t[].plain_left > 0:
            return t[].plain_left
        # With no buffered record, the bytes already received bound
        # the plaintext they can yield. They may include framing or
        # only part of a record. The caller still reads in either case.
        if t[].rx.readable() == 0:
            return TcpTransport.queued(src, gen, 0)
        return -1

    @staticmethod
    def recv(src: Int, gen: Int, state: Int, dst: Int, room: Int) -> Int:
        var t = _tls(state)
        while True:
            if t[].state == _FAILED:
                var r = _flush(src, gen, t)  # the alert
                if r != 1:
                    return r if r == WANT_WRITE else ERR_TLS
                return _drain(src, gen, t)
            if t[].plain_left > 0:
                var n = min(room, t[].plain_left)
                copy_bytes(dst, t[].rx.read_ptr(), n)
                t[].consume_plain(n)
                return n
            if t[].state == _PEER_CLOSED:
                return 0
            var step = _process_record(t)
            if step < 0:
                _fail(t, -step)
                continue
            if step == 1:
                continue
            # What a read queued (the answer to a KeyUpdate) is written
            # before waiting for the peer, unless a send is waiting for
            # room: then it goes out under that send, behind the record it
            # was sealed after. (The connection has one wait for room, and
            # the reader taking it left the send waiting to its deadline.)
            if t[].tx.readable() > 0 and not t[].send_waits:
                var r = _flush(src, gen, t)
                if r != 1:
                    return r
            ref pool = exec_at(src_at(src)[].executor)[].io.bufs
            pool.take(t[].rx, HEADER_LEN + MAX_CIPHERTEXT)
            if t[].state != _OPEN:
                # The handshake's flight is written to `tx`, which goes to the pool
                # when the connection first waits: taken from it too, or every
                # handshake would add a buffer there that none takes out.
                pool.take(t[].tx, 2048)
            t[].reserve_record()
            var n = TcpTransport.recv(src, gen, 0, t[].rx.write_ptr(), t[].rx.writable())
            if n > 0:
                t[].rx.commit(n)
                continue
            if n == WANT_READ and t[].rx.readable() == 0:
                # Nothing to hold while waiting (`rx` is empty here, and
                # `tx` unless a send is waiting to write it).
                pool.give(t[].rx)
                if t[].tx.readable() == 0:
                    pool.give(t[].tx)
                if t[].state == _OPEN:
                    _rest(t, exec_at(src_at(src)[].executor)[].now())
            return n  # 0 (end of input), WANT_READ or an error

    @staticmethod
    def send(src: Int, gen: Int, state: Int, data: Int, n: Int) -> Int:
        var r = Self._send(src, gen, state, data, n)
        _tls(state)[].send_waits = r == WANT_WRITE
        return r

    @staticmethod
    def _send(src: Int, gen: Int, state: Int, data: Int, n: Int) -> Int:
        var t = _tls(state)
        var ready = _send_ready(src, gen, state, t)
        if ready != _SEND_NOW:
            return ready
        var k = min(n, TlsConfigPtr(unsafe_from_address=t[].config)[].max_fragment)
        if t[].tx.readable() == 0:
            # Sealed in place in the connection's send queue, if it has one
            # (io_uring): no copy of the record into `tx`, nor out of it.
            var room = TcpTransport.send_room(src, gen, sealed_len(k))
            if room > 0:
                if t[].write.seal_to(room, CT_APPLICATION_DATA, data, k):
                    TcpTransport.send_commit(src, gen, sealed_len(k))
                    return k
                TcpTransport.send_commit(src, gen, 0)  # nothing written
            elif room != 0:
                return room  # WANT_WRITE (call again with the same bytes) or an error
        if not t[].write.seal(t[].tx, CT_APPLICATION_DATA, data, k):
            return ERR_TLS
        t[].pending = k
        var r = _flush(src, gen, t)
        if r != 1:
            return r  # WANT_WRITE: the record waits in tx; call again with the same bytes
        t[].pending = 0
        return k

    @staticmethod
    def expect(src: Int, gen: Int, state: Int, n: Int):
        # As records: each with its header, content type and tag.
        var room = tls_record_room(state)
        TcpTransport.expect(src, gen, 0, n + (n // room + 1) * sealed_len(0))

    @staticmethod
    def record_room(state: Int) -> Int:
        return tls_record_room(state)

    @staticmethod
    def send_pieces(src: Int, gen: Int, state: Int, pieces: Int, count: Int, n: Int) -> Int:
        var r = tls_send_pieces(src, gen, state, pieces, count, n)
        _tls(state)[].send_waits = r == WANT_WRITE
        return r

    @staticmethod
    def shutdown(src: Int, gen: Int, state: Int) -> Int:
        var r = tls_shutdown(src, gen, state)
        if r == 1:
            _ = TcpTransport.shutdown(src, gen, 0)
        return r

    @staticmethod
    def close(src: Int, gen: Int, state: Int):
        var t = _tls(state)
        if (t[].state == _OPEN or t[].state == _PEER_CLOSED) and not t[].sent_close:
            if t[].write.seal(t[].tx, CT_ALERT, Int(_CLOSE_NOTIFY.ptr()), 2):
                _ = _flush(src, gen, t)  # best effort: one attempt, no waiting
        t.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=t).unsafe_with_layout(Layout[TlsConn].single()))
        TcpTransport.close(src, gen, 0)

    @staticmethod
    def protocol(state: Int) -> Int:
        var t = _tls(state)
        if len(t[].alpn) == 2 and t[].alpn[0] == UInt8(ord("h")) and t[].alpn[1] == UInt8(ord("2")):
            return PROTO_H2
        return PROTO_HTTP11 if len(t[].alpn) > 0 else PROTO_UNKNOWN


def tls_record_room(state: Int) -> Int:
    """The most content one record carries on this session (`send`'s and
    `tls_send_pieces`'s limit)."""
    var t = _tls(state)
    return TlsConfigPtr(unsafe_from_address=t[].config)[].max_fragment


def tls_send_pieces(src: Int, gen: Int, state: Int, pieces: Int, count: Int, n: Int) -> Int:
    """`TlsTransport.send` of one record whose content is `count` pieces,
    (address, length) Int pairs at `pieces`, `n` bytes in all (at most
    `tls_record_room`): sealed from where they are (`seal_gather`), into the
    connection's send queue on io_uring. `n` once the record is taken,
    WANT_WRITE (call again with the same pieces), WANT_READ, or an error."""
    var t = _tls(state)
    if n > TlsConfigPtr(unsafe_from_address=t[].config)[].max_fragment:
        return ERR_TLS
    var ready = _send_ready(src, gen, state, t)
    if ready != _SEND_NOW:
        return ready
    if t[].tx.readable() == 0:
        var room = TcpTransport.send_room(src, gen, sealed_len(n))
        if room > 0:
            if t[].write.seal_gather(room, CT_APPLICATION_DATA, pieces, count, n):
                TcpTransport.send_commit(src, gen, sealed_len(n))
                return n
            TcpTransport.send_commit(src, gen, 0)
            return ERR_TLS
        elif room != 0:
            return room  # WANT_WRITE or an error
    t[].tx.reserve(sealed_len(n))
    if not t[].write.seal_gather(t[].tx.write_ptr(), CT_APPLICATION_DATA, pieces, count, n):
        return ERR_TLS
    t[].tx.commit(sealed_len(n))
    t[].pending = n
    var r = _flush(src, gen, t)
    if r != 1:
        return r  # WANT_WRITE: the record waits in tx; call again with the same pieces
    t[].pending = 0
    return n


def tls_held(state: Int) -> Int:
    """Readable bytes in the session's own buffers. Count once on the
    connection, even when many requests share it. pending is a length
    within the send already accounted for, with no storage of its own."""
    if state == 0:
        return 0
    var t = _tls(state)
    var n = t[].rx.readable() - t[].plain_tail + t[].hs.readable() + t[].tx.readable()
    if t[].q != 0:
        var q = _q(t)
        for k in range(len(q[].out)):
            n += q[].out[k].readable()
    return n


def tls_alpn(state: Int) -> String:
    """The ALPN protocol a session chose ("" if none)."""
    var t = _tls(state)
    var out = String()
    for i in range(len(t[].alpn)):
        out += chr(Int(t[].alpn[i]))
    return out^


def tls_resumed(state: Int) -> Bool:
    """Whether a session resumed from a ticket."""
    return _tls(state)[].resumed


def tls_is_open(state: Int) -> Bool:
    """Whether the handshake is complete (and the session not failed)."""
    var st = _tls(state)[].state
    return st == _OPEN or st == _PEER_CLOSED


def tls_server_name(state: Int) -> String:
    """The host name the client asked for (SNI), or ""."""
    var t = _tls(state)
    var out = String()
    for i in range(len(t[].sni)):
        out += chr(Int(t[].sni[i]))
    return out^


def tls_group(state: Int) -> Int:
    """The key exchange group used (IANA code)."""
    return _tls(state)[].group


def tls_client_certificate(state: Int) -> ClientCertificate:
    """The certificate the client authenticated with (or the one of the
    session it resumed), once the handshake is done; else empty. Read from
    its DER the first time it's asked for. 0 (no TLS) is empty too."""
    if state == 0 or not tls_is_open(state):
        return ClientCertificate()
    var t = _tls(state)
    if len(t[].peer) == 0:
        if len(t[].peer_der) > 0:
            t[].peer.append(client_certificate_from_der(t[].peer_der))
        else:
            t[].peer.append(ClientCertificate())
    return t[].peer[0].copy()


def tls_cert_requested(state: Int) -> Bool:
    """Whether the handshake asked the client for a certificate."""
    return _tls(state)[].cert_requested


def tls_hello_retried(state: Int) -> Bool:
    """Whether the handshake needed a HelloRetryRequest."""
    return _tls(state)[].retried


def tls_export(state: Int, label: StringSpan, context: Int, context_len: Int, dst: Int, n: Int) -> Bool:
    """Keying material exported from the session (RFC 8446 7.5):
    HKDF-Expand-Label(Derive-Secret(exporter_master_secret, label, ""),
    "exporter", Hash(context), n). No context and an empty one are the
    same in TLS 1.3."""
    var t = _tls(state)
    if not tls_is_open(state):
        return False
    var s = t[].s
    var buf = Array[UInt8, 3 * MAX_HASH](fill=0)
    var empty = Int(buf.unsafe_ptr())
    var ctx = empty + MAX_HASH
    var secret = ctx + MAX_HASH
    var ok: Bool
    try:
        var h0 = HashState(s.digest)
        var h1 = HashState(s.digest)
        ok = h0.current(empty) == s.hash_len
        ok = ok and (context_len == 0 or h1.update(context, context_len))
        ok = ok and h1.current(ctx) == s.hash_len
    except:
        ok = False
    ok = ok and hkdf_expand_label(secret, s.hash_len, s, _arr(t[].exporter), label, empty, s.hash_len)
    ok = ok and hkdf_expand_label(dst, n, s, secret, "exporter", ctx, s.hash_len)
    wipe(secret, MAX_HASH)
    _ = buf^
    return ok


def tls_shutdown(src: Int, gen: Int, state: Int) -> Int:
    """Send close_notify now, keeping the session open for reading (recv
    returns 0 once the peer's close_notify arrives). 1, WANT_WRITE (call
    again), or an error; later sends fail."""
    var t = _tls(state)
    if not t[].sent_close:
        if t[].state != _OPEN and t[].state != _PEER_CLOSED:
            return ERR_TLS
        if not t[].write.seal(t[].tx, CT_ALERT, Int(_CLOSE_NOTIFY.ptr()), 2):
            return ERR_TLS
        t[].sent_close = True
    return _flush(src, gen, t)


def tls_key_update(state: Int, request_peer: Bool) -> Bool:
    """Move our sending keys on (RFC 8446 4.6.3): queue a KeyUpdate, sent
    before the next record, asking the peer to update too if
    `request_peer`."""
    var t = _tls(state)
    if t[].state != _OPEN and t[].state != _PEER_CLOSED:
        return False
    var ok: Bool
    if request_peer:
        ok = t[].write.seal(t[].tx, CT_HANDSHAKE, Int(_KEY_UPDATE_REQUESTED.ptr()), 5)
    else:
        ok = t[].write.seal(t[].tx, CT_HANDSHAKE, Int(_KEY_UPDATE_NOT_REQUESTED.ptr()), 5)
    var secret = Array[UInt8, MAX_HASH](fill=0)
    ok = ok and next_traffic_secret(t[].s, _arr(t[].server_secret), _arr(secret))
    if ok:
        # Only a secret that was derived takes the old one's place: were the
        # KeyUpdate not sealed, or the derivation to fail, what `secret` holds
        # is not a secret, and a later update would derive keys from it.
        for i in range(MAX_HASH):
            t[].server_secret[i] = secret[i]
    wipe(_arr(secret), MAX_HASH)
    _ = secret^
    return ok and t[].write.set(t[].s, _arr(t[].server_secret))


# --------------------------------------------------------------------------
# TLS over QUIC (RFC 9001): the handshake without records
# --------------------------------------------------------------------------

comptime QUIC_INITIAL = 0
comptime QUIC_HANDSHAKE = 1
comptime QUIC_APP = 2
"""Encryption levels, for `quic_crypto`, `quic_output` and `quic_secrets`
(QUIC's 0-RTT level carries no handshake data)."""


def _no_params_hook(peer: Int, peer_len: Int, ours: Int, ours_len: Int):
    pass


def quic_session(
    config: Int, params: Int, params_len: Int, hook: def(Int, Int, Int, Int) thin -> None = _no_params_hook
) -> Int:
    """A server session for one QUIC connection, sending our transport
    parameters (the `params_len` bytes at `params`, which `hook` may change): its
    address, for the `quic_*` and `tls_*` functions and `quic_free`; or 0."""
    if config == 0:
        return 0
    var mem = alloc(Layout[TlsConn].single())
    mem.unsafe_ptr().unsafe_write(TlsConn(config))
    var state = Int(mem^.unsafe_leak())
    var t = _tls(state)
    var side = alloc(Layout[_QuicSide].single())
    side.unsafe_ptr().unsafe_write(_QuicSide(hook))
    t[].q = Int(side^.unsafe_leak())
    t[].quic = True
    for _ in range(3):
        _q(t)[].out.append(ByteBuf(1024))
    for i in range(params_len):
        _q(t)[].params.append(UInt8(_byte(params + i)))
    return state


def quic_free(state: Int):
    if state == 0:
        return
    var t = _tls(state)
    t.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=t).unsafe_with_layout(Layout[TlsConn].single()))


def _quic_level(t: TlsPtr) -> Int:
    """The level the client's next handshake bytes belong to."""
    if t[].state == _WAIT_HELLO or t[].state == _WAIT_HELLO2:
        return QUIC_INITIAL
    if _client_flight(t):
        return QUIC_HANDSHAKE
    return QUIC_APP


def quic_crypto(state: Int, level: Int, data: Int, n: Int) -> Int:
    """The client's CRYPTO data at `level`, in order (QUIC reassembles the
    frames): 0, or the TLS alert that ends the connection (QUIC sends it as
    CRYPTO_ERROR, 0x100 plus the alert). Bytes at a level the handshake
    isn't at are refused: unexpected_message (RFC 9001 4.1.3)."""
    var t = _tls(state)
    if t[].state == _FAILED or t[].state == _PEER_CLOSED:
        return ALERT_UNEXPECTED_MESSAGE
    if n == 0:
        return 0
    if level != _quic_level(t):
        t[].state = _FAILED
        return ALERT_UNEXPECTED_MESSAGE
    var code = _handshake_bytes(t, data, n)
    if code != 0:
        t[].state = _FAILED
    return code


def quic_output(state: Int, level: Int) -> Pointer[ByteBuf, MutUntrackedOrigin]:
    """Our handshake bytes at `level` not yet sent: QUIC takes them into
    CRYPTO frames and consumes what it took."""
    return Pointer(to=_q(_tls(state))[].out[level]).unsafe_origin_cast[MutUntrackedOrigin]()


def quic_secrets(state: Int, level: Int, client_dst: Int, server_dst: Int) -> Int:
    """The client's and the server's traffic secrets at QUIC_HANDSHAKE or
    QUIC_APP, into buffers of MAX_HASH bytes: their length (the suite's
    hash), or 0 while the handshake doesn't have them. The handshake
    secrets are there from the ServerHello until the client's Finished, so
    QUIC takes them as soon as `quic_crypto` has handled the ClientHello;
    the 1-RTT ones from then on."""
    var t = _tls(state)
    var n = t[].s.hash_len
    var client: Int
    if level == QUIC_HANDSHAKE and _client_flight(t):
        client = _arr(t[].client_secret)
        unsafe_memcpy(
            dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=server_dst),
            src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=_arr(_q(t)[].server_hs)),
            count=n,
        )
    elif level == QUIC_APP and (_client_flight(t) or t[].state == _OPEN):
        client = _arr(t[].client_app) if _client_flight(t) else _arr(t[].client_secret)
        unsafe_memcpy(
            dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=server_dst),
            src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=_arr(t[].server_secret)),
            count=n,
        )
    else:
        return 0
    unsafe_memcpy(
        dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=client_dst),
        src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=client),
        count=n,
    )
    return n


def quic_cipher(state: Int) -> Int:
    """The negotiated cipher suite (its IANA code), once there is one."""
    return _tls(state)[].s.id


def quic_handshake_done(state: Int) -> Bool:
    """The client's Finished arrived and checked out."""
    return _tls(state)[].state == _OPEN


def quic_peer_params(state: Int) -> List[UInt8]:
    """The client's transport parameters, as it sent them."""
    return _q(_tls(state))[].peer_params.copy()
