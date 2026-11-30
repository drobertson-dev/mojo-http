"""TLS 1.3 client sessions, for the outbound client (mojo_http/client):
one connection's handshake and records, with no I/O of their own. The
caller writes `tx` to the socket, reads into the room `tls_room` gives,
and hands what arrived to `tls_received`, which appends the application
data to the caller's buffer. A caller that sends in one step and may be
left with a part unsent uses `tls_out` and `tls_sent_part`; one whose write
waits on the socket, keeping the address it was given while another task
reads, sets the records aside first (`tls_out_take`): what a read seals
meanwhile, the answer to a KeyUpdate, waits behind them and never moves
them.

    ClientHello                       ->
                                      <-  ServerHello, [ChangeCipherSpec],
                                          {EncryptedExtensions, Certificate,
                                           CertificateVerify, Finished}
    [ChangeCipherSpec], {Finished}    ->
    application data both ways (NewSessionTicket dropped, KeyUpdate handled)

The profile (docs/OUTBOUND.md):
- **Versions and algorithms:** TLS 1.3 only, X25519, AES-128-GCM-SHA256
  or ChaCha20-Poly1305-SHA256.
- **The server's signature:** ECDSA P-256 or P-384, or RSA-PSS with
  SHA-256 or SHA-384 (RSA keys of 2048 bits or more).
- **Its certificate:** checked (x509.mojo) before the client sends
  anything of its own. SNI only for DNS names.
- **ALPN:** offers http/1.1 (or the session's `alpn`: "postgresql", or
  none for Redis). A server may leave it out, but not choose another.
- **Verification** (`verify`): the chain and the name (VERIFY_FULL, the
  default), the chain only (VERIFY_CA), or neither (VERIFY_NONE, for
  PostgreSQL's sslmode=require: encrypted, the server unchecked). The
  CertificateVerify signature is checked in every case.
- **Client certificates** (mutual TLS): a server's CertificateRequest is
  answered with the session's `TlsIdentity` (Certificate, then a
  CertificateVerify signed with a scheme the server listed: ECDSA P-256 or
  P-384, RSA-PSS), or with an empty Certificate when there is none or no
  scheme fits; the server then decides.
- **Not supported** (the handshake fails): HelloRetryRequest, TLS 1.2,
  PSK and 0-RTT, a CertificateRequest after the handshake.
- **Tickets:** checked for form and dropped, 32 at most.
- **The end:** a TCP EOF without close_notify is truncation
  (ERR_TLS_TRUNCATED), which the caller reports.

No alert is sent on a failure: the connection is closed. Secrets, hashes
and what is signed live in the session, on the heap: no address of a
stack value goes to a call (probes/p31). The table of the extension
types a message has shown (`ExtensionTypes`, 8 KiB) is on the stack of
the function that reads the message: it is indexed in place, through a
method that is always inlined, and its address is given to no call."""

from std.atomic import Atomic, Ordering
from std.memory import alloc, dealloc, Layout, ThinAllocation, unsafe_memcpy

from mojo_http.http.buffer import ByteBuf, copy_bytes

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
    x25519,
    x25519_public,
)
from .keys import MAX_HASH, KeySchedule, Suite, finished_key, finished_mac, next_traffic_secret, suite
from .messages import (
    ALERT_CLOSE_NOTIFY,
    EXT_ALPN,
    EXT_EARLY_DATA,
    EXT_KEY_SHARE,
    EXT_SERVER_NAME,
    EXT_SIGNATURE_ALGORITHMS,
    EXT_SUPPORTED_GROUPS,
    EXT_SUPPORTED_VERSIONS,
    ExtensionTypes,
    GROUP_X25519,
    HS_CERTIFICATE,
    HS_CERTIFICATE_REQUEST,
    HS_CERTIFICATE_VERIFY,
    HS_CLIENT_HELLO,
    HS_ENCRYPTED_EXTENSIONS,
    HS_FINISHED,
    HS_KEY_UPDATE,
    HS_NEW_SESSION_TICKET,
    HS_SERVER_HELLO,
    SIG_ECDSA_SECP256R1_SHA256,
    SIG_ECDSA_SECP384R1_SHA384,
    SIG_RSA_PSS_RSAE_SHA256,
    SIG_RSA_PSS_RSAE_SHA384,
    SIG_RSA_PSS_RSAE_SHA512,
    TLS13,
    _Reader,
    _append_u16,
    _append_u24,
    build_certificate,
    build_certificate_verify,
    build_finished,
    certificate_verify_input,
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
)
from .x509 import leaf_key, verify_chain

comptime ERR_TLS_CLIENT = 7200
"""The handshake or a record failed."""
comptime ERR_TLS_CERTIFICATE = 7201
"""The server's certificate isn't trusted for the name asked for."""
comptime ERR_TLS_TRUNCATED = 7202
"""The connection closed without close_notify."""

comptime _SIG_ECDSA_SECP384R1_SHA384 = SIG_ECDSA_SECP384R1_SHA384
comptime _ALERT_CERTIFICATE_REQUIRED = 116

comptime _WAIT_SERVER_HELLO = 0
comptime _WAIT_EXTENSIONS = 1
comptime _WAIT_CERTIFICATE = 2
comptime _WAIT_VERIFY = 3
comptime _WAIT_FINISHED = 4
comptime _OPEN = 5
comptime _CLOSED = 6
"""The server's close_notify arrived."""
comptime _FAILED = 7

comptime _MAX_MESSAGE = 1 << 16
"""The largest handshake message taken (a Certificate, in practice)."""
comptime _MAX_CHAIN = 16
comptime _MAX_TICKETS = 32
comptime _REKEY_AFTER = 1 << 24
"""Records sent under one key before a KeyUpdate replaces it (the server's
bound, session.mojo)."""
comptime _MAX_IDLE_RECORDS = 32
"""KeyUpdates and empty application data records in a row, with no
application data between them, taken at most: the 33rd is refused (the
server's bound, session.mojo)."""
comptime _KEEP_TAKEN = 1 << 16
"""The most storage kept for the records set aside for a write once they
are sent: a large message's is freed."""

