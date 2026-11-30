"""Certificates checked by AWS-LC's X.509 code (`X509_verify_cert`).

A server's, for the outbound client: the chain the server sent, up to a
trusted root; each certificate's validity; the server-authentication
purpose; and the name the client asked for, a DNS name (its SANs) or an IP
address (its IP SANs). There is no way to skip the check.

A client's, for the server asking for one (mutual TLS,
`verify_client_chain`): the chain up to the server's client roots, each
certificate's validity and the client-authentication purpose; no name.
What the application sees of it is read here too
(`client_certificate_from_der`).

The trust store is a PEM file of roots, which replaces the defaults, or
the system's: /etc/ssl/cert.pem on macOS (not the Keychain); on Linux the
first readable of the distributions' bundles, else AWS-LC's default paths
(docs/OUTBOUND.md). A server's client roots are PEM text
(`TrustStore(pem=)`). No AIA fetching or revocation."""

from std.ffi import c_int, external_call
from std.os.path import exists
from std.sys.info import CompilationTarget

from .crypto import PublicKey, digest_once, sha256
from mojo_http.platform.socket import Ipv6, ends_in_number, parse_ipv4, parse_ipv6

from .identity import ClientCertificate

comptime _X509_PURPOSE_SSL_CLIENT = c_int(1)
comptime _X509_PURPOSE_SSL_SERVER = c_int(2)
comptime _NID_SUBJECT_ALT_NAME = c_int(85)
comptime _X509_CHECK_FLAG_NEVER_CHECK_SUBJECT = UInt32(0x20)
comptime _GEN_EMAIL = 1
comptime _GEN_DNS = 2
comptime _GEN_URI = 6
comptime _XN_FLAG_RFC2253 = UInt(0x1110317)
"""ASN1_STRFLGS_RFC2253 | XN_FLAG_SEP_COMMA_PLUS | XN_FLAG_DN_REV |
XN_FLAG_FN_SN | XN_FLAG_DUMP_UNKNOWN_FIELDS: AWS-LC's XN_FLAG_RFC2253."""

# X509_V_ERR_* codes (x509.h)
comptime X509_UNABLE_TO_GET_ISSUER_CERT = 2
comptime X509_CERT_SIGNATURE_FAILURE = 7
comptime X509_CERT_NOT_YET_VALID = 9
comptime X509_CERT_HAS_EXPIRED = 10
comptime X509_DEPTH_ZERO_SELF_SIGNED_CERT = 18
comptime X509_SELF_SIGNED_CERT_IN_CHAIN = 19
comptime X509_UNABLE_TO_GET_ISSUER_CERT_LOCALLY = 20
comptime X509_UNABLE_TO_VERIFY_LEAF_SIGNATURE = 21
comptime X509_CERT_REVOKED = 23
comptime X509_INVALID_CA = 24
comptime X509_INVALID_PURPOSE = 26
comptime X509_CERT_UNTRUSTED = 27
comptime X509_MALFORMED = -1
"""Not AWS-LC's: a certificate that doesn't parse."""


def default_ca_files() -> List[String]:
    comptime if CompilationTarget.is_macos():
        return [String("/etc/ssl/cert.pem")]
    return [String("/etc/ssl/certs/ca-certificates.crt"), String("/etc/pki/tls/certs/ca-bundle.crt"), String("/etc/ssl/cert.pem")]


