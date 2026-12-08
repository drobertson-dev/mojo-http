"""Cryptographic primitives for TLS 1.3, from AWS-LC.

No cryptography is written in Mojo: this compiler has silent miscompiles,
and nothing guarantees it keeps code constant-time (docs/PROTOCOLS.md,
TLS 1.3). These are thin bindings over AWS-LC's libcrypto, which conda-forge's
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


def aead_aes_256_gcm() -> Int:
    """AES-256-GCM with caller-chosen nonces (QUIC: packet numbers)."""
    return external_call["EVP_aead_aes_256_gcm", Int]()


def aead_xchacha20_poly1305() -> Int:
    """ChaCha20-Poly1305 with 24-byte nonces, safe to choose at random
    (session tickets). AWS-LC allows one context to be used from several
    threads at once."""
    return external_call["EVP_aead_xchacha20_poly1305", Int]()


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


def sha512() -> Int:
    return external_call["EVP_sha512", Int]()


def md5() -> Int:
    """For PostgreSQL's md5 password exchange only, which is built on it."""
    return external_call["EVP_md5", Int]()


# --------------------------------------------------------------------------
# AEAD
# --------------------------------------------------------------------------


def aead_new(algorithm: Int, key: Int, key_len: Int) -> Int:
    """A keyed `EVP_AEAD_CTX` (the key is copied in), or 0."""
    return external_call["EVP_AEAD_CTX_new", Int](algorithm, key, key_len, AEAD_TAG_LEN)


def aead_free(ctx: Int):
    if ctx != 0:
        external_call["EVP_AEAD_CTX_free", NoneType](ctx)


def aead_seal(
    ctx: Int, dst: Int, max_out: Int, nonce: Int, nonce_len: Int, data: Int, n: Int, ad: Int, ad_len: Int
) -> Int:
    """Encrypt and authenticate `n` bytes into `dst` (ciphertext then tag;
    `dst` may be `data` itself): the output length, or -1."""
    var out_len = UInt(0)
    var ok = external_call["EVP_AEAD_CTX_seal", c_int](
        ctx, dst, Int(Pointer(to=out_len)), max_out, nonce, nonce_len, data, n, ad, ad_len
    )
    var result = Int(out_len) if ok == 1 else -1
    _ = out_len
    return result


def aead_seal_scatter(
    ctx: Int,
    dst: Int,
    tag_dst: Int,
    max_tag: Int,
    nonce: Int,
    nonce_len: Int,
    data: Int,
    n: Int,
    extra: Int,
    extra_len: Int,
    ad: Int,
    ad_len: Int,
) -> Int:
    """Encrypt and authenticate `n` bytes into `dst` (which may be `data`
    itself) and `extra_len` more plaintext bytes from `extra`, whose
    ciphertext goes to `tag_dst`, followed by the tag: how many bytes went to
    `tag_dst`, or -1. TLS 1.3 records seal their content type this way, so
    the content needn't first be copied next to it."""
    var tag_len = UInt(0)
    var ok = external_call["EVP_AEAD_CTX_seal_scatter", c_int](
        ctx, dst, tag_dst, Int(Pointer(to=tag_len)), max_tag, nonce, nonce_len, data, n, extra, extra_len, ad, ad_len
    )
    var result = Int(tag_len) if ok == 1 else -1
    _ = tag_len
    return result


# Streaming AEAD (EVP_CIPHER): a record sealed from several pieces in one
# pass (`RecordKeys.seal_gather`). The one-shot EVP_AEAD calls above take
# their plaintext in one piece.

comptime EVP_CTRL_AEAD_GET_TAG = 0x10


def cipher_aes_128_gcm() -> Int:
    return external_call["EVP_aes_128_gcm", Int]()


def cipher_aes_256_gcm() -> Int:
    return external_call["EVP_aes_256_gcm", Int]()


def cipher_chacha20_poly1305() -> Int:
    return external_call["EVP_chacha20_poly1305", Int]()


def cipher_ctx_new(cipher: Int, key: Int) -> Int:
    """An encrypting context for `cipher` with `key` (12-byte nonces, set
    per record by `cipher_ctx_nonce`), or 0."""
    var ctx = external_call["EVP_CIPHER_CTX_new", Int]()
    if ctx == 0:
        return 0
    if external_call["EVP_EncryptInit_ex", c_int](ctx, cipher, 0, key, 0) != 1:
        cipher_ctx_free(ctx)
        return 0
    return ctx


