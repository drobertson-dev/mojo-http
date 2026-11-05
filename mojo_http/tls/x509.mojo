"""Server certificates, checked for the outbound client by AWS-LC's X.509
code (`X509_verify_cert`): the chain the server sent, up to a trusted
root; each certificate's validity; the server-authentication purpose; and
the name the client asked for, a DNS name (its SANs) or an IP address (its
IP SANs). There is no way to skip the check.

The trust store is a PEM file of roots, which replaces the defaults, or
the system's: /etc/ssl/cert.pem on macOS (not the Keychain); on Linux the
first readable of the distributions' bundles, else AWS-LC's default paths
(mojo-native-http's profile, its docs/OUTBOUND.md). No AIA fetching or
revocation."""

from std.ffi import c_int, external_call
from std.os.path import exists
from std.sys.info import CompilationTarget

from .crypto import PublicKey

comptime _X509_PURPOSE_SSL_SERVER = c_int(2)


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


def verify_chain(store: Int, chain: List[List[UInt8]], host: String, ip: List[UInt8], check_name: Bool = True) -> Tuple[Int, String]:
    """Check the server's chain (its certificate first) against a
    TrustStore's `store`, for `host`, or for the IP address `ip` (4 or 16
    bytes; empty for a DNS name), or for any name (`check_name` False). The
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
            var named: c_int = 1
            if not check_name:
                pass
            elif len(ip) > 0:
                named = external_call["X509_VERIFY_PARAM_set1_ip", c_int](param, ip.unsafe_ptr(), len(ip))
            else:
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
