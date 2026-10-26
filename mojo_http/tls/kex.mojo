"""Server-side key exchange for TLS 1.3: X25519, the post-quantum hybrid
X25519MLKEM768 (draft-ietf-tls-ecdhe-mlkem), the default whenever a client
offers it, and P-256 (secp256r1, which RFC 8446 9.1 requires).

X25519MLKEM768 joins two exchanges, ML-KEM-768 first:

    client share  = ML-KEM-768 encapsulation key (1184) || X25519 public (32)
    server share  = ML-KEM-768 ciphertext (1088)        || X25519 public (32)
    shared secret = ML-KEM shared secret (32)           || X25519 secret (32)

so the connection stays secure if either one holds. P-256 shares are
uncompressed points (0x04 || x || y); the secret is the x-coordinate of the
shared point (RFC 8446 7.4.2). All the cryptography is AWS-LC's: its KEM
interface for ML-KEM-768 (validating the client's key as FIPS 203
requires), its X25519, and its P-256 (which checks that the client's point
is on the curve). Buffers are passed as addresses.
"""

from std.ffi import c_int, external_call

from .crypto import X25519_LEN, x25519
from .messages import GROUP_SECP256R1, GROUP_X25519, GROUP_X25519MLKEM768

comptime MLKEM768_ENCAPS_KEY = 1184
comptime MLKEM768_CIPHERTEXT = 1088
comptime MLKEM_SHARED = 32
comptime HYBRID_CLIENT_SHARE = MLKEM768_ENCAPS_KEY + X25519_LEN
comptime HYBRID_SERVER_SHARE = MLKEM768_CIPHERTEXT + X25519_LEN
comptime P256_SHARE = 65
comptime P256_SECRET = 32
comptime MAX_SERVER_SHARE = HYBRID_SERVER_SHARE
comptime MAX_SHARED = MLKEM_SHARED + X25519_LEN

comptime _NID_MLKEM768 = 989
comptime _NID_P256 = 415
comptime _POINT_UNCOMPRESSED = 4
comptime _EVP_PKEY_KEM = 970


def client_share_len(group: Int) -> Int:
    """The key share length a client must send for `group`, or 0."""
    if group == GROUP_X25519:
        return X25519_LEN
    if group == GROUP_X25519MLKEM768:
        return HYBRID_CLIENT_SHARE
    if group == GROUP_SECP256R1:
        return P256_SHARE
    return 0


def shared_secret_len(group: Int) -> Int:
    if group == GROUP_X25519MLKEM768:
        return MAX_SHARED
    return P256_SECRET if group == GROUP_SECP256R1 else X25519_LEN


def _x25519_server(client_public: Int, public_dst: Int, secret_dst: Int) -> Bool:
    """A fresh X25519 key pair: its public value, and the secret shared
    with `client_public` (False for a degenerate client value)."""
    var private_key = Array[UInt8, X25519_LEN](fill=0)
    var priv = Int(private_key.unsafe_ptr())
    external_call["X25519_keypair", NoneType](public_dst, priv)
    var ok = x25519(secret_dst, priv, client_public)
    external_call["OPENSSL_cleanse", NoneType](priv, X25519_LEN)
    _ = private_key^
    return ok


def _p256_server(client_public: Int, public_dst: Int, secret_dst: Int) -> Bool:
    """A fresh P-256 key pair: its uncompressed public point, and the
    x-coordinate of the point shared with `client_public`. False unless the
    client's point is uncompressed and on the curve."""
    if Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=client_public)[]) != _POINT_UNCOMPRESSED:
        return False
    var group = external_call["EC_group_p256", Int]()
    var peer = external_call["EC_POINT_new", Int](group)
    var key = external_call["EC_KEY_new_by_curve_name", Int](c_int(_NID_P256))
    var ok = peer != 0 and key != 0
    ok = ok and external_call["EC_POINT_oct2point", c_int](group, peer, client_public, P256_SHARE, 0) == 1
    ok = ok and external_call["EC_KEY_generate_key", c_int](key) == 1
    if ok:
        var public = external_call["EC_KEY_get0_public_key", Int](key)
        ok = (
            external_call["EC_POINT_point2oct", Int](group, public, c_int(_POINT_UNCOMPRESSED), public_dst, P256_SHARE, 0)
            == P256_SHARE
        )
    ok = ok and external_call["ECDH_compute_key", c_int](secret_dst, P256_SECRET, peer, key, 0) == P256_SECRET
    if peer != 0:
        external_call["EC_POINT_free", NoneType](peer)
    if key != 0:
        external_call["EC_KEY_free", NoneType](key)  # clears the private key
    if not ok:
        external_call["ERR_clear_error", NoneType]()
    return ok