def cipher_ctx_free(ctx: Int):
    if ctx != 0:
        external_call["EVP_CIPHER_CTX_free", NoneType](ctx)


def cipher_ctx_nonce(ctx: Int, nonce: Int) -> Bool:
    """Start a message under `nonce` (the key kept)."""
    return external_call["EVP_EncryptInit_ex", c_int](ctx, 0, 0, 0, nonce) == 1


def cipher_ctx_update(ctx: Int, dst: Int, src: Int, n: Int) -> Int:
    """Encrypt `n` bytes into `dst` (`dst` 0: authenticate them as
    additional data): how many bytes were written (all of them, for these
    stream-like AEADs), or -1."""
    var out_len = c_int(0)
    var ok = external_call["EVP_EncryptUpdate", c_int](ctx, dst, Int(Pointer(to=out_len)), src, c_int(n))
    var result = Int(out_len) if ok == 1 else -1
    _ = out_len
    return result


def cipher_ctx_finish(ctx: Int, dst: Int) -> Int:
    """End the message: what's left of the ciphertext (nothing, for these)
    then the 16-byte tag, at `dst`: how many bytes in all, or -1."""
    var out_len = c_int(0)
    var ok = external_call["EVP_EncryptFinal_ex", c_int](ctx, dst, Int(Pointer(to=out_len)))
    var n = Int(out_len)
    _ = out_len
    if ok != 1:
        return -1
    if external_call["EVP_CIPHER_CTX_ctrl", c_int](ctx, c_int(EVP_CTRL_AEAD_GET_TAG), c_int(AEAD_TAG_LEN), dst + n) != 1:
        return -1
    return n + AEAD_TAG_LEN


def aead_open(
    ctx: Int, dst: Int, max_out: Int, nonce: Int, nonce_len: Int, data: Int, n: Int, ad: Int, ad_len: Int
) -> Int:
    """Authenticate and decrypt `n` bytes (ciphertext then tag) into `dst`
    (which may be `data` itself): the plaintext length, or -1 if
    authentication fails."""
    var out_len = UInt(0)
    var ok = external_call["EVP_AEAD_CTX_open", c_int](
        ctx, dst, Int(Pointer(to=out_len)), max_out, nonce, nonce_len, data, n, ad, ad_len
    )
    var result = Int(out_len) if ok == 1 else -1
    _ = out_len
    return result


struct Aead(Movable):
    """A keyed AEAD context (`EVP_AEAD_CTX`); the key is copied in."""

    var _ctx: Int

    def __init__(out self, algorithm: Int, key: Int, key_len: Int) raises:
        self._ctx = aead_new(algorithm, key, key_len)
        if self._ctx == 0:
            raise Error("EVP_AEAD_CTX_new failed")

    def __deinit__(deinit self):
        aead_free(self._ctx)

    def seal(
        self, dst: Int, max_out: Int, nonce: Int, nonce_len: Int, data: Int, n: Int, ad: Int, ad_len: Int
    ) -> Int:
        return aead_seal(self._ctx, dst, max_out, nonce, nonce_len, data, n, ad, ad_len)

    def open(
        self, dst: Int, max_out: Int, nonce: Int, nonce_len: Int, data: Int, n: Int, ad: Int, ad_len: Int
    ) -> Int:
        return aead_open(self._ctx, dst, max_out, nonce, nonce_len, data, n, ad, ad_len)


# --------------------------------------------------------------------------
# Block and stream ciphers (QUIC header protection, RFC 9001 5.4)
# --------------------------------------------------------------------------

comptime AES_KEY_SIZE = 256
"""Room for AWS-LC's `AES_KEY` (60 round-key words and a count: 244
bytes)."""


def aes_set_encrypt_key(key: Int, key_len: Int, schedule: Int) -> Bool:
    """Expand a 16- or 32-byte key into the `AES_KEY` at `schedule`
    (AES_KEY_SIZE bytes, 4-aligned)."""
    return external_call["AES_set_encrypt_key", c_int](key, c_int(key_len * 8), schedule) == 0