struct TrustStore(ImplicitlyCopyable):
    """An `X509_STORE` of trusted roots. Copies share it (AWS-LC counts
    its references atomically, and verifying from several threads at once
    is safe)."""

    var store: Int

    def __init__(out self, ca_file: String) raises:
        self.store = external_call["X509_STORE_new", Int]()
        if self.store == 0:
            raise Error("X509_STORE_new failed")
        var loaded = False
        if ca_file.byte_length() > 0:
            if not self._load(ca_file):
                external_call["X509_STORE_free", NoneType](self.store)
                raise Error(String("can't read the CA file ", ca_file))
            loaded = True
        else:
            for path in default_ca_files():
                if not loaded and exists(path) and self._load(path):
                    loaded = True
            if not loaded:
                loaded = external_call["X509_STORE_set_default_paths", c_int](self.store) == 1
        external_call["ERR_clear_error", NoneType]()
        if not loaded:
            external_call["X509_STORE_free", NoneType](self.store)
            raise Error("no trusted roots: give a CA file")

    def __init__(out self, *, pem: StringSpan) raises:
        """A store of the roots in `pem` (one or more certificates), for
        verifying clients; none is an error."""
        # Built in a local: `self` is only whole (and destroyed) once
        # `store` is set, so a failure frees the store once, here.
        var store = external_call["X509_STORE_new", Int]()
        if store == 0:
            raise Error("X509_STORE_new failed")
        var certs = _pem_certificates(pem)
        var added = 0
        for x in certs:
            if external_call["X509_STORE_add_cert", c_int](store, x) == 1:
                added += 1
            external_call["X509_free", NoneType](x)
        external_call["ERR_clear_error", NoneType]()
        if added == 0:
            external_call["X509_STORE_free", NoneType](store)
            raise Error("no PEM certificate among the client roots")
        self.store = store

    def __init__(out self, *, unloaded: Bool) raises:
        """A store with no roots, for a client that won't use TLS (nothing
        read)."""
        self.store = external_call["X509_STORE_new", Int]()
        if self.store == 0:
            raise Error("X509_STORE_new failed")

    def _load(self, path: String) -> Bool:
        var cpath = List[UInt8](path.as_bytes())
        cpath.append(0)
        var ok = external_call["X509_STORE_load_locations", c_int](self.store, cpath.unsafe_ptr(), Int(0)) == 1
        _ = cpath^
        return ok

    def __init__(out self, *, copy: Self):
        self.store = copy.store
        _ = external_call["X509_STORE_up_ref", c_int](self.store)

    def __init__(out self, *, adopt: Int):
        """Take over a reference to an X509_STORE (from `retained`)."""
        self.store = adopt

    def retained(self) -> Int:
        """The store's address with a reference of its own, for a holder
        that keeps it as an Int and lets go with `TrustStore(adopt=)`."""
        _ = external_call["X509_STORE_up_ref", c_int](self.store)
        return self.store

    def __deinit__(deinit self):
        external_call["X509_STORE_free", NoneType](self.store)


def _c_text(p: Int) -> String:
    var out = String()
    if p == 0:
        return out^
    var i = 0
    while True:
        var c = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p + i)[]
        if c == 0:
            break
        out += chr(Int(c))
        i += 1
    return out^


def _pem_certificates(pem: StringSpan) -> List[Int]:
    """Each certificate in PEM text, as an `X509` (the caller frees them)."""
    var out = List[Int]()
    var bio = external_call["BIO_new_mem_buf", Int](Int(pem.unsafe_ptr()), pem.byte_length())
    if bio == 0:
        return out^
    while True:
        var x = external_call["PEM_read_bio_X509", Int](bio, 0, 0, 0)
        if x == 0:
            break
        out.append(x)
    _ = external_call["BIO_free", c_int](bio)
    external_call["ERR_clear_error", NoneType]()  # the end of input is reported as one
    return out^


def certificate_authorities(pem: StringSpan) -> List[UInt8]:
    """The body of a certificate_authorities extension (RFC 8446 4.2.4)
    naming each root in `pem`: each subject as a DER DistinguishedName
    with its 16-bit length. Empty if they won't all fit in the extension
    (then none is named)."""
    var out = List[UInt8]()
    var certs = _pem_certificates(pem)
    for x in certs:
        var name = external_call["X509_get_subject_name", Int](x)
        var n = Int(external_call["i2d_X509_NAME", c_int](name, Int(0)))
        if n <= 0:
            continue
        if len(out) + 2 + n > 0xFF00:
            out.clear()
            break
        var at = len(out) + 2
        out.resize(at + n, 0)
        out[at - 2] = UInt8(n >> 8)
        out[at - 1] = UInt8(n & 0xFF)
        var p = Int(out.unsafe_ptr()) + at
        var wrote = Int(external_call["i2d_X509_NAME", c_int](name, Int(Pointer(to=p))))
        _ = p
        if wrote != n:
            out.resize(at - 2, 0)
    for x in certs:
        external_call["X509_free", NoneType](x)
    external_call["ERR_clear_error", NoneType]()
    return out^


