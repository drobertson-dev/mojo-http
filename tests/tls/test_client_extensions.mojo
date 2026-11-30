# The TLS 1.3 client session (mojo_http/tls/client.mojo) past the
# ServerHello, against a server scripted here: each message is built for
# the client's transcript and secrets as they are (which the test reads),
# sealed, and handed to the session as records. The messages that carry
# extensions, with as many as a message holds: an EncryptedExtensions, a
# CertificateRequest and a NewSessionTicket are taken, one with a type
# repeated is refused wherever the repeat is, and telling a repeat costs
# one lookup for each extension, however many came before it.

from std.memory import unsafe_memcpy
from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.http.buffer import ByteBuf
from mojo_http.tls.client import (
    ERR_TLS_CLIENT,
    TlsClient,
    tls_client_free,
    tls_client_new,
    tls_code,
    tls_open,
    tls_out,
    tls_out_len,
    tls_received,
    tls_room,
    tls_room_len,
    tls_sent,
    tls_why,
)
from mojo_http.tls.crypto import PrivateKey, certificate_chain_der, sha256, x25519_public
from mojo_http.tls.keys import MAX_HASH, finished_key, finished_mac
from mojo_http.tls.messages import (
    GROUP_X25519,
    ClientHello,
    build_certificate,
    build_certificate_verify,
    build_finished,
    build_server_hello,
    certificate_verify_input,
    parse_client_hello,
)
from mojo_http.tls.record import CT_HANDSHAKE, MAX_PLAINTEXT, RecordKeys, append_plaintext
from mojo_http.tls.x509 import TrustStore

comptime D = "tests/tls/data/"
comptime WAIT_CERTIFICATE = 2
comptime FAILED = 7
comptime MOST = 16378
"""Empty extensions beside signature_algorithms in the largest
CertificateRequest the client takes (64 KiB)."""
comptime MOST_IN_A_TICKET = 16370

comptime ClientPtr = Pointer[TlsClient, MutUntrackedOrigin]


def read_text(name: StringSpan) raises -> String:
    with open(String(D, name), "r") as f:
        return f.read()


def bytes_of(buf: ByteBuf) -> List[UInt8]:
    var out = List[UInt8](length=buf.readable(), fill=0)
    unsafe_memcpy(
        dest=out.unsafe_ptr(), src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=buf.read_ptr()), count=len(out)
    )
    return out^


