# Client certificates (mutual TLS), in memory: the outbound TLS client
# (mojo_http/tls/client.mojo) with and without a TlsIdentity against a
# server session (mojo_http/tls/session.mojo) asking for none, optionally
# or always, the records carried here. Each mode, key kind (ECDSA P-256 and
# P-384, RSA-PSS) and refusal (no certificate, another CA, expired, the
# wrong purpose) with its alert; what the application sees of the
# certificate; tickets carrying it; a certificate reload between and
# during handshakes. The same against independent implementations (OpenSSL,
# Python's ssl, curl, aioquic) is in scripts/mtls-check.sh. Test data:
# tests/tls/data/README.md.

from std.memory import unsafe_memcpy
from std.testing import assert_equal, assert_false, assert_raises, assert_true, TestSuite

from mojo_http.tls.client import (
    ERR_TLS_CERTIFICATE,
    TlsIdentity,
    tls_client_free,
    tls_client_new,
    tls_code,
    tls_open,
    tls_out,
    tls_out_len,
    tls_received,
    tls_room,
    tls_room_len,
    tls_seal,
    tls_sent,
    tls_why,
)
from mojo_http.tls.crypto import certificate_chain_der
from mojo_http.tls.identity import CLIENT_AUTH_NONE, CLIENT_AUTH_OPTIONAL, CLIENT_AUTH_REQUIRED, ClientCertificate
from mojo_http.tls.keys import MAX_HASH, TLS_AES_128_GCM_SHA256
from mojo_http.tls.messages import ClientHello, PskOffer, parse_client_hello, psk_offer
from mojo_http.tls.session import (
    TlsConfig,
    TlsConfigPtr,
    TlsTransport,
    _FAILED,
    _fail,
    _find_ticket,
    _process_record,
    _tls,
    quic_free,
    tls_cert_requested,
    tls_client_certificate,
    tls_is_open,
)
from mojo_http.tls.ticket import TICKET_CERT_MAX, TICKET_MAX, TicketKey, now_seconds
from mojo_http.tls.x509 import TrustStore, certificate_current

comptime D = "tests/tls/data/"
comptime ALICE_SHA256 = "bb389f036991d68d80cab8969f06c55ad953ff306ff32fc302a3525c39a4c73f"


def read_text(name: StringSpan) raises -> String:
    with open(String(D, name), "r") as f:
        return f.read()


def server_config(mode: Int, cert: StringSpan = "test_ecdsa") raises -> TlsConfig:
    var cfg = TlsConfig(read_text(String(cert, "_cert.pem")), read_text(String(cert, "_key.pem")))
    if mode != CLIENT_AUTH_NONE:
        cfg.set_client_auth(mode, read_text("client_ca_cert.pem"))
    return cfg^


def identity(name: StringSpan) raises -> TlsIdentity:
    return TlsIdentity(read_text(String(name, "_cert.pem")), read_text(String(name, "_key.pem")))


struct Pair(Movable):
    """A client session and a server session, and what each has said."""

    var client: Int
    var server: Int
    var alert: Int
    """The server's alert (0: none)."""
    var app: List[UInt8]
    """Application data the client received."""
    var filled: Int

    def __init__(out self, cfg: TlsConfig, store: TrustStore, who: TlsIdentity):
        self.client = tls_client_new(store.store, "example.test", List[UInt8](), identity=who.addr)
        self.server = TlsTransport.open(0, 0, Int(Pointer(to=cfg)))
        self.alert = 0
        self.app = List[UInt8]()
        self.filled = 0

    def __deinit__(deinit self):
        tls_client_free(self.client)
        quic_free(self.server)

    def to_server(mut self) -> Bool:
        """The client's records to the server: whether there were any."""
        var n = tls_out_len(self.client)
        if n == 0:
            return False
        var t = _tls(self.server)
        t[].rx.append(tls_out(self.client), n)
        tls_sent(self.client)
        while t[].state != _FAILED:
            var step = _process_record(t)
            if step < 0:
                _fail(t, -step)
                self.alert = -step
                break
            if step == 0:
                break
        return True

    def to_client(mut self) -> Bool:
        var t = _tls(self.server)
        var n = t[].tx.readable()
        if n == 0:
            return False
        var at = 0
        while at < n and tls_code(self.client) == 0:
            var k = min(n - at, tls_room_len(self.client))
            unsafe_memcpy(
                dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=tls_room(self.client)),
                src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=t[].tx.read_ptr() + at),
                count=k,
            )
            _ = tls_received(self.client, k, self.app, self.filled)
            at += k
        t[].tx.clear()
        return True

    def handshake(mut self):
        """Records both ways until neither side has anything to say."""
        for _ in range(8):
            var moved = self.to_server()
            moved = self.to_client() or moved
            if not moved:
                break

    # Queries as methods: `self` lives through each call (a session's
    # address alone doesn't keep the pair alive: R3).
    def code(self) -> Int:
        return tls_code(self.client)

    def why(self) -> String:
        return tls_why(self.client)

    def server_open(self) -> Bool:
        return tls_is_open(self.server)

    def requested(self) -> Bool:
        return tls_cert_requested(self.server)

    def certificate(self) -> ClientCertificate:
        return tls_client_certificate(self.server)

    def send(mut self, text: String) -> Int:
        """`text` from the client: the bytes the server got."""
        if not tls_seal(self.client, Int(text.unsafe_ptr()), text.byte_length()):
            return -1
        _ = self.to_server()
        var t = _tls(self.server)
        var n = t[].plain.readable()
        t[].plain.clear()
        return n


