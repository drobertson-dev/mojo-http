"""PostgreSQL's password exchanges, client side: SCRAM-SHA-256 (RFC 5802
and RFC 7677, as PostgreSQL uses them) and the older md5 hash.

SCRAM, in three messages:

    var s = Scram(password, nonce)        # nonce: random, base64
    s.first()                             # n,,n=,r=<nonce>
    s.final(server_first) -> 0            # c=biws,r=<nonce'>,p=<proof>
    s.verify(server_final)                # v=<server signature>

The user name goes empty, as libpq sends it: the server takes the startup
message's. No channel binding (`n,,`). The password is used as its UTF-8
bytes, without SASLprep: an ASCII password, or one SASLprep leaves as it
is, works; one it would change (an NFKC-unstable or a non-ASCII space)
doesn't. The cryptography is AWS-LC's (mojo_http/tls/crypto.mojo).
"""

from mojo_http.tls.crypto import ct_equal, digest_once, hmac, md5, pbkdf2, random_bytes, sha256, wipe

comptime SCRAM_SHA_256 = "SCRAM-SHA-256"
comptime MAX_ITERATIONS = 1_000_000
"""More than any server should ask: PBKDF2 runs on the worker's thread."""

comptime _B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"


def b64_encode(p: Int, n: Int) -> String:
    """Standard base64 (RFC 4648, with padding)."""
    var t = _B64.as_bytes()
    var out = List[UInt8](capacity=(n + 2) // 3 * 4)
    var i = 0
    while i < n:
        var b0 = _byte(p, i)
        var b1 = _byte(p, i + 1) if i + 1 < n else 0
        var b2 = _byte(p, i + 2) if i + 2 < n else 0
        out.append(t[b0 >> 2])
        out.append(t[((b0 & 3) << 4) | (b1 >> 4)])
        out.append(t[((b1 & 15) << 2) | (b2 >> 6)] if i + 1 < n else UInt8(61))
        out.append(t[b2 & 63] if i + 2 < n else UInt8(61))
        i += 3
    return String(unsafe_from_utf8=Span(out))


def _sextet(c: Int) -> Int:
    if c >= 65 and c <= 90:
        return c - 65
    if c >= 97 and c <= 122:
        return c - 71
    if c >= 48 and c <= 57:
        return c + 4
    if c == 43:
        return 62
    if c == 47:
        return 63
    return -1


def b64_decode(text: StringSpan, mut out: List[UInt8]) -> Bool:
    """Standard base64 with its padding into `out`; False if malformed."""
    var b = text.as_bytes()
    var n = len(b)
    if n % 4 != 0:
        return False
    var i = 0
    while i < n:
        var pad = 0
        var v = 0
        for k in range(4):
            var c = Int(b[i + k])
            if c == 61 and k >= 2 and i + 4 == n:
                pad += 1
                v <<= 6
                continue
            if pad > 0:
                return False
            var s = _sextet(c)
            if s < 0:
                return False
            v = (v << 6) | s
        out.append(UInt8((v >> 16) & 0xFF))
        if pad < 2:
            out.append(UInt8((v >> 8) & 0xFF))
        if pad < 1:
            out.append(UInt8(v & 0xFF))
        i += 4
    return True


def _byte(p: Int, i: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)[unsafe_offset=i])


def new_nonce() -> String:
    """18 random bytes, base64: printable and comma-free, as SCRAM wants."""
    var raw = List[UInt8](length=18, fill=0)
    if not random_bytes(Int(raw.unsafe_ptr()), 18):
        return String()
    var s = b64_encode(Int(raw.unsafe_ptr()), 18)
    _ = raw^
    return s^


def _hex(p: Int, n: Int) -> String:
    var digits = "0123456789abcdef".as_bytes()
    var out = List[UInt8](capacity=2 * n)
    for i in range(n):
        var b = _byte(p, i)
        out.append(digits[b >> 4])
        out.append(digits[b & 15])
    return String(unsafe_from_utf8=Span(out))


def md5_password(user: StringSpan, password: StringSpan, salt: Int) -> String:
    """`md5` + md5hex(md5hex(password + user) + the 4-byte `salt` at
    `salt`): an AuthenticationMD5Password's answer."""
    var inner = String(password, user)
    var d = List[UInt8](length=16, fill=0)
    _ = digest_once(Int(d.unsafe_ptr()), md5(), Int(inner.unsafe_ptr()), inner.byte_length())
    var h = _hex(Int(d.unsafe_ptr()), 16)
    var outer = List[UInt8](h.as_bytes())
    for i in range(4):
        outer.append(UInt8(_byte(salt, i)))
    _ = digest_once(Int(d.unsafe_ptr()), md5(), Int(outer.unsafe_ptr()), len(outer))
    var answer = String("md5", _hex(Int(d.unsafe_ptr()), 16))
    wipe(Int(inner.unsafe_ptr()), inner.byte_length())
    _ = inner^
    _ = outer^
    _ = d^
    return answer^


def _attr(msg: StringSpan, key: StringSpan) -> String:
    """The value of `key=` among a SCRAM message's comma-separated
    attributes, or "" (a value can't be empty, so that's never one)."""
    var b = msg.as_bytes()
    var k = key.as_bytes()
    var n = len(b)
    var i = 0
    while i < n:
        var start = i
        while i < n and b[i] != 44:  # ','
            i += 1
        if i - start > len(k) and b[start + len(k)] == 61:  # '='
            var same = True
            for j in range(len(k)):
                if b[start + j] != k[j]:
                    same = False
                    break
            if same:
                # By bytes, not `msg[byte=...]`: the message is the server's,
                # not checked UTF-8, and a text slice that starts inside a
                # character aborts the process. Every attribute read here is
                # ASCII (base64, digits, an error name): anything else is no value.
                for j in range(start + len(k) + 1, i):
                    if b[j] >= 0x80:
                        return String()
                return String(StringSlice(unsafe_from_utf8=b[start + len(k) + 1 : i]))
        i += 1
    return String()