struct Server(Movable):
    """A client session and the server it is talking to, which is this
    test: it seals with the client's own idea of the server's secret."""

    var c: Int
    var sealer: RecordKeys
    var app: List[UInt8]
    var filled: Int

    def __init__(out self, roots: TrustStore):
        self.c = tls_client_new(roots.store, "example.test", List[UInt8]())
        self.sealer = RecordKeys()
        self.app = List[UInt8]()
        self.filled = 0

    def __deinit__(deinit self):
        tls_client_free(self.c)

    def client(self) -> ClientPtr:
        return ClientPtr(unsafe_from_address=self.c)

    def state(self) -> Int:
        return self.client()[].state

    def why(self) -> String:
        return tls_why(self.c)

    def code(self) -> Int:
        return tls_code(self.c)

    def is_open(self) -> Bool:
        return tls_open(self.c)

    def lookups(self) -> Int:
        return self.client()[].ext_lookups

    def tickets(self) -> Int:
        return self.client()[].tickets

    def cert_requested(self) -> Bool:
        return self.client()[].cert_requested

    def feed(mut self, wire: List[UInt8]):
        """Records from the server, as the socket would bring them."""
        var at = 0
        while at < len(wire) and tls_code(self.c) == 0:
            var k = min(len(wire) - at, tls_room_len(self.c))
            unsafe_memcpy(
                dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=tls_room(self.c)),
                src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(wire.unsafe_ptr()) + at),
                count=k,
            )
            _ = tls_received(self.c, k, self.app, self.filled)
            at += k

    def rekey(mut self) raises:
        """Seal from here on with the server's secret as the client has it."""
        var t = self.client()
        assert_true(self.sealer.set(t[].s, Int(t[].server_secret.unsafe_ptr())))

    def hello(mut self) raises:
        """The ServerHello for the client's ClientHello, then the handshake
        keys."""
        var sent = List[UInt8](length=tls_out_len(self.c) - 5, fill=0)
        unsafe_memcpy(
            dest=sent.unsafe_ptr(),
            src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=tls_out(self.c) + 5),
            count=len(sent),
        )
        tls_sent(self.c)
        var ch = ClientHello.empty()
        assert_equal(parse_client_hello(Int(sent.unsafe_ptr()), len(sent), ch), 0)
        var private = List[UInt8](length=32, fill=9)
        var share = List[UInt8](length=32, fill=0)
        x25519_public(Int(share.unsafe_ptr()), Int(private.unsafe_ptr()))
        var random = List[UInt8](length=32, fill=0x42)
        var message = ByteBuf(256)
        build_server_hello(
            message,
            Int(random.unsafe_ptr()),
            Int(sent.unsafe_ptr()) + ch.session_id_off,
            ch.session_id_len,
            0x1301,
            GROUP_X25519,
            Int(share.unsafe_ptr()),
            32,
        )
        var record = ByteBuf(512)
        append_plaintext(record, CT_HANDSHAKE, message.read_ptr(), message.readable())
        self.feed(bytes_of(record))
        _ = sent^
        _ = private^
        _ = share^
        _ = random^
        _ = message^
        assert_equal(tls_code(self.c), 0, tls_why(self.c))
        self.rekey()

    def says(mut self, message: List[UInt8]) raises:
        """A handshake message, as records of at most 2^14 bytes."""
        var wire = ByteBuf(len(message) + 1024)
        var done = 0
        while done < len(message):
            var k = min(len(message) - done, MAX_PLAINTEXT)
            assert_true(self.sealer.seal(wire, CT_HANDSHAKE, Int(message.unsafe_ptr()) + done, k))
            done += k
        self.feed(bytes_of(wire))

    def certificate(mut self, chain: List[List[UInt8]]) raises:
        var buf = ByteBuf(2048)
        build_certificate(buf, chain)
        self.says(bytes_of(buf))

    def certificate_verify(mut self, key: PrivateKey) raises:
        var t = self.client()
        var h = List[UInt8](length=MAX_HASH, fill=0)
        assert_equal(t[].transcript.current(Int(h.unsafe_ptr())), t[].s.hash_len)
        var content = List[UInt8](length=160, fill=0)
        var n = certificate_verify_input(Int(content.unsafe_ptr()), Int(h.unsafe_ptr()), t[].s.hash_len)
        var sig = List[UInt8](length=1024, fill=0)
        var sig_len = key.sign(sha256(), False, Int(content.unsafe_ptr()), n, Int(sig.unsafe_ptr()), 1024)
        assert_true(sig_len > 0)
        var buf = ByteBuf(2048)
        build_certificate_verify(buf, 0x0403, Int(sig.unsafe_ptr()), sig_len)
        _ = h^
        _ = content^
        _ = sig^
        self.says(bytes_of(buf))

    def finished(mut self) raises:
        var t = self.client()
        var h = List[UInt8](length=MAX_HASH, fill=0)
        var fk = List[UInt8](length=MAX_HASH, fill=0)
        var mac = List[UInt8](length=MAX_HASH, fill=0)
        assert_equal(t[].transcript.current(Int(h.unsafe_ptr())), t[].s.hash_len)
        assert_true(finished_key(t[].s, Int(t[].server_secret.unsafe_ptr()), Int(fk.unsafe_ptr())))
        assert_true(finished_mac(t[].s, Int(fk.unsafe_ptr()), Int(h.unsafe_ptr()), Int(mac.unsafe_ptr())))
        var buf = ByteBuf(256)
        build_finished(buf, Int(mac.unsafe_ptr()), t[].s.hash_len)
        _ = h^
        _ = fk^
        _ = mac^
        self.says(bytes_of(buf))


def roots() raises -> TrustStore:
    return TrustStore(String(D, "test_ecdsa_cert.pem"))