def store() raises -> TrustStore:
    return TrustStore(String(D, "test_ecdsa_cert.pem"))


def test_required_with_a_certificate() raises:
    var cfg = server_config(CLIENT_AUTH_REQUIRED)
    var roots = store()
    var p = Pair(cfg, roots, identity("client"))
    p.handshake()
    assert_equal(p.code(), 0, p.why())
    assert_true(p.server_open())
    assert_true(p.requested())
    var cert = p.certificate()
    assert_true(cert.present())
    assert_equal(cert.subject, "CN=alice,O=mojo-http tests")
    assert_equal(cert.issuer, "CN=client_ca test root,O=mojo-http tests")
    assert_equal(len(cert.dns_names), 1)
    assert_equal(cert.dns_names[0], "alice.example.test")
    assert_equal(len(cert.emails), 1)
    assert_equal(cert.emails[0], "alice@example.test")
    assert_equal(len(cert.uris), 1)
    assert_equal(cert.uris[0], "spiffe://example.test/alice")
    assert_equal(cert.fingerprint, ALICE_SHA256)
    assert_equal(len(cert.der), 557)
    # Asked again: the same.
    assert_equal(p.certificate().fingerprint, ALICE_SHA256)
    # Application data after it.
    assert_equal(p.send("ping"), 4)
    _ = p^
    _ = cfg^
    _ = roots^


def test_each_key_kind() raises:
    # RSA-PSS (bob) and ECDSA P-384 (carol) CertificateVerify signatures.
    var cfg = server_config(CLIENT_AUTH_REQUIRED)
    var roots = store()
    var names = ["client_rsa", "client_p384"]
    var subjects = ["CN=bob,O=mojo-http tests", "CN=carol,O=mojo-http tests"]
    for i in range(2):
        var p = Pair(cfg, roots, identity(names[i]))
        p.handshake()
        assert_equal(p.code(), 0, p.why())
        assert_true(p.server_open(), names[i])
        assert_equal(p.certificate().subject, subjects[i])
        _ = p^
    _ = cfg^
    _ = roots^


def test_required_refusals() raises:
    var cfg = server_config(CLIENT_AUTH_REQUIRED)
    var roots = store()
    # No certificate: certificate_required (116), which the client reports.
    var none = Pair(cfg, roots, TlsIdentity())
    none.handshake()
    assert_equal(none.alert, 116)
    assert_false(none.server_open())
    assert_true(none.why().find("requires a client certificate") >= 0, none.why())
    _ = none^
    # Another CA: unknown_ca (48). Expired: certificate_expired (45). For
    # servers only: unsupported_certificate (43).
    var names = ["other_client", "client_expired", "client_server_only"]
    var alerts = [48, 45, 43]
    for i in range(3):
        var p = Pair(cfg, roots, identity(names[i]))
        p.handshake()
        assert_equal(p.alert, alerts[i], names[i])
        assert_false(p.server_open())
        assert_false(p.certificate().present())
        assert_true(p.why().find("refused our client certificate") >= 0, p.why())
        _ = p^
    _ = cfg^
    _ = roots^