comptime _HRR_RANDOM = "\xcf\x21\xad\x74\xe5\x9a\x61\x11\xbe\x1d\x8c\x02\x1e\x65\xb8\x91\xc2\xa2\x11\x16\x7a\xbb\x8c\x5e\x07\x9e\x09\xe2\xc8\xa8\x33\x9c"
"""SHA-256("HelloRetryRequest"), the random of a HelloRetryRequest (RFC
8446 4.1.3)."""
comptime _CCS_RECORD = "\x14\x03\x03\x00\x01\x01"
"""The dummy ChangeCipherSpec of middlebox compatibility mode (RFC 8446 D.4)."""
comptime _KEY_UPDATE_NOT_REQUESTED = "\x18\x00\x00\x01\x00"
comptime _KEY_UPDATE_REQUESTED = "\x18\x00\x00\x01\x01"


comptime VERIFY_FULL = 2
"""The server's chain, and that it's for the host (or IP)."""
comptime VERIFY_CA = 1
"""The chain, whatever name it's for."""
comptime VERIFY_NONE = 0
"""Neither: encrypted, but to whoever answered."""


struct _Identity(Movable):
    var refs: Atomic[Int]
    var chain: List[List[UInt8]]
    var key: PrivateKey
    var kind: Int
    var bits: Int

    def __init__(out self, var chain: List[List[UInt8]], var key: PrivateKey, kind: Int, bits: Int):
        self.refs = Atomic[Int](1)
        self.chain = chain^
        self.key = key^
        self.kind = kind
        self.bits = bits


comptime _IdentityPtr = Pointer[_Identity, MutUntrackedOrigin]


def _identity_retain(addr: Int):
    if addr != 0:
        _ = _IdentityPtr(unsafe_from_address=addr)[].refs.fetch_add[ordering=Ordering.ACQUIRE_RELEASE](1)


def _identity_release(addr: Int):
    if addr == 0:
        return
    var p = _IdentityPtr(unsafe_from_address=addr)
    if p[].refs.fetch_sub[ordering=Ordering.ACQUIRE_RELEASE](1) == 1:
        p.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[_Identity].single()))


struct TlsIdentity(ImplicitlyCopyable):
    """A client certificate chain (leaf first) and its private key, which
    a TLS client presents when a server asks (mutual TLS): ECDSA P-256 or
    P-384, or RSA of 2048 bits or more. Empty (the default) for none.
    Copies share it; it is freed with the last."""

    var addr: Int
    """The shared `_Identity`, or 0."""

    def __init__(out self):
        self.addr = 0

    def __init__(out self, cert_pem: StringSpan, key_pem: StringSpan) raises:
        """From PEM text; raises if the key doesn't match the (first)
        certificate or isn't a kind a TLS 1.3 client signs with."""
        var chain = certificate_chain_der(cert_pem)
        var key = PrivateKey(key_pem)
        if not certificate_matches_key(cert_pem, key):
            raise Error("the client key doesn't match the (first) client certificate")
        var kind = key.kind()
        var bits = key.bits()
        if not ((kind == KEY_EC and (bits == 256 or bits == 384)) or (kind == KEY_RSA and bits >= 2048)):
            raise Error("unsupported client key: use ECDSA P-256 or P-384, or RSA of 2048 bits or more")
        var mem = alloc(Layout[_Identity].single())
        mem.unsafe_ptr().unsafe_write(_Identity(chain^, key^, kind, bits))
        self.addr = Int(mem^.unsafe_leak())

    @staticmethod
    def from_files(cert_file: String, key_file: String) raises -> TlsIdentity:
        """From a PEM certificate file and a PEM (unencrypted) key file."""
        var cert: String
        var key: String
        with open(cert_file, "r") as f:
            cert = f.read()
        with open(key_file, "r") as f:
            key = f.read()
        return TlsIdentity(cert, key)

    def __init__(out self, *, copy: Self):
        self.addr = copy.addr
        _identity_retain(self.addr)

    def __deinit__(deinit self):
        _identity_release(self.addr)

    def present(self) -> Bool:
        return self.addr != 0


struct TlsClient(Movable):
    var state: Int
    var code: Int
    """0, or the failure's code (`why` says what)."""
    var why: String
    var host: String
    var ip: List[UInt8]
    """The address's bytes when the host is an IP literal; else empty."""
    var store: Int
    """The TrustStore's X509_STORE (the client's TLS config keeps it)."""
    var rx: ByteBuf
    var tx: ByteBuf
    var taken: ByteBuf
    """The records set aside for a write that waits (`tls_out_take`), where
    they stay until `tls_taken_sent`. Nothing is appended here."""
    var answer_waits: Bool
    """Our answer to a KeyUpdate is in `tx`, not yet on its way: a request
    that arrives meanwhile is answered by it too."""
    var idle: Int
    """KeyUpdates and empty records in a row (`_MAX_IDLE_RECORDS`)."""
    var ext_lookups: Int
    """The lookups made to tell a repeated extension, in the messages taken
    so far: one for each extension (`ExtensionTypes.looked`; the tests
    count them)."""
    var hs: ByteBuf
    var s: Suite
    var ks: KeySchedule
    var transcript: HashState
    var read: RecordKeys
    var write: RecordKeys
    var private_key: Array[UInt8, 32]
    var session_id: Array[UInt8, 32]
    var shared: Array[UInt8, 32]
    var server_secret: Array[UInt8, MAX_HASH]
    var client_secret: Array[UInt8, MAX_HASH]
    var h: Array[UInt8, MAX_HASH]
    var fkey: Array[UInt8, MAX_HASH]
    var mac: Array[UInt8, MAX_HASH]
    var content: Array[UInt8, 160]
    var peer_key: Int
    """The certificate's `EVP_PKEY`, until its CertificateVerify."""
    var tickets: Int
    var alpn: String
    """The application protocol offered ("" for none)."""
    var alpn_chosen: Bool
    """The server named it as its choice (it may also say nothing)."""
    var verify: Int
    var identity: Int
    """The `_Identity` presented if the server asks (a reference held), or
    0."""
    var cert_requested: Bool
    """The server sent a CertificateRequest."""
    var cert_scheme: Int
    """The scheme our CertificateVerify uses (0: an empty Certificate)."""
    var client_app: Array[UInt8, MAX_HASH]
    """Our application secret, while our last flight is put together."""

    def __init__(out self, store: Int, host: String, var ip: List[UInt8], alpn: String = "http/1.1", verify: Int = VERIFY_FULL, identity: Int = 0):
        self.state = _WAIT_SERVER_HELLO
        self.code = 0
        self.why = String()
        self.host = host.copy()
        self.ip = ip^
        self.store = store
        self.rx = ByteBuf(HEADER_LEN + MAX_CIPHERTEXT)
        self.tx = ByteBuf(1024)
        self.taken = ByteBuf(1024)
        self.answer_waits = False
        self.idle = 0
        self.ext_lookups = 0
        self.hs = ByteBuf(4096)
        self.s = Suite(0, 0, 0, 0, 0)
        self.ks = KeySchedule()
        self.transcript = HashState()
        self.read = RecordKeys()
        self.write = RecordKeys()
        self.private_key = Array[UInt8, 32](fill=0)
        self.session_id = Array[UInt8, 32](fill=0)
        self.shared = Array[UInt8, 32](fill=0)
        self.server_secret = Array[UInt8, MAX_HASH](fill=0)
        self.client_secret = Array[UInt8, MAX_HASH](fill=0)
        self.h = Array[UInt8, MAX_HASH](fill=0)
        self.fkey = Array[UInt8, MAX_HASH](fill=0)
        self.mac = Array[UInt8, MAX_HASH](fill=0)
        self.content = Array[UInt8, 160](fill=0)
        self.peer_key = 0
        self.tickets = 0
        self.alpn = alpn.copy()
        self.alpn_chosen = False
        self.verify = verify
        self.identity = identity
        _identity_retain(identity)
        self.cert_requested = False
        self.cert_scheme = 0
        self.client_app = Array[UInt8, MAX_HASH](fill=0)

    def __deinit__(deinit self):
        _identity_release(self.identity)
        wipe(Int(self.client_app.unsafe_ptr()), MAX_HASH)
        if self.peer_key != 0:
            _ = PublicKey(owned_pkey=self.peer_key)  # frees it
        wipe(Int(self.private_key.unsafe_ptr()), 32)
        wipe(Int(self.shared.unsafe_ptr()), 32)
        wipe(Int(self.server_secret.unsafe_ptr()), MAX_HASH)
        wipe(Int(self.client_secret.unsafe_ptr()), MAX_HASH)
        wipe(Int(self.fkey.unsafe_ptr()), MAX_HASH)
        self.ks.wipe()