def empty(mut exts: List[UInt8], kind: Int):
    """An extension of type `kind` with nothing in it."""
    exts.append(UInt8(kind >> 8))
    exts.append(UInt8(kind & 0xFF))
    exts.append(0)
    exts.append(0)


def message(kind: Int, head: List[Int], exts: List[UInt8]) -> List[UInt8]:
    """A handshake message: its type and length, `head`, then the
    extensions with their length."""
    var body = len(head) + 2 + len(exts)
    var m = List[UInt8]()
    for b in [kind, body >> 16, (body >> 8) & 0xFF, body & 0xFF]:
        m.append(UInt8(b))
    for b in head:
        m.append(UInt8(b))
    m.append(UInt8(len(exts) >> 8))
    m.append(UInt8(len(exts) & 0xFF))
    m.extend(Span(exts))
    return m^


def encrypted_extensions(alpn: Int, names: Int, groups: Int, other: Int = -1) -> List[UInt8]:
    """EncryptedExtensions with ALPN (http/1.1) `alpn` times, an empty
    server_name `names` times, supported_groups (x25519) `groups` times,
    and an extension of type `other` if it is one."""
    var exts = List[UInt8]()
    for _ in range(names):
        empty(exts, 0)
    for _ in range(alpn):
        for b in [0, 16, 0, 11, 0, 9, 8]:
            exts.append(UInt8(b))
        exts.extend(String("http/1.1").as_bytes())
    for _ in range(groups):
        for b in [0, 10, 0, 4, 0, 2, 0, 0x1D]:
            exts.append(UInt8(b))
    if other >= 0:
        empty(exts, other)
    return message(8, List[Int](), exts)


def certificate_request(count: Int, base: Int, again: Int = -1) -> List[UInt8]:
    """A CertificateRequest: signature_algorithms, `count` empty extensions
    of the types from `base` up, and the type `again` once more if it is
    one."""
    var exts = List[UInt8]()
    for b in [0, 13, 0, 4, 0, 2, 4, 3]:
        exts.append(UInt8(b))
    for i in range(count):
        empty(exts, base + i)
    if again >= 0:
        empty(exts, again)
    return message(13, [0], exts)


def ticket(count: Int, base: Int, again: Int = -1) -> List[UInt8]:
    """A NewSessionTicket with `count` empty extensions of the types from
    `base` up, and the type `again` once more if it is one."""
    var exts = List[UInt8]()
    for i in range(count):
        empty(exts, base + i)
    if again >= 0:
        empty(exts, again)
    # lifetime, age_add, a nonce of one byte, a ticket of one
    return message(4, [0, 0, 28, 32, 1, 2, 3, 4, 1, 0, 0, 1, 0x5A], exts)


def waiting_for_extensions(store: TrustStore) raises -> Server:
    var s = Server(store)
    s.hello()
    return s^


def waiting_for_a_certificate(store: TrustStore) raises -> Server:
    var s = waiting_for_extensions(store)
    s.says(encrypted_extensions(1, 0, 0))
    assert_equal(s.code(), 0, s.why())
    assert_equal(s.state(), WAIT_CERTIFICATE)
    assert_equal(s.lookups(), 1)
    return s^


def open_session(store: TrustStore) raises -> Server:
    var s = waiting_for_a_certificate(store)
    var key = PrivateKey(read_text("test_ecdsa_key.pem"))
    s.certificate(certificate_chain_der(read_text("test_ecdsa_cert.pem")))
    s.certificate_verify(key)
    s.finished()
    assert_equal(s.code(), 0, s.why())
    assert_true(s.is_open())
    s.rekey()  # the server's application secret
    return s^


def test_encrypted_extensions() raises:
    var store = roots()
    var s = waiting_for_extensions(store)
    s.says(encrypted_extensions(1, 1, 1))
    assert_equal(s.code(), 0, s.why())
    assert_equal(s.state(), WAIT_CERTIFICATE)
    assert_equal(s.lookups(), 3, "a lookup for each extension")
    # Each of the three a server may send, twice.
    for which in range(3):
        var r = waiting_for_extensions(store)
        r.says(encrypted_extensions(2 if which == 0 else 1, 2 if which == 1 else 1, 2 if which == 2 else 1))
        assert_equal(r.code(), ERR_TLS_CLIENT)
        assert_equal(r.why(), "a repeated extension in EncryptedExtensions")
    # One this client didn't offer is refused where it stands.
    var u = waiting_for_extensions(store)
    u.says(encrypted_extensions(1, 0, 0, 0xFA00))
    assert_equal(u.why(), "EncryptedExtensions has an extension this client didn't offer")
    _ = store^