def _parse(der: List[UInt8]) -> Int:
    """An `X509` from DER, or 0 (malformed, or bytes left over)."""
    var p = Int(der.unsafe_ptr())
    var start = p
    var x = external_call["d2i_X509", Int](Int(0), Pointer(to=p), len(der))
    if x != 0 and p != start + len(der):
        external_call["X509_free", NoneType](x)
        x = 0
    _ = p
    return x


def address_bytes(host: StringSpan) -> List[UInt8]:
    """An IP literal's bytes (4 or 16), which a certificate's addresses are
    checked against; empty for a name (`localhost` included: it is checked
    as a name)."""
    var out = List[UInt8]()
    var v6 = Ipv6(0, 0)
    if parse_ipv6(host, v6):
        for i in range(8):
            out.append(UInt8((v6.hi >> UInt64(56 - 8 * i)) & 0xFF))
        for i in range(8):
            out.append(UInt8((v6.lo >> UInt64(56 - 8 * i)) & 0xFF))
    elif not (host == "localhost") and parse_ipv4(host) >= 0:
        var v4 = parse_ipv4(host)
        for i in range(4):
            out.append(UInt8((v4 >> (24 - 8 * i)) & 0xFF))
    return out^


def verify_chain(store: Int, chain: List[List[UInt8]], host: String, ip: List[UInt8], check_name: Bool = True) -> Tuple[Int, String]:
    """Check the server's chain (its certificate first) against a
    TrustStore's `store`, for `host`, or for the IP address `ip` (4 or 16
    bytes; empty for a DNS name), or for any name (`check_name` False). A
    name is matched against the certificate's subjectAltName only; an
    empty one, one that begins with a dot, or one whose last label is a
    number (`ends_in_number`: an address to the resolver, written some
    other way than `a.b.c.d`) matches nothing; and a `host` that is an IP
    literal is checked as that address whether or not `ip` was given. The
    leaf's public key (an `EVP_PKEY` to give to `PublicKey(owned_pkey=)`)
    and "", or 0 and why not."""
    if len(chain) == 0:
        return (0, String("the server sent no certificate"))
    var certs = List[Int]()
    var why = String()
    for der in chain:
        var x = _parse(der)
        if x == 0:
            why = "a malformed certificate"
            break
        certs.append(x)
    var key = 0
    if why.byte_length() == 0:
        var untrusted = external_call["OPENSSL_sk_new_null", Int]()
        for i in range(1, len(certs)):
            _ = external_call["OPENSSL_sk_push", Int](untrusted, certs[i])
        var ctx = external_call["X509_STORE_CTX_new", Int]()
        if ctx == 0 or external_call["X509_STORE_CTX_init", c_int](ctx, store, certs[0], untrusted) != 1:
            why = "X509_STORE_CTX_init failed"
        else:
            _ = external_call["X509_STORE_CTX_set_purpose", c_int](ctx, _X509_PURPOSE_SSL_SERVER)
            var param = external_call["X509_STORE_CTX_get0_param", Int](ctx)
            # An address is matched against the certificate's addresses,
            # never as text against its names, whoever worked out its bytes.
            var address = ip.copy() if len(ip) > 0 else address_bytes(host)
            var named: c_int = 1
            if not check_name:
                pass
            elif len(address) > 0:
                named = external_call["X509_VERIFY_PARAM_set1_ip", c_int](param, address.unsafe_ptr(), len(address))
            elif host.byte_length() == 0 or host.startswith(".") or ends_in_number(host):
                # No name is no name to check it against: AWS-LC takes an
                # empty one as "check none" and says it's set. And a name
                # with nothing before its first dot is no host: a wildcard
                # would be matched by the label that isn't there. Nor is a
                # host whose last label is a number, which is an address
                # to the resolver however it is written (`127.1`,
                # `192.2.1`): it is not matched as text against a name
                # (`*.2.1`), and it is no address a certificate can hold.
                named = 0
            else:
                # A certificate's names are its subjectAltName's (RFC 9110
                # 4.3.4, RFC 9525); its subject's common name is not one.
                external_call["X509_VERIFY_PARAM_set_hostflags", NoneType](param, _X509_CHECK_FLAG_NEVER_CHECK_SUBJECT)
                named = external_call["X509_VERIFY_PARAM_set1_host", c_int](param, host.unsafe_ptr(), host.byte_length())
            if named != 1:
                why = "can't check the certificate for that name"
            elif external_call["X509_verify_cert", c_int](ctx) != 1:
                var code = external_call["X509_STORE_CTX_get_error", c_int](ctx)
                why = String("certificate rejected: ", _c_text(external_call["X509_verify_cert_error_string", Int](Int(code))))
            else:
                key = external_call["X509_get_pubkey", Int](certs[0])
                if key == 0:
                    why = "the certificate's key can't be read"
        if ctx != 0:
            external_call["X509_STORE_CTX_free", NoneType](ctx)
        external_call["OPENSSL_sk_free", NoneType](untrusted)
    for x in certs:
        external_call["X509_free", NoneType](x)
    external_call["ERR_clear_error", NoneType]()
    _ = host
    _ = ip
    return (key, why^)