comptime _Ptr = Pointer[TlsClient, MutUntrackedOrigin]


@always_inline
def _tls(addr: Int) -> _Ptr:
    return _Ptr(unsafe_from_address=addr)


@always_inline
def _byte(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


@always_inline
def _at(a: Array[UInt8, MAX_HASH]) -> Int:
    return Int(a.unsafe_ptr())


def _fail(t: _Ptr, code: Int, var why: String) -> Bool:
    """Stop with `code`, the first failure's; False, for the caller to
    return."""
    if t[].code == 0:
        t[].code = code
        t[].why = why^
    t[].state = _FAILED
    return False


def _bad(t: _Ptr, what: StaticString) -> Bool:
    return _fail(t, ERR_TLS_CLIENT, String(what))


# --------------------------------------------------------------------------
# The session's life
# --------------------------------------------------------------------------


def tls_client_new(
    store: Int, host: String, var ip: List[UInt8], alpn: String = "http/1.1", verify: Int = VERIFY_FULL, identity: Int = 0
) -> Int:
    """A session to `host` (a DNS name, or an IP literal whose bytes are
    `ip`) verified against `store` as `verify` says, offering `alpn` ("" for
    no ALPN), presenting the TlsIdentity whose `addr` is `identity` if the
    server asks for a certificate (0: none), its ClientHello queued: its
    address, to free with `tls_client_free`. Check `tls_code` (entropy can
    fail)."""
    var mem = alloc(Layout[TlsClient].single())
    mem.unsafe_ptr().unsafe_write(TlsClient(store, host, ip^, alpn, verify, identity))
    var addr = Int(mem^.unsafe_leak())
    _ = _hello(_tls(addr))
    return addr


def tls_client_free(addr: Int):
    if addr == 0:
        return
    var t = _tls(addr)
    t.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=t).unsafe_with_layout(Layout[TlsClient].single()))


def tls_code(addr: Int) -> Int:
    return _tls(addr)[].code


def tls_why(addr: Int) -> String:
    return _tls(addr)[].why.copy()


def tls_open(addr: Int) -> Bool:
    """Whether the handshake is done (and the session not failed)."""
    var st = _tls(addr)[].state
    return st == _OPEN or st == _CLOSED


def tls_alpn_chosen(addr: Int) -> Bool:
    """Whether the server chose the protocol offered (RFC 7301), rather than
    leaving the extension out. For a protocol that must be agreed, as
    HTTP/2's `h2` (RFC 9113 3.2)."""
    return _tls(addr)[].alpn_chosen


def tls_closed(addr: Int) -> Bool:
    """Whether the server's close_notify has arrived."""
    return _tls(addr)[].state == _CLOSED


def tls_reusable(addr: Int) -> Bool:
    """Whether the connection can carry another request: open, with
    nothing received or queued past the last response."""
    var t = _tls(addr)
    var unsent = t[].tx.readable() + t[].taken.readable()
    return t[].state == _OPEN and t[].rx.readable() == 0 and unsent == 0 and t[].hs.readable() == 0


def tls_out(addr: Int) -> Int:
    """The records waiting for the socket, and their length."""
    return _tls(addr)[].tx.read_ptr()


def tls_out_len(addr: Int) -> Int:
    return _tls(addr)[].tx.readable()


def tls_sent(addr: Int):
    """`tls_out` was written whole, in one step: nothing was sealed since
    `tls_out_len` was read."""
    var t = _tls(addr)
    t[].tx.clear()
    t[].answer_waits = False


def tls_sent_part(addr: Int, n: Int):
    """`n` bytes of `tls_out` were written (a non-blocking socket's partial
    write); the rest stays."""
    var t = _tls(addr)
    t[].tx.consume(n)
    if t[].tx.readable() == 0:
        t[].answer_waits = False


