# Session tickets and resumption: tickets (mojo_http/tls/ticket.mojo) round
# trip and refuse damage, expiry and other keys; the PSK binder of a real
# resumption ClientHello from OpenSSL 3.6.4 (tests/tls/data, with the PSK
# from its session file) checks out under our key schedule, as it does
# under an independent Python implementation (hmac/hashlib). Resumption
# against real clients is in scripts/tls-interop.sh.

from std.testing import assert_equal, assert_true, assert_false, TestSuite

from mojo_http.http.buffer import ByteBuf
from mojo_http.tls.crypto import HashState, sha256
from mojo_http.tls.keys import MAX_HASH, KeySchedule, TLS_AES_128_GCM_SHA256, TLS_AES_256_GCM_SHA384, suite
from mojo_http.tls.messages import (
    ClientHello,
    PskOffer,
    build_new_session_ticket,
    build_server_hello,
    parse_client_hello,
    psk_offer,
)
from mojo_http.tls.ticket import TICKET_LIFETIME, TICKET_MAX, TICKET_NONCE, TicketKey

comptime OPENSSL_PSK = "e089b7f0fdc431d5a0561276e138d3a5a23b6aa41be99c28d7920d9f24802f0a"
comptime OPENSSL_BINDER = "99056c2bb296792827d6463c95435224e3a9c2a2138c374ae32834abdf88963d"


def unhex(s: StringSpan) -> List[UInt8]:
    var out = List[UInt8]()
    var b = s.as_bytes()
    var i = 0
    while i + 1 < len(b):
        out.append(UInt8(_nibble(b[i]) * 16 + _nibble(b[i + 1])))
        i += 2
    return out^


def _nibble(c: UInt8) -> Int:
    var v = Int(c)
    if v >= ord("a"):
        return v - ord("a") + 10
    return v - ord("0")