def leaf_key(chain: List[List[UInt8]]) -> Tuple[Int, String]:
    """The server's certificate's public key, the chain unchecked (TLS
    without verification: the handshake's signature is still checked
    against it). As `verify_chain` answers."""
    if len(chain) == 0:
        return (0, String("the server sent no certificate"))
    var x = _parse(chain[0])
    if x == 0:
        return (0, String("a malformed certificate"))
    var key = external_call["X509_get_pubkey", Int](x)
    external_call["X509_free", NoneType](x)
    external_call["ERR_clear_error", NoneType]()
    if key == 0:
        return (0, String("the certificate's key can't be read"))
    return (key, String())


def verify_client_chain(store: Int, chain: List[List[UInt8]], mut x509_error: Int) -> Int:
    """Check a client's chain (its certificate first) against a
    TrustStore's `store`: up to a root there, each certificate valid now,
    and the leaf fit for client authentication (no name is checked). The
    leaf's public key (an `EVP_PKEY` for `PublicKey(owned_pkey=)`), or 0
    with `x509_error` set (an X509_V_ERR code, or X509_MALFORMED)."""
    x509_error = 0
    if len(chain) == 0:
        x509_error = X509_MALFORMED
        return 0
    var certs = List[Int]()
    for der in chain:
        var x = _parse(der)
        if x == 0:
            x509_error = X509_MALFORMED
            break
        certs.append(x)
    var key = 0
    if x509_error == 0:
        var untrusted = external_call["OPENSSL_sk_new_null", Int]()
        for i in range(1, len(certs)):
            _ = external_call["OPENSSL_sk_push", Int](untrusted, certs[i])
        var ctx = external_call["X509_STORE_CTX_new", Int]()
        if ctx == 0 or external_call["X509_STORE_CTX_init", c_int](ctx, store, certs[0], untrusted) != 1:
            x509_error = X509_CERT_UNTRUSTED
        else:
            _ = external_call["X509_STORE_CTX_set_purpose", c_int](ctx, _X509_PURPOSE_SSL_CLIENT)
            if external_call["X509_verify_cert", c_int](ctx) != 1:
                x509_error = Int(external_call["X509_STORE_CTX_get_error", c_int](ctx))
                if x509_error == 0:
                    x509_error = X509_CERT_UNTRUSTED
            else:
                key = external_call["X509_get_pubkey", Int](certs[0])
                if key == 0:
                    x509_error = X509_MALFORMED
        if ctx != 0:
            external_call["X509_STORE_CTX_free", NoneType](ctx)
        external_call["OPENSSL_sk_free", NoneType](untrusted)
    for x in certs:
        external_call["X509_free", NoneType](x)
    external_call["ERR_clear_error", NoneType]()
    return key