def tls_out_take(addr: Int) -> Int:
    """Set the records waiting for the socket aside for a write that waits
    (it keeps their address across its waits, while another task may read):
    their length. They are at `tls_taken` and stay there until
    `tls_taken_sent`; what is sealed meanwhile waits in `tls_out` for the
    next write, so the bytes go out in the order they were sealed. One
    write at a time: not called again before `tls_taken_sent`."""
    var t = _tls(addr)
    if t[].taken.readable() == 0:
        swap(t[].tx, t[].taken)
        t[].answer_waits = False
    return t[].taken.readable()


def tls_taken(addr: Int) -> Int:
    """The records `tls_out_take` set aside, and their length."""
    return _tls(addr)[].taken.read_ptr()


def tls_taken_len(addr: Int) -> Int:
    return _tls(addr)[].taken.readable()


def tls_taken_sent(addr: Int):
    """The records set aside were written whole."""
    var t = _tls(addr)
    if t[].taken.cap > _KEEP_TAKEN:
        t[].taken = ByteBuf(1024)
    else:
        t[].taken.clear()


def tls_room(addr: Int) -> Int:
    """Where the socket's next bytes go (at least one record's room)."""
    var t = _tls(addr)
    t[].rx.reserve(HEADER_LEN + MAX_CIPHERTEXT)
    return t[].rx.write_ptr()


def tls_room_len(addr: Int) -> Int:
    return _tls(addr)[].rx.writable()


def tls_received(addr: Int, n: Int, mut dest: List[UInt8], mut filled: Int) -> Int:
    """`n` bytes arrived at `tls_room`: each complete record handled, its
    application data appended to `dest` at `filled` (which moves on). 0,
    or the failure's code (`tls_why`)."""
    var t = _tls(addr)
    t[].rx.commit(n)
    while t[].state != _FAILED and t[].state != _CLOSED:
        if not _record(t, dest, filled):
            break
    return t[].code


def tls_seal(addr: Int, data: Int, n: Int) -> Bool:
    """Queue `n` bytes of application data, as records of at most 2^14
    bytes (a KeyUpdate first, once a key has sealed enough)."""
    var t = _tls(addr)
    if t[].state != _OPEN and t[].state != _CLOSED:
        return False
    var done = 0
    while done < n:
        if t[].write.seq >= UInt64(_REKEY_AFTER) and not _update_write(t):
            return _bad(t, "the TLS key update failed")
        var k = min(n - done, MAX_PLAINTEXT)
        if not t[].write.seal(t[].tx, CT_APPLICATION_DATA, data + done, k):
            return _bad(t, "sealing a TLS record failed")
        done += k
    return True


def tls_close_notify(addr: Int) -> Bool:
    """Queue this side's close_notify (RFC 8446 6.1): the end of what it
    sends. The session still receives, and the connection stays open until
    it is closed."""
    var t = _tls(addr)
    if t[].state != _OPEN and t[].state != _CLOSED:
        return False
    var alert = List[UInt8](length=2, fill=UInt8(1))  # (level: warning)
    alert[1] = UInt8(ALERT_CLOSE_NOTIFY)
    var ok = t[].write.seal(t[].tx, CT_ALERT, Int(alert.unsafe_ptr()), 2)
    _ = alert^
    if not ok:
        return _bad(t, "sealing a TLS record failed")
    return True


# --------------------------------------------------------------------------
# The handshake
# --------------------------------------------------------------------------


def _hello(t: _Ptr) -> Bool:
    """Queue the ClientHello (RFC 8446 4.1.2), with a fresh X25519 key and
    a legacy session id (compatibility mode, D.4)."""
    var ok = random_bytes(Int(t[].private_key.unsafe_ptr()), 32)
    ok = ok and random_bytes(Int(t[].session_id.unsafe_ptr()), 32)
    ok = ok and random_bytes(Int(t[].content.unsafe_ptr()), 32)  # the client random
    ok = ok and t[].transcript.start(sha256())  # each suite offered hashes with SHA-256
    if not ok:
        return _bad(t, "TLS setup failed (randomness or hashing)")
    x25519_public(Int(t[].shared.unsafe_ptr()), Int(t[].private_key.unsafe_ptr()))
    var exts = ByteBuf(256)
    if len(t[].ip) == 0:
        var n = t[].host.byte_length()
        _append_u16(exts, EXT_SERVER_NAME)  # one host_name (RFC 6066 3)
        _append_u16(exts, n + 5)
        _append_u16(exts, n + 3)
        exts.append_byte(0)
        _append_u16(exts, n)
        exts.append_str(t[].host)
    exts.append_str("\x00\x0a\x00\x04\x00\x02\x00\x1d")  # supported_groups: x25519
    exts.append_str("\x00\x0d\x00\x0a\x00\x08\x04\x03\x05\x03\x08\x04\x08\x05")  # signature_algorithms
    exts.append_str("\x00\x2b\x00\x03\x02\x03\x04")  # supported_versions: TLS 1.3
    exts.append_str("\x00\x33\x00\x26\x00\x24\x00\x1d\x00\x20")  # key_share: x25519
    exts.append(Int(t[].shared.unsafe_ptr()), 32)
    var an = t[].alpn.byte_length()
    if an > 0:
        _append_u16(exts, EXT_ALPN)  # one protocol (RFC 7301 3.1)
        _append_u16(exts, an + 3)
        _append_u16(exts, an + 1)
        exts.append_byte(UInt8(an))
        exts.append_str(t[].alpn)
    var msg = ByteBuf(128 + exts.readable())
    msg.append_byte(UInt8(HS_CLIENT_HELLO))
    _append_u24(msg, 2 + 32 + 1 + 32 + 2 + 4 + 2 + 2 + exts.readable())
    _append_u16(msg, 0x0303)
    msg.append(Int(t[].content.unsafe_ptr()), 32)
    msg.append_byte(32)
    msg.append(Int(t[].session_id.unsafe_ptr()), 32)
    msg.append_str("\x00\x04\x13\x01\x13\x03")  # AES-128-GCM-SHA256, ChaCha20-Poly1305-SHA256
    msg.append_str("\x01\x00")  # compression: null
    _append_u16(msg, exts.readable())
    msg.append(exts.read_ptr(), exts.readable())
    wipe(Int(t[].shared.unsafe_ptr()), 32)
    if not t[].transcript.update(msg.read_ptr(), msg.readable()):
        return _bad(t, "TLS setup failed (hashing)")
    append_plaintext(t[].tx, CT_HANDSHAKE, msg.read_ptr(), msg.readable())
    _ = exts^
    _ = msg^
    return True