def aes_encrypt_block(schedule: Int, src: Int, dst: Int):
    """One AES block (16 bytes): ECB, for a header protection mask."""
    external_call["AES_encrypt", NoneType](src, dst, schedule)


def chacha20(dst: Int, src: Int, n: Int, key: Int, nonce: Int, counter: UInt32):
    """`n` bytes of ChaCha20 (RFC 8439) under a 32-byte key, a 12-byte
    nonce and a block counter, XORed with `src` into `dst`."""
    external_call["CRYPTO_chacha_20", NoneType](dst, src, n, key, nonce, counter)


def wipe(p: Int, n: Int):
    """Overwrite secret bytes (`OPENSSL_cleanse`, which the compiler can't
    remove as a dead store)."""
    external_call["OPENSSL_cleanse", NoneType](p, n)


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


def digest_once(dst: Int, digest: Int, data: Int, n: Int) -> Int:
    """The hash of `n` bytes into `dst` (room for the digest size): its
    length, or -1."""
    var out_len = UInt32(0)
    var ok = external_call["EVP_Digest", c_int](data, n, dst, Int(Pointer(to=out_len)), digest, 0)
    var result = Int(out_len) if ok == 1 else -1
    _ = out_len
    return result


def pbkdf2(dst: Int, out_len: Int, digest: Int, password: Int, password_len: Int, salt: Int, salt_len: Int, iterations: Int) -> Bool:
    """PBKDF2 with HMAC over `digest` (RFC 8018): `out_len` bytes into
    `dst` (SCRAM's salted password)."""
    return external_call["PKCS5_PBKDF2_HMAC", c_int](
        password, password_len, salt, salt_len, UInt32(iterations), digest, out_len, dst
    ) == 1


struct HashState(Movable):
    """A running hash (`EVP_MD_CTX`) that can report its value at any point
    and keep going: what the TLS transcript needs."""

    var _ctx: Int

    def __init__(out self, digest: Int) raises:
        self._ctx = external_call["EVP_MD_CTX_new", Int]()
        if self._ctx == 0:
            raise Error("EVP_MD_CTX_new failed")
        if not self.start(digest):
            raise Error("EVP_DigestInit_ex failed")

    def __init__(out self):
        """A state to `start` later, once the hash is known (0 if out of
        memory; `start` then fails)."""
        self._ctx = external_call["EVP_MD_CTX_new", Int]()

    def __deinit__(deinit self):
        external_call["EVP_MD_CTX_free", NoneType](self._ctx)

    def start(self, digest: Int) -> Bool:
        """(Re)start hashing with `digest`, from nothing."""
        return self._ctx != 0 and external_call["EVP_DigestInit_ex", c_int](self._ctx, digest, 0) == 1

    def end(mut self):
        """Give the state back: for a transcript that is complete. From here on
        `start` and `update` fail and `current` reports -1, as for a state there
        was no memory for."""
        external_call["EVP_MD_CTX_free", NoneType](self._ctx)  # takes a null
        self._ctx = 0

    def update(self, data: Int, n: Int) -> Bool:
        return self._ctx != 0 and external_call["EVP_DigestUpdate", c_int](self._ctx, data, n) == 1

    def current(self, dst: Int) -> Int:
        """The hash of everything so far, into `dst`, leaving this state
        unchanged: the length, or -1."""
        return self.current_with(0, 0, dst)

    def current_with(self, extra: Int, n: Int, dst: Int) -> Int:
        """The hash of everything so far followed by `n` more bytes, leaving
        this state unchanged (for a PSK binder over a truncated ClientHello):
        the length, or -1."""
        if self._ctx == 0:
            return -1
        var copy = external_call["EVP_MD_CTX_new", Int]()
        if copy == 0:
            return -1
        var result = -1
        var ok = external_call["EVP_MD_CTX_copy_ex", c_int](copy, self._ctx) == 1
        if ok and n > 0:
            ok = external_call["EVP_DigestUpdate", c_int](copy, extra, n) == 1
        if ok:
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


# --------------------------------------------------------------------------
# Keys, certificates and signatures
# --------------------------------------------------------------------------