def test_a_chain_with_its_intermediate() raises:
    # frank's certificate is from an intermediate under the client CA: with
    # the intermediate sent too it verifies; the leaf alone doesn't.
    var cfg = server_config(CLIENT_AUTH_REQUIRED)
    var roots = store()
    var p = Pair(cfg, roots, identity("client_chain"))
    p.handshake()
    assert_true(p.server_open(), p.why())
    var cert = p.certificate()
    assert_equal(cert.subject, "CN=frank,O=mojo-http tests")
    assert_equal(cert.issuer, "CN=client intermediate,O=mojo-http tests")
    _ = p^
    var leaf = TlsIdentity(read_text("client_chain_leaf_cert.pem"), read_text("client_chain_key.pem"))
    var alone = Pair(cfg, roots, leaf)
    alone.handshake()
    assert_equal(alone.alert, 48)
    _ = alone^
    _ = cfg^
    _ = roots^


def test_optional() raises:
    var cfg = server_config(CLIENT_AUTH_OPTIONAL)
    var roots = store()
    var none = Pair(cfg, roots, TlsIdentity())
    none.handshake()
    assert_equal(none.code(), 0, none.why())
    assert_true(none.server_open())
    assert_true(none.requested())
    assert_false(none.certificate().present())
    assert_equal(none.send("anonymous"), 9)
    _ = none^
    var some = Pair(cfg, roots, identity("client"))
    some.handshake()
    assert_true(some.server_open())
    assert_equal(some.certificate().fingerprint, ALICE_SHA256)
    _ = some^
    # One that doesn't verify is still refused.
    var bad = Pair(cfg, roots, identity("other_client"))
    bad.handshake()
    assert_equal(bad.alert, 48)
    _ = bad^
    _ = cfg^
    _ = roots^


def test_not_asked() raises:
    # A client with a certificate, a server that doesn't ask: none sent.
    var cfg = server_config(CLIENT_AUTH_NONE)
    var roots = store()
    var p = Pair(cfg, roots, identity("client"))
    p.handshake()
    assert_true(p.server_open())
    assert_false(p.requested())
    assert_false(p.certificate().present())
    _ = p^
    _ = cfg^
    _ = roots^


def test_reload() raises:
    # A handshake whose flight went out before the reload keeps the old
    # certificate (the client trusts only that one) and carries data after
    # it; one after the reload gets the new one.
    var cfg = server_config(CLIENT_AUTH_NONE)
    var ecdsa = store()
    var rsa = TrustStore(String(D, "test_rsa_cert.pem"))
    var before = Pair(cfg, ecdsa, TlsIdentity())
    _ = before.to_server()  # ClientHello: the flight is signed with the ECDSA key
    cfg.reload(read_text("test_rsa_cert.pem"), read_text("test_rsa_key.pem"))
    before.handshake()
    assert_equal(before.code(), 0, before.why())
    assert_true(before.server_open())
    var after = Pair(cfg, rsa, TlsIdentity())
    after.handshake()
    assert_equal(after.code(), 0, after.why())
    _ = after^
    var stale = Pair(cfg, ecdsa, TlsIdentity())
    stale.handshake()
    assert_equal(stale.code(), ERR_TLS_CERTIFICATE)
    _ = stale^
    assert_equal(before.send("still here"), 10)
    _ = before^
    # A mismatched pair is refused, and nothing changes.
    with assert_raises():
        cfg.reload(read_text("test_ecdsa_cert.pem"), read_text("test_rsa_key.pem"))
    var again = Pair(cfg, rsa, TlsIdentity())
    again.handshake()
    assert_equal(again.code(), 0, again.why())
    _ = again^
    _ = cfg^
    _ = ecdsa^
    _ = rsa^


def test_tickets_carry_the_certificate() raises:
    var key = TicketKey()
    var psk = List[UInt8](length=32, fill=9)
    var cert = List[UInt8]()
    for i in range(700):
        cert.append(UInt8(i & 255))
    var ticket = List[UInt8](length=TICKET_MAX + len(cert), fill=0)
    var n = key.seal(TLS_AES_128_GCM_SHA256, 1, Int(psk.unsafe_ptr()), 32, Int(ticket.unsafe_ptr()), Int(cert.unsafe_ptr()), len(cert))
    assert_equal(n, TICKET_MAX - 16 + len(cert))  # a 32-byte PSK, not 48
    var got = List[UInt8](length=MAX_HASH, fill=0)
    var id = 0
    var back = List[UInt8]()
    assert_equal(key.open(Int(ticket.unsafe_ptr()), n, 1, id, Int(got.unsafe_ptr()), back), 32)
    assert_true(back == cert)
    # Damage anywhere (the certificate included) refuses it.
    ticket[n - 20] ^= 1
    assert_equal(key.open(Int(ticket.unsafe_ptr()), n, 1, id, Int(got.unsafe_ptr()), back), -1)
    assert_equal(len(back), 0)
    # Too large to carry: refused when sealing.
    var big = List[UInt8](length=TICKET_CERT_MAX + 1, fill=1)
    var room = List[UInt8](length=TICKET_MAX + len(big), fill=0)
    assert_equal(key.seal(TLS_AES_128_GCM_SHA256, 1, Int(psk.unsafe_ptr()), 32, Int(room.unsafe_ptr()), Int(big.unsafe_ptr()), len(big)), -1)
    _ = psk^
    _ = cert^
    _ = ticket^
    _ = got^
    _ = big^
    _ = room^


