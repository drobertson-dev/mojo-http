"""Cryptographic primitives for TLS 1.3, from AWS-LC.

No cryptography is written in Mojo: this compiler has silent miscompiles,
and nothing guarantees it keeps code constant-time (docs/PLAN.md, Milestone
8). These are thin bindings over AWS-LC's libcrypto, which conda-forge's
`aws-lc` package (pinned in pixi.toml) installs as `libcrypto-awslc`, next
to and separate from OpenSSL. Programs using them link it with
`-Xlinker -lcrypto-awslc` plus its directory and an rpath (tests/run.sh
adds these).

Buffers are passed as addresses, as elsewhere in mojo_http; the caller keeps
them alive across each call.
"""

from std.ffi import c_int, external_call

comptime AEAD_TAG_LEN = 16
"""Authentication tag length of every TLS 1.3 AEAD."""
comptime X25519_LEN = 32
"""X25519 private key, public value and shared secret length."""


# --------------------------------------------------------------------------
# Algorithms (static AWS-LC objects, as addresses)
# --------------------------------------------------------------------------


def aead_aes_128_gcm() -> Int:
    """AES-128-GCM with caller-chosen nonces (test vectors)."""
    return external_call["EVP_aead_aes_128_gcm", Int]()


def aead_aes_128_gcm_tls13() -> Int:
    """AES-128-GCM that also enforces TLS 1.3's nonce rules."""
    return external_call["EVP_aead_aes_128_gcm_tls13", Int]()


def aead_aes_256_gcm_tls13() -> Int:
    return external_call["EVP_aead_aes_256_gcm_tls13", Int]()


def aead_chacha20_poly1305() -> Int:
    return external_call["EVP_aead_chacha20_poly1305", Int]()


def sha256() -> Int:
    return external_call["EVP_sha256", Int]()


def sha384() -> Int:
    return external_call["EVP_sha384", Int]()


# --------------------------------------------------------------------------
# AEAD
# --------------------------------------------------------------------------


struct Aead(Movable):
    """A keyed AEAD context (`EVP_AEAD_CTX`); the key is copied in."""

    var _ctx: Int

    def __init__(out self, algorithm: Int, key: Int, key_len: Int) raises:
        self._ctx = external_call["EVP_AEAD_CTX_new", Int](
            algorithm, key, key_len, AEAD_TAG_LEN
        )
        if self._ctx == 0:
            raise Error("EVP_AEAD_CTX_new failed")

    def __deinit__(deinit self):
        external_call["EVP_AEAD_CTX_free", NoneType](self._ctx)

    def seal(
        self, dst: Int, max_out: Int, nonce: Int, nonce_len: Int, data: Int, n: Int, ad: Int, ad_len: Int
    ) -> Int:
        """Encrypt and authenticate `n` bytes into `dst` (ciphertext then
        tag): the output length, or -1."""
        var out_len = UInt(0)
        var ok = external_call["EVP_AEAD_CTX_seal", c_int](
            self._ctx, dst, Int(Pointer(to=out_len)), max_out, nonce, nonce_len, data, n, ad, ad_len
        )
        var result = Int(out_len) if ok == 1 else -1
        _ = out_len
        return result

    def open(
        self, dst: Int, max_out: Int, nonce: Int, nonce_len: Int, data: Int, n: Int, ad: Int, ad_len: Int
    ) -> Int:
        """Authenticate and decrypt `n` bytes (ciphertext then tag) into
        `dst`: the plaintext length, or -1 if authentication fails."""
        var out_len = UInt(0)
        var ok = external_call["EVP_AEAD_CTX_open", c_int](
            self._ctx, dst, Int(Pointer(to=out_len)), max_out, nonce, nonce_len, data, n, ad, ad_len
        )
        var result = Int(out_len) if ok == 1 else -1
        _ = out_len
        return result


# --------------------------------------------------------------------------
# Key exchange, key derivation, randomness, comparison
# --------------------------------------------------------------------------