comptime KEY_RSA = 6
"""`EVP_PKEY_id` of RSA keys (NID_rsaEncryption)."""
comptime KEY_EC = 408
"""`EVP_PKEY_id` of elliptic-curve keys (NID_X9_62_id_ecPublicKey)."""
comptime NID_P256 = 415
comptime NID_P384 = 715
comptime MAX_SIGNATURE = 1024
"""Room for any signature we make (RSA-8192 is 1024 bytes)."""


def _mem_bio(text: StringSpan) -> Int:
    return external_call["BIO_new_mem_buf", Int](Int(text.unsafe_ptr()), text.byte_length())


def _free_bio(bio: Int):
    _ = external_call["BIO_free", c_int](bio)


struct PrivateKey(Movable):
    """A private key (`EVP_PKEY`) for signing the handshake."""

    var _pkey: Int

    def __init__(out self, pem: StringSpan) raises:
        """Load an unencrypted PEM private key (PKCS#8, or the traditional
        EC/RSA forms). An encrypted one is refused, and nothing is asked."""
        var bio = _mem_bio(pem)
        if bio == 0:
            raise Error("BIO_new_mem_buf failed")
        # A passphrase is given outright, and it is the empty one. With
        # neither a passphrase nor a callback the library asks for one:
        # `Enter PEM pass phrase:` on the terminal, or a read of standard
        # input, which waits for as long as that stays open (a server
        # started from a shell, or with a pipe for its input, would sit
        # there). The empty passphrase opens no encrypted key, so one fails
        # at once, as any other text that is not a key does.
        var no_passphrase = List[UInt8](length=1, fill=0)
        self._pkey = external_call["PEM_read_bio_PrivateKey", Int](bio, 0, 0, Int(no_passphrase.unsafe_ptr()))
        _ = no_passphrase^
        _free_bio(bio)
        if self._pkey == 0:
            external_call["ERR_clear_error", NoneType]()
            if pem.find("ENCRYPTED") != -1:
                raise Error("the private key is encrypted: give it decrypted (`openssl pkey -in key.pem -out plain.pem`)")
            raise Error("not a PEM private key")

    def __deinit__(deinit self):
        external_call["EVP_PKEY_free", NoneType](self._pkey)

    def kind(self) -> Int:
        """KEY_EC, KEY_RSA, or another `EVP_PKEY_id`."""
        return Int(external_call["EVP_PKEY_id", c_int](self._pkey))

    def bits(self) -> Int:
        return Int(external_call["EVP_PKEY_bits", c_int](self._pkey))

    def sign(self, digest: Int, rsa_pss: Bool, data: Int, n: Int, dst: Int, room: Int) -> Int:
        """Sign `n` bytes, hashing with `digest` (RSA keys with PSS padding
        and a hash-length salt when `rsa_pss`): the signature's length in
        `dst`, or -1. ECDSA signatures are DER-encoded, as TLS uses them."""
        return _digest_sign_verify(True, self._pkey, digest, rsa_pss, data, n, dst, room)


struct PublicKey(Movable):
    """A certificate's public key, for checking signatures."""

    var _pkey: Int

    def __init__(out self, cert_pem: StringSpan) raises:
        var bio = _mem_bio(cert_pem)
        if bio == 0:
            raise Error("BIO_new_mem_buf failed")
        var x509 = external_call["PEM_read_bio_X509", Int](bio, 0, 0, 0)
        _free_bio(bio)
        if x509 == 0:
            external_call["ERR_clear_error", NoneType]()
            raise Error("not a PEM certificate")
        self._pkey = external_call["X509_get_pubkey", Int](x509)
        external_call["X509_free", NoneType](x509)
        if self._pkey == 0:
            raise Error("X509_get_pubkey failed")

    def __init__(out self, *, owned_pkey: Int):
        """Take over an `EVP_PKEY` (a verified certificate's,
        `x509.verify_chain`)."""
        self._pkey = owned_pkey

    def __deinit__(deinit self):
        external_call["EVP_PKEY_free", NoneType](self._pkey)

    def kind(self) -> Int:
        """KEY_EC, KEY_RSA, or another `EVP_PKEY_id`."""
        return Int(external_call["EVP_PKEY_id", c_int](self._pkey))

    def bits(self) -> Int:
        return Int(external_call["EVP_PKEY_bits", c_int](self._pkey))

    def curve(self) -> Int:
        """An EC key's curve (NID_P256, NID_P384, ...), else 0."""
        var ec = external_call["EVP_PKEY_get0_EC_KEY", Int](self._pkey)
        if ec == 0:
            return 0
        var group = external_call["EC_KEY_get0_group", Int](ec)
        return Int(external_call["EC_GROUP_get_curve_name", c_int](group)) if group != 0 else 0

    def verify(self, digest: Int, rsa_pss: Bool, data: Int, n: Int, sig: Int, sig_len: Int) -> Bool:
        return _digest_sign_verify(False, self._pkey, digest, rsa_pss, data, n, sig, sig_len) == 1