struct Scram(Movable):
    """One SCRAM-SHA-256 exchange's client side."""

    var password: List[UInt8]
    """Its bytes (a copy of our own, wiped at the end)."""
    var nonce: String
    var first_bare: String
    var auth_message: String
    var salted: List[UInt8]
    var why: String
    """Why `final` or `verify` refused the server's message."""

    def __init__(out self, password: StringSpan, nonce: StringSpan, user: StringSpan = ""):
        """`user` stays empty for PostgreSQL (the RFC's examples name one)."""
        self.password = List[UInt8](password.as_bytes())
        self.nonce = String(nonce)
        self.first_bare = String("n=", user, ",r=", nonce)
        self.auth_message = String()
        self.salted = List[UInt8]()
        self.why = String()

    def __deinit__(deinit self):
        # Each wipe, then the list's own end: an address doesn't keep it
        # alive (docs/ASYNC-ENVELOPE.md, rule 8).
        wipe(Int(self.password.unsafe_ptr()), len(self.password))
        _ = self.password^
        wipe(Int(self.salted.unsafe_ptr()), len(self.salted))
        _ = self.salted^

    def first(self) -> String:
        """The client-first-message."""
        return String("n,,", self.first_bare)

    def final(mut self, server_first: StringSpan, mut out: String) -> Bool:
        """The client-final-message for the server-first-message, into
        `out`; False (see `why`) if the server's message won't do."""
        var r = _attr(server_first, "r")
        var salt_text = _attr(server_first, "s")
        var iter_text = _attr(server_first, "i")
        if _attr(server_first, "m").byte_length() > 0:
            self.why = "the server asks for a SCRAM extension"
            return False
        if r.byte_length() <= self.nonce.byte_length() or not r.startswith(self.nonce):
            self.why = "the server's SCRAM nonce doesn't extend ours"
            return False
        var salt = List[UInt8]()
        if salt_text.byte_length() == 0 or not b64_decode(salt_text, salt):
            self.why = "the server's SCRAM salt is malformed"
            return False
        var iterations: Int
        try:
            iterations = Int(iter_text)
        except:
            iterations = 0
        if iterations < 1 or iterations > MAX_ITERATIONS:
            self.why = String("the server's SCRAM iteration count is out of range (", iter_text, ")")
            return False
        self.salted = List[UInt8](length=32, fill=0)
        var ok = pbkdf2(
            Int(self.salted.unsafe_ptr()), 32, sha256(),
            Int(self.password.unsafe_ptr()), len(self.password),
            Int(salt.unsafe_ptr()), len(salt), iterations,
        )
        _ = salt^
        if not ok:
            self.why = "PBKDF2 failed"
            return False
        var without_proof = String("c=biws,r=", r)
        self.auth_message = String(self.first_bare, ",", server_first, ",", without_proof)
        var client_key = List[UInt8](length=32, fill=0)
        var stored_key = List[UInt8](length=32, fill=0)
        var signature = List[UInt8](length=32, fill=0)
        var label = "Client Key"
        _ = hmac(Int(client_key.unsafe_ptr()), sha256(), Int(self.salted.unsafe_ptr()), 32, Int(label.unsafe_ptr()), label.byte_length())
        _ = digest_once(Int(stored_key.unsafe_ptr()), sha256(), Int(client_key.unsafe_ptr()), 32)
        _ = hmac(
            Int(signature.unsafe_ptr()), sha256(), Int(stored_key.unsafe_ptr()), 32,
            Int(self.auth_message.unsafe_ptr()), self.auth_message.byte_length(),
        )
        for i in range(32):
            signature[i] ^= client_key[i]
        out = String(without_proof, ",p=", b64_encode(Int(signature.unsafe_ptr()), 32))
        wipe(Int(client_key.unsafe_ptr()), 32)
        _ = client_key^
        _ = stored_key^
        _ = signature^
        return True

    def verify(mut self, server_final: StringSpan) -> Bool:
        """Whether the server-final-message proves the server knows the
        password (its signature over the exchange)."""
        var e = _attr(server_final, "e")
        if e.byte_length() > 0:
            self.why = String("the server refused the SCRAM exchange: ", e)
            return False
        var v = List[UInt8]()
        if not b64_decode(_attr(server_final, "v"), v) or len(v) != 32 or len(self.salted) != 32:
            self.why = "the server's SCRAM signature is malformed"
            return False
        var server_key = List[UInt8](length=32, fill=0)
        var expected = List[UInt8](length=32, fill=0)
        var label = "Server Key"
        _ = hmac(Int(server_key.unsafe_ptr()), sha256(), Int(self.salted.unsafe_ptr()), 32, Int(label.unsafe_ptr()), label.byte_length())
        _ = hmac(
            Int(expected.unsafe_ptr()), sha256(), Int(server_key.unsafe_ptr()), 32,
            Int(self.auth_message.unsafe_ptr()), self.auth_message.byte_length(),
        )
        var same = ct_equal(Int(expected.unsafe_ptr()), Int(v.unsafe_ptr()), 32)
        _ = server_key^
        _ = expected^
        _ = v^
        if not same:
            self.why = "the server's SCRAM signature is wrong (not the real server?)"
        return same
