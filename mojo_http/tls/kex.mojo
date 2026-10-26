"""Server-side key exchange for TLS 1.3: X25519, and the post-quantum hybrid
X25519MLKEM768 (draft-ietf-tls-ecdhe-mlkem), the default whenever a client
offers it.

X25519MLKEM768 joins two exchanges, ML-KEM-768 first:

    client share  = ML-KEM-768 encapsulation key (1184) || X25519 public (32)
    server share  = ML-KEM-768 ciphertext (1088)        || X25519 public (32)
    shared secret = ML-KEM shared secret (32)           || X25519 secret (32)

so the connection stays secure if either one holds. All the cryptography is
AWS-LC's: its KEM interface for ML-KEM-768 (validating the client's key as
FIPS 203 requires) and its X25519. Buffers are passed as addresses.
"""

from std.ffi import c_int, external_call

from .crypto import X25519_LEN, x25519
from .messages import GROUP_X25519, GROUP_X25519MLKEM768

comptime MLKEM768_ENCAPS_KEY = 1184
comptime MLKEM768_CIPHERTEXT = 1088
comptime MLKEM_SHARED = 32
comptime HYBRID_CLIENT_SHARE = MLKEM768_ENCAPS_KEY + X25519_LEN
comptime HYBRID_SERVER_SHARE = MLKEM768_CIPHERTEXT + X25519_LEN
comptime MAX_SERVER_SHARE = HYBRID_SERVER_SHARE
comptime MAX_SHARED = MLKEM_SHARED + X25519_LEN

comptime _NID_MLKEM768 = 989
comptime _EVP_PKEY_KEM = 970


def client_share_len(group: Int) -> Int:
    """The key share length a client must send for `group`, or 0."""
    if group == GROUP_X25519:
        return X25519_LEN
    if group == GROUP_X25519MLKEM768:
        return HYBRID_CLIENT_SHARE
    return 0


def shared_secret_len(group: Int) -> Int:
    return MAX_SHARED if group == GROUP_X25519MLKEM768 else X25519_LEN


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