def _server_hello(t: _Ptr, m: Int, n: Int) -> Bool:
    """ServerHello (RFC 8446 4.1.3): TLS 1.3, one of our suites, an X25519
    share; then the handshake keys."""
    var r = _Reader(m, 4, n)
    var legacy = r.u16()
    var random = r.take(32)
    var sid = r.sub(1)
    var cipher = r.u16()
    var compression = r.u8()
    var exts = r.sub(2)
    if not r.done():
        return _bad(t, "a malformed ServerHello")
    var version = 0
    var share = -1
    var share_group = 0
    var other = False
    while exts.ok and exts.pos < exts.end:
        var kind = exts.u16()
        var e = exts.sub(2)
        if kind == EXT_SUPPORTED_VERSIONS and version == 0:
            version = e.u16()
        elif kind == EXT_KEY_SHARE and share_group == 0:
            share_group = e.u16()
            var key = e.sub(2)
            if key.end - key.pos == 32:
                share = key.pos
        else:
            other = True
            _ = e.take(e.end - e.pos)
        if not e.done():
            return _bad(t, "a malformed ServerHello")
    if not exts.ok:
        return _bad(t, "a malformed ServerHello")
    if ct_equal(m + random, Int(_HRR_RANDOM.ptr()), 32):
        return _bad(t, "the server asks for a HelloRetryRequest, which this client doesn't support")
    if legacy != 0x0303 or version != TLS13:
        return _bad(t, "the server doesn't speak TLS 1.3")
    if sid.end - sid.pos != 32 or not ct_equal(m + sid.pos, Int(t[].session_id.unsafe_ptr()), 32):
        return _bad(t, "the ServerHello doesn't echo the session id")
    if (cipher != 0x1301 and cipher != 0x1303) or compression != 0:
        return _bad(t, "the server chose a cipher suite this client didn't offer")
    if other:
        return _bad(t, "the ServerHello has an extension this client didn't offer")
    if share_group != GROUP_X25519 or share < 0:
        return _bad(t, "the server chose a key exchange this client didn't offer")
    t[].s = suite(cipher)
    var ok = t[].transcript.update(m, n)
    ok = ok and x25519(Int(t[].shared.unsafe_ptr()), Int(t[].private_key.unsafe_ptr()), m + share)
    wipe(Int(t[].private_key.unsafe_ptr()), 32)
    if not ok:
        return _bad(t, "the server's key share is unusable")
    try:
        t[].ks.start(t[].s)
    except:
        return _bad(t, "the TLS key schedule failed")
    ok = t[].ks.to_handshake(Int(t[].shared.unsafe_ptr()), 32)
    wipe(Int(t[].shared.unsafe_ptr()), 32)
    ok = ok and t[].transcript.current(_at(t[].h)) == t[].s.hash_len
    ok = ok and t[].ks.derive(_at(t[].server_secret), "s hs traffic", _at(t[].h))
    ok = ok and t[].ks.derive(_at(t[].client_secret), "c hs traffic", _at(t[].h))
    ok = ok and t[].read.set(t[].s, _at(t[].server_secret)) and t[].write.set(t[].s, _at(t[].client_secret))
    if not ok:
        return _bad(t, "the TLS key schedule failed")
    t[].state = _WAIT_EXTENSIONS
    return True


def _extensions(t: _Ptr, m: Int, n: Int) -> Bool:
    """EncryptedExtensions (RFC 8446 4.3.1): only answers to what was
    offered. ALPN is the one offered, or absent; supported_groups is the
    server's preference, which we ignore."""
    var r = _Reader(m, 4, n)
    var exts = r.sub(2)
    if not r.done():
        return _bad(t, "malformed EncryptedExtensions")
    var seen = ExtensionTypes()
    while exts.ok and exts.pos < exts.end:
        var kind = exts.u16()
        var e = exts.sub(2)
        if not seen.first(kind):
            return _bad(t, "a repeated extension in EncryptedExtensions")
        if kind == EXT_SERVER_NAME:
            if len(t[].ip) > 0:
                return _bad(t, "EncryptedExtensions has an extension this client didn't offer")
        elif kind == EXT_ALPN:
            var names = e.sub(2)
            var len_name = names.u8()
            var at = names.take(len_name)
            if not names.done():
                return _bad(t, "malformed EncryptedExtensions")
            var an = t[].alpn.byte_length()
            if an == 0 or len_name != an or not ct_equal(m + at, Int(t[].alpn.unsafe_ptr()), an):
                return _bad(t, "the server chose an application protocol other than the one offered")
            t[].alpn_chosen = True
        elif kind == EXT_SUPPORTED_GROUPS:
            var groups = e.sub(2)
            var k = groups.end - groups.pos
            if not groups.ok or k == 0 or k % 2 != 0:
                return _bad(t, "malformed EncryptedExtensions")
            _ = groups.take(k)
        else:
            return _bad(t, "EncryptedExtensions has an extension this client didn't offer")
        if not e.done():
            return _bad(t, "malformed EncryptedExtensions")
    if not exts.ok or not t[].transcript.update(m, n):
        return _bad(t, "malformed EncryptedExtensions")
    t[].ext_lookups += seen.looked
    t[].state = _WAIT_CERTIFICATE
    return True


def _certificate(t: _Ptr, m: Int, n: Int) -> Bool:
    """Certificate (RFC 8446 4.4.2): the chain, verified for the host."""
    var r = _Reader(m, 4, n)
    var context = r.sub(1)
    var list_len = r.u24()
    var at = r.take(list_len)
    if not r.done() or context.end != context.pos:
        return _bad(t, "a malformed Certificate")
    var entries = _Reader(m, at, at + list_len)
    var chain = List[List[UInt8]]()
    while entries.ok and entries.pos < entries.end:
        var k = entries.u24()
        var der = entries.take(k)
        var ext = entries.sub(2)
        if not entries.ok or k == 0:
            return _bad(t, "a malformed Certificate")
        if ext.end != ext.pos:
            return _bad(t, "certificate extensions this client didn't ask for")
        if len(chain) == _MAX_CHAIN:
            return _bad(t, "a chain of more than 16 certificates")
        var cert = List[UInt8](length=k, fill=0)
        unsafe_memcpy(
            dest=cert.unsafe_ptr(),
            src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=m + der),
            count=k,
        )
        chain.append(cert^)
    if not entries.ok:
        return _bad(t, "a malformed Certificate")
    var v = leaf_key(chain) if t[].verify == VERIFY_NONE else verify_chain(t[].store, chain, t[].host, t[].ip, t[].verify == VERIFY_FULL)
    if v[0] == 0:
        return _fail(t, ERR_TLS_CERTIFICATE, v[1].copy())
    t[].peer_key = v[0]
    if not t[].transcript.update(m, n):
        return _bad(t, "TLS hashing failed")
    t[].state = _WAIT_VERIFY
    return True


