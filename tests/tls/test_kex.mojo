# Server-side key exchange (mojo_http/tls/kex.mojo): X25519 and the
# post-quantum hybrid X25519MLKEM768. A client is simulated with AWS-LC's
# ML-KEM key generation and decapsulation and X25519; both sides must reach
# the same secret. The full interop check is a real handshake with OpenSSL.

from std.ffi import external_call
from std.testing import assert_equal, assert_true, assert_false, TestSuite

from mojo_http.tls.crypto import X25519_LEN, ct_equal, x25519, x25519_public
from mojo_http.tls.kex import (
    HYBRID_CLIENT_SHARE,
    HYBRID_SERVER_SHARE,
    MAX_SERVER_SHARE,
    MAX_SHARED,
    MLKEM768_CIPHERTEXT,
    MLKEM768_ENCAPS_KEY,
    MLKEM_SHARED,
    MlKem768KeyPair,
    mlkem768_encapsulate,
    server_key_exchange,
    shared_secret_len,
)
from mojo_http.tls.messages import GROUP_X25519, GROUP_X25519MLKEM768, ClientHello, parse_client_hello


def addr(b: List[UInt8]) -> Int:
    return Int(b.unsafe_ptr())


def client_x25519(private_key: List[UInt8]) -> List[UInt8]:
    var pub = List[UInt8](length=X25519_LEN, fill=0)
    x25519_public(addr(pub), addr(private_key))
    return pub^


def test_mlkem768_round_trip() raises:
    var client = MlKem768KeyPair()
    var ek = List[UInt8](length=MLKEM768_ENCAPS_KEY, fill=0)
    assert_true(client.encapsulation_key(addr(ek)))
    var ct = List[UInt8](length=MLKEM768_CIPHERTEXT, fill=0)
    var server_secret = List[UInt8](length=MLKEM_SHARED, fill=0)
    assert_true(mlkem768_encapsulate(addr(ek), addr(ct), addr(server_secret)))
    var client_secret = List[UInt8](length=MLKEM_SHARED, fill=0)
    assert_true(client.decapsulate(addr(ct), addr(client_secret)))
    assert_true(ct_equal(addr(server_secret), addr(client_secret), MLKEM_SHARED))
    _ = ek^
    _ = ct^
    _ = server_secret^
    _ = client_secret^


def test_hybrid_exchange_agrees() raises:
    # Client: ML-KEM-768 key pair and an X25519 key; share = ek || x25519.
    var kem = MlKem768KeyPair()
    var priv = List[UInt8](length=X25519_LEN, fill=0)
    for i in range(X25519_LEN):
        priv[i] = UInt8(3 * i + 1)
    var share = List[UInt8](length=HYBRID_CLIENT_SHARE, fill=0)
    assert_true(kem.encapsulation_key(addr(share)))
    var pub = client_x25519(priv)
    for i in range(X25519_LEN):
        share[MLKEM768_ENCAPS_KEY + i] = pub[i]
    # Server.
    var server_share = List[UInt8](length=MAX_SERVER_SHARE, fill=0)
    var server_secret = List[UInt8](length=MAX_SHARED, fill=0)
    var n = server_key_exchange(
        GROUP_X25519MLKEM768, addr(share), len(share), addr(server_share), addr(server_secret)
    )
    assert_equal(n, HYBRID_SERVER_SHARE)
    assert_equal(shared_secret_len(GROUP_X25519MLKEM768), 64)
    # Client: decapsulate the ciphertext and finish X25519 with the
    # server's value; the secret is ML-KEM's then X25519's.
    var client_secret = List[UInt8](length=MAX_SHARED, fill=0)
    assert_true(kem.decapsulate(addr(server_share), addr(client_secret)))
    assert_true(
        x25519(addr(client_secret) + MLKEM_SHARED, addr(priv), addr(server_share) + MLKEM768_CIPHERTEXT)
    )
    assert_true(ct_equal(addr(server_secret), addr(client_secret), MAX_SHARED))
    _ = priv^
    _ = share^
    _ = server_share^
    _ = server_secret^
    _ = client_secret^