def _digest_sign_verify(
    signing: Bool, pkey: Int, digest: Int, rsa_pss: Bool, data: Int, n: Int, sig: Int, sig_room: Int
) -> Int:
    """EVP_DigestSign (the signature length, or -1) or EVP_DigestVerify (1
    if the signature is valid, else -1)."""
    var ctx = external_call["EVP_MD_CTX_new", Int]()
    if ctx == 0:
        return -1
    var pctx = 0
    var result = -1
    var ok: c_int
    if signing:
        ok = external_call["EVP_DigestSignInit", c_int](ctx, Int(Pointer(to=pctx)), digest, 0, pkey)
    else:
        ok = external_call["EVP_DigestVerifyInit", c_int](ctx, Int(Pointer(to=pctx)), digest, 0, pkey)
    if ok == 1 and rsa_pss:
        ok = external_call["EVP_PKEY_CTX_set_rsa_padding", c_int](pctx, c_int(6))  # RSA_PKCS1_PSS_PADDING
        if ok == 1:
            ok = external_call["EVP_PKEY_CTX_set_rsa_pss_saltlen", c_int](pctx, c_int(-1))  # = hash length
    if ok == 1:
        if signing:
            var sig_len = UInt(sig_room)
            if external_call["EVP_DigestSign", c_int](ctx, sig, Int(Pointer(to=sig_len)), data, n) == 1:
                result = Int(sig_len)
            _ = sig_len
        elif external_call["EVP_DigestVerify", c_int](ctx, sig, sig_room, data, n) == 1:
            result = 1
    _ = pctx
    external_call["EVP_MD_CTX_free", NoneType](ctx)
    if result < 0:
        external_call["ERR_clear_error", NoneType]()
    return result


def certificate_chain_der(pem: StringSpan) raises -> List[List[UInt8]]:
    """Every certificate in a PEM file, in order (leaf first), as DER."""
    var bio = _mem_bio(pem)
    if bio == 0:
        raise Error("BIO_new_mem_buf failed")
    var chain = List[List[UInt8]]()
    while True:
        var x509 = external_call["PEM_read_bio_X509", Int](bio, 0, 0, 0)
        if x509 == 0:
            break
        var n = Int(external_call["i2d_X509", c_int](x509, 0))
        var der = List[UInt8](length=max(n, 0), fill=0)
        var p = Int(der.unsafe_ptr())
        var written = Int(external_call["i2d_X509", c_int](x509, Int(Pointer(to=p))))
        _ = p
        external_call["X509_free", NoneType](x509)
        if n <= 0 or written != n:
            _free_bio(bio)
            raise Error("i2d_X509 failed")
        chain.append(der^)
    external_call["ERR_clear_error", NoneType]()  # end of input is reported as an error
    _free_bio(bio)
    if len(chain) == 0:
        raise Error("no PEM certificate")
    return chain^


def certificate_matches_key(cert_pem: StringSpan, key: PrivateKey) -> Bool:
    """Whether the first certificate in `cert_pem` is for `key`."""
    var bio = _mem_bio(cert_pem)
    if bio == 0:
        return False
    var x509 = external_call["PEM_read_bio_X509", Int](bio, 0, 0, 0)
    _free_bio(bio)
    if x509 == 0:
        external_call["ERR_clear_error", NoneType]()
        return False
    var ok = external_call["X509_check_private_key", c_int](x509, key._pkey) == 1
    external_call["X509_free", NoneType](x509)
    external_call["ERR_clear_error", NoneType]()
    return ok