def _verify(t: _Ptr, m: Int, n: Int) -> Bool:
    """CertificateVerify (RFC 8446 4.4.3): the certificate's key signed the
    transcript so far, with a scheme offered and fit for the key."""
    var r = _Reader(m, 4, n)
    var scheme = r.u16()
    var sig = r.sub(2)
    if not r.done() or sig.end == sig.pos:
        return _bad(t, "a malformed CertificateVerify")
    var key = PublicKey(owned_pkey=t[].peer_key)
    t[].peer_key = 0
    var rsa = scheme == SIG_RSA_PSS_RSAE_SHA256 or scheme == SIG_RSA_PSS_RSAE_SHA384
    var fits: Bool
    if scheme == SIG_ECDSA_SECP256R1_SHA256:
        fits = key.kind() == KEY_EC and key.curve() == NID_P256
    elif scheme == _SIG_ECDSA_SECP384R1_SHA384:
        fits = key.kind() == KEY_EC and key.curve() == NID_P384
    elif rsa:
        if key.kind() == KEY_RSA and key.bits() < 2048:
            return _fail(t, ERR_TLS_CERTIFICATE, "the certificate's RSA key is under 2048 bits")
        fits = key.kind() == KEY_RSA
    else:
        return _bad(t, "the server signed with a scheme this client didn't offer")
    if not fits:
        return _bad(t, "the server's signature scheme doesn't fit its certificate's key")
    if t[].transcript.current(_at(t[].h)) != t[].s.hash_len:
        return _bad(t, "TLS hashing failed")
    var k = certificate_verify_input(Int(t[].content.unsafe_ptr()), _at(t[].h), t[].s.hash_len)
    var digest = sha384() if scheme == _SIG_ECDSA_SECP384R1_SHA384 or scheme == SIG_RSA_PSS_RSAE_SHA384 else sha256()
    if not key.verify(digest, rsa, Int(t[].content.unsafe_ptr()), k, m + sig.pos, sig.end - sig.pos):
        return _bad(t, "the server's CertificateVerify signature is wrong")
    if not t[].transcript.update(m, n):
        return _bad(t, "TLS hashing failed")
    t[].state = _WAIT_FINISHED
    return True


def _cert_request(t: _Ptr, m: Int, n: Int) -> Bool:
    """CertificateRequest (RFC 8446 4.3.2), before the server's
    Certificate: an empty context (the main handshake's), and
    signature_algorithms, from which our CertificateVerify's scheme is
    chosen (none fitting our key: we'll send an empty Certificate). Other
    extensions (certificate_authorities, oid_filters) are ignored."""
    if t[].cert_requested:
        return _bad(t, "a second CertificateRequest")
    var r = _Reader(m, 4, n)
    var context = r.sub(1)
    var exts = r.sub(2)
    if not r.done() or context.end != context.pos:
        return _bad(t, "a malformed CertificateRequest")
    var seen = ExtensionTypes()
    var sigs = False
    var scheme = 0
    while exts.ok and exts.pos < exts.end:
        var kind = exts.u16()
        var e = exts.sub(2)
        if not seen.first(kind):
            return _bad(t, "a repeated extension in CertificateRequest")
        if kind == EXT_SIGNATURE_ALGORITHMS:
            var list = e.sub(2)
            if not e.done() or (list.end - list.pos) % 2 != 0 or list.end == list.pos:
                return _bad(t, "a malformed CertificateRequest")
            sigs = True
            var best = 99
            while list.ok and list.pos < list.end:
                var offered = list.u16()
                var rank = _scheme_rank(t[].identity, offered)
                if rank < best:
                    best = rank
                    scheme = offered
        elif not e.ok:
            return _bad(t, "a malformed CertificateRequest")
    if not exts.ok or not sigs:
        return _bad(t, "a CertificateRequest without signature_algorithms")
    if not t[].transcript.update(m, n):
        return _bad(t, "TLS hashing failed")
    t[].ext_lookups += seen.looked
    t[].cert_requested = True
    t[].cert_scheme = scheme
    return True


def _scheme_rank(identity: Int, scheme: Int) -> Int:
    """How well `scheme` suits our key (lower is better), 99 if not at
    all: the key's own hash for ECDSA, RSA-PSS with SHA-256 first."""
    if identity == 0:
        return 99
    var id = _IdentityPtr(unsafe_from_address=identity)
    if id[].kind == KEY_EC:
        if id[].bits == 256 and scheme == SIG_ECDSA_SECP256R1_SHA256:
            return 0
        if id[].bits == 384 and scheme == SIG_ECDSA_SECP384R1_SHA384:
            return 0
        return 99
    if scheme == SIG_RSA_PSS_RSAE_SHA256:
        return 0
    if scheme == SIG_RSA_PSS_RSAE_SHA384:
        return 1
    return 2 if scheme == SIG_RSA_PSS_RSAE_SHA512 else 99