def x25519(dst: Int, private_key: Int, peer_public: Int) -> Bool:
    """The 32-byte shared secret; False for a degenerate peer value (an
    all-zero result), which TLS must reject."""
    return external_call["X25519", c_int](dst, private_key, peer_public) == 1


def x25519_public(dst: Int, private_key: Int):
    """The 32-byte public value for a 32-byte private key."""
    external_call["X25519_public_from_private", NoneType](dst, private_key)


def hkdf_extract(dst: Int, digest: Int, secret: Int, secret_len: Int, salt: Int, salt_len: Int) -> Int:
    """HKDF-Extract (RFC 5869) into `dst` (room for the digest size): the
    pseudorandom key's length, or -1."""
    var out_len = UInt(0)
    var ok = external_call["HKDF_extract", c_int](
        dst, Int(Pointer(to=out_len)), digest, secret, secret_len, salt, salt_len
    )
    var result = Int(out_len) if ok == 1 else -1
    _ = out_len
    return result


def hkdf_expand(dst: Int, out_len: Int, digest: Int, prk: Int, prk_len: Int, info: Int, info_len: Int) -> Bool:
    """HKDF-Expand (RFC 5869): `out_len` bytes into `dst`."""
    return external_call["HKDF_expand", c_int](dst, out_len, digest, prk, prk_len, info, info_len) == 1


def hmac(dst: Int, digest: Int, key: Int, key_len: Int, data: Int, data_len: Int) -> Int:
    """HMAC of `data` into `dst` (room for the digest size): its length, or
    -1."""
    var out_len = UInt32(0)
    var r = external_call["HMAC", Int](
        digest, key, key_len, data, data_len, dst, Int(Pointer(to=out_len))
    )
    var result = Int(out_len) if r != 0 else -1
    _ = out_len
    return result


def digest_size(digest: Int) -> Int:
    return external_call["EVP_MD_size", Int](digest)


struct HashState(Movable):
    """A running hash (`EVP_MD_CTX`) that can report its value at any point
    and keep going: what the TLS transcript needs."""

    var _ctx: Int

    def __init__(out self, digest: Int) raises:
        self._ctx = external_call["EVP_MD_CTX_new", Int]()
        if self._ctx == 0:
            raise Error("EVP_MD_CTX_new failed")
        if external_call["EVP_DigestInit_ex", c_int](self._ctx, digest, 0) != 1:
            external_call["EVP_MD_CTX_free", NoneType](self._ctx)
            raise Error("EVP_DigestInit_ex failed")

    def __deinit__(deinit self):
        external_call["EVP_MD_CTX_free", NoneType](self._ctx)

    def update(self, data: Int, n: Int) -> Bool:
        return external_call["EVP_DigestUpdate", c_int](self._ctx, data, n) == 1

    def current(self, dst: Int) -> Int:
        """The hash of everything so far, into `dst`, leaving this state
        unchanged: the length, or -1."""
        var copy = external_call["EVP_MD_CTX_new", Int]()
        if copy == 0:
            return -1
        var result = -1
        if external_call["EVP_MD_CTX_copy_ex", c_int](copy, self._ctx) == 1:
            var out_len = UInt32(0)
            if external_call["EVP_DigestFinal_ex", c_int](copy, dst, Int(Pointer(to=out_len))) == 1:
                result = Int(out_len)
            _ = out_len
        external_call["EVP_MD_CTX_free", NoneType](copy)
        return result


def random_bytes(dst: Int, n: Int) -> Bool:
    """`n` bytes from AWS-LC's CSPRNG."""
    return external_call["RAND_bytes", c_int](dst, n) == 1


def ct_equal(a: Int, b: Int, n: Int) -> Bool:
    """Compare `n` bytes in constant time (for MACs and other secrets)."""
    return external_call["CRYPTO_memcmp", c_int](a, b, n) == 0