def hex_at(addr: Int, n: Int) -> String:
    var digits = "0123456789abcdef"
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)
    var out = String()
    for i in range(n):
        out += digits[byte = Int(p[unsafe_offset=i]) // 16]
        out += digits[byte = Int(p[unsafe_offset=i]) % 16]
    return out^


def load(name: StringSpan) raises -> List[UInt8]:
    with open(String("tests/tls/data/", name), "r") as f:
        return unhex(f.read().strip())


def psk_bytes() -> List[UInt8]:
    var psk = List[UInt8]()
    for i in range(32):
        psk.append(UInt8(0xA0 + i))
    return psk^


# ------------------------------------------------------------ tickets


def test_ticket_round_trip() raises:
    var key = TicketKey()
    var psk = psk_bytes()
    var ticket = List[UInt8](length=TICKET_MAX, fill=0)
    var n = key.seal(TLS_AES_128_GCM_SHA256, 1000, Int(psk.unsafe_ptr()), 32, Int(ticket.unsafe_ptr()))
    assert_equal(n, TICKET_NONCE + 8 + 32 + 16)
    var got = List[UInt8](length=MAX_HASH, fill=0)
    var id = 0
    assert_equal(key.open(Int(ticket.unsafe_ptr()), n, 1000 + 60, id, Int(got.unsafe_ptr())), 32)
    assert_equal(id, TLS_AES_128_GCM_SHA256)
    for i in range(32):
        assert_equal(got[i], psk[i])
    _ = psk^
    _ = ticket^
    _ = got^


def test_ticket_sha384_psk() raises:
    var key = TicketKey()
    var psk = List[UInt8](length=48, fill=7)
    var ticket = List[UInt8](length=TICKET_MAX, fill=0)
    var n = key.seal(TLS_AES_256_GCM_SHA384, 5, Int(psk.unsafe_ptr()), 48, Int(ticket.unsafe_ptr()))
    assert_equal(n, TICKET_MAX)
    var got = List[UInt8](length=MAX_HASH, fill=0)
    var id = 0
    assert_equal(key.open(Int(ticket.unsafe_ptr()), n, 5, id, Int(got.unsafe_ptr())), 48)
    assert_equal(id, TLS_AES_256_GCM_SHA384)
    _ = psk^
    _ = ticket^
    _ = got^


def test_tickets_differ() raises:
    # Random nonces: the same state never gives the same ticket.
    var key = TicketKey()
    var psk = psk_bytes()
    var a = List[UInt8](length=TICKET_MAX, fill=0)
    var b = List[UInt8](length=TICKET_MAX, fill=0)
    var n = key.seal(TLS_AES_128_GCM_SHA256, 1, Int(psk.unsafe_ptr()), 32, Int(a.unsafe_ptr()))
    _ = key.seal(TLS_AES_128_GCM_SHA256, 1, Int(psk.unsafe_ptr()), 32, Int(b.unsafe_ptr()))
    assert_true(hex_at(Int(a.unsafe_ptr()), n) != hex_at(Int(b.unsafe_ptr()), n))
    _ = psk^
    _ = a^
    _ = b^


def test_damaged_tickets_refused() raises:
    var key = TicketKey()
    var psk = psk_bytes()
    var ticket = List[UInt8](length=TICKET_MAX, fill=0)
    var n = key.seal(TLS_AES_128_GCM_SHA256, 100, Int(psk.unsafe_ptr()), 32, Int(ticket.unsafe_ptr()))
    var got = List[UInt8](length=MAX_HASH, fill=0)
    var id = 0
    for i in range(n):  # nonce, ciphertext and tag
        ticket[i] ^= 0x01
        assert_equal(key.open(Int(ticket.unsafe_ptr()), n, 100, id, Int(got.unsafe_ptr())), -1)
        ticket[i] ^= 0x01
    assert_equal(key.open(Int(ticket.unsafe_ptr()), n - 1, 100, id, Int(got.unsafe_ptr())), -1)
    assert_equal(key.open(Int(ticket.unsafe_ptr()), 10, 100, id, Int(got.unsafe_ptr())), -1)
    assert_equal(key.open(Int(ticket.unsafe_ptr()), TICKET_MAX + 1, 100, id, Int(got.unsafe_ptr())), -1)
    assert_equal(key.open(Int(ticket.unsafe_ptr()), n, 100, id, Int(got.unsafe_ptr())), 32)
    _ = psk^
    _ = ticket^
    _ = got^


def test_expired_tickets_refused() raises:
    var key = TicketKey()
    var psk = psk_bytes()
    var ticket = List[UInt8](length=TICKET_MAX, fill=0)
    var n = key.seal(TLS_AES_128_GCM_SHA256, 50000, Int(psk.unsafe_ptr()), 32, Int(ticket.unsafe_ptr()))
    var got = List[UInt8](length=MAX_HASH, fill=0)
    var id = 0
    var t = Int(ticket.unsafe_ptr())
    var g = Int(got.unsafe_ptr())
    assert_equal(key.open(t, n, 50000 + TICKET_LIFETIME, id, g), 32)
    assert_equal(key.open(t, n, 50000 + TICKET_LIFETIME + 1, id, g), -1)
    assert_equal(key.open(t, n, 49999, id, g), -1)  # from the future
    _ = psk^
    _ = ticket^
    _ = got^


def test_other_keys_tickets_refused() raises:
    # Another key (another process, or before a restart).
    var mine = TicketKey()
    var other = TicketKey()
    var psk = psk_bytes()
    var ticket = List[UInt8](length=TICKET_MAX, fill=0)
    var n = other.seal(TLS_AES_128_GCM_SHA256, 1, Int(psk.unsafe_ptr()), 32, Int(ticket.unsafe_ptr()))
    var got = List[UInt8](length=MAX_HASH, fill=0)
    var id = 0
    assert_equal(mine.open(Int(ticket.unsafe_ptr()), n, 1, id, Int(got.unsafe_ptr())), -1)
    _ = psk^
    _ = ticket^
    _ = got^


# ------------------------------------------------------------ binders


def test_openssl_binder() raises:
    # OpenSSL's resumption ClientHello: one identity (our 80-byte ticket),
    # one SHA-256 binder over the hello up to the binders list.
    var msg = load("clienthello_openssl_psk.hex")
    var m = Int(msg.unsafe_ptr())
    var ch = ClientHello.empty()
    assert_equal(parse_client_hello(m, len(msg), ch), 0)
    assert_true(ch.psk_dhe)
    assert_equal(ch.psk_binders_off, len(msg) - 35)
    var offer = PskOffer(0, 0, 0, 0, 0)
    assert_true(psk_offer(m, ch, 0, offer))
    assert_equal(offer.identity_len, 80)
    assert_equal(offer.binder_len, 32)
    assert_false(psk_offer(m, ch, 1, offer))
    _ = psk_offer(m, ch, 0, offer)
    assert_equal(hex_at(m + offer.binder_off, 32), OPENSSL_BINDER)

    var psk = unhex(OPENSSL_PSK)
    var s = suite(TLS_AES_128_GCM_SHA256)
    var ks = KeySchedule()
    ks.start_psk(s, Int(psk.unsafe_ptr()), 32)
    var transcript = HashState(sha256())
    var h = List[UInt8](length=MAX_HASH, fill=0)
    var binder = List[UInt8](length=MAX_HASH, fill=0)
    assert_equal(transcript.current_with(m, ch.psk_binders_off, Int(h.unsafe_ptr())), 32)
    assert_true(ks.binder(Int(h.unsafe_ptr()), Int(binder.unsafe_ptr())))
    assert_equal(hex_at(Int(binder.unsafe_ptr()), 32), OPENSSL_BINDER)

    # Any other PSK gives another binder.
    psk[0] ^= 1
    ks.start_psk(s, Int(psk.unsafe_ptr()), 32)
    assert_true(ks.binder(Int(h.unsafe_ptr()), Int(binder.unsafe_ptr())))
    assert_true(hex_at(Int(binder.unsafe_ptr()), 32) != OPENSSL_BINDER)
    _ = msg^
    _ = psk^
    _ = h^
    _ = binder^


def test_current_with_matches_update() raises:
    # Hashing "so far + extra" without changing the running hash.
    var data = List[UInt8](length=100, fill=0x5A)
    var d = Int(data.unsafe_ptr())
    var running = HashState(sha256())
    _ = running.update(d, 40)
    var a = List[UInt8](length=MAX_HASH, fill=0)
    var b = List[UInt8](length=MAX_HASH, fill=0)
    assert_equal(running.current_with(d + 40, 60, Int(a.unsafe_ptr())), 32)
    var whole = HashState(sha256())
    _ = whole.update(d, 100)
    _ = whole.current(Int(b.unsafe_ptr()))
    assert_equal(hex_at(Int(a.unsafe_ptr()), 32), hex_at(Int(b.unsafe_ptr()), 32))
    _ = running.current(Int(a.unsafe_ptr()))
    var first = HashState(sha256())
    _ = first.update(d, 40)
    _ = first.current(Int(b.unsafe_ptr()))
    assert_equal(hex_at(Int(a.unsafe_ptr()), 32), hex_at(Int(b.unsafe_ptr()), 32))
    _ = data^
    _ = a^
    _ = b^


# ------------------------------------------------------------ messages


def test_new_session_ticket_layout() raises:
    var buf = ByteBuf(256)
    var nonce: List[UInt8] = [0]
    var ticket: List[UInt8] = [1, 2, 3]
    build_new_session_ticket(buf, 7200, 0x01020304, Int(nonce.unsafe_ptr()), 1, Int(ticket.unsafe_ptr()), 3)
    # type 4, length 17; lifetime 7200; age_add; nonce<1>; ticket<3>; no extensions
    assert_equal(hex_at(buf.read_ptr(), buf.readable()), "04000011" + "00001c20" + "01020304" + "0100" + "0003010203" + "0000")
    _ = buf^
    _ = nonce^
    _ = ticket^


def test_new_session_ticket_grease() raises:
    var buf = ByteBuf(256)
    var nonce: List[UInt8] = [0]
    var ticket: List[UInt8] = [1, 2, 3]
    build_new_session_ticket(buf, 7200, 0, Int(nonce.unsafe_ptr()), 1, Int(ticket.unsafe_ptr()), 3, 0x3A3A)
    # Extensions: 4 bytes, one empty extension of the GREASE type.
    assert_equal(hex_at(buf.read_ptr() + buf.readable() - 6, 6), "00043a3a0000")
    assert_equal(hex_at(buf.read_ptr(), 4), "04000015")
    _ = buf^
    _ = nonce^
    _ = ticket^


def test_server_hello_selects_psk() raises:
    var share = List[UInt8](length=32, fill=9)
    var random = List[UInt8](length=32, fill=1)
    var plain = ByteBuf(256)
    var resumed = ByteBuf(256)
    build_server_hello(plain, Int(random.unsafe_ptr()), 0, 0, 0x1301, 0x001D, Int(share.unsafe_ptr()), 32)
    build_server_hello(resumed, Int(random.unsafe_ptr()), 0, 0, 0x1301, 0x001D, Int(share.unsafe_ptr()), 32, 2)
    assert_equal(resumed.readable(), plain.readable() + 6)
    # pre_shared_key (41), length 2, selected_identity 2: the last extension.
    assert_equal(hex_at(resumed.read_ptr() + resumed.readable() - 6, 6), "002900020002")
    _ = share^
    _ = random^
    _ = plain^
    _ = resumed^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