def _client_auth_flight(t: _Ptr, mut flight: ByteBuf) -> Bool:
    """Our Certificate, and CertificateVerify when we sign, into `flight`
    and the transcript (after the server's Finished, before ours)."""
    var mark = flight.end
    if t[].cert_scheme == 0:
        build_certificate(flight, List[List[UInt8]]())  # none to send
        return t[].transcript.update(flight.ptr() + mark, flight.end - mark)
    var id = _IdentityPtr(unsafe_from_address=t[].identity)
    build_certificate(flight, id[].chain)
    if not t[].transcript.update(flight.ptr() + mark, flight.end - mark):
        return False
    var s = t[].s
    if t[].transcript.current(_at(t[].h)) != s.hash_len:
        return False
    var scheme = t[].cert_scheme
    var k = certificate_verify_input(Int(t[].content.unsafe_ptr()), _at(t[].h), s.hash_len, client=True)
    var digest = sha256()
    if scheme == SIG_ECDSA_SECP384R1_SHA384 or scheme == SIG_RSA_PSS_RSAE_SHA384:
        digest = sha384()
    elif scheme == SIG_RSA_PSS_RSAE_SHA512:
        digest = sha512()
    var sig = List[UInt8](length=MAX_SIGNATURE, fill=0)
    var sig_len = id[].key.sign(digest, id[].kind == KEY_RSA, Int(t[].content.unsafe_ptr()), k, Int(sig.unsafe_ptr()), len(sig))
    if sig_len <= 0:
        return False
    mark = flight.end
    build_certificate_verify(flight, scheme, Int(sig.unsafe_ptr()), sig_len)
    _ = sig^
    return t[].transcript.update(flight.ptr() + mark, flight.end - mark)


def _finished(t: _Ptr, m: Int, n: Int) -> Bool:
    """The server's Finished (RFC 8446 4.4.4); then our flight (our
    certificate if asked, and Finished), and the application keys."""
    var s = t[].s
    if n != 4 + s.hash_len:
        return _bad(t, "a malformed Finished")
    var ok = t[].transcript.current(_at(t[].h)) == s.hash_len
    ok = ok and finished_key(s, _at(t[].server_secret), _at(t[].fkey))
    ok = ok and finished_mac(s, _at(t[].fkey), _at(t[].h), _at(t[].mac))
    if not ok:
        return _bad(t, "TLS hashing failed")
    if not ct_equal(_at(t[].mac), m + 4, s.hash_len):
        return _bad(t, "the server's Finished doesn't verify")
    # The application secrets come from the transcript up to the server's
    # Finished; our Finished covers our certificate too.
    ok = t[].transcript.update(m, n) and t[].transcript.current(_at(t[].h)) == s.hash_len
    ok = ok and finished_key(s, _at(t[].client_secret), _at(t[].fkey))
    ok = ok and t[].ks.to_master()
    ok = ok and t[].ks.derive(_at(t[].server_secret), "s ap traffic", _at(t[].h))
    ok = ok and t[].ks.derive(_at(t[].client_app), "c ap traffic", _at(t[].h))
    t[].ks.wipe()
    if not ok:
        return _bad(t, "the TLS key schedule failed")
    var flight = ByteBuf(4096)
    if t[].cert_requested and not _client_auth_flight(t, flight):
        return _bad(t, "signing our CertificateVerify failed")
    ok = t[].transcript.current(_at(t[].h)) == s.hash_len
    ok = ok and finished_mac(s, _at(t[].fkey), _at(t[].h), _at(t[].mac))
    build_finished(flight, _at(t[].mac), s.hash_len)
    t[].tx.append_str(_CCS_RECORD)
    var done = 0
    while ok and done < flight.readable():
        var k = min(flight.readable() - done, MAX_PLAINTEXT)
        ok = t[].write.seal(t[].tx, CT_HANDSHAKE, flight.read_ptr() + done, k)
        done += k
    _ = flight^
    wipe(_at(t[].fkey), MAX_HASH)
    for i in range(MAX_HASH):
        t[].client_secret[i] = t[].client_app[i]
    wipe(_at(t[].client_app), MAX_HASH)
    ok = ok and t[].read.set(s, _at(t[].server_secret)) and t[].write.set(s, _at(t[].client_secret))
    if not ok:
        return _bad(t, "the TLS key schedule failed")
    t[].state = _OPEN
    return True


def _ticket(t: _Ptr, m: Int, n: Int) -> Bool:
    """NewSessionTicket (RFC 8446 4.6.1): checked for form, then dropped
    (this client doesn't resume)."""
    if t[].tickets == _MAX_TICKETS:
        return _bad(t, "more than 32 session tickets")
    t[].tickets += 1
    var r = _Reader(m, 4, n)
    _ = r.take(8)  # ticket_lifetime, ticket_age_add
    var nonce = r.sub(1)
    var ticket = r.sub(2)
    var exts = r.sub(2)
    if not r.done() or not nonce.ok or ticket.end == ticket.pos:
        return _bad(t, "a malformed NewSessionTicket")
    var seen = ExtensionTypes()
    while exts.ok and exts.pos < exts.end:
        var kind = exts.u16()
        var e = exts.sub(2)
        if not seen.first(kind):
            return _bad(t, "a malformed NewSessionTicket")
        if not e.ok or (kind == EXT_EARLY_DATA and e.end - e.pos != 4):
            return _bad(t, "a malformed NewSessionTicket")
    if not exts.ok:
        return _bad(t, "a malformed NewSessionTicket")
    t[].ext_lookups += seen.looked
    return True


def _update_write(t: _Ptr, request: Bool = False) -> Bool:
    """Our KeyUpdate (update_not_requested, unless `request`: this client
    never asks, its tests do), then our next keys."""
    var message = Int(_KEY_UPDATE_REQUESTED.ptr()) if request else Int(_KEY_UPDATE_NOT_REQUESTED.ptr())
    var ok = t[].write.seal(t[].tx, CT_HANDSHAKE, message, 5)
    ok = ok and next_traffic_secret(t[].s, _at(t[].client_secret), _at(t[].h))
    for i in range(MAX_HASH):
        t[].client_secret[i] = t[].h[i]
    wipe(_at(t[].h), MAX_HASH)
    return ok and t[].write.set(t[].s, _at(t[].client_secret))


def _key_update(t: _Ptr, m: Int, n: Int) -> Bool:
    """The server's KeyUpdate (RFC 8446 4.6.3): its next keys; ours too
    if it asks."""
    if n != 5 or _byte(m + 4) > 1:
        return _bad(t, "a malformed KeyUpdate")
    t[].idle += 1
    if t[].idle > _MAX_IDLE_RECORDS:
        return _bad(t, "more than 32 TLS KeyUpdates in a row")
    var ok = next_traffic_secret(t[].s, _at(t[].server_secret), _at(t[].h))
    for i in range(MAX_HASH):
        t[].server_secret[i] = t[].h[i]
    wipe(_at(t[].h), MAX_HASH)
    ok = ok and t[].read.set(t[].s, _at(t[].server_secret))
    # One answer waits at a time, behind what a write is sending: a server
    # that asks again before it has read the answer is answered by that
    # one (the next application data is under a key newer than every
    # request), so a server that doesn't read can't make answers pile up.
    if ok and _byte(m + 4) == 1 and not t[].answer_waits:
        ok = _update_write(t)
        t[].answer_waits = ok
    return ok or _bad(t, "the TLS key update failed")


