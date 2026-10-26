"""TLS 1.3 server sessions: the handshake state machine, and `TlsTransport`,
which carries a connection's bytes over TLS (see mojo_http/net/transport.mojo).

A session reads records from the socket into `rx`, reassembles handshake
messages in `hs`, keeps decrypted application data in `plain` until the
connection takes it, and queues records for the socket in `tx`:

    ClientHello  ->  ServerHello, [ChangeCipherSpec], {EncryptedExtensions,
                     Certificate, CertificateVerify, Finished}
    {Finished}   ->  application data both ways (KeyUpdate handled)

`send` reports bytes as taken only once their record has been written to
the socket; after WANT_WRITE the caller sends the same bytes again (the
connection's send loop does). So when a response counts as sent, it is in
the kernel, closes included.

A client whose key shares are all for groups we don't use gets a
HelloRetryRequest for X25519MLKEM768 or X25519 (RFC 8446 4.1.4).

Not yet: session tickets and resumption, 0-RTT, client certificates.
"""

from std.memory import alloc, dealloc, Layout, ThinAllocation

from mojo_http.http.buffer import ByteBuf
from mojo_http.net.transport import WANT_READ, WANT_WRITE, TcpTransport, Transport
from mojo_http.runtime.io import ERR_TLS

from .crypto import (
    KEY_EC,
    KEY_RSA,
    MAX_SIGNATURE,
    HashState,
    PrivateKey,
    certificate_chain_der,
    certificate_matches_key,
    ct_equal,
    random_bytes,
    sha256,
    wipe,
)
from .kex import MAX_SERVER_SHARE, MAX_SHARED, server_key_exchange, shared_secret_len
from .keys import MAX_HASH, KeySchedule, Suite, finished_key, finished_mac, next_traffic_secret, suite
from .messages import (
    ALERT_BAD_RECORD_MAC,
    ALERT_CLOSE_NOTIFY,
    ALERT_DECODE_ERROR,
    ALERT_DECRYPT_ERROR,
    ALERT_HANDSHAKE_FAILURE,
    ALERT_ILLEGAL_PARAMETER,
    ALERT_INTERNAL_ERROR,
    ALERT_RECORD_OVERFLOW,
    ALERT_UNEXPECTED_MESSAGE,
    HS_CLIENT_HELLO,
    HS_FINISHED,
    HS_KEY_UPDATE,
    MAX_CLIENT_HELLO,
    NEED_HELLO_RETRY,
    SIG_ECDSA_SECP256R1_SHA256,
    SIG_RSA_PSS_RSAE_SHA256,
    ClientHello,
    Negotiated,
    build_certificate,
    build_certificate_verify,
    build_encrypted_extensions,
    build_finished,
    build_hello_retry_request,
    build_server_hello,
    certificate_verify_input,
    negotiate,
    parse_client_hello,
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

comptime HTTP11_ALPN = "\x08http/1.1"


struct TlsConfig(Movable):
    """A listener's certificate chain, private key and ALPN preference,
    shared read-only by its connections."""

    var chain: List[List[UInt8]]
    var key: PrivateKey
    var sig_scheme: Int
    var rsa_pss: Bool
    var alpn: String
    """ProtocolNameList in wire format, most preferred first."""

    def __init__(out self, cert_pem: StringSpan, key_pem: StringSpan, alpn: StringSpan = HTTP11_ALPN) raises:
        """`cert_pem`: the leaf certificate, then any intermediates."""
        self.chain = certificate_chain_der(cert_pem)
        self.key = PrivateKey(key_pem)
        if not certificate_matches_key(cert_pem, self.key):
            raise Error("the private key doesn't match the (first) certificate")
        var kind = self.key.kind()
        if kind == KEY_EC and self.key.bits() == 256:
            self.sig_scheme = SIG_ECDSA_SECP256R1_SHA256
            self.rsa_pss = False
        elif kind == KEY_RSA and self.key.bits() >= 2048:
            self.sig_scheme = SIG_RSA_PSS_RSAE_SHA256
            self.rsa_pss = True
        else:
            raise Error("unsupported key: use ECDSA P-256 or RSA of 2048 bits or more")
        self.alpn = String(alpn)


comptime TlsConfigPtr = Pointer[TlsConfig, MutUntrackedOrigin]

comptime _WAIT_HELLO = 0
comptime _WAIT_FINISHED = 1
comptime _OPEN = 2
comptime _PEER_CLOSED = 3
comptime _FAILED = 4
comptime _WAIT_HELLO2 = 5
"""After a HelloRetryRequest: waiting for the second ClientHello."""

comptime _CCS_RECORD = "\x14\x03\x03\x00\x01\x01"
"""The dummy ChangeCipherSpec of middlebox compatibility mode (RFC 8446 D.4)."""


struct TlsConn(Movable):
    var config: Int
    var state: Int
    var rx: ByteBuf
    var hs: ByteBuf
    var plain: ByteBuf
    var tx: ByteBuf
    var pending: Int
    """Application bytes in the record now in `tx` (see `TlsTransport.send`)."""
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
    var alpn: Array[UInt8, 256]
    var alpn_len: Int
    """The ALPN protocol chosen, if any."""
    var retry_suite: Int
    var retry_group: Int
    """What a HelloRetryRequest committed to."""
    var ccs_sent: Bool

    def __init__(out self, config: Int):
        self.config = config
        self.state = _WAIT_HELLO
        self.rx = ByteBuf(4096)
        self.hs = ByteBuf(2048)
        self.plain = ByteBuf(4096)
        self.tx = ByteBuf(4096)
        self.pending = 0
        self.read = RecordKeys()
        self.write = RecordKeys()
        self.s = Suite(0, 0, 0, 0, 0)
        self.ks = KeySchedule()
        self.transcript = HashState()
        self.client_secret = Array[UInt8, MAX_HASH](fill=0)
        self.server_secret = Array[UInt8, MAX_HASH](fill=0)
        self.client_app = Array[UInt8, MAX_HASH](fill=0)
        self.expected_finished = Array[UInt8, MAX_HASH](fill=0)
        self.alpn = Array[UInt8, 256](fill=0)
        self.alpn_len = 0
        self.retry_suite = 0
        self.retry_group = 0
        self.ccs_sent = False

    def __deinit__(deinit self):
        wipe(Int(self.client_secret.unsafe_ptr()), MAX_HASH)
        wipe(Int(self.server_secret.unsafe_ptr()), MAX_HASH)
        wipe(Int(self.client_app.unsafe_ptr()), MAX_HASH)
        self.ks.wipe()


comptime TlsPtr = Pointer[TlsConn, MutUntrackedOrigin]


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


def _send_hello_retry(t: TlsPtr, msg: Int, msg_len: Int, ch: ClientHello, chosen: Negotiated) -> Int:
    """Ask for a key share for `chosen.group`. The transcript continues from
    message_hash(ClientHello1) and the HelloRetryRequest (RFC 8446 4.4.1)."""
    t[].s = suite(chosen.suite)
    var s = t[].s
    try:
        t[].ks.start(s)
    except:
        return ALERT_INTERNAL_ERROR
    var h1 = Array[UInt8, MAX_HASH](fill=0)
    try:
        var first = HashState(s.digest)
        if not first.update(msg, msg_len) or first.current(_arr(h1)) != s.hash_len:
            return ALERT_INTERNAL_ERROR
    except:
        return ALERT_INTERNAL_ERROR
    var message_hash = ByteBuf(64)
    message_hash.append_byte(254)  # message_hash
    message_hash.append_byte(0)
    message_hash.append_byte(0)
    message_hash.append_byte(UInt8(s.hash_len))
    message_hash.append(_arr(h1), s.hash_len)
    _ = h1^
    if not t[].transcript.start(s.digest):
        return ALERT_INTERNAL_ERROR
    _transcript_add(t, message_hash, 0)
    _ = message_hash^
    var hrr = ByteBuf(128)
    build_hello_retry_request(hrr, msg + ch.session_id_off, ch.session_id_len, chosen.suite, chosen.group)
    _transcript_add(t, hrr, 0)
    append_plaintext(t[].tx, CT_HANDSHAKE, hrr.read_ptr(), hrr.readable())
    _ = hrr^  # keep alive past the copy (R3)
    if ch.session_id_len > 0:
        t[].tx.append_str(_CCS_RECORD)
        t[].ccs_sent = True
    t[].retry_suite = chosen.suite
    t[].retry_group = chosen.group
    t[].state = _WAIT_HELLO2
    return 0


def _handle_client_hello(t: TlsPtr, msg: Int, msg_len: Int) -> Int:
    var cfg = TlsConfigPtr(unsafe_from_address=t[].config)
    var second = t[].state == _WAIT_HELLO2
    var ch = ClientHello.empty()
    var code = parse_client_hello(msg, msg_len, ch)
    if code != 0:
        return code
    var chosen = Negotiated(0, 0, 0, 0, 0, 0, 0)
    code = negotiate(msg, ch, cfg[].sig_scheme, cfg[].alpn, chosen)
    if code == NEED_HELLO_RETRY:
        if second:
            return ALERT_ILLEGAL_PARAMETER  # still no share for the group we asked for
        return _send_hello_retry(t, msg, msg_len, ch, chosen)
    if code != 0:
        return code
    if second and (chosen.suite != t[].retry_suite or chosen.group != t[].retry_group):
        return ALERT_ILLEGAL_PARAMETER
    if not second:
        t[].s = suite(chosen.suite)
        try:
            t[].ks.start(t[].s)
        except:
            return ALERT_INTERNAL_ERROR
        if not t[].transcript.start(t[].s.digest):
            return ALERT_INTERNAL_ERROR
    var s = t[].s
    if not t[].transcript.update(msg, msg_len):
        return ALERT_INTERNAL_ERROR
    for i in range(chosen.alpn_len):
        t[].alpn[i] = UInt8(_byte(msg + chosen.alpn_off + i))
    t[].alpn_len = chosen.alpn_len

    # Key exchange and ServerHello (plaintext, then compatibility CCS).
    var share = Array[UInt8, MAX_SERVER_SHARE](fill=0)
    var secret = Array[UInt8, MAX_SHARED](fill=0)
    var share_len = server_key_exchange(
        chosen.group, msg + chosen.share_off, chosen.share_len, Int(share.unsafe_ptr()), Int(secret.unsafe_ptr())
    )
    if share_len < 0:
        return ALERT_ILLEGAL_PARAMETER
    var random = Array[UInt8, 32](fill=0)
    if not random_bytes(Int(random.unsafe_ptr()), 32):
        return ALERT_INTERNAL_ERROR
    var sh = ByteBuf(256 + share_len)
    build_server_hello(
        sh,
        Int(random.unsafe_ptr()),
        msg + ch.session_id_off,
        ch.session_id_len,
        chosen.suite,
        chosen.group,
        Int(share.unsafe_ptr()),
        share_len,
    )
    _transcript_add(t, sh, 0)
    append_plaintext(t[].tx, CT_HANDSHAKE, sh.read_ptr(), sh.readable())
    _ = sh^  # keep alive: `sh.readable()` would otherwise end it before the copy (R3)
    if ch.session_id_len > 0 and not t[].ccs_sent:
        t[].tx.append_str(_CCS_RECORD)
        t[].ccs_sent = True

    # Handshake traffic secrets.
    var ok = t[].ks.to_handshake(Int(secret.unsafe_ptr()), shared_secret_len(chosen.group))
    wipe(Int(secret.unsafe_ptr()), MAX_SHARED)
    _ = secret^
    _ = share^
    _ = random^
    var h = Array[UInt8, MAX_HASH](fill=0)
    var server_hs = Array[UInt8, MAX_HASH](fill=0)
    ok = ok and t[].transcript.current(_arr(h)) == s.hash_len
    ok = ok and t[].ks.derive(_arr(server_hs), "s hs traffic", _arr(h))
    ok = ok and t[].ks.derive(_arr(t[].client_secret), "c hs traffic", _arr(h))
    ok = ok and t[].write.set(s, _arr(server_hs)) and t[].read.set(s, _arr(t[].client_secret))
    if not ok:
        return ALERT_INTERNAL_ERROR

    # The encrypted flight.
    var flight = ByteBuf(4096)
    build_encrypted_extensions(flight, Int(t[].alpn.unsafe_ptr()), t[].alpn_len)
    _transcript_add(t, flight, 0)
    var mark = flight.end
    build_certificate(flight, cfg[].chain)
    _transcript_add(t, flight, mark)
    _ = t[].transcript.current(_arr(h))
    var content = Array[UInt8, 160](fill=0)
    var n = certificate_verify_input(Int(content.unsafe_ptr()), _arr(h), s.hash_len)
    var sig = List[UInt8](length=MAX_SIGNATURE, fill=0)
    var sig_len = cfg[].key.sign(sha256(), cfg[].rsa_pss, Int(content.unsafe_ptr()), n, Int(sig.unsafe_ptr()), len(sig))
    _ = content^
    if sig_len <= 0:
        return ALERT_INTERNAL_ERROR
    mark = flight.end
    build_certificate_verify(flight, cfg[].sig_scheme, Int(sig.unsafe_ptr()), sig_len)
    _ = sig^
    _transcript_add(t, flight, mark)
    var fkey = Array[UInt8, MAX_HASH](fill=0)
    var mac = Array[UInt8, MAX_HASH](fill=0)
    _ = t[].transcript.current(_arr(h))
    ok = finished_key(s, _arr(server_hs), _arr(fkey)) and finished_mac(s, _arr(fkey), _arr(h), _arr(mac))
    if not ok:
        return ALERT_INTERNAL_ERROR
    mark = flight.end
    build_finished(flight, _arr(mac), s.hash_len)
    _transcript_add(t, flight, mark)
    var done = 0
    while done < flight.readable():
        var k = min(flight.readable() - done, MAX_PLAINTEXT)
        if not t[].write.seal(t[].tx, CT_HANDSHAKE, flight.read_ptr() + done, k):
            return ALERT_INTERNAL_ERROR
        done += k
    _ = flight^

    # Application secrets, and the Finished we expect from the client.
    ok = t[].ks.to_master() and t[].transcript.current(_arr(h)) == s.hash_len
    ok = ok and t[].ks.derive(_arr(t[].client_app), "c ap traffic", _arr(h))
    ok = ok and t[].ks.derive(_arr(t[].server_secret), "s ap traffic", _arr(h))
    ok = ok and finished_key(s, _arr(t[].client_secret), _arr(fkey))
    ok = ok and finished_mac(s, _arr(fkey), _arr(h), _arr(t[].expected_finished))
    ok = ok and t[].write.set(s, _arr(t[].server_secret))
    wipe(_arr(server_hs), MAX_HASH)
    wipe(_arr(fkey), MAX_HASH)
    _ = server_hs^
    _ = fkey^
    _ = mac^
    _ = h^
    if not ok:
        return ALERT_INTERNAL_ERROR
    t[].ks.wipe()
    t[].state = _WAIT_FINISHED
    return 0


def _handle_finished(t: TlsPtr, msg: Int, msg_len: Int) -> Int:
    var n = t[].s.hash_len
    if msg_len != 4 + n:
        return ALERT_DECODE_ERROR
    if not ct_equal(msg + 4, _arr(t[].expected_finished), n):
        return ALERT_DECRYPT_ERROR
    for i in range(MAX_HASH):
        t[].client_secret[i] = t[].client_app[i]
    wipe(_arr(t[].client_app), MAX_HASH)
    if not t[].read.set(t[].s, _arr(t[].client_secret)):
        return ALERT_INTERNAL_ERROR
    t[].state = _OPEN
    return 0


comptime _KEY_UPDATE_NOT_REQUESTED = "\x18\x00\x00\x01\x00"


def _handle_key_update(t: TlsPtr, msg: Int, msg_len: Int) -> Int:
    """The client's keys move on; if it asks, ours do too (RFC 8446 4.6.3)."""
    if msg_len != 5:
        return ALERT_DECODE_ERROR
    var request = _byte(msg + 4)
    if request > 1:
        return ALERT_ILLEGAL_PARAMETER
    var next = Array[UInt8, MAX_HASH](fill=0)
    var ok = next_traffic_secret(t[].s, _arr(t[].client_secret), _arr(next))
    for i in range(MAX_HASH):
        t[].client_secret[i] = next[i]
    ok = ok and t[].read.set(t[].s, _arr(t[].client_secret))
    if ok and request == 1:
        ok = t[].write.seal(t[].tx, CT_HANDSHAKE, Int(_KEY_UPDATE_NOT_REQUESTED.unsafe_ptr()), 5)
        ok = ok and next_traffic_secret(t[].s, _arr(t[].server_secret), _arr(next))
        for i in range(MAX_HASH):
            t[].server_secret[i] = next[i]
        ok = ok and t[].write.set(t[].s, _arr(t[].server_secret))
    wipe(_arr(next), MAX_HASH)
    _ = next^
    return 0 if ok else ALERT_INTERNAL_ERROR


def _handle_handshake(t: TlsPtr, msg: Int, msg_len: Int) -> Int:
    var kind = _byte(msg)
    if (t[].state == _WAIT_HELLO or t[].state == _WAIT_HELLO2) and kind == HS_CLIENT_HELLO:
        return _handle_client_hello(t, msg, msg_len)
    if t[].state == _WAIT_FINISHED and kind == HS_FINISHED:
        return _handle_finished(t, msg, msg_len)
    if t[].state == _OPEN and kind == HS_KEY_UPDATE:
        return _handle_key_update(t, msg, msg_len)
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
        var code = _handle_handshake(t, p, msg_len)
        if code != 0:
            return code
        t[].hs.consume(msg_len)
        if t[].state != before and t[].hs.readable() > 0:
            return ALERT_UNEXPECTED_MESSAGE  # handshake messages can't span a key change
    return 0


def _process_record(t: TlsPtr) -> Int:
    """Handle one complete record from `rx`: 1 if one was handled, 0 if
    more input is needed, or -alert."""
    var avail = t[].rx.readable()
    if avail < HEADER_LEN:
        return 0
    var p = t[].rx.read_ptr()
    var outer = _byte(p)
    var length = _byte(p + 3) << 8 | _byte(p + 4)
    if length > MAX_CIPHERTEXT:
        return -ALERT_RECORD_OVERFLOW
    if avail < HEADER_LEN + length:
        return 0
    var content_type = outer
    var content_len = length
    if outer == CT_CHANGE_CIPHER_SPEC:
        # Compatibility mode: one byte 0x01 after the first ClientHello,
        # before the second ClientHello or the Finished.
        var expected = t[].state == _WAIT_FINISHED or t[].state == _WAIT_HELLO2
        if not expected or length != 1 or _byte(p + HEADER_LEN) != 1:
            return -ALERT_UNEXPECTED_MESSAGE
        t[].rx.consume(HEADER_LEN + length)
        return 1
    if t[].read.active():
        if outer != CT_APPLICATION_DATA:
            return -ALERT_UNEXPECTED_MESSAGE
        var ct = 0
        content_len = t[].read.open(p, length, ct)
        if content_len == -2:
            return -ALERT_RECORD_OVERFLOW
        if content_len < 0:
            return -ALERT_BAD_RECORD_MAC
        content_type = ct
    elif outer != CT_HANDSHAKE or length > MAX_PLAINTEXT or length == 0:
        return -ALERT_UNEXPECTED_MESSAGE  # only the ClientHello comes unprotected
    var content = p + HEADER_LEN
    var code = 0
    if content_type == CT_HANDSHAKE:
        if content_len == 0:
            return -ALERT_UNEXPECTED_MESSAGE
        code = _handshake_bytes(t, content, content_len)
    elif content_type == CT_APPLICATION_DATA:
        if t[].state != _OPEN:
            return -ALERT_UNEXPECTED_MESSAGE
        t[].plain.append(content, content_len)
    elif content_type == CT_ALERT:
        if content_len != 2:
            return -ALERT_DECODE_ERROR
        if _byte(content + 1) == ALERT_CLOSE_NOTIFY:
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
    var body = Array[UInt8, 2](fill=0)
    body[0] = 2  # fatal
    body[1] = UInt8(alert)
    if t[].write.active():
        _ = t[].write.seal(t[].tx, CT_ALERT, Int(body.unsafe_ptr()), 2)
    else:
        append_plaintext(t[].tx, CT_ALERT, Int(body.unsafe_ptr()), 2)
    _ = body^
    t[].state = _FAILED


def _flush(src: Int, gen: Int, t: TlsPtr) -> Int:
    """Write `tx` to the socket: 1 when it's empty, WANT_* or an error."""
    while t[].tx.readable() > 0:
        var k = TcpTransport.send(src, gen, 0, t[].tx.read_ptr(), t[].tx.readable())
        if k < 0:
            return k
        t[].tx.consume(k)
    return 1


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
    def recv(src: Int, gen: Int, state: Int, dst: Int, room: Int) -> Int:
        var t = _tls(state)
        while True:
            if t[].tx.readable() > 0:
                var r = _flush(src, gen, t)
                if r != 1:
                    return r
            if t[].state == _FAILED:
                return ERR_TLS
            if t[].plain.readable() > 0:
                var n = min(room, t[].plain.readable())
                var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst)
                var q = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=t[].plain.read_ptr())
                for i in range(n):
                    p[unsafe_offset=i] = q[unsafe_offset=i]
                t[].plain.consume(n)
                return n
            if t[].state == _PEER_CLOSED:
                return 0
            var step = _process_record(t)
            if step < 0:
                _fail(t, -step)
                continue
            if step == 1:
                continue
            t[].rx.reserve(HEADER_LEN + MAX_CIPHERTEXT)
            var n = TcpTransport.recv(src, gen, 0, t[].rx.write_ptr(), t[].rx.writable())
            if n > 0:
                t[].rx.commit(n)
                continue
            return n  # 0 (end of input), WANT_READ or an error

    @staticmethod
    def send(src: Int, gen: Int, state: Int, data: Int, n: Int) -> Int:
        var t = _tls(state)
        if t[].state == _FAILED:
            return ERR_TLS
        if t[].tx.readable() > 0:
            var r = _flush(src, gen, t)
            if r != 1:
                return r
            if t[].pending > 0:
                var k = t[].pending
                t[].pending = 0
                return k
        if t[].state != _OPEN and t[].state != _PEER_CLOSED:
            return WANT_READ  # the handshake isn't done; reading drives it
        var k = min(n, MAX_PLAINTEXT)
        if not t[].write.seal(t[].tx, CT_APPLICATION_DATA, data, k):
            return ERR_TLS
        t[].pending = k
        var r = _flush(src, gen, t)
        if r != 1:
            return r  # WANT_WRITE: the record waits in tx; call again with the same bytes
        t[].pending = 0
        return k

    @staticmethod
    def close(src: Int, gen: Int, state: Int):
        var t = _tls(state)
        if t[].state == _OPEN or t[].state == _PEER_CLOSED:
            var body = Array[UInt8, 2](fill=0)
            body[0] = 1  # warning
            body[1] = UInt8(ALERT_CLOSE_NOTIFY)
            if t[].write.seal(t[].tx, CT_ALERT, Int(body.unsafe_ptr()), 2):
                _ = _flush(src, gen, t)  # best effort: one attempt, no waiting
            _ = body^
        t.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=t).unsafe_with_layout(Layout[TlsConn].single()))
        TcpTransport.close(src, gen, 0)


def tls_alpn(state: Int) -> String:
    """The ALPN protocol a session chose ("" if none)."""
    var t = _tls(state)
    var out = String()
    for i in range(t[].alpn_len):
        out += chr(Int(t[].alpn[i]))
    return out^