def test_a_certificate_request_with_as_many_extensions_as_it_holds() raises:
    var store = roots()
    var s = waiting_for_a_certificate(store)
    var request = certificate_request(MOST, 1000)
    assert_equal(len(request), 65527)
    s.says(request)
    assert_equal(s.code(), 0, s.why())
    assert_equal(s.state(), WAIT_CERTIFICATE)
    assert_true(s.cert_requested())
    # One lookup each: a scan of those before it would be 134 million.
    assert_equal(s.lookups(), 1 + 1 + MOST, "a lookup for each extension")
    _ = store^


def test_a_certificate_request_with_a_repeated_extension() raises:
    var store = roots()
    # (count, base, the type again): the first, the last, the one every
    # request has, the edges of a word of the table and of the table.
    var cases = [
        (1000, 1000, 1000),
        (1000, 1000, 1999),
        (MOST - 1, 1000, 1000 + MOST - 2),
        (MOST - 1, 1000, 1000),
        (10, 1000, 13),
        (1, 0, 0),
        (1, 63, 63),
        (1, 64, 64),
        (2, 63, 64),
        (1, 1023, 1023),
        (1, 1024, 1024),
        (1, 65535, 65535),
    ]
    for one in cases:
        var s = waiting_for_a_certificate(store)
        s.says(certificate_request(one[0], one[1], one[2]))
        assert_equal(s.code(), ERR_TLS_CLIENT, String("type ", one[2], " again"))
        assert_equal(s.why(), "a repeated extension in CertificateRequest")
        assert_equal(s.state(), FAILED)
        assert_false(s.cert_requested())
    # Types that share a bit's place in different words are not repeats.
    for pair in [(0, 64), (0, 1024), (0, 32768), (63, 127), (1, 65535)]:
        var s = waiting_for_a_certificate(store)
        s.says(certificate_request(1, pair[0], pair[1]))
        assert_equal(s.code(), 0, s.why())
        assert_true(s.cert_requested())
        assert_equal(s.lookups(), 1 + 3)
    _ = store^


def test_a_session_ticket_with_as_many_extensions_as_it_holds() raises:
    var store = roots()
    var s = open_session(store)
    var before = s.lookups()
    var t = ticket(MOST_IN_A_TICKET, 1000)
    assert_equal(len(t), 65499)
    s.says(t)
    assert_equal(s.code(), 0, s.why())
    assert_equal(s.tickets(), 1)
    assert_equal(s.lookups() - before, MOST_IN_A_TICKET, "a lookup for each extension")
    # And for every ticket a connection may send.
    for _ in range(31):
        s.says(t)
    assert_equal(s.code(), 0, s.why())
    assert_equal(s.tickets(), 32)
    assert_equal(s.lookups() - before, 32 * MOST_IN_A_TICKET)
    s.says(t)
    assert_equal(s.why(), "more than 32 session tickets")
    _ = store^


def test_a_session_ticket_with_a_repeated_extension() raises:
    var store = roots()
    var cases = [
        (1000, 1000, 1000),
        (1000, 1000, 1999),
        (MOST_IN_A_TICKET - 1, 1000, 1000 + MOST_IN_A_TICKET - 2),
        (1, 63, 63),
        (2, 63, 64),
        (1, 65535, 65535),
    ]
    for one in cases:
        var s = open_session(store)
        s.says(ticket(one[0], one[1], one[2]))
        assert_equal(s.code(), ERR_TLS_CLIENT, String("type ", one[2], " again"))
        assert_equal(s.why(), "a malformed NewSessionTicket")
    var s = open_session(store)
    s.says(ticket(2, 63, 127))
    assert_equal(s.code(), 0, s.why())
    assert_equal(s.tickets(), 1)
    _ = store^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