def unhex(s: StringSpan) -> List[UInt8]:
    var out = List[UInt8]()
    var b = s.as_bytes()
    var i = 0
    while i + 1 < len(b):
        var hi = Int(b[i]) - (87 if Int(b[i]) >= 97 else 48)
        var lo = Int(b[i + 1]) - (87 if Int(b[i + 1]) >= 97 else 48)
        out.append(UInt8(hi * 16 + lo))
        i += 2
    return out^


def offered(mode: Int, cert: List[UInt8]) raises -> Int:
    """OpenSSL's resumption ClientHello (tests/tls/data), its identity
    replaced by a ticket of a config in `mode` carrying `cert`: the index
    `_find_ticket` takes (-1: a full handshake)."""
    var cfg = server_config(mode)
    var msg = unhex(read_text("clienthello_openssl_psk.hex").strip())
    var m = Int(msg.unsafe_ptr())
    var ch = ClientHello.empty()
    assert_equal(parse_client_hello(m, len(msg), ch), 0)
    var offer = PskOffer(0, 0, 0, 0, 0)
    assert_true(psk_offer(m, ch, 0, offer))
    var psk = List[UInt8](length=32, fill=5)
    var ticket = List[UInt8](length=TICKET_MAX + len(cert), fill=0)
    var n = cfg.tickets.seal(
        TLS_AES_128_GCM_SHA256, now_seconds(), Int(psk.unsafe_ptr()), 32, Int(ticket.unsafe_ptr()), Int(cert.unsafe_ptr()), len(cert)
    )
    assert_equal(n, offer.identity_len, "the ticket must fit the identity's place")
    for i in range(n):
        msg[offer.identity_off + i] = ticket[i]
    var got = List[UInt8](length=MAX_HASH, fill=0)
    var psk_len = 0
    var suite_id = 0
    var found = List[UInt8]()
    var index = _find_ticket(
        TlsConfigPtr(unsafe_from_address=Int(Pointer(to=cfg))), Int(msg.unsafe_ptr()), ch, 0, Int(got.unsafe_ptr()), psk_len, suite_id, offer, found
    )
    assert_true(found == cert)
    _ = msg^
    _ = psk^
    _ = ticket^
    _ = got^
    _ = cfg^
    return index


def test_required_needs_a_ticket_with_a_certificate() raises:
    # A ticket from a session without a client certificate resumes where
    # certificates are optional or not asked for, never where they are
    # required (that client gets a full handshake, with a
    # CertificateRequest).
    var none = List[UInt8]()
    assert_equal(offered(CLIENT_AUTH_NONE, none), 0)
    assert_equal(offered(CLIENT_AUTH_OPTIONAL, none), 0)
    assert_equal(offered(CLIENT_AUTH_REQUIRED, none), -1)
    # A ticket's certificate is checked again: one expired since isn't taken.
    var alice = certificate_chain_der(read_text("client_cert.pem"))[0].copy()
    var erin = certificate_chain_der(read_text("client_expired_cert.pem"))[0].copy()
    assert_true(certificate_current(alice))
    assert_false(certificate_current(erin))
    assert_false(certificate_current(List[UInt8](length=10, fill=1)))


def test_bad_client_roots_refused() raises:
    var cfg = server_config(CLIENT_AUTH_NONE)
    with assert_raises():
        cfg.set_client_auth(CLIENT_AUTH_REQUIRED, "not a certificate")
    assert_equal(cfg.client_auth, CLIENT_AUTH_NONE)
    with assert_raises():
        cfg.set_client_auth(7, read_text("client_ca_cert.pem"))
    with assert_raises():
        _ = TlsIdentity(read_text("client_cert.pem"), read_text("client_rsa_key.pem"))
    _ = cfg^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