def test_x25519_exchange_agrees() raises:
    var priv = List[UInt8](length=X25519_LEN, fill=0)
    for i in range(X25519_LEN):
        priv[i] = UInt8(5 * i + 2)
    var pub = client_x25519(priv)
    var server_share = List[UInt8](length=MAX_SERVER_SHARE, fill=0)
    var server_secret = List[UInt8](length=MAX_SHARED, fill=0)
    assert_equal(server_key_exchange(GROUP_X25519, addr(pub), 32, addr(server_share), addr(server_secret)), 32)
    var client_secret = List[UInt8](length=X25519_LEN, fill=0)
    assert_true(x25519(addr(client_secret), addr(priv), addr(server_share)))
    assert_true(ct_equal(addr(server_secret), addr(client_secret), X25519_LEN))
    # Each exchange uses a fresh server key.
    var again = List[UInt8](length=MAX_SERVER_SHARE, fill=0)
    assert_equal(server_key_exchange(GROUP_X25519, addr(pub), 32, addr(again), addr(server_secret)), 32)
    assert_false(ct_equal(addr(server_share), addr(again), X25519_LEN))
    _ = priv^
    _ = pub^
    _ = client_secret^


def test_bad_client_shares_rejected() raises:
    var share_dst = List[UInt8](length=MAX_SERVER_SHARE, fill=0)
    var secret = List[UInt8](length=MAX_SHARED, fill=0)
    # Wrong lengths.
    var short = List[UInt8](length=HYBRID_CLIENT_SHARE - 1, fill=1)
    assert_equal(server_key_exchange(GROUP_X25519MLKEM768, addr(short), len(short), addr(share_dst), addr(secret)), -1)
    # An encapsulation key whose coefficients are out of range (all bits
    # set), which FIPS 203's input check must refuse.
    var bad = List[UInt8](length=HYBRID_CLIENT_SHARE, fill=0xFF)
    assert_equal(server_key_exchange(GROUP_X25519MLKEM768, addr(bad), len(bad), addr(share_dst), addr(secret)), -1)
    # An all-zero X25519 value gives an all-zero secret: refused.
    var zero = List[UInt8](length=X25519_LEN, fill=0)
    assert_equal(server_key_exchange(GROUP_X25519, addr(zero), 32, addr(share_dst), addr(secret)), -1)
    # A group we don't implement.
    assert_equal(server_key_exchange(0x0017, addr(zero), 32, addr(share_dst), addr(secret)), -1)
    _ = short^
    _ = bad^
    _ = zero^
    _ = share_dst^
    _ = secret^


def test_encapsulate_to_a_real_client() raises:
    # The ML-KEM-768 key OpenSSL 3.6 sent in its ClientHello is accepted.
    var text: String
    with open("tests/tls/data/clienthello_openssl.hex", "r") as f:
        text = String(f.read().strip())
    var msg = List[UInt8]()
    var b = text.as_bytes()
    var i = 0
    while i + 1 < len(b):
        var hi = Int(b[i]) - ord("a") + 10 if Int(b[i]) >= ord("a") else Int(b[i]) - ord("0")
        var lo = Int(b[i + 1]) - ord("a") + 10 if Int(b[i + 1]) >= ord("a") else Int(b[i + 1]) - ord("0")
        msg.append(UInt8(hi * 16 + lo))
        i += 2
    var ch = ClientHello.empty()
    assert_equal(parse_client_hello(addr(msg), len(msg), ch), 0)
    assert_true(ch.hybrid_share_off != 0)
    var share_dst = List[UInt8](length=MAX_SERVER_SHARE, fill=0)
    var secret = List[UInt8](length=MAX_SHARED, fill=0)
    assert_equal(
        server_key_exchange(
            GROUP_X25519MLKEM768, addr(msg) + ch.hybrid_share_off, HYBRID_CLIENT_SHARE, addr(share_dst), addr(secret)
        ),
        HYBRID_SERVER_SHARE,
    )
    _ = msg^
    _ = share_dst^
    _ = secret^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
