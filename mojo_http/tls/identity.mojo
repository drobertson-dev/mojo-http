"""Client certificates (mutual TLS), as the server is told to ask for them
and as the application sees them. Plain values: nothing here calls AWS-LC,
so the server core can name them without linking the TLS code."""

comptime CLIENT_AUTH_NONE = 0
"""No CertificateRequest: clients aren't asked for a certificate."""
comptime CLIENT_AUTH_OPTIONAL = 1
"""A client is asked, and may send none; one it sends must verify."""
comptime CLIENT_AUTH_REQUIRED = 2
"""A client without a certificate that verifies is refused: no certificate
is alert certificate_required (116)."""


struct ClientAuth(Copyable):
    """Whether a TLS server asks clients for certificates, and the roots
    (PEM text, one or more certificates) they are verified against. The
    numbers of the modes are Python's `ssl.CERT_NONE`, `CERT_OPTIONAL` and
    `CERT_REQUIRED`."""

    var mode: Int
    var ca_pem: String

    def __init__(out self):
        """No client certificates (the default)."""
        self.mode = CLIENT_AUTH_NONE
        self.ca_pem = String()

    def __init__(out self, mode: Int, ca_pem: StringSpan):
        self.mode = mode
        self.ca_pem = String(ca_pem)

    @staticmethod
    def required(ca_pem: StringSpan) -> ClientAuth:
        return ClientAuth(CLIENT_AUTH_REQUIRED, ca_pem)

    @staticmethod
    def optional(ca_pem: StringSpan) -> ClientAuth:
        return ClientAuth(CLIENT_AUTH_OPTIONAL, ca_pem)


struct ClientCertificate(Copyable, Defaultable):
    """The certificate a client authenticated with, verified against the
    server's client roots; every field empty when there was none.

    - `subject`, `issuer`: distinguished names in RFC 4514 form, as
      OpenSSL prints them with `-nameopt RFC2253` ("CN=alice,O=Example",
      bytes outside ASCII escaped as \\XX);
    - `dns_names`, `emails`, `uris`: the subjectAltName entries of those
      kinds, in order (any that aren't printable ASCII are left out);
    - `fingerprint`: SHA-256 of the certificate's DER, 64 lowercase hex
      digits;
    - `der`: the certificate itself, for anything else.

    A resumed session has the certificate of the handshake it resumes."""

    var subject: String
    var issuer: String
    var dns_names: List[String]
    var emails: List[String]
    var uris: List[String]
    var fingerprint: String
    var der: List[UInt8]

    def __init__(out self):
        self.subject = String()
        self.issuer = String()
        self.dns_names = List[String]()
        self.emails = List[String]()
        self.uris = List[String]()
        self.fingerprint = String()
        self.der = List[UInt8]()

    def present(self) -> Bool:
        """Whether the client authenticated with a certificate."""
        return len(self.der) > 0

    def __bool__(self) -> Bool:
        return self.present()


def no_client_certificate(state: Int) -> ClientCertificate:
    """The server core's default lookup (no TLS): nothing."""
    return ClientCertificate()