def certificate_current(der: List[UInt8]) -> Bool:
    """Whether a certificate parses and is within its validity period now
    (a ticket's client certificate, checked again when it resumes)."""
    var x = _parse(der)
    if x == 0:
        external_call["ERR_clear_error", NoneType]()
        return False
    var before = external_call["X509_cmp_current_time", c_int](external_call["X509_get0_notBefore", Int](x))
    var after = external_call["X509_cmp_current_time", c_int](external_call["X509_get0_notAfter", Int](x))
    external_call["X509_free", NoneType](x)
    external_call["ERR_clear_error", NoneType]()
    return before < 0 and after > 0


def _name_text(name: Int) -> String:
    """An X509_NAME in RFC 4514 form (OpenSSL's RFC2253 printing, which
    escapes every byte outside ASCII)."""
    var out = String()
    var bio = external_call["BIO_new", Int](external_call["BIO_s_mem", Int]())
    if bio == 0:
        return out^
    if Int(external_call["X509_NAME_print_ex", c_int](bio, name, c_int(0), _XN_FLAG_RFC2253)) >= 0:
        var data = 0
        var n = UInt(0)
        if external_call["BIO_mem_contents", c_int](bio, Int(Pointer(to=data)), Int(Pointer(to=n))) == 1:
            out = _ascii(data, Int(n), True)
        _ = data
        _ = n
    _ = external_call["BIO_free", c_int](bio)
    return out^


def _ascii(p: Int, n: Int, spaces: Bool) -> String:
    """The bytes as text if they are printable ASCII (spaces only if
    `spaces`), else empty."""
    var out = String(capacity_bytes=n)
    for i in range(n):
        var c = Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p + i)[])
        if c < 0x20 or c > 0x7E or (c == 0x20 and not spaces):
            return String()
        out += chr(c)
    return out^


def client_certificate_from_der(der: List[UInt8]) -> ClientCertificate:
    """What the application sees of a (verified) client certificate; empty
    if `der` doesn't parse."""
    var cert = ClientCertificate()
    var x = _parse(der)
    if x == 0:
        external_call["ERR_clear_error", NoneType]()
        return cert^
    cert.der = der.copy()
    cert.subject = _name_text(external_call["X509_get_subject_name", Int](x))
    cert.issuer = _name_text(external_call["X509_get_issuer_name", Int](x))
    var names = external_call["X509_get_ext_d2i", Int](x, _NID_SUBJECT_ALT_NAME, Int(0), Int(0))
    if names != 0:
        var count = Int(external_call["OPENSSL_sk_num", UInt](names))
        for i in range(count):
            var gen = external_call["OPENSSL_sk_value", Int](names, UInt(i))
            var kind = c_int(-1)
            var value = external_call["GENERAL_NAME_get0_value", Int](gen, Int(Pointer(to=kind)))
            var k = Int(kind)
            _ = kind
            if value != 0 and (k == _GEN_DNS or k == _GEN_EMAIL or k == _GEN_URI):
                var data = external_call["ASN1_STRING_get0_data", Int](value)
                var n = Int(external_call["ASN1_STRING_length", c_int](value))
                var text = _ascii(data, n, False)
                if text.byte_length() > 0:
                    if k == _GEN_DNS:
                        cert.dns_names.append(text^)
                    elif k == _GEN_EMAIL:
                        cert.emails.append(text^)
                    else:
                        cert.uris.append(text^)
        external_call["GENERAL_NAMES_free", NoneType](names)
    external_call["X509_free", NoneType](x)
    external_call["ERR_clear_error", NoneType]()
    var digest = List[UInt8](length=32, fill=0)
    if digest_once(Int(digest.unsafe_ptr()), sha256(), Int(der.unsafe_ptr()), len(der)) == 32:
        var hex = String(capacity_bytes=64)
        for b in digest:
            hex += _HEX[byte=Int(b >> 4)]
            hex += _HEX[byte=Int(b & 15)]
        cert.fingerprint = hex^
    _ = digest^
    return cert^


comptime _HEX = "0123456789abcdef"