def _message(t: _Ptr, m: Int, n: Int) -> Bool:
    var kind = _byte(m)
    var st = t[].state
    if st == _WAIT_SERVER_HELLO and kind == HS_SERVER_HELLO:
        return _server_hello(t, m, n)
    if st == _WAIT_EXTENSIONS and kind == HS_ENCRYPTED_EXTENSIONS:
        return _extensions(t, m, n)
    if st == _WAIT_CERTIFICATE and kind == HS_CERTIFICATE:
        return _certificate(t, m, n)
    if st == _WAIT_CERTIFICATE and kind == HS_CERTIFICATE_REQUEST:
        return _cert_request(t, m, n)
    if st == _WAIT_VERIFY and kind == HS_CERTIFICATE_VERIFY:
        return _verify(t, m, n)
    if st == _WAIT_FINISHED and kind == HS_FINISHED:
        return _finished(t, m, n)
    if st == _OPEN and kind == HS_NEW_SESSION_TICKET:
        return _ticket(t, m, n)
    if st == _OPEN and kind == HS_KEY_UPDATE:
        return _key_update(t, m, n)
    return _fail(t, ERR_TLS_CLIENT, String("an unexpected TLS handshake message (type ", kind, ")"))


def _handshake(t: _Ptr, data: Int, n: Int) -> Bool:
    """Reassemble handshake messages and handle each complete one."""
    t[].hs.append(data, n)
    while t[].hs.readable() >= 4:
        var m = t[].hs.read_ptr()
        var k = 4 + (_byte(m + 1) << 16 | _byte(m + 2) << 8 | _byte(m + 3))
        if k > _MAX_MESSAGE:
            return _bad(t, "a TLS handshake message over 64 KiB")
        if t[].hs.readable() < k:
            break
        var kind = _byte(m)
        if not _message(t, m, k):
            return False
        t[].hs.consume(k)
        var key_change = kind == HS_SERVER_HELLO or kind == HS_FINISHED or kind == HS_KEY_UPDATE
        if key_change and t[].hs.readable() > 0:
            return _bad(t, "a key change in the middle of a TLS record")  # RFC 8446 5.1
    return True


def _record(t: _Ptr, mut dest: List[UInt8], mut filled: Int) -> Bool:
    """Handle the next record in `rx`, if it is complete: True if one was
    (and the session goes on)."""
    var avail = t[].rx.readable()
    if avail < HEADER_LEN:
        return False
    var p = t[].rx.read_ptr()
    var outer = _byte(p)
    var length = _byte(p + 3) << 8 | _byte(p + 4)
    if outer < CT_CHANGE_CIPHER_SPEC or outer > CT_APPLICATION_DATA:
        return _bad(t, "the server's reply isn't TLS")
    if length > MAX_CIPHERTEXT or (outer != CT_APPLICATION_DATA and length > MAX_PLAINTEXT):
        return _bad(t, "a TLS record over the size limit")
    if avail < HEADER_LEN + length:
        return False
    var content = p + HEADER_LEN
    var kind = outer
    var count = length
    if outer == CT_CHANGE_CIPHER_SPEC:
        # Dropped, however many, from our ClientHello to the server's
        # Finished (RFC 8446 5), even inside a fragmented handshake message.
        if t[].state >= _OPEN or length != 1 or _byte(content) != 1:
            return _bad(t, "an unexpected ChangeCipherSpec")
        t[].rx.consume(HEADER_LEN + length)
        return True
    if t[].read.active():
        if outer != CT_APPLICATION_DATA:
            return _bad(t, "an unprotected TLS record after the ServerHello")
        count = t[].read.open(p, length, kind)
        if count == -2:
            return _bad(t, "a TLS record over the size limit")
        if count == -3:
            return _bad(t, "a TLS record with no content type")
        if count < 0:
            return _bad(t, "a TLS record failed authentication")
    elif outer == CT_ALERT and length == 2:
        return _fail(t, ERR_TLS_CLIENT, String("the server refused the TLS handshake (alert ", _byte(content + 1), ")"))
    elif outer != CT_HANDSHAKE or length == 0:
        return _bad(t, "an unexpected TLS record before the ServerHello")
    if t[].hs.readable() > 0 and kind != CT_HANDSHAKE:
        return _bad(t, "a TLS record inside a fragmented handshake message")
    if kind == CT_HANDSHAKE:
        if count == 0:
            return _bad(t, "an empty TLS handshake record")
        if not _handshake(t, content, count):
            return False
    elif kind == CT_APPLICATION_DATA:
        if t[].state != _OPEN:
            return _bad(t, "application data before the TLS handshake finished")
        if count > 0:
            t[].idle = 0
        else:
            t[].idle += 1
            if t[].idle > _MAX_IDLE_RECORDS:
                return _bad(t, "more than 32 empty TLS records in a row")
        if len(dest) - filled < count:
            dest.resize(filled + count + MAX_PLAINTEXT, 0)
        copy_bytes(Int(dest.unsafe_ptr()) + filled, content, count)
        filled += count
    elif kind == CT_ALERT:
        if count != 2:
            return _bad(t, "a malformed TLS alert")
        var alert = _byte(content + 1)
        if alert == ALERT_CLOSE_NOTIFY and t[].state == _OPEN:
            t[].state = _CLOSED
        elif alert == _ALERT_CERTIFICATE_REQUIRED:
            return _fail(t, ERR_TLS_CLIENT, "the server requires a client certificate (TLS alert 116)")
        elif t[].cert_requested and (alert == 42 or alert == 43 or alert == 44 or alert == 45 or alert == 48):
            return _fail(t, ERR_TLS_CLIENT, String("the server refused our client certificate (TLS alert ", alert, ")"))
        else:
            return _fail(t, ERR_TLS_CLIENT, String("the server sent TLS alert ", alert))
    else:
        return _bad(t, "a TLS record of an unknown type")
    t[].rx.consume(HEADER_LEN + length)
    return True