def mlkem768_encapsulate(encaps_key: Int, ciphertext_dst: Int, secret_dst: Int) -> Bool:
    """Encapsulate to a client's ML-KEM-768 key: the 1088-byte ciphertext
    and the 32-byte shared secret. False if the key isn't a valid
    encapsulation key."""
    var pkey = external_call["EVP_PKEY_kem_new_raw_public_key", Int](
        c_int(_NID_MLKEM768), encaps_key, MLKEM768_ENCAPS_KEY
    )
    if pkey == 0:
        external_call["ERR_clear_error", NoneType]()
        return False
    var ctx = external_call["EVP_PKEY_CTX_new", Int](pkey, 0)
    var ok = ctx != 0 and external_call["EVP_PKEY_public_check", c_int](ctx) == 1
    if ok:
        var ct_len = UInt(MLKEM768_CIPHERTEXT)
        var ss_len = UInt(MLKEM_SHARED)
        ok = (
            external_call["EVP_PKEY_encapsulate", c_int](
                ctx, ciphertext_dst, Int(Pointer(to=ct_len)), secret_dst, Int(Pointer(to=ss_len))
            )
            == 1
            and ct_len == UInt(MLKEM768_CIPHERTEXT)
            and ss_len == UInt(MLKEM_SHARED)
        )
        _ = ct_len
        _ = ss_len
    if ctx != 0:
        external_call["EVP_PKEY_CTX_free", NoneType](ctx)
    external_call["EVP_PKEY_free", NoneType](pkey)
    if not ok:
        external_call["ERR_clear_error", NoneType]()
    return ok


def server_key_exchange(group: Int, client_share: Int, client_share_len: Int, share_dst: Int, secret_dst: Int) -> Int:
    """The server's side of `group`: its key share in `share_dst` (room for
    MAX_SERVER_SHARE) and the shared secret in `secret_dst` (room for
    MAX_SHARED; `shared_secret_len(group)` bytes). The share's length, or
    -1 if the client's share is unusable (illegal_parameter)."""
    if group == GROUP_X25519:
        if client_share_len != X25519_LEN:
            return -1
        return X25519_LEN if _x25519_server(client_share, share_dst, secret_dst) else -1
    if group == GROUP_X25519MLKEM768:
        if client_share_len != HYBRID_CLIENT_SHARE:
            return -1
        if not mlkem768_encapsulate(client_share, share_dst, secret_dst):
            return -1
        if not _x25519_server(
            client_share + MLKEM768_ENCAPS_KEY, share_dst + MLKEM768_CIPHERTEXT, secret_dst + MLKEM_SHARED
        ):
            return -1
        return HYBRID_SERVER_SHARE
    if group == GROUP_SECP256R1:
        if client_share_len != P256_SHARE:
            return -1
        return P256_SHARE if _p256_server(client_share, share_dst, secret_dst) else -1
    return -1


struct MlKem768KeyPair(Movable):
    """An ML-KEM-768 key pair: the client side, for tests (and a future
    client)."""

    var _pkey: Int

    def __init__(out self) raises:
        var ctx = external_call["EVP_PKEY_CTX_new_id", Int](c_int(_EVP_PKEY_KEM), 0)
        var pkey = 0
        var ok = (
            ctx != 0
            and external_call["EVP_PKEY_CTX_kem_set_params", c_int](ctx, c_int(_NID_MLKEM768)) == 1
            and external_call["EVP_PKEY_keygen_init", c_int](ctx) == 1
            and external_call["EVP_PKEY_keygen", c_int](ctx, Int(Pointer(to=pkey))) == 1
        )
        if ctx != 0:
            external_call["EVP_PKEY_CTX_free", NoneType](ctx)
        self._pkey = pkey
        if not ok or pkey == 0:
            raise Error("ML-KEM-768 key generation failed")

    def __deinit__(deinit self):
        external_call["EVP_PKEY_free", NoneType](self._pkey)

    def encapsulation_key(self, dst: Int) -> Bool:
        var n = UInt(MLKEM768_ENCAPS_KEY)
        var ok = external_call["EVP_PKEY_get_raw_public_key", c_int](self._pkey, dst, Int(Pointer(to=n))) == 1
        var result = ok and n == UInt(MLKEM768_ENCAPS_KEY)
        _ = n
        return result

    def decapsulate(self, ciphertext: Int, secret_dst: Int) -> Bool:
        var ctx = external_call["EVP_PKEY_CTX_new", Int](self._pkey, 0)
        if ctx == 0:
            return False
        var n = UInt(MLKEM_SHARED)
        var ok = external_call["EVP_PKEY_decapsulate", c_int](
            ctx, secret_dst, Int(Pointer(to=n)), ciphertext, MLKEM768_CIPHERTEXT
        ) == 1
        _ = n
        external_call["EVP_PKEY_CTX_free", NoneType](ctx)
        return ok
