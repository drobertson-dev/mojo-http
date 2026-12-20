# Protocol fuzzing: mutated and generated inputs through the parsers that
# read bytes from the network, with each parser's guarantees checked on every
# input. Run under AddressSanitizer (scripts/proto-fuzz.sh), so a read or
# write outside the input or the parser's own buffers stops the run too.
#
#   proto TARGET ITERATIONS SEED
#
# Every input is copied into an allocation of exactly its size, so a byte
# read past the end is a heap-buffer-overflow, not a read of slack capacity.
# A broken guarantee prints the target, seed, iteration and the input in
# hex, then exits 1: the same TARGET and SEED with at least that many
# ITERATIONS replays it. The targets, and what each checks, are in
# tests/fuzz/README.md.

from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.sys import argv, exit

from mojo_http.client.client import _BODY, _Call, _DONE, _HEAD, _S_PIECE, _advance, _call, _call_eof, _call_reading, _stream_step
from mojo_http.client.protocol import (
    ERR_HTTP_CLIENT,
    ERR_HTTP_LIMIT,
    FRAME_CHUNKED,
    FRAME_EOF,
    FRAME_LENGTH,
    FRAME_NONE,
    MAX_FIELDS,
    Response,
    parse_response_head,
)
from mojo_http.compress import Deflater, Inflater, INFLATE_MALFORMED, INFLATE_OK, INFLATE_TOO_LARGE, INFLATE_TRUNCATED
from mojo_http.grpc.proto import ProtoReader
from mojo_http.h2.hpack import (
    COMPRESSION_ERROR,
    HPACK_OK,
    LIST_ABUSIVE,
    LIST_TOO_LARGE,
    HpackDecoder,
    HpackEncoder,
    HpackTables,
)
from mojo_http.h3.frames import H3Settings, frame_header, read_settings
from mojo_http.h3.qpack import QPACK_DECOMPRESSION_FAILED, QPACK_OK, QPACK_TOO_LARGE, QpackTables, qpack_decode
from mojo_http.http.buffer import ByteBuf
from mojo_http.http.parser import (
    MAX_HEADERS,
    ChunkedDecoder,
    RequestHead,
    eq_ignore_case,
    field_value_ok,
    find_head_end,
    is_token,
    parse_head,
)
from mojo_http.quic.conn import CID_LEN, MIN_INITIAL_DATAGRAM, STATE_CLOSED, STATE_CLOSING, STATE_HANDSHAKE, QuicConn
from mojo_http.quic.frames import ACK, ACK_ECN, CRYPTO, MAX_STREAM_DATA, PING, STREAM, Frame, next_ack_range, read_frame
from mojo_http.quic.packet import HEADER_INVALID, HEADER_OK, HEADER_SHORT, VERSION_NEGOTIATION, Header, parse_header, put_varint
from mojo_http.quic.protection import INITIAL_SECRET_LEN, TAG_LEN, PacketKeys, initial_secrets
from mojo_http.net.udp import PEER_SIZE
from mojo_http.quic.params import TransportParams, read_params, write_params
from mojo_http.redis.resp import R_ARRAY, R_BULK, R_ERROR, R_INT, R_NIL, R_STATUS, Reply, reply_length
from mojo_http.tls.client import (
    TlsClient,
    _WAIT_EXTENSIONS as CLIENT_WAIT_EXTENSIONS,
    tls_client_free,
    tls_client_new,
    tls_code,
    tls_open,
    tls_out,
    tls_out_len,
    tls_received,
    tls_room,
    tls_room_len,
    tls_sent,
    tls_why,
)
from mojo_http.tls.crypto import (
    AEAD_TAG_LEN,
    aead_aes_128_gcm,
    aead_aes_256_gcm,
    aead_chacha20_poly1305,
    aead_free,
    aead_new,
    aead_seal,
    sha256,
)
from mojo_http.tls.keys import (
    IV_LEN,
    MAX_HASH,
    TLS_AES_128_GCM_SHA256,
    TLS_AES_256_GCM_SHA384,
    TLS_CHACHA20_POLY1305_SHA256,
    Suite,
    next_traffic_secret,
    suite,
    traffic_key_iv,
)
from mojo_http.tls.messages import (
    ALERT_BAD_RECORD_MAC,
    ALERT_CLOSE_NOTIFY,
    ALERT_DECODE_ERROR,
    ALERT_DECRYPT_ERROR,
    ALERT_ILLEGAL_PARAMETER,
    ALERT_RECORD_OVERFLOW,
    ALERT_UNEXPECTED_MESSAGE,
    HS_CLIENT_HELLO,
    HS_FINISHED,
    HS_KEY_UPDATE,
    MAX_CLIENT_HELLO,
    ClientHello,
    parse_client_hello,
)
from mojo_http.tls.record import (
    CT_ALERT,
    CT_APPLICATION_DATA,
    CT_CHANGE_CIPHER_SPEC,
    CT_HANDSHAKE,
    HEADER_LEN,
    MAX_CIPHERTEXT,
    MAX_PLAINTEXT,
    RecordKeys,
)
from mojo_http.tls.session import (
    QUIC_APP,
    QUIC_HANDSHAKE,
    QUIC_INITIAL,
    TlsConfig,
    TlsTransport,
    _FAILED,
    _OPEN,
    _PEER_CLOSED,
    _WAIT_FINISHED,
    _WAIT_HELLO,
    _fail,
    _process_record,
    _tls,
    quic_cipher,
    quic_free,
    quic_secrets,
)
from mojo_http.tls.x509 import TrustStore


# ------------------------------------------------------------------ bytes


@always_inline
def _at(p: Int, i: Int) -> UInt8:
    return Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p)[unsafe_offset=i]


@always_inline
def _put(p: Int, i: Int, v: UInt8):
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p)[unsafe_offset=i] = v


def exact_new(data: List[UInt8]) -> Int:
    """A copy of `data` in an allocation of exactly its length (one byte for
    an empty input, never read)."""
    var n = len(data)
    var p = Int(alloc(Layout[UInt8](length=max(n, 1))).unsafe_leak())
    for i in range(n):
        _put(p, i, data[i])
    return p


def exact_free(p: Int, n: Int):
    var ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p)
    dealloc(ThinAllocation(unsafe_owned_ptr=ptr).unsafe_with_layout(Layout[UInt8](length=max(n, 1))))


def bytes_of(s: StringSpan) -> List[UInt8]:
    var out = List[UInt8](capacity=s.byte_length())
    for b in s.as_bytes():
        out.append(b)
    return out^


def _nibble(c: Int) -> Int:
    if c >= 0x61:
        return c - 0x61 + 10
    if c >= 0x41:
        return c - 0x41 + 10
    return c - 0x30


def unhex(h: StringSpan) -> List[UInt8]:
    var b = h.as_bytes()
    var out = List[UInt8](capacity=len(b) // 2)
    var i = 0
    while i + 1 < len(b):
        if b[i] == 0x20 or b[i] == 0x0A or b[i] == 0x0D:
            i += 1
            continue
        out.append(UInt8(_nibble(Int(b[i])) * 16 + _nibble(Int(b[i + 1]))))
        i += 2
    return out^


def tohex(b: List[UInt8]) -> String:
    comptime DIGITS = "0123456789abcdef"
    var out = String(capacity_bytes=len(b) * 2)
    for c in b:
        var v = Int(c)
        out += String(DIGITS[byte = v >> 4 : (v >> 4) + 1])
        out += String(DIGITS[byte = v & 15 : (v & 15) + 1])
    return out^


def read_text(path: StringSpan) raises -> String:
    with open(String(path), "r") as f:
        return f.read()


# ------------------------------------------------------------------ randomness


struct Rng(Movable):
    """SplitMix64."""

    var s: UInt64

    def __init__(out self, seed: Int):
        self.s = UInt64(seed) * 0x9E3779B97F4A7C15 + 0x632BE59BD9B4E019

    def next(mut self) -> UInt64:
        self.s += 0x9E3779B97F4A7C15
        var z = self.s
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) * 0x94D049BB133111EB
        return z ^ (z >> 31)

    def below(mut self, n: Int) -> Int:
        if n <= 1:
            return 0
        return Int(self.next() % UInt64(n))

    def chance(mut self, percent: Int) -> Bool:
        return self.below(100) < percent

    def byte(mut self) -> UInt8:
        return UInt8(Int(self.next() & 0xFF))


def splice(b: List[UInt8], at: Int, remove: Int, ins: List[UInt8]) -> List[UInt8]:
    """`b` with `remove` bytes at `at` replaced by `ins`."""
    var out = List[UInt8](capacity=len(b) - remove + len(ins))
    for i in range(at):
        out.append(b[i])
    for c in ins:
        out.append(c)
    for i in range(at + remove, len(b)):
        out.append(b[i])
    return out^


def run_of(b: List[UInt8], at: Int, n: Int) -> List[UInt8]:
    var out = List[UInt8](capacity=n)
    for i in range(at, at + n):
        out.append(b[i])
    return out^


struct Mutator(Movable):
    var rng: Rng
    var interesting: List[UInt8]
    var tokens: List[List[UInt8]]
    """Target-specific byte strings worth inserting (field names, lengths)."""

    def __init__(out self, seed: Int, var tokens: List[List[UInt8]]):
        self.rng = Rng(seed)
        self.interesting = List[UInt8]()
        for v in [0, 1, 2, 7, 8, 9, 10, 13, 16, 31, 32, 34, 44, 45, 47, 48, 57, 58, 59, 61, 63, 64, 65, 70, 92, 97,
                  102, 126, 127, 128, 129, 191, 192, 224, 240, 254, 255]:
            self.interesting.append(UInt8(v))
        self.tokens = tokens^

    def mutate(mut self, seed: List[UInt8], corpus: List[List[UInt8]]) -> List[UInt8]:
        var b = seed.copy()
        var rounds = 1 + self.rng.below(6)
        for _ in range(rounds):
            var n = len(b)
            var op = self.rng.below(12)
            if op == 0 and n > 0:
                var i = self.rng.below(n)
                b[i] = b[i] ^ UInt8(1 << self.rng.below(8))
            elif op == 1 and n > 0:
                b[self.rng.below(n)] = self.interesting[self.rng.below(len(self.interesting))]
            elif op == 2:
                var ins = List[UInt8]()
                for _ in range(1 + self.rng.below(8)):
                    ins.append(self.rng.byte())
                b = splice(b, self.rng.below(n + 1), 0, ins)
            elif op == 3 and n > 0:
                var i = self.rng.below(n)
                b = splice(b, i, 1 + self.rng.below(min(32, n - i)), List[UInt8]())
            elif op == 4 and n > 0:
                var i = self.rng.below(n)
                var k = 1 + self.rng.below(min(64, n - i))
                b = splice(b, self.rng.below(n + 1), 0, run_of(b, i, k))
            elif op == 5 and len(corpus) > 0:
                ref other = corpus[self.rng.below(len(corpus))]
                if len(other) > 0:
                    var i = self.rng.below(len(other))
                    var k = 1 + self.rng.below(min(256, len(other) - i))
                    var at = self.rng.below(n + 1)
                    var cut = self.rng.below(n - at + 1) if self.rng.chance(50) else 0
                    b = splice(b, at, cut, run_of(other, i, k))
            elif op == 6 and n > 0:
                b = splice(b, self.rng.below(n), n - self.rng.below(n), List[UInt8]())
            elif op == 7 and n > 0:
                var i = self.rng.below(n)
                for j in range(i, min(n, i + 1 + self.rng.below(8))):
                    b[j] = self.rng.byte()
            elif op == 8 and len(self.tokens) > 0:
                b = splice(b, self.rng.below(n + 1), 0, self.tokens[self.rng.below(len(self.tokens))].copy())
            elif op == 9 and n > 0:
                var i = self.rng.below(n)
                var d = 1 + self.rng.below(4)
                b[i] = b[i] + UInt8(d) if self.rng.chance(50) else b[i] - UInt8(d)
            elif op == 10 and n > 0 and len(self.tokens) > 0:
                var i = self.rng.below(n)
                b = splice(b, i, 1 + self.rng.below(min(16, n - i)), self.tokens[self.rng.below(len(self.tokens))].copy())
            elif op == 11 and n > 1:
                # Swap two runs' order: reorders fields, frames and chunks.
                var i = self.rng.below(n - 1)
                var k = 1 + self.rng.below(min(32, (n - i) // 2))
                var first = run_of(b, i, k)
                var second = run_of(b, i + k, k)
                b = splice(b, i, 2 * k, second)
                b = splice(b, i + k, 0, first)
        return b^

    def input(mut self, corpus: List[List[UInt8]]) -> List[UInt8]:
        """A mutated seed, mostly; now and then a seed as it is, or noise."""
        var roll = self.rng.below(100)
        if roll < 3:
            var noise = List[UInt8]()
            for _ in range(self.rng.below(200)):
                noise.append(self.rng.byte())
            return noise^
        var seed = corpus[self.rng.below(len(corpus))].copy()
        if roll < 8:
            return seed^
        return self.mutate(seed, corpus)


def cuts(mut rng: Rng, n: Int) -> List[Int]:
    """Increasing split points ending at `n`: one piece, single bytes, or
    random sizes."""
    var out = List[Int]()
    var style = rng.below(4)
    var at = 0
    while at < n:
        if style == 0:
            at = n
        elif style == 1:
            at += 1
        else:
            at = min(n, at + 1 + rng.below(32 if style == 2 else 512))
        out.append(at)
    if len(out) == 0:
        out.append(0)
    return out^


def fail(msg: String) raises:
    raise Error(msg)


# ------------------------------------------------------------ HTTP/1.1 heads


def h1_seeds() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for t in [
        "GET / HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET /baseline11?a=1&b=2 HTTP/1.1\r\nHost: localhost:8080\r\nUser-Agent: x\r\nAccept: */*\r\n\r\n",
        "POST /echo HTTP/1.1\r\nHost: h\r\nContent-Length: 5\r\nContent-Type: text/plain\r\n\r\nhello",
        "POST /up HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nX-T: 1\r\n\r\n",
        "GET http://example.com:80/p?q HTTP/1.1\r\nHost: example.com\r\nConnection: close\r\n\r\n",
        "OPTIONS * HTTP/1.1\r\nHost: h\r\n\r\n",
        "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n",
        "GET /old HTTP/1.0\r\nConnection: keep-alive\r\n\r\n",
        "PUT /f HTTP/1.1\r\nHost: h\r\nExpect: 100-continue\r\nContent-Length: 3\r\n\r\nabc",
        "GET /ws HTTP/1.1\r\nHost: h\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: h\r\nCookie: a=1; b=2\r\nX-Empty:\r\nX-Tab: \tv\t\r\n\r\nGET /2 HTTP/1.1\r\nHost: h\r\n\r\n",
        "DELETE /items/7 HTTP/1.1\r\nHost: h\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n",
    ]:
        s.append(bytes_of(t))
    # obs-text in a value
    var b = bytes_of("GET / HTTP/1.1\r\nHost: h\r\nX-Latin: caf")
    b.append(0xE9)
    for c in bytes_of("\r\n\r\n"):
        b.append(c)
    s.append(b^)
    return s^


def h1_tokens() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for t in [
        "\r\n", "\r\n\r\n", "\n", "\r", " ", "\t", ":", ": ", "Host: h\r\n", "Content-Length: ",
        "Transfer-Encoding: chunked\r\n", "Transfer-Encoding: gzip, chunked\r\n", "Content-Length: 1\r\n",
        "Content-Length: 99999999999999999999\r\n", "Content-Length: -1\r\n", "Connection: close\r\n",
        "Expect: 100-continue\r\n", "HTTP/1.1", "HTTP/1.0", "HTTP/2.0", "HTTP/1.10", " HTTP/1.1\r\n",
        "0\r\n\r\n", "ffffffffffffffff\r\n", "1;ext=v\r\n", "%00", "/../", "?", "#",
    ]:
        s.append(bytes_of(t))
    return s^


def _is_tchar(c: Int) -> Bool:
    if (c >= 0x30 and c <= 0x39) or (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A):
        return True
    for t in "!#$%&'*+-.^_`|~".as_bytes():
        if c == Int(t):
            return True
    return False


def _lower_eq(p: Int, off: Int, n: Int, lit: StringSpan) -> Bool:
    if n != lit.byte_length():
        return False
    var lb = lit.as_bytes()
    for i in range(n):
        var c = Int(_at(p, off + i))
        if c >= 0x41 and c <= 0x5A:
            c += 32
        if c != Int(lb[i]):
            return False
    return True


def check_head(p: Int, r: Int, h: RequestHead) raises:
    """What parse_head promises about a head it accepts."""
    if h.head_len != r:
        fail(String("head_len ", h.head_len, " but parse_head returned ", r))
    if h.method_len <= 0 or h.method_off < 0 or h.method_off + h.method_len > r:
        fail("method outside the head")
    for i in range(h.method_len):
        if not _is_tchar(Int(_at(p, h.method_off + i))):
            fail("method byte not a tchar")
    if h.target_len <= 0 or h.target_off < 0 or h.target_off + h.target_len > r:
        fail("target outside the head")
    for i in range(h.target_len):
        var c = Int(_at(p, h.target_off + i))
        if c <= 0x20 or c >= 0x7F:
            fail(String("target byte ", c))
    if h.version_minor != 0 and h.version_minor != 1:
        fail(String("version_minor ", h.version_minor))
    if h.header_count() > MAX_HEADERS:
        fail("more headers than MAX_HEADERS")
    var hosts = 0
    var lengths = 0
    var te = 0
    for f in range(h.header_count()):
        var no = h.headers[4 * f]
        var nl = h.headers[4 * f + 1]
        var vo = h.headers[4 * f + 2]
        var vl = h.headers[4 * f + 3]
        if nl <= 0 or no < 0 or no + nl > r or vl < 0 or vo < 0 or vo + vl > r:
            fail(String("field ", f, " outside the head"))
        for i in range(nl):
            if not _is_tchar(Int(_at(p, no + i))):
                fail(String("field ", f, " name byte not a tchar"))
        for i in range(vl):
            var c = Int(_at(p, vo + i))
            if (c < 0x20 and c != 0x09) or c == 0x7F:
                fail(String("field ", f, " value holds control byte ", c))
        if vl > 0 and (_at(p, vo) == 0x20 or _at(p, vo) == 0x09 or _at(p, vo + vl - 1) == 0x20 or _at(p, vo + vl - 1) == 0x09):
            fail(String("field ", f, " value not trimmed"))
        if _lower_eq(p, no, nl, "host"):
            hosts += 1
        elif _lower_eq(p, no, nl, "content-length"):
            lengths += 1
        elif _lower_eq(p, no, nl, "transfer-encoding"):
            te += 1
    if h.version_minor == 1 and hosts != 1:
        fail(String("HTTP/1.1 head accepted with ", hosts, " Host fields"))
    if te > 0 and lengths > 0:
        fail("Transfer-Encoding and Content-Length both accepted")
    if h.chunked and h.content_length >= 0:
        fail("chunked with a Content-Length")
    if te > 0 and h.version_minor == 0:
        fail("Transfer-Encoding accepted on HTTP/1.0")
    if h.content_length < -1:
        fail(String("content_length ", h.content_length))
    if lengths == 0 and h.content_length >= 0:
        fail("a Content-Length with no such field")


def t_h1(data: List[UInt8], mut rng: Rng) raises -> Int:
    var n = len(data)
    var p = exact_new(data)
    var h = RequestHead()
    var r = parse_head(p, n, h)
    var outcome = 0 if r == 0 else (1 if r > 0 else 2)
    try:
        if r > n:
            fail(String("head length ", r, " past the input's ", n))
        if r < 0 and r != -400 and r != -413 and r != -417 and r != -431 and r != -501 and r != -505:
            fail(String("status ", r))
        if r > 0:
            check_head(p, r, h)
        # The server scans for the terminator as bytes arrive, from three
        # before the previous end: it must find the same one.
        var whole = find_head_end(p, n, 0)
        var found = -1
        var prev = 0
        for cut in cuts(rng, n):
            found = find_head_end(p, cut, prev - 3)
            if found >= 0:
                break
            prev = cut
        if found != whole:
            fail(String("terminator at ", found, " fed in pieces, ", whole, " whole"))
        if r > 0 and h.chunked and r < n:
            var body = run_of(data, r, n - r)
            _ = check_chunked(body, rng)
    finally:
        exact_free(p, n)
    return outcome


# ------------------------------------------------------------ chunked bodies


def chunked_seeds() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for t in [
        "0\r\n\r\n",
        "5\r\nhello\r\n0\r\n\r\n",
        "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n",
        "A;name=value\r\n0123456789\r\n0\r\n\r\n",
        "3\r\nabc\r\n0\r\nX-Trailer: yes\r\nX-Two: 2\r\n\r\n",
        "1\r\na\r\n0\r\n\r\nGET / HTTP/1.1\r\nHost: h\r\n\r\n",
        "000010\r\n0123456789abcdef\r\n0\r\n\r\n",
        "4 ; ext\r\nabcd\r\n0\r\n\r\n",
    ]:
        s.append(bytes_of(t))
    return s^


def chunked_tokens() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for t in [
        "\r\n", "\n", "\r", "0\r\n\r\n", "0\r\n", ";", ";a=\"b\"", " ", "\t", "ffffffffffffffffff", "7fffffffffffffff",
        "Content-Length: 1\r\n", "Transfer-Encoding: x\r\n", "X: y\r\n", "x:\r\n", " folded\r\n",
    ]:
        s.append(bytes_of(t))
    return s^


struct ChunkedResult(Movable):
    var code: Int
    """The read position after the body, a negative status, or -1000 when
    the body isn't finished."""
    var body: List[UInt8]

    def __init__(out self, code: Int, var body: List[UInt8]):
        self.code = code
        self.body = body^


def decode_chunked(data: List[UInt8], points: List[Int], unfold: Bool) raises -> ChunkedResult:
    var n = len(data)
    var p = exact_new(data)
    var d = ChunkedDecoder(unfold)
    var pos = 0
    var code = -1000
    var max_body = 1 << 16
    try:
        for cut in points:
            var r = d.feed(p, 0, pos, cut, max_body)
            if r < 0:
                code = r
                break
            if r > cut or r < pos:
                fail(String("feed returned ", r, " for [", pos, ", ", cut, ")"))
            if d.body_len > r:
                fail(String("body_len ", d.body_len, " past the read position ", r))
            if d.done():
                code = r
                break
            if r != cut:
                fail(String("unfinished body stopped at ", r, " of ", cut))
            pos = r
        if code >= 0 or code == -1000:
            if d.body_len > max_body:
                fail("body past max_body")
        var body = List[UInt8]()
        if code >= 0 or code == -1000:
            for i in range(d.body_len):
                body.append(_at(p, i))
        if code < 0 and code != -1000 and code != -400 and code != -413:
            fail(String("status ", code))
        return ChunkedResult(code, body^)
    finally:
        exact_free(p, n)


def check_chunked(data: List[UInt8], mut rng: Rng) raises -> Int:
    var whole = List[Int]()
    whole.append(len(data))
    var unfold = rng.chance(20)
    var a = decode_chunked(data, whole, unfold)
    var b = decode_chunked(data, cuts(rng, len(data)), unfold)
    if a.code != b.code:
        fail(String("whole ended ", a.code, ", in pieces ", b.code))
    if a.body != b.body:
        fail("whole and in pieces decoded different bodies")
    return 0 if a.code == -1000 else (1 if a.code >= 0 else 2)


def t_chunked(data: List[UInt8], mut rng: Rng) raises -> Int:
    return check_chunked(data, rng)


# ------------------------------------------------------------ HPACK


def hpack_seeds() raises -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for raw in read_text("tests/h2/data/hpack-vectors.txt").split("\n"):
        var line = String(raw)
        if line.startswith("block "):
            s.append(unhex(line[byte=6:]))
    # A size update, an indexed field, a never-indexed literal, a long run.
    s.append(unhex("3fe11f82"))
    s.append(unhex("1f0a03616263"))
    s.append(unhex("4088f2b4b5a2ff"))
    return s^


def hpack_tokens() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for h in ["20", "3fe11f", "3fffffffff0f", "ff", "7f", "ffffffffffffffffff7f", "80", "00", "10", "40", "0f",
              "8000", "ff80", "7fffffffff", "1fffffff0f", "7f80808080808080808001", "ff80808080808080808001",
              "3f80808080808080808001", "40" + "7f80808080808080808001", "0f8080808080808080808001"]:
        s.append(unhex(h))
    return s^


def check_fields(decoded: ByteBuf, fields: List[Int]) raises:
    if len(fields) % 4 != 0:
        fail("field list not in fours")
    for i in range(0, len(fields), 4):
        if fields[i] < 0 or fields[i + 1] < 0 or fields[i + 2] < 0 or fields[i + 3] < 0:
            fail("negative field offset")
        if fields[i] + fields[i + 1] > decoded.end or fields[i + 2] + fields[i + 3] > decoded.end:
            fail("field past the decoded bytes")


def t_hpack(data: List[UInt8], mut rng: Rng, t: HpackTables) raises -> Int:
    # One connection's blocks: the input in one to three pieces, decoded in
    # turn with the same table.
    var d = HpackDecoder(4096 if rng.chance(80) else rng.below(5000))
    var points = List[Int]()
    if rng.chance(30):
        points = cuts(rng, len(data))
    else:
        points.append(len(data))
    var start = 0
    var outcome = 0
    var max_list = 16384 if rng.chance(70) else rng.below(600)
    for cut in points:
        var block = run_of(data, start, cut - start)
        start = cut
        var p = exact_new(block)
        var out = ByteBuf(64)
        var fields = List[Int]()
        var r = d.decode(t, p, len(block), out, fields, max_list)
        exact_free(p, len(block))
        if r != HPACK_OK and r != LIST_TOO_LARGE and r != LIST_ABUSIVE and r != COMPRESSION_ERROR:
            fail(String("decode returned ", r))
        if r == HPACK_OK or r == LIST_TOO_LARGE:
            check_fields(out, fields)
        if d.used < 0 or d.used > d.size or d.size > d.max_size or d.count < 0:
            fail(String("table: used ", d.used, " size ", d.size, " max ", d.max_size, " count ", d.count))
        outcome = 1 if r == HPACK_OK else 2
        if r == COMPRESSION_ERROR or r == LIST_ABUSIVE:
            break  # the connection ends
    return outcome


def t_hpack_roundtrip(mut rng: Rng, t: HpackTables) raises -> Int:
    """Random field lists through our encoder, then our decoder: the same
    fields back (names in lower case), block after block, with the tables
    in step through insertions, evictions and size updates."""
    var cap = 4096 if rng.chance(50) else 64 + rng.below(4096)
    var e = HpackEncoder(cap)
    var d = HpackDecoder(4096)
    var names = List[List[UInt8]]()
    var values = List[List[UInt8]]()
    for nm in ["content-type", "x-request-id", "set-cookie", "authorization", "cache-control", "x-a", "etag"]:
        names.append(bytes_of(nm))
    for _ in range(1 + rng.below(12)):
        if rng.chance(15):
            e.set_peer_limit(rng.below(4097))
        var want_n = List[List[UInt8]]()
        var want_v = List[List[UInt8]]()
        var out = ByteBuf(256)
        e.begin_block(out)
        var nfields = rng.below(12)
        var held = List[List[UInt8]]()  # keeps every name and value alive until encoded
        for _ in range(nfields):
            var name: List[UInt8]
            if rng.chance(60):
                name = names[rng.below(len(names))].copy()
            else:
                name = List[UInt8]()
                for _ in range(1 + rng.below(20)):
                    var c = 0x61 + rng.below(26) if rng.chance(85) else Int(bytes_of("-_.!#$%&'*+^`|~0123456789")[rng.below(25)])
                    if rng.chance(10):
                        c = 0x41 + rng.below(26)  # upper case: sent in lower case
                    name.append(UInt8(c))
                names.append(name.copy())
            var value: List[UInt8]
            if len(values) > 0 and rng.chance(40):
                value = values[rng.below(len(values))].copy()
            else:
                value = List[UInt8]()
                for _ in range(rng.below(60 if rng.chance(90) else 3000)):
                    value.append(rng.byte() if rng.chance(20) else UInt8(0x20 + rng.below(95)))
                values.append(value.copy())
            e.field(out, t, Int(name.unsafe_ptr()), len(name), Int(value.unsafe_ptr()), len(value))
            var lowered = List[UInt8]()
            for c in name:
                lowered.append(c + 32 if c >= 0x41 and c <= 0x5A else c)
            want_n.append(lowered^)
            want_v.append(value.copy())
            held.append(name^)
            held.append(value^)
        var block = List[UInt8]()
        for i in range(out.start, out.end):
            block.append(_at(out.ptr(), i))
        var p = exact_new(block)
        var got = ByteBuf(64)
        var fields = List[Int]()
        var r = d.decode(t, p, len(block), got, fields, 1 << 20)
        exact_free(p, len(block))
        if r != HPACK_OK:
            fail(String("our own block refused: ", r))
        check_fields(got, fields)
        if len(fields) != 4 * len(want_n):
            fail(String(len(fields) // 4, " fields back, ", len(want_n), " sent"))
        for i in range(len(want_n)):
            var nn = fields[4 * i + 1]
            var vn = fields[4 * i + 3]
            if nn != len(want_n[i]) or vn != len(want_v[i]):
                fail(String("field ", i, " came back a different length"))
            for j in range(nn):
                if _at(got.ptr(), fields[4 * i] + j) != want_n[i][j]:
                    fail(String("field ", i, "'s name came back different"))
            for j in range(vn):
                if _at(got.ptr(), fields[4 * i + 2] + j) != want_v[i][j]:
                    fail(String("field ", i, "'s value came back different"))
        # An encoder may use less of the table than the decoder holds
        # (RFC 7541 4.2) and needn't say so: the decoder then keeps older
        # entries the encoder has evicted. Once it has said so, they match.
        if d.used < e.used or (e.limit == d.size and d.used != e.used):
            fail(String("tables out of step: decoder ", d.used, " of ", d.size, ", encoder ", e.used, " of ", e.limit))
        _ = held^
    return 1


# ------------------------------------------------------------ QPACK


def qpack_seeds() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    # Field sections from RFC 9204 Appendix B's static-only parts, and ours.
    for h in ["0000d1d7", "0000510b2f696e6465782e68746d6c", "0000c15f1d0161", "00002f0161026263",
              "0000d95f4d8a089d5c0b8170dc780f03", "000037036b65790376616c", "0000ff0f"]:
        s.append(unhex(h))
    return s^


def t_qpack(data: List[UInt8], mut rng: Rng, mut t: QpackTables) raises -> Int:
    var p = exact_new(data)
    var out = ByteBuf(64)
    var fields = List[Int]()
    var r = qpack_decode(t, p, len(data), out, fields, 16384 if rng.chance(70) else rng.below(600))
    exact_free(p, len(data))
    if r != QPACK_OK and r != QPACK_TOO_LARGE and r != QPACK_DECOMPRESSION_FAILED:
        fail(String("qpack_decode returned ", r))
    if r == QPACK_OK or r == QPACK_TOO_LARGE:
        check_fields(out, fields)
    return 1 if r == QPACK_OK else 2


# ------------------------------------------------------------ QUIC


def quic_frame_seeds() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for h in [
        "0000000001",                                   # padding, ping
        "02050001000a",                                 # ACK
        "0364020102030a0b0c",                           # ACK_ECN with a range and counts
        "060005" + "68656c6c6f",                        # CRYPTO
        "0f0410" + "05" + "776f726c64",                 # STREAM with OFF, LEN, FIN
        "0b0403616263",                                 # STREAM, LEN only
        "04030102",                                     # RESET_STREAM
        "050301",                                       # STOP_SENDING
        "0704" + "746f6b6e",                            # NEW_TOKEN
        "1040ff", "11020a", "1203", "1303", "1440ff", "15020a", "1605", "1705",
        "180100" + "08" + "0102030405060708" + "00112233445566778899aabbccddeeff",  # NEW_CONNECTION_ID
        "1901",                                         # RETIRE_CONNECTION_ID
        "1a0102030405060708", "1b0102030405060708",     # PATH_CHALLENGE, PATH_RESPONSE
        "1c0a0003616263", "1d0a00", "1e",               # CONNECTION_CLOSE, HANDSHAKE_DONE
    ]:
        s.append(unhex(h))
    return s^


def quic_tokens() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for h in ["3f", "7fff", "bfffffff", "ffffffffffffffff", "c000000000000000", "00", "40", "80", "02", "03", "06",
              "08", "0f", "18", "1c", "1d", "4002"]:
        s.append(unhex(h))
    return s^


def t_quic_frames(data: List[UInt8], mut rng: Rng) raises -> Int:
    var n = len(data)
    var p = exact_new(data)
    var at = 0
    var frames = 0
    var outcome = 1
    try:
        while at < n:
            var f = Frame.empty()
            var r = read_frame(p, n, at, f)
            if r < 0:
                outcome = 2
                break
            if r <= at or r > n:
                fail(String("next frame at ", r, " after ", at))
            if f.data_len < 0 or f.data < 0 or f.data + f.data_len > n:
                fail(String("frame type ", f.type, " data outside the payload"))
            if f.type == ACK or f.type == ACK_ECN:
                var largest = f.a
                var smallest = f.a - f.first_range
                if smallest < 0 or f.c < 0:
                    fail("ACK's first range below zero")
                var pos = f.data
                for _ in range(f.c):
                    if not next_ack_range(p, n, pos, largest, smallest):
                        break
                    if pos > n or smallest > largest or smallest < 0:
                        fail("ACK range out of order")
            at = r
            frames += 1
    finally:
        exact_free(p, n)
    return outcome


def quic_header_seeds() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for h in [
        # Initial: version 1, DCID 8, SCID 4, token 0, length 0x1e, then payload.
        "c300000001" + "08" + "0102030405060708" + "04" + "0a0b0c0d" + "00" + "401e" + "000000000000000000000000000000" + "000000000000000000000000000000",
        # Initial with a token.
        "c000000001" + "04" + "01020304" + "00" + "03" + "aabbcc" + "05" + "0000000000",
        # Handshake, 0-RTT
        "e000000001" + "04" + "01020304" + "04" + "05060708" + "04" + "00000000",
        "d000000001" + "00" + "00" + "02" + "0000",
        # Retry: token then a 16-byte tag.
        "f000000001" + "04" + "01020304" + "04" + "05060708" + "aabbccdd" + "00000000000000000000000000000000",
        # Version Negotiation
        "8000000000" + "04" + "01020304" + "04" + "05060708" + "00000001" + "ff00001d",
        # Short header
        "40" + "0102030405060708" + "00112233",
    ]:
        s.append(unhex(h))
    return s^


def t_quic_header(data: List[UInt8], mut rng: Rng) raises -> Int:
    var n = len(data)
    var p = exact_new(data)
    var h = Header.empty()
    var short_len = 8 if rng.chance(70) else rng.below(21)
    var r = parse_header(p, n, short_len, h)
    try:
        if r != HEADER_OK and r != HEADER_SHORT and r != HEADER_INVALID:
            fail(String("parse_header returned ", r))
        if r == HEADER_OK:
            if h.dcid < 0 or h.dcid_len < 0 or h.dcid + h.dcid_len > n:
                fail("DCID outside the packet")
            if h.scid < 0 or h.scid_len < 0 or h.scid + h.scid_len > n:
                fail("SCID outside the packet")
            if h.token < 0 or h.token_len < 0 or h.token + h.token_len > n:
                fail("token outside the packet")
            if h.end <= 0 or h.end > n:
                fail(String("packet end ", h.end, " of ", n))
            if h.pn_offset < 0 or h.pn_offset > h.end:
                fail(String("packet number at ", h.pn_offset, ", end ", h.end))
            if h.type != VERSION_NEGOTIATION and (h.dcid_len > 20 or h.scid_len > 20):
                fail("connection ID longer than 20")
    finally:
        exact_free(p, n)
    return 1 if r == HEADER_OK else 2


def quic_params_seeds() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    var tp = TransportParams()
    var out = List[UInt8]()
    write_params(tp, out)
    s.append(out^)
    for h in ["0104800075300304800005dc0408c00000000400000005048010000006048010000007048010000008024064090240640e01070f0401020304",
              "0f00", "0e0104", "2ab2" + "00", "000401020304", "0210" + "00112233445566778899aabbccddeeff"]:
        s.append(unhex(h))
    return s^


def t_quic_params(data: List[UInt8], mut rng: Rng) raises -> Int:
    var p = exact_new(data)
    var tp = TransportParams()
    var r = read_params(p, len(data), rng.chance(50), tp)
    exact_free(p, len(data))
    return 1 if r == 0 else 2


def h3_settings_seeds() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for h in ["0400", "040601400003000700", "0406064004000000", "040921fafa0a0b0c0d0e0f", "0402" + "0201", "0004010203"]:
        s.append(unhex(h))
    return s^


def t_h3_settings(data: List[UInt8], mut rng: Rng) raises -> Int:
    var n = len(data)
    var p = exact_new(data)
    var outcome = 0
    try:
        var ft = 0
        var length = 0
        var k = frame_header(p, n, ft, length)
        if k < 0 or k > n:
            fail(String("frame header took ", k, " of ", n))
        if k > 0 and length >= 0 and length <= n - k:
            var s = H3Settings()
            outcome = 1 if read_settings(p + k, length, s) == 0 else 2
    finally:
        exact_free(p, n)
    return outcome


# ------------------------------------------------------------ TLS


def hello_seeds() raises -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for name in ["clienthello_openssl.hex", "clienthello_bssl.hex", "clienthello_openssl_psk.hex"]:
        s.append(unhex(read_text(String("tests/tls/data/", name)).strip()))
    return s^


def hello_tokens() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for h in ["0000", "ffff", "002b0003020304", "0033", "000a", "000d", "0010", "0000", "0029", "002d", "0039",
              "11ec", "001d", "0017", "1301", "0a0a", "00", "ff", "0303", "0304"]:
        s.append(unhex(h))
    return s^


def t_hello(data: List[UInt8], mut rng: Rng) raises -> Int:
    # Keep the declared length in step with the input now and then, so the
    # parser gets past the header into the extensions.
    var msg = data.copy()
    if len(msg) >= 4 and rng.chance(70):
        var body = len(msg) - 4
        msg[1] = UInt8((body >> 16) & 0xFF)
        msg[2] = UInt8((body >> 8) & 0xFF)
        msg[3] = UInt8(body & 0xFF)
    var n = len(msg)
    var p = exact_new(msg)
    var ch = ClientHello.empty()
    var r = parse_client_hello(p, n, ch)
    try:
        if r == 0:
            for pair in [
                (ch.session_id_off, ch.session_id_len), (ch.alpn_off, ch.alpn_len), (ch.sni_off, ch.sni_len),
                (ch.psk_identities_off, ch.psk_identities_len), (ch.psk_binders_off, ch.psk_binders_len),
                (ch.quic_params_off, ch.quic_params_len),
            ]:
                if pair[0] < 0 or pair[1] < 0 or pair[0] + pair[1] > n:
                    fail(String("a ClientHello field at ", pair[0], " (", pair[1], " bytes) outside ", n))
            if ch.x25519_share_off < 0 or (ch.x25519_share_off > 0 and ch.x25519_share_off + 32 > n):
                fail("X25519 share outside the message")
            if ch.p256_share_off < 0 or (ch.p256_share_off > 0 and ch.p256_share_off + 65 > n):
                fail("P-256 share outside the message")
            if ch.hybrid_share_off < 0 or (ch.hybrid_share_off > 0 and ch.hybrid_share_off + 1216 > n):
                fail("hybrid share outside the message")
            if ch.session_id_len > 32:
                fail("session ID longer than 32")
    finally:
        exact_free(p, n)
    return 1 if r == 0 else 2


# ------------------------------------------------------------ TLS records


def tls_aead(id: Int) -> Int:
    """A suite's AEAD without the TLS 1.3 variants' nonce-order check, so a
    peer here may skip or repeat sequence numbers."""
    if id == TLS_AES_128_GCM_SHA256:
        return aead_aes_128_gcm()
    if id == TLS_AES_256_GCM_SHA384:
        return aead_aes_256_gcm()
    return aead_chacha20_poly1305()


struct Sealer(Movable):
    """A peer's record protection for one traffic secret, without the
    library's limits: any inner plaintext (content, type and padding, or
    none of those), at any sequence number."""

    var ctx: Int
    var iv: List[UInt8]
    var seq: Int
    """The next sequence number this peer uses."""

    def __init__(out self, s: Suite, secret: List[UInt8]):
        var key = List[UInt8](length=32, fill=0)
        self.iv = List[UInt8](length=IV_LEN, fill=0)
        _ = traffic_key_iv(s, Int(secret.unsafe_ptr()), Int(key.unsafe_ptr()), Int(self.iv.unsafe_ptr()))
        self.ctx = aead_new(tls_aead(s.id), Int(key.unsafe_ptr()), s.key_len)
        self.seq = 0
        _ = key^

    def __deinit__(deinit self):
        aead_free(self.ctx)

    def seal(self, inner: List[UInt8], seq: Int) -> List[UInt8]:
        """A whole record: the header (application_data), then `inner`
        sealed at `seq` with the header as additional data."""
        var length = len(inner) + AEAD_TAG_LEN
        var rec = List[UInt8](length=HEADER_LEN + length, fill=0)
        rec[0] = UInt8(CT_APPLICATION_DATA)
        rec[1] = 3
        rec[2] = 3
        rec[3] = UInt8((length >> 8) & 0xFF)
        rec[4] = UInt8(length & 0xFF)
        for i in range(len(inner)):
            rec[HEADER_LEN + i] = inner[i]
        var nonce = self.iv.copy()
        for i in range(8):
            nonce[IV_LEN - 1 - i] = nonce[IV_LEN - 1 - i] ^ UInt8((seq >> (8 * i)) & 0xFF)
        var base = Int(rec.unsafe_ptr())
        _ = aead_seal(self.ctx, base + HEADER_LEN, length, Int(nonce.unsafe_ptr()), IV_LEN, base + HEADER_LEN, len(inner), base, HEADER_LEN)
        _ = nonce^
        return rec^


def random_bytes_of(mut rng: Rng, n: Int, zeros: Bool = False) -> List[UInt8]:
    var out = List[UInt8](capacity=n)
    for _ in range(n):
        out.append(UInt8(0) if zeros and rng.chance(30) else rng.byte())
    return out^


def strip_padding(inner: List[UInt8], mut content_type: Int) -> Int:
    """RFC 8446 5.4: the last non-zero byte is the type, the rest before it
    the content. Its length, or -1 when every byte is zero."""
    var i = len(inner) - 1
    while i >= 0 and inner[i] == 0:
        i -= 1
    if i >= 0:
        content_type = Int(inner[i])
    return i


def t_tls_record(mut rng: Rng) raises -> Int:
    """Records sealed by a peer (any content, type, padding and sequence
    number; damaged now and then) opened by `RecordKeys.open`, each in an
    allocation of exactly its size; and the library's own `seal` opened by
    its twin. The result is what RFC 8446 5.2 and 5.4 give, the content
    comes back, and the sequence number moves only when a record
    authenticates."""
    var ids = List[Int]()
    ids.append(TLS_AES_128_GCM_SHA256)
    ids.append(TLS_AES_256_GCM_SHA384)
    ids.append(TLS_CHACHA20_POLY1305_SHA256)
    var s = suite(ids[rng.below(3)])
    var secret = random_bytes_of(rng, MAX_HASH)
    var peer = Sealer(s, secret)
    var keys = RecordKeys()
    if not keys.set(s, Int(secret.unsafe_ptr())):
        fail("RecordKeys.set failed")
    var outcome = 1
    for _ in range(1 + rng.below(4)):
        var inner: List[UInt8]
        var record: List[UInt8]
        var expect = 0
        var expect_type = 0
        if rng.chance(30):
            # The library's seal: the content, then its type.
            var n = rng.below(64) if rng.chance(60) else (rng.below(MAX_PLAINTEXT + 1) if rng.chance(70) else MAX_PLAINTEXT - rng.below(3))
            var content = random_bytes_of(rng, n, True)
            var ct = 1 + rng.below(255)
            var buf = ByteBuf(64)
            # Fresh keys for each: the TLS 1.3 AEAD takes its nonce mask
            # from the first nonce it seals, and refuses one out of order.
            var ours = RecordKeys()
            _ = ours.set(s, Int(secret.unsafe_ptr()))
            ours.seq = keys.seq
            if not ours.seal(buf, ct, Int(content.unsafe_ptr()), n):
                fail(String("seal refused ", n, " bytes"))
            record = List[UInt8](capacity=buf.readable())
            for i in range(buf.readable()):
                record.append(_at(buf.read_ptr(), i))
            inner = content^
            inner.append(UInt8(ct))
            expect = n
            expect_type = ct
        else:
            var shape = rng.below(100)
            if shape < 5:
                inner = List[UInt8](length=rng.below(24), fill=0)  # no type at all
            else:
                var n = rng.below(80) if rng.chance(80) else rng.below(MAX_PLAINTEXT + 1)
                inner = random_bytes_of(rng, n, True)
                inner.append(UInt8(rng.below(256)) if rng.chance(10) else UInt8(1 + rng.below(255)))
                var pad = 0
                var roll = rng.below(100)
                if roll < 30:
                    pad = 1 + rng.below(40)
                elif roll < 36:
                    pad = max(0, MAX_PLAINTEXT + 1 - len(inner) - rng.below(3))  # to the limit, or just under
                elif roll < 40:
                    pad = MAX_PLAINTEXT + 2 - len(inner) + rng.below(4)  # past it
                for _ in range(pad):
                    inner.append(0)
            var seq = Int(keys.seq)
            var roll = rng.below(100)
            if roll < 4:
                seq += 1 + rng.below(3)
            elif roll < 8 and seq > 0:
                seq -= 1
            record = peer.seal(inner, seq)
            if seq != Int(keys.seq) or len(inner) == 0:
                expect = -1
            elif len(inner) > MAX_PLAINTEXT + 1:
                expect = -2
            else:
                expect = strip_padding(inner, expect_type)
                if expect < 0:
                    expect = -3
        if rng.chance(12):
            # Damage: a flipped bit anywhere but the length (the header is
            # additional data), or the length cut short.
            if rng.chance(70):
                var at = rng.below(len(record) - 2)
                at = at if at < 3 else at + 2
                record[at] = record[at] ^ UInt8(1 << rng.below(8))
            else:
                var length = rng.below(len(record) - HEADER_LEN)
                record = run_of(record, 0, HEADER_LEN + length)
                record[3] = UInt8(length >> 8)
                record[4] = UInt8(length & 0xFF)
            expect = -1
        var length = (Int(record[3]) << 8) | Int(record[4])
        var p = exact_new(record)
        var before = Int(keys.seq)
        var ct = -1
        var r = keys.open(p, length, ct)
        try:
            if r != expect:
                fail(String("open returned ", r, ", expected ", expect, " (inner ", len(inner), " bytes, record ", len(record), ")"))
            if Int(keys.seq) != before + (0 if expect == -1 else 1):
                fail(String("sequence number ", before, " -> ", keys.seq, " for result ", r))
            if r >= 0:
                if ct != expect_type:
                    fail(String("content type ", ct, ", expected ", expect_type))
                for i in range(r):
                    if _at(p, HEADER_LEN + i) != inner[i]:
                        fail(String("content byte ", i, " came back different"))
            else:
                outcome = 2
        finally:
            exact_free(p, len(record))
    _ = secret^  # read through its address above (R3)
    return outcome


# ------------------------------------------------------------ TLS sessions

comptime ClientPtr = Pointer[TlsClient, MutUntrackedOrigin]


@fieldwise_init
struct Rec(Copyable, Movable):
    """One record of a client flight, as the model reads it."""

    var outer: Int
    var plain: Bool
    var body: List[UInt8]
    """Unprotected: the content. Protected: the inner plaintext as sealed
    (content, type, padding)."""
    var gen: Int
    """Protected: the keys sealed with (0 the handshake's, 1 the first
    application keys, 2 after one KeyUpdate...)."""
    var seq: Int
    var corrupt: Bool
    var wire: List[UInt8]


def plain_rec(outer: Int, var body: List[UInt8]) -> Rec:
    var wire = List[UInt8](capacity=HEADER_LEN + len(body))
    wire.append(UInt8(outer & 0xFF))
    wire.append(3)
    wire.append(3)
    wire.append(UInt8((len(body) >> 8) & 0xFF))
    wire.append(UInt8(len(body) & 0xFF))
    for b in body:
        wire.append(b)
    return Rec(outer, True, body^, -1, 0, False, wire^)


def bytes_list(h: StringSpan) -> List[UInt8]:
    return unhex(h)


def hs_message(kind: Int, body: List[UInt8]) -> List[UInt8]:
    var m = List[UInt8](capacity=4 + len(body))
    m.append(UInt8(kind))
    m.append(UInt8((len(body) >> 16) & 0xFF))
    m.append(UInt8((len(body) >> 8) & 0xFF))
    m.append(UInt8(len(body) & 0xFF))
    for b in body:
        m.append(b)
    return m^


struct TlsModel(Movable):
    """What the server must do with a client's records (RFC 8446 5 and 4.6,
    and the server's documented choices: dummy ChangeCipherSpecs dropped
    until the client's Finished, even inside a fragmented message; at most
    32 records in a row that make no progress; 0-RTT records skipped, up to
    16 KiB, after a ClientHello that offered early data)."""

    var st: Int
    """The session's state constants (_WAIT_HELLO...)."""
    var alert: Int
    """The alert the server must send, or -1."""
    var idle: Int
    var hs: List[UInt8]
    var gen: Int
    """The keys the server reads with: -1 none yet, else as `Rec.gen`."""
    var seq: Int
    var early_skip: Int
    var app: List[UInt8]
    var hello: List[UInt8]
    var early: Bool
    var finished: List[UInt8]
    var known: Bool
    """False once an input's outcome can't be predicted (damaged bytes)."""
    var waiting: Bool
    var trace: String

    def __init__(out self, var hello: List[UInt8], early: Bool):
        self.st = _WAIT_HELLO
        self.alert = -1
        self.idle = 0
        self.hs = List[UInt8]()
        self.gen = -1
        self.seq = 0
        self.early_skip = 0
        self.app = List[UInt8]()
        self.hello = hello^
        self.early = early
        self.finished = List[UInt8]()
        self.known = True
        self.waiting = False
        self.trace = String()

    def refuse(mut self, alert: Int):
        self.alert = alert
        self.st = _FAILED

    def idle_one(mut self) -> Bool:
        self.idle += 1
        return self.idle <= 32

    def run(mut self, recs: List[Rec]):
        for i in range(len(recs)):
            if not self.known or self.waiting or self.st == _FAILED or self.st == _PEER_CLOSED:
                return
            self.step(recs[i])
            self.trace += String(" ", i, ":", self.st, "/", self.alert)

    def step(mut self, rec: Rec):
        var outer = rec.outer
        var length = len(rec.wire) - HEADER_LEN
        if outer < CT_CHANGE_CIPHER_SPEC or outer > CT_APPLICATION_DATA:
            return self.refuse(ALERT_UNEXPECTED_MESSAGE)
        if length > MAX_CIPHERTEXT or (outer != CT_APPLICATION_DATA and length > MAX_PLAINTEXT):
            return self.refuse(ALERT_RECORD_OVERFLOW)
        if outer == CT_CHANGE_CIPHER_SPEC:
            if self.st != _WAIT_FINISHED or length != 1 or rec.body[0] != 1 or not self.idle_one():
                return self.refuse(ALERT_UNEXPECTED_MESSAGE)
            return
        var ctype: Int
        var content: List[UInt8]
        if outer == CT_ALERT and (self.gen < 0 or self.st == _WAIT_FINISHED):
            ctype = CT_ALERT
            content = rec.body.copy()
        elif self.gen >= 0:
            if outer != CT_APPLICATION_DATA:
                return self.refuse(ALERT_UNEXPECTED_MESSAGE)
            var authentic = not rec.plain and rec.gen == self.gen and rec.seq == self.seq and not rec.corrupt and len(rec.body) > 0
            if not authentic:
                if self.early_skip > 0:
                    if length > self.early_skip:
                        return self.refuse(ALERT_UNEXPECTED_MESSAGE)
                    self.early_skip -= length
                    return
                return self.refuse(ALERT_BAD_RECORD_MAC)
            self.seq += 1
            self.early_skip = 0
            if len(rec.body) > MAX_PLAINTEXT + 1:
                return self.refuse(ALERT_RECORD_OVERFLOW)
            ctype = 0
            var n = strip_padding(rec.body, ctype)
            if n < 0:
                return self.refuse(ALERT_UNEXPECTED_MESSAGE)
            content = run_of(rec.body, 0, n)
        elif outer != CT_HANDSHAKE or length == 0:
            return self.refuse(ALERT_UNEXPECTED_MESSAGE)
        else:
            ctype = CT_HANDSHAKE
            content = rec.body.copy()
        if len(self.hs) > 0 and ctype != CT_HANDSHAKE:
            return self.refuse(ALERT_UNEXPECTED_MESSAGE)
        if ctype == CT_HANDSHAKE:
            if len(content) == 0:
                return self.refuse(ALERT_UNEXPECTED_MESSAGE)
            for b in content:
                self.hs.append(b)
            while len(self.hs) >= 4:
                var mlen = 4 + (Int(self.hs[1]) << 16 | Int(self.hs[2]) << 8 | Int(self.hs[3]))
                if mlen > MAX_CLIENT_HELLO:
                    return self.refuse(ALERT_DECODE_ERROR)
                if len(self.hs) < mlen:
                    break
                var before = self.st
                var kind = Int(self.hs[0])
                if kind == HS_KEY_UPDATE and not self.idle_one():
                    return self.refuse(ALERT_UNEXPECTED_MESSAGE)
                var msg = run_of(self.hs, 0, mlen)
                if self.st == _WAIT_HELLO and kind == HS_CLIENT_HELLO:
                    if msg != self.hello:
                        self.known = False
                        return
                    self.st = _WAIT_FINISHED
                    self.gen = 0
                    self.seq = 0
                    self.early_skip = 16384 if self.early else 0
                elif self.st == _WAIT_FINISHED and kind == HS_FINISHED:
                    if mlen != len(self.finished):
                        return self.refuse(ALERT_DECODE_ERROR)
                    if msg != self.finished:
                        return self.refuse(ALERT_DECRYPT_ERROR)
                    self.st = _OPEN
                    self.gen = 1
                    self.seq = 0
                elif self.st == _OPEN and kind == HS_KEY_UPDATE:
                    if mlen != 5:
                        return self.refuse(ALERT_DECODE_ERROR)
                    if msg[4] > 1:
                        return self.refuse(ALERT_ILLEGAL_PARAMETER)
                    self.gen += 1
                    self.seq = 0
                else:
                    return self.refuse(ALERT_UNEXPECTED_MESSAGE)
                self.hs = run_of(self.hs, mlen, len(self.hs) - mlen)
                if self.st != before:
                    self.idle = 0
                if (self.st != before or kind == HS_KEY_UPDATE) and len(self.hs) > 0:
                    return self.refuse(ALERT_UNEXPECTED_MESSAGE)
        elif ctype == CT_APPLICATION_DATA:
            if self.st != _OPEN:
                return self.refuse(ALERT_UNEXPECTED_MESSAGE)
            if len(content) == 0:
                if not self.idle_one():
                    return self.refuse(ALERT_UNEXPECTED_MESSAGE)
            else:
                self.idle = 0
                for b in content:
                    self.app.append(b)
        elif ctype == CT_ALERT:
            if len(content) == 0:
                return self.refuse(ALERT_UNEXPECTED_MESSAGE)
            if len(content) != 2:
                return self.refuse(ALERT_DECODE_ERROR)
            if content[1] == ALERT_CLOSE_NOTIFY and self.st == _OPEN:
                self.st = _PEER_CLOSED
            else:
                self.st = _FAILED  # the peer's alert: nothing to answer
        else:
            return self.refuse(ALERT_UNEXPECTED_MESSAGE)


struct TlsRun(Movable):
    """One in-process connection: our TLS client (for its ClientHello, its
    keys, and as the judge of what the server sends), the server session,
    and a peer's sealers for each of the client's traffic secrets."""

    var client: Int
    var server: Int
    var s: Suite
    var secrets: List[List[UInt8]]
    var sealers: List[Sealer]
    var finished: List[UInt8]
    var alert: Int
    """The alert the server sent, or -1."""
    var app: List[UInt8]
    """What the server delivered."""
    var all_app: List[UInt8]
    """Every byte of application data the flights carried, in order."""
    var out: List[UInt8]
    """The server's output not yet given to the client."""
    var last_out: List[UInt8]
    """The last record the server wrote."""
    var dest: List[UInt8]
    var filled: Int
    var log: String

    def __init__(out self, client: Int, server: Int):
        self.client = client
        self.server = server
        self.s = Suite(0, 0, 0, 0, 0)
        self.secrets = List[List[UInt8]]()
        self.sealers = List[Sealer]()
        self.finished = List[UInt8]()
        self.alert = -1
        self.app = List[UInt8]()
        self.all_app = List[UInt8]()
        self.out = List[UInt8]()
        self.last_out = List[UInt8]()
        self.dest = List[UInt8]()
        self.filled = 0
        self.log = String()

    def __deinit__(deinit self):
        tls_client_free(self.client)
        quic_free(self.server)

    def add_secret(mut self, var secret: List[UInt8]):
        self.sealers.append(Sealer(self.s, secret))
        self.secrets.append(secret^)

    def ensure(mut self, gen: Int):
        """Sealers up to `gen`, each KeyUpdate's secret from the last."""
        while len(self.sealers) <= gen:
            var next = List[UInt8](length=MAX_HASH, fill=0)
            _ = next_traffic_secret(self.s, Int(self.secrets[len(self.secrets) - 1].unsafe_ptr()), Int(next.unsafe_ptr()))
            self.add_secret(next^)

    def feed(mut self, data: List[UInt8], points: List[Int]):
        """Hand `data` to the server in pieces, as `TlsTransport.recv` does:
        each complete record processed, its application data taken, a
        refusal answered with its alert; what the server writes is taken
        after each piece."""
        var t = _tls(self.server)
        var at = 0
        for cut in points:
            if self.alert >= 0 or t[].state == _FAILED or t[].state == _PEER_CLOSED:
                break
            # The unread bytes and the new ones, in an allocation of exactly
            # their size: a read past them is a heap-buffer-overflow.
            var keep = t[].rx.readable()
            var rx = ByteBuf(max(keep + cut - at, 1))
            rx.append(t[].rx.read_ptr(), keep)
            rx.append(Int(data.unsafe_ptr()) + at, cut - at)
            t[].rx = rx^
            at = cut
            while t[].state != _FAILED and t[].state != _PEER_CLOSED:
                var step = _process_record(t)
                for i in range(t[].plain_left):
                    self.app.append(_at(t[].rx.read_ptr(), i))
                t[].consume_plain(t[].plain_left)
                if step < 0:
                    _fail(t, -step)
                    self.alert = -step
                    break
                if step == 0:
                    break
            self.take_output()

    def take_output(mut self):
        var t = _tls(self.server)
        if t[].tx.readable() == 0:
            return
        var at = 0
        var p = t[].tx.read_ptr()
        var n = t[].tx.readable()
        while at + HEADER_LEN <= n:
            var end = at + HEADER_LEN + (Int(_at(p, at + 3)) << 8 | Int(_at(p, at + 4)))
            if end > n:
                break
            if end == n:
                self.last_out = List[UInt8](capacity=end - at)
                for i in range(at, end):
                    self.last_out.append(_at(p, i))
            at = end
        for i in range(n):
            self.out.append(_at(p, i))
        t[].tx.clear()

    def to_client(mut self, n: Int) -> Int:
        """The first `n` bytes of the server's output to the client: its
        failure code, or 0."""
        var code = 0
        var at = 0
        while at < n and code == 0:
            var room = tls_room(self.client)
            var k = min(n - at, tls_room_len(self.client))
            for i in range(k):
                _put(room, i, self.out[at + i])
            code = tls_received(self.client, k, self.dest, self.filled)
            at += k
        self.out = run_of(self.out, n, len(self.out) - n)
        return code


def hello_with(hello: List[UInt8], ext: List[UInt8]) -> List[UInt8]:
    """A ClientHello (as TlsClient writes it: a 32-byte session ID, two
    suites) with one more extension at the end."""
    var m = hello.copy()
    for b in ext:
        m.append(b)
    var body = len(m) - 4
    m[1] = UInt8((body >> 16) & 0xFF)
    m[2] = UInt8((body >> 8) & 0xFF)
    m[3] = UInt8(body & 0xFF)
    var EXTS = 4 + 2 + 32 + 1 + 32 + 2 + 4 + 2
    var exts = (Int(m[EXTS]) << 8 | Int(m[EXTS + 1])) + len(ext)
    m[EXTS] = UInt8(exts >> 8)
    m[EXTS + 1] = UInt8(exts & 0xFF)
    return m^


def junk_record(mut rng: Rng) -> Rec:
    """A record out of place or malformed, unprotected."""
    var k = rng.below(12)
    if k == 0:
        return plain_rec(CT_CHANGE_CIPHER_SPEC, bytes_list("01"))
    if k == 1:
        return plain_rec(CT_CHANGE_CIPHER_SPEC, bytes_list("02" if rng.chance(50) else "0101"))
    if k == 2:
        return plain_rec(CT_ALERT, bytes_list("0100" if rng.chance(50) else "0228"))
    if k == 3:
        return plain_rec(CT_ALERT, random_bytes_of(rng, rng.below(2) * 3))
    if k == 4:
        return plain_rec(CT_APPLICATION_DATA, random_bytes_of(rng, rng.below(40)))
    if k == 5:
        return plain_rec(CT_HANDSHAKE, List[UInt8]())
    if k == 6:
        return plain_rec(CT_HANDSHAKE, hs_message(HS_FINISHED, random_bytes_of(rng, 32)))
    if k == 7:
        return plain_rec(CT_HANDSHAKE, bytes_list("01020001"))  # past MAX_CLIENT_HELLO
    if k == 8:
        var t = [0, 19, 24, 0x80, 0x16 ^ 0x80, 255][rng.below(6)]
        return plain_rec(t, random_bytes_of(rng, rng.below(20)))
    if k == 9:
        return plain_rec(CT_HANDSHAKE, random_bytes_of(rng, MAX_PLAINTEXT + 1))  # record_overflow
    if k == 10:
        return plain_rec(CT_HANDSHAKE, hs_message(HS_KEY_UPDATE, bytes_list("00")))
    return plain_rec(CT_HANDSHAKE, hs_message(rng.below(256), random_bytes_of(rng, rng.below(30))))


def pieces_of(mut rng: Rng, msg: List[UInt8]) -> List[List[UInt8]]:
    """A message whole, or split at random points."""
    var out = List[List[UInt8]]()
    if len(msg) < 2 or rng.chance(65):
        out.append(msg.copy())
        return out^
    var at = 0
    var k = 2 + rng.below(4)
    while at < len(msg):
        var n = len(msg) - at if k == 1 else 1 + rng.below(max(1, (len(msg) - at) // k * 2))
        n = min(n, len(msg) - at)
        out.append(run_of(msg, at, n))
        at += n
        k = max(1, k - 1)
    return out^


def first_flight(mut rng: Rng, hello: List[UInt8], mut recs: List[Rec]):
    """The ClientHello, whole or in fragments, maybe with records out of
    place before, between or after them, or bytes after it in its record."""
    if rng.chance(4):
        recs.append(junk_record(rng))
    var parts = pieces_of(rng, hello)
    for i in range(len(parts)):
        var body = parts[i].copy()
        if i == len(parts) - 1 and rng.chance(3):
            for b in random_bytes_of(rng, 1 + rng.below(6)):
                body.append(b)  # more handshake bytes after it
        recs.append(plain_rec(CT_HANDSHAKE, body^))
        if i < len(parts) - 1 and rng.chance(3):
            recs.append(junk_record(rng))
    if rng.chance(30):
        for _ in range(1 + rng.below(3)):
            recs.append(plain_rec(CT_CHANGE_CIPHER_SPEC, bytes_list("01")) if rng.chance(80) else junk_record(rng))


def inner_of(mut rng: Rng, content: List[UInt8], ctype: Int) -> List[UInt8]:
    """Content, its type and padding: mostly none, some, to the limit, or
    past it; now and then all zeros or another type."""
    var roll = rng.below(200)
    if roll == 0:
        return List[UInt8](length=rng.below(20), fill=0)
    var inner = content.copy()
    inner.append(UInt8(ctype) if roll > 2 else UInt8([0, 20, 24, 255][rng.below(4)]))
    roll = rng.below(100)
    var pad = 0
    if roll < 25:
        pad = 1 + rng.below(32)
    elif roll < 27:
        pad = max(0, MAX_PLAINTEXT + 1 - len(inner) - rng.below(2))
    elif roll < 28:
        pad = MAX_PLAINTEXT + 2 - len(inner) + rng.below(3)
    for _ in range(pad):
        inner.append(0)
    return inner^


def sealed(mut run: TlsRun, mut rng: Rng, cur: Int, var inner: List[UInt8]) -> Rec:
    """A protected record under our current keys; now and then under the
    wrong ones, at the wrong sequence number, or damaged."""
    var gen = cur
    var roll = rng.below(400)
    if roll == 0 and gen > 0:
        gen -= 1
    elif roll == 1:
        gen += 1
    run.ensure(gen)
    var seq = run.sealers[gen].seq
    if roll == 2:
        seq += 1
    elif roll == 3 and seq > 0:
        seq -= 1
    var honest = gen == cur and seq == run.sealers[gen].seq
    var wire = run.sealers[gen].seal(inner, seq)
    run.sealers[gen].seq = seq + 1
    var corrupt = roll >= 4 and roll < 7
    # What it carries as application data, by its real type (RFC 8446 5.4:
    # the last non-zero byte, whatever the type we meant); only from a
    # record the server can open (one under the wrong keys or damaged is
    # refused, or skipped while 0-RTT records are).
    var ct = 0
    var n = strip_padding(inner, ct)
    if honest and not corrupt and ct == CT_APPLICATION_DATA and len(inner) <= MAX_PLAINTEXT + 1:
        for i in range(n):
            run.all_app.append(inner[i])
    if corrupt:
        var at = rng.below(len(wire) - 2)
        at = at if at < 3 else at + 2
        if at == 0:
            at = 1  # the type stays application_data
        wire[at] = wire[at] ^ UInt8(1 << rng.below(8))
    return Rec(CT_APPLICATION_DATA, False, inner^, gen, seq, corrupt, wire^)


def handshake_records(mut run: TlsRun, mut rng: Rng, msg: List[UInt8], cur: Int, mut recs: List[Rec]):
    var parts = pieces_of(rng, msg)
    for i in range(len(parts)):
        var body = parts[i].copy()
        if i == len(parts) - 1 and rng.chance(3):
            for b in hs_message(HS_KEY_UPDATE, bytes_list("00")):
                body.append(b)  # another message in the same record
        if i > 0 and rng.chance(3):
            recs.append(plain_rec(CT_CHANGE_CIPHER_SPEC, bytes_list("01")))
        recs.append(sealed(run, rng, cur, inner_of(rng, body, CT_HANDSHAKE)))


def second_flight(mut run: TlsRun, mut rng: Rng, mut recs: List[Rec]):
    """Dummy ChangeCipherSpecs, our Finished (damaged now and then), then
    what follows the handshake: application data, empty records,
    KeyUpdates, alerts, handshake messages a server never takes, and
    records out of place."""
    var cur = 0
    var ccs = rng.below(3) if rng.chance(95) else 30 + rng.below(5)
    for _ in range(ccs):
        recs.append(plain_rec(CT_CHANGE_CIPHER_SPEC, bytes_list("01")))
    if rng.chance(4):
        var k = rng.below(3)
        if k == 0:
            recs.append(junk_record(rng))
        elif k == 1:
            recs.append(sealed(run, rng, cur, inner_of(rng, random_bytes_of(rng, rng.below(30)), CT_APPLICATION_DATA)))
        else:
            recs.append(sealed(run, rng, cur, inner_of(rng, bytes_list("0228"), CT_ALERT)))
    var fin = run.finished.copy()
    var damage = rng.below(100)
    if damage < 4:
        var at = 4 + rng.below(len(fin) - 4)
        fin[at] = fin[at] ^ UInt8(1 << rng.below(8))
    elif damage < 6:
        fin = hs_message(HS_FINISHED, random_bytes_of(rng, len(fin) - 4 + [-1, 1, 16][rng.below(3)]))
    elif damage < 7:
        fin[0] = UInt8([HS_KEY_UPDATE, HS_CLIENT_HELLO, 4, 0][rng.below(4)])
    handshake_records(run, rng, fin, cur, recs)
    cur = 1
    var empties_long = rng.chance(3)
    for _ in range(rng.below(8)):
        var item = rng.below(100)
        if item < 45 or item >= 94:
            var data = random_bytes_of(rng, rng.below(200) if item < 94 else rng.below(MAX_PLAINTEXT + 1))
            recs.append(sealed(run, rng, cur, inner_of(rng, data, CT_APPLICATION_DATA)))
        elif item < 55:
            for _ in range(1 + rng.below(3) if not empties_long else 30 + rng.below(5)):
                recs.append(sealed(run, rng, cur, inner_of(rng, List[UInt8](), CT_APPLICATION_DATA)))
        elif item < 75:
            var request = rng.below(2) if rng.chance(95) else 2 + rng.below(254)
            var ku = hs_message(HS_KEY_UPDATE, List[UInt8](length=1, fill=UInt8(request)))
            if rng.chance(3):
                ku = hs_message(HS_KEY_UPDATE, random_bytes_of(rng, [0, 2, 3][rng.below(3)]))
            var reps = 1 if rng.chance(97) else 30 + rng.below(5)
            for _ in range(reps):
                handshake_records(run, rng, ku, cur, recs)
                cur += 1
        elif item < 82:
            var a = bytes_list("0100")
            if rng.chance(40):
                a[0] = UInt8(1 + rng.below(2))
                a[1] = UInt8([10, 40, 90, 0][rng.below(4)])
            if rng.chance(5):
                a = random_bytes_of(rng, [0, 1, 3][rng.below(3)])
            recs.append(sealed(run, rng, cur, inner_of(rng, a, CT_ALERT)))
        elif item < 85:
            recs.append(plain_rec(CT_CHANGE_CIPHER_SPEC, bytes_list("01")))
        elif item < 89:
            var kind = [HS_CLIENT_HELLO, 4, HS_FINISHED, 5, 11, 15, 13, 254][rng.below(8)]
            handshake_records(run, rng, hs_message(kind, random_bytes_of(rng, rng.below(40))), cur, recs)
        elif item < 91:
            recs.append(plain_rec(CT_ALERT, bytes_list("0100")))
        else:
            recs.append(junk_record(rng))


def flatten(recs: List[Rec]) -> List[UInt8]:
    var out = List[UInt8]()
    for r in recs:
        for b in r.wire:
            out.append(b)
    return out^


def describe(recs: List[Rec]) -> String:
    var s = String()
    for i in range(len(recs)):
        ref r = recs[i]
        if r.plain:
            s += String(" ", i, ":plain(", r.outer, ",", len(r.body), ")")
        else:
            var ct = 0
            var n = strip_padding(r.body, ct)
            s += String(" ", i, ":sealed(g", r.gen, ",s", r.seq, ",t", ct, ",", n, "/", len(r.body), "", ",bad" if r.corrupt else "", ")")
    return s^


def client_alert(why: String) -> Int:
    """The alert number at the end of a TlsClient failure's message, or -1."""
    var at = why.find("alert ").or_else(-1)
    if at < 0:
        return -1
    var n = 0
    var b = why.as_bytes()
    var i = at + 6
    var digits = 0
    while i < len(b) and b[i] >= 0x30 and b[i] <= 0x39:
        n = n * 10 + Int(b[i] - 0x30)
        i += 1
        digits += 1
    return n if digits > 0 else -1


def check_against_model(run: TlsRun, model: TlsModel, what: String) raises:
    var st = _tls(run.server)[].state
    if st != model.st or run.alert != model.alert:
        fail(String(what, ": server state ", st, " alert ", run.alert, "; expected state ", model.st, " alert ", model.alert,
                    "\nrecords:", run.log, "\nmodel:", model.trace))
    if run.app != model.app:
        fail(String(what, ": the server delivered ", len(run.app), " bytes of application data, expected ", len(model.app),
                    "\nrecords:", run.log))


def check_always(run: TlsRun, what: String) raises:
    """Whatever the input: application data only from our sealed records,
    in order; a refusal is one alert, the last record written, in the
    clear only before the server has keys."""
    if len(run.app) > len(run.all_app):
        fail(String(what, ": more application data delivered than sent"))
    for i in range(len(run.app)):
        if run.app[i] != run.all_app[i]:
            fail(String(what, ": delivered application data differs at byte ", i))
    var t = _tls(run.server)
    if run.alert >= 0:
        if t[].state != _FAILED:
            fail(String(what, ": alert ", run.alert, " sent, yet the session goes on"))
        if t[].write.active():
            if len(run.last_out) != HEADER_LEN + 2 + 1 + AEAD_TAG_LEN or Int(run.last_out[0]) != CT_APPLICATION_DATA:
                fail(String(what, ": the protected alert isn't the last record written"))
        else:
            var want = List[UInt8]()
            for b in [CT_ALERT, 3, 3, 0, 2, 2, run.alert]:
                want.append(UInt8(b))
            if run.last_out != want:
                fail(String(what, ": the plaintext alert isn't the last record written: ", tohex(run.last_out)))


def t_tls_session(mut m: Mutator, cfg: Int, store: Int) raises -> Int:
    """A server session (TlsConn, as TlsTransport.recv drives it) fed by our
    TLS client's handshake, its records rebuilt, reordered, fragmented,
    padded and damaged: the first flight (the ClientHello, sometimes with
    early_data or padding added), then the second (the Finished) and what
    follows it. A model of RFC 8446's record and handshake rules says what
    the server must do with each record; the client must read whatever
    the server writes; after it the connection must still carry data both
    ways."""
    var c = tls_client_new(store, "example.test", List[UInt8]())
    var run = TlsRun(c, TlsTransport.open(0, 0, cfg))
    if tls_code(c) != 0:
        fail(String("client: ", tls_why(c)))
    var cp = ClientPtr(unsafe_from_address=c)
    var record = List[UInt8]()
    for i in range(tls_out_len(c)):
        record.append(_at(tls_out(c), i))
    tls_sent(c)
    var hello = run_of(record, HEADER_LEN, len(record) - HEADER_LEN)
    # Extensions the server must take, the client's transcript redone.
    var early = m.rng.chance(25)
    if early:
        hello = hello_with(hello, bytes_list("002a0000"))
    if m.rng.chance(10):
        var n = m.rng.below(300)
        var ext = List[UInt8]()
        for b in [0, 21, n >> 8, n & 255]:
            ext.append(UInt8(b))
        for _ in range(n):
            ext.append(0)
        hello = hello_with(hello, ext)
    if m.rng.chance(10):
        hello = hello_with(hello, bytes_list("002d00020100" if m.rng.chance(50) else "002d00020101"))
    _ = cp[].transcript.start(sha256())
    _ = cp[].transcript.update(Int(hello.unsafe_ptr()), len(hello))
    var model = TlsModel(hello.copy(), early)
    var sent = hello.copy()
    if m.rng.chance(6):
        var corpus = List[List[UInt8]]()
        corpus.append(hello.copy())
        sent = m.mutate(hello, corpus)
        model.known = False
    var recs = List[Rec]()
    first_flight(m.rng, sent, recs)
    var stream = flatten(recs)
    if m.rng.chance(6):
        var corpus = List[List[UInt8]]()
        corpus.append(stream.copy())
        stream = m.mutate(stream, corpus)
        model.known = False
    model.run(recs)
    run.log = describe(recs)
    run.feed(stream, cuts(m.rng, len(stream)))
    check_always(run, "first flight")
    if model.known:
        check_against_model(run, model, "first flight")
    # The client reads the answer: the ServerHello alone first, for its
    # handshake secret.
    var hs_secret = List[UInt8]()
    if len(run.out) >= HEADER_LEN:
        var first = min(len(run.out), HEADER_LEN + (Int(run.out[3]) << 8 | Int(run.out[4])))
        var code = run.to_client(first)
        if code == 0 and cp[].state == CLIENT_WAIT_EXTENSIONS:
            run.s = cp[].s
            hs_secret = List[UInt8](length=MAX_HASH, fill=0)
            for i in range(MAX_HASH):
                hs_secret[i] = cp[].client_secret[i]
    var code = run.to_client(len(run.out))
    var why = tls_why(c)
    if model.known:
        if model.st == _WAIT_FINISHED and (code != 0 or not tls_open(c)):
            fail(String("first flight: the server took the ClientHello but the client failed: ", why, "\nrecords:", run.log))
        if model.alert >= 0 and client_alert(why) != model.alert:
            fail(String("first flight: the server sent alert ", model.alert, " but the client saw: ", why, "\nrecords:", run.log))
        if model.alert < 0 and model.st == _FAILED and code != 0:
            fail(String("first flight: the client failed on what the server sent: ", why))
    if not model.known or model.st != _WAIT_FINISHED or len(hs_secret) == 0:
        return 1 if model.st == _WAIT_FINISHED else 2
    # The second flight, from our own keys.
    run.add_secret(hs_secret^)
    var app_secret = List[UInt8](length=MAX_HASH, fill=0)
    for i in range(MAX_HASH):
        app_secret[i] = cp[].client_secret[i]
    run.add_secret(app_secret^)
    var mac = List[UInt8](length=run.s.hash_len, fill=0)
    for i in range(run.s.hash_len):
        mac[i] = cp[].mac[i]
    run.finished = hs_message(HS_FINISHED, mac)
    model.finished = run.finished.copy()
    tls_sent(c)  # its own Finished: ours replaces it
    recs.clear()
    second_flight(run, m.rng, recs)
    stream = flatten(recs)
    var damaged = m.rng.chance(6)
    if damaged:
        var corpus = List[List[UInt8]]()
        corpus.append(stream.copy())
        stream = m.mutate(stream, corpus)
        model.known = False
    model.trace = String()
    model.run(recs)
    run.log = describe(recs)
    run.feed(stream, cuts(m.rng, len(stream)))
    check_always(run, "second flight")
    if model.known:
        check_against_model(run, model, "second flight")
    code = run.to_client(len(run.out))
    why = tls_why(c)
    if run.alert >= 0 and client_alert(why) != run.alert:
        fail(String("second flight: the server sent alert ", run.alert, " but the client saw: ", why, "\nrecords:", run.log))
    if run.alert < 0 and code != 0:
        fail(String("second flight: the client failed on what the server sent: ", why, "\nrecords:", run.log))
    var st = _tls(run.server)[].state
    if st != _OPEN and st != _PEER_CLOSED:
        return 2
    # Still a connection: the server's records reach the client...
    var t = _tls(run.server)
    var ping = random_bytes_of(m.rng, 1 + m.rng.below(100))
    if not t[].write.seal(t[].tx, CT_APPLICATION_DATA, Int(ping.unsafe_ptr()), len(ping)):
        fail("the server can't seal")
    run.take_output()
    var start = run.filled
    code = run.to_client(len(run.out))
    if code != 0 or run.filled - start != len(ping):
        fail(String("after the flights the client can't read the server: ", tls_why(c), "\nrecords:", run.log))
    for i in range(len(ping)):
        if run.dest[start + i] != ping[i]:
            fail("the server's data reached the client changed")
    # ...and ours reach the server, under the keys the model says it holds.
    if st == _OPEN and not damaged and _tls(run.server)[].rx.readable() == 0 and len(model.hs) == 0:
        var data = random_bytes_of(m.rng, 1 + m.rng.below(100))
        run.ensure(model.gen)
        var inner = data.copy()
        inner.append(UInt8(CT_APPLICATION_DATA))
        var wire = run.sealers[model.gen].seal(inner, model.seq)
        var before = len(run.app)
        for b in data:
            run.all_app.append(b)
        var whole = List[Int]()
        whole.append(len(wire))
        run.feed(wire, whole)
        if run.alert >= 0 or len(run.app) - before != len(data):
            fail(String("after the flights the server can't read the client (alert ", run.alert, ")\nrecords:", run.log))
        check_always(run, "after the flights")
    return 1


# ------------------------------------------------------------ the outbound client's responses


def response_seeds() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for t in [
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Type: text/plain\r\n\r\nhello",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6;ext=1\r\n world\r\n0\r\nX-Trailer: t\r\n\r\n",
        "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\nLink: </s.css>\r\n\r\nHTTP/1.1 201 Created\r\nContent-Length: 2\r\n\r\nok",
        "HTTP/1.0 200 OK\r\nServer: x\r\n\r\nbody until the end",
        "HTTP/1.1 200 OK\r\n\r\nno framing: until the end",
        "HTTP/1.1 204 No Content\r\nX-A: 1\r\n\r\n",
        "HTTP/1.1 304 Not Modified\r\nETag: \"x\"\r\nContent-Length: 10\r\n\r\n",
        "HTTP/1.1 200 OK\r\nX-Fold: a\r\n  b\r\n\tc\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 3\r\n\r\nnot",
        "HTTP/1.1 200\r\nContent-Length: 0\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 500 Internal Server Error\r\nTransfer-Encoding: chunked\r\nConnection: keep-alive, close\r\n\r\n0\r\n\r\n",
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length:\r\n 4\r\nTransfer-Encoding:\r\n\tchunked\r\n\r\n4\r\nabcd\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nSet-Cookie: a=b\r\nSet-Cookie: c=d\r\nX-Empty:\r\nContent-Length: 1\r\n\r\nx",
    ]:
        s.append(bytes_of(t))
    var b = bytes_of("HTTP/1.1 200 OK\r\nX-Obs: caf")
    b.append(0xE9)
    for c in bytes_of("\r\nContent-Length: 1\r\n\r\nx"):
        b.append(c)
    s.append(b^)
    return s^


def response_tokens() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for t in [
        "\r\n", "\r\n\r\n", "\n", "\r", " ", "\t", ":", "\r\n ", "\r\n\t", "HTTP/1.1 ", "HTTP/1.0 ", "HTTP/2 ", "100 ",
        "Content-Length: ", "Content-Length: 1\r\n", "Content-Length: 99999999999999999999\r\n", "Content-Length: 5, 5\r\n",
        "Transfer-Encoding: chunked\r\n", "Transfer-Encoding: gzip\r\n", "Connection: close\r\n",
        "HTTP/1.1 100 Continue\r\n\r\n", "0\r\n\r\n", "ffffffffffffffff\r\n", "1;a=\"b\"\r\n", "X-T: 1\r\n",
        "Content-Length: 0\r\n\r\n",
    ]:
        s.append(bytes_of(t))
    var nul = List[UInt8]()
    nul.append(0)
    s.append(nul^)
    var d = List[UInt8]()
    d.append(0x7F)
    s.append(d^)
    return s^


struct ClientRead(Movable):
    """A call's outcome: the failure, or the response; and whether every
    byte had arrived when it was decided."""

    var code: Int
    var why: String
    var status: Int
    var names: List[String]
    var values: List[List[UInt8]]
    var body: List[UInt8]
    var reusable: Bool
    var length: Int
    var chunked: Bool
    var fed_all: Bool

    def __init__(out self):
        self.code = 0
        self.why = String()
        self.status = 0
        self.names = List[String]()
        self.values = List[List[UInt8]]()
        self.body = List[UInt8]()
        self.reusable = False
        self.length = -1
        self.chunked = False
        self.fed_all = False

    def same(self, other: Self) -> Bool:
        if self.code != other.code or self.why != other.why:
            return False
        if self.code != 0:
            return True
        if self.status != other.status or self.body != other.body or len(self.names) != len(other.names):
            return False
        for i in range(len(self.names)):
            if self.names[i] != other.names[i] or self.values[i] != other.values[i]:
                return False
        return self.length == other.length and self.chunked == other.chunked


def client_read(data: List[UInt8], points: List[Int], head_request: Bool, max_body: Int) -> ClientRead:
    """`data` arriving at a call (mojo_http/client) at each of `points`, then
    the connection closing, as `read_response` does; but the call's buffer
    is exactly what has arrived each time, so a read past it is a
    heap-buffer-overflow."""
    var mem = unsafe_alloc[_Call](1)
    mem.unsafe_write(_Call(0))
    var addr = Int(mem)
    var c = _call(addr)
    c[].head_request = head_request
    c[].max_body = max_body
    c[].connected = True
    var r = ClientRead()
    var at = 0
    for cut in points:
        if not _call_reading(addr):
            break
        # What arrived before (as the call left it: a chunked body is
        # decoded in place), then the new bytes.
        var buf = List[UInt8](capacity=max(cut, 1))
        for i in range(c[].filled):
            buf.append(c[].buf[i])
        for i in range(at, cut):
            buf.append(data[i])
        c[].buf = buf^
        c[].filled = cut
        at = cut
        _advance(c)
    r.fed_all = at == len(data)
    if _call_reading(addr):
        _call_eof(c)
        r.fed_all = True
    r.code = c[].code
    r.why = c[].message.copy()
    if r.code == 0:
        ref resp = c[].response
        r.status = resp.status
        for h in resp.headers:
            r.names.append(h.name.copy())
            r.values.append(h.value.copy())
        r.body = resp.body.copy()
        r.reusable = resp.reusable
        r.length = resp.length
        r.chunked = resp.chunked
    c.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[_Call].single()))
    return r^


def _take_pieces(addr: Int, mut r: ClientRead):
    """Every piece the stream has to give now."""
    var c = _call(addr)
    while _stream_step(addr, -1) == _S_PIECE:
        for i in range(c[].piece_len):
            r.body.append(c[].buf[c[].piece_at + i])


def stream_read(data: List[UInt8], points: List[Int], head_request: Bool) -> ClientRead:
    """As `client_read`, the body read as a stream (`ResponseStream.next`):
    after each arrival, every piece it gives is taken. The call's buffer
    is exactly what it holds each time (a stream keeps only what it
    hasn't given), so a read or a move past it is a heap-buffer-overflow."""
    var mem = unsafe_alloc[_Call](1)
    mem.unsafe_write(_Call(0))
    var addr = Int(mem)
    var c = _call(addr)
    c[].head_request = head_request
    c[].connected = True
    c[].streaming = True
    var r = ClientRead()
    var at = 0
    for cut in points:
        if c[].code != 0 or c[].phase == _DONE:
            break
        var buf = List[UInt8](capacity=max(c[].filled + cut - at, 1))
        for i in range(c[].filled):
            buf.append(c[].buf[i])
        for i in range(at, cut):
            buf.append(data[i])
        c[].filled = len(buf)
        c[].buf = buf^
        at = cut
        if c[].phase == _HEAD:
            _advance(c)
        if c[].phase == _BODY and c[].code == 0:
            _take_pieces(addr, r)
    r.fed_all = at == len(data)
    if c[].code == 0 and c[].phase == _HEAD:
        _call_eof(c)
        r.fed_all = True
    elif c[].code == 0 and c[].phase == _BODY:
        c[].eof = True  # the connection closes
        _take_pieces(addr, r)
        r.fed_all = True
    r.code = c[].code
    r.why = c[].message.copy()
    if r.code == 0:
        ref resp = c[].response
        r.status = resp.status
        for h in resp.headers:
            r.names.append(h.name.copy())
            r.values.append(h.value.copy())
        r.reusable = resp.reusable
        r.length = resp.length
        r.chunked = resp.chunked
    c.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[_Call].single()))
    return r^


def _lower_token(name: String) -> Bool:
    var b = name.as_bytes()
    if len(b) == 0 or not is_token(Int(name.unsafe_ptr()), len(b)):
        return False
    for c in b:
        if c >= 0x41 and c <= 0x5A:
            return False
    return True


def _value_ok(v: List[UInt8]) -> Bool:
    if len(v) > 0 and (v[0] == 0x20 or v[0] == 0x09 or v[len(v) - 1] == 0x20 or v[len(v) - 1] == 0x09):
        return False
    return field_value_ok(Int(v.unsafe_ptr()), len(v))


def _is_close(v: List[UInt8]) -> Bool:
    """Whether a Connection value lists `close`."""
    var i = 0
    while i <= len(v):
        var j = i
        while j < len(v) and v[j] != 0x2C:
            j += 1
        var s = i
        var e = j
        while s < e and (v[s] == 0x20 or v[s] == 0x09):
            s += 1
        while e > s and (v[e - 1] == 0x20 or v[e - 1] == 0x09):
            e -= 1
        if e - s == 5 and eq_ignore_case(Int(v.unsafe_ptr()) + s, 5, "close"):
            return True
        i = j + 1
    return False


def exact_list(data: List[UInt8], n: Int) -> List[UInt8]:
    """The first `n` bytes of `data` in a list of exactly that capacity."""
    var out = List[UInt8](capacity=max(n, 1))
    for i in range(n):
        out.append(data[i])
    return out^


def check_response_head(b: List[UInt8], r: Int, framing: Int, resp: Response, head_request: Bool, max_body: Int) raises:
    """What parse_response_head promises about a head it takes."""
    var p = Int(b.unsafe_ptr())
    var n = len(b)
    if r > n or r < 16:
        fail(String("head length ", r, " of ", n))
    if _at(p, r - 4) != 0x0D or _at(p, r - 3) != 0x0A or _at(p, r - 2) != 0x0D or _at(p, r - 1) != 0x0A:
        fail("a head that doesn't end in CRLF CRLF")
    for i in range(r):
        if i > 0 and _at(p, i) == 0x0A and _at(p, i - 1) != 0x0D:
            fail("a bare LF in a head taken")
        if i < r - 4 and _at(p, i) == 0x0D and _at(p, i + 1) == 0x0A and _at(p, i + 2) == 0x0D and _at(p, i + 3) == 0x0A:
            fail(String("the head taken goes past its first empty line, at ", i))
    if resp.status < 100 or resp.status > 999:
        fail(String("status ", resp.status))
    if len(resp.headers) > MAX_FIELDS:
        fail("more fields than MAX_FIELDS")
    var lengths = 0
    var length = -1
    var te = 0
    var close = False
    for h in resp.headers:
        if not _lower_token(h.name):
            fail(String("field name ", h.name))
        if not _value_ok(h.value):
            fail(String("field ", h.name, "'s value: ", tohex(h.value)))
        if h.name == "content-length":
            lengths += 1
            length = 0
            for c in h.value:
                length = length * 10 + Int(c - 0x30)
        elif h.name == "transfer-encoding":
            te += 1
        elif h.name == "connection" and _is_close(h.value):
            close = True
    if lengths > 1 or te > 1:
        fail("a framing field twice")
    if (resp.status < 200 or resp.status == 204) and (lengths > 0 or te > 0):
        fail("framing fields on a response without a body")
    var none = resp.status < 200 or resp.status == 204 or resp.status == 304 or head_request
    if none != (framing == FRAME_NONE):
        fail(String("framing ", framing, " for status ", resp.status, " head ", head_request))
    if framing == FRAME_CHUNKED and (te != 1 or lengths != 0 or not resp.chunked):
        fail("chunked framing without one Transfer-Encoding alone")
    if framing == FRAME_LENGTH and (lengths != 1 or te != 0 or resp.length != length or length > max_body):
        fail(String("length framing: ", resp.length, " for ", lengths, " Content-Length (", length, ")"))
    if framing == FRAME_EOF and (lengths != 0 or te != 0 or resp.reusable):
        fail("read-to-the-end framing with framing fields, or reusable")
    if resp.reusable and (close or _at(p, 7) != 0x31):
        fail("reusable, with Connection: close or HTTP/1.0")
    _ = b  # read through its address above (R3)


def t_client_response(data: List[UInt8], mut rng: Rng) raises -> Int:
    var n = len(data)
    var head_request = rng.chance(8)
    var max_body = 1 << 20 if rng.chance(85) else rng.below(64)
    var exact = exact_list(data, n)
    var outcome = 0
    if True:
        # The head parser on the bytes alone.
        var resp = Response()
        var head = parse_response_head(Span(exact), head_request, max_body, resp)
        var r = head[0]
        if r < 0 and r != -ERR_HTTP_CLIENT and r != -ERR_HTTP_LIMIT:
            fail(String("parse_response_head returned ", r))
        if r > 0:
            check_response_head(exact, r, head[1], resp, head_request, max_body)
            # Every part of a head taken is incomplete, never refused...
            for k in [0, 1, r // 2, r - 1, rng.below(r)]:
                var q = exact_list(data, k)
                var part = Response()
                var pr = parse_response_head(Span(q), head_request, max_body, part)
                if pr[0] != 0:
                    fail(String("the first ", k, " bytes of a ", r, "-byte head: ", pr[0], " ", pr[2]))
            # ...and what follows it changes nothing.
            var longer = run_of(data, 0, r)
            for b in random_bytes_of(rng, 1 + rng.below(16)):
                longer.append(b)
            var q = exact_list(longer, len(longer))
            var other = Response()
            var lr = parse_response_head(Span(q), head_request, max_body, other)
            if lr[0] != r or lr[1] != head[1] or other.status != resp.status or len(other.headers) != len(resp.headers):
                fail("bytes after a head changed how it was read")
        # The whole response through a call, at once and in pieces.
        var whole = List[Int]()
        whole.append(n)
        var a = client_read(data, whole, head_request, max_body)
        var b = client_read(data, cuts(rng, n), head_request, max_body)
        if not a.same(b):
            fail(String("whole: ", a.code, " ", a.why, " status ", a.status, " body ", len(a.body), "; in pieces: ", b.code, " ", b.why,
                        " status ", b.status, " body ", len(b.body)))
        if a.fed_all and b.fed_all and a.reusable != b.reusable:
            fail("whole and in pieces disagree on reusing the connection")
        # And its body read as a stream: the same response, the pieces its
        # body. (Not where the call refused for a bound: `max_body` is on
        # what is gathered, and a stream gathers nothing.)
        var s = stream_read(data, cuts(rng, n), head_request)
        if a.code != ERR_HTTP_LIMIT and not a.same(s):
            fail(String("gathered: ", a.code, " ", a.why, " status ", a.status, " body ", len(a.body), "; as a stream: ", s.code, " ", s.why,
                        " status ", s.status, " body ", len(s.body)))
        if a.code == 0 and a.fed_all and s.fed_all and a.reusable != s.reusable:
            fail("gathered and as a stream disagree on reusing the connection")
        if a.code != 0 and a.code != ERR_HTTP_CLIENT and a.code != ERR_HTTP_LIMIT:
            fail(String("failure code ", a.code))
        if a.code == 0:
            if a.status < 200 or a.status == 101:
                fail(String("a final response with status ", a.status))
            if len(a.body) > max_body:
                fail(String("a body of ", len(a.body), " past max_body ", max_body))
            if a.length >= 0 and not head_request and a.status != 304 and len(a.body) != a.length:
                fail(String("a body of ", len(a.body), " for Content-Length ", a.length))
            outcome = 1
        else:
            outcome = 2
    return outcome


# ------------------------------------------------------------ a QUIC connection

comptime QConnPtr = Pointer[QuicConn, MutUntrackedOrigin]

comptime A2_CLIENT_HELLO = (
    "010000ed0303ebf8fa56f12939b9584a3896472ec40bb863cfd3e86804fe3a47"
    "f06a2b69484c00000413011302010000c000000010000e00000b6578616d706c"
    "652e636f6dff01000100000a00080006001d0017001800100007000504616c70"
    "6e000500050100000000003300260024001d00209370b2c9caa47fbabaf4559f"
    "edba753de171fa71f50f1ce15d43e994ec74d748002b0003020304000d001000"
    "0e0403050306030203080408050806002d00020101001c000240010039003204"
    "08ffffffffffffffff05048000ffff07048000ffff0801100104800075300901"
    "100f088394c8f03e51570806048000ffff"
)
"""RFC 9001 A.2's ClientHello: ALPN "alpn", quic_transport_parameters with
initial_source_connection_id 8394c8f03e515708, no legacy_session_id."""

comptime _A2_DCID = "8394c8f03e515708"
"""The Destination Connection ID of the client's first Initial (the RFC's),
and its Source Connection ID, which its parameters must echo."""


def _put_varint_list(mut b: List[UInt8], v: Int, size: Int = 0):
    var tmp = Array[UInt8, 8](fill=0)
    var n = put_varint(Int(tmp.unsafe_ptr()), v, size)
    for i in range(n):
        b.append(tmp[i])
    _ = tmp^


def crypto_frame(offset: Int, data: List[UInt8]) -> List[UInt8]:
    var f = List[UInt8]()
    _put_varint_list(f, CRYPTO)
    _put_varint_list(f, offset)
    _put_varint_list(f, len(data))
    for c in data:
        f.append(c)
    return f^


def stream_frame(id: Int, offset: Int, data: List[UInt8], fin: Bool) -> List[UInt8]:
    var f = List[UInt8]()
    _put_varint_list(f, STREAM | 0x04 | 0x02 | (1 if fin else 0))
    _put_varint_list(f, id)
    _put_varint_list(f, offset)
    _put_varint_list(f, len(data))
    for c in data:
        f.append(c)
    return f^


def ack_frame(largest: Int, first_range: Int) -> List[UInt8]:
    var f = List[UInt8]()
    _put_varint_list(f, ACK)
    _put_varint_list(f, largest)
    _put_varint_list(f, 0)  # delay
    _put_varint_list(f, 0)  # range count
    _put_varint_list(f, first_range)
    return f^


struct QuicPeer(Movable):
    """A minimal QUIC client for one connection: Initial keys from the DCID,
    then Handshake and 1-RTT keys taken from the server's own TLS session
    (its view holds both sides' secrets), so it can seal real packets at
    each level without a QUIC client of its own."""

    var dcid: List[UInt8]
    """The server's connection ID (its SCID), where packets go."""
    var scid: List[UInt8]
    var keys: List[PacketKeys]
    """Initial, Handshake, 1-RTT."""
    var pn: List[Int]
    var cipher: Int

    def __init__(out self, odcid: List[UInt8], server_scid: List[UInt8], client_scid: List[UInt8]):
        self.dcid = server_scid.copy()
        self.scid = client_scid.copy()
        self.keys = List[PacketKeys]()
        for _ in range(3):
            self.keys.append(PacketKeys())
        self.pn = List[Int](length=3, fill=0)
        self.cipher = TLS_AES_128_GCM_SHA256
        var secrets = List[UInt8](length=2 * INITIAL_SECRET_LEN, fill=0)
        _ = initial_secrets(Int(odcid.unsafe_ptr()), len(odcid), Int(secrets.unsafe_ptr()), Int(secrets.unsafe_ptr()) + 32)
        try:
            self.keys[QUIC_INITIAL] = PacketKeys(TLS_AES_128_GCM_SHA256, Int(secrets.unsafe_ptr()))
        except:
            pass
        _ = secrets^

    def take_keys(mut self, conn_tls: Int, level: Int) -> Bool:
        """The client's traffic secret for `level` from the server's TLS
        session, as its Handshake or 1-RTT sending keys."""
        if self.keys[level].ready():
            return True
        self.cipher = quic_cipher(conn_tls)
        var client = List[UInt8](length=MAX_HASH, fill=0)
        var server = List[UInt8](length=MAX_HASH, fill=0)
        var n = quic_secrets(conn_tls, level, Int(client.unsafe_ptr()), Int(server.unsafe_ptr()))
        var ok = False
        if n > 0:
            try:
                self.keys[level] = PacketKeys(self.cipher, Int(client.unsafe_ptr()))
                ok = True
            except:
                ok = False
        _ = client^
        _ = server^
        return ok

    def datagram(mut self, level: Int, payload: List[UInt8], pad_to: Int) -> List[UInt8]:
        """One packet at `level` with `payload`'s frames, padded to `pad_to`
        bytes, sealed. Empty if the level has no keys."""
        if not self.keys[level].ready():
            return List[UInt8]()
        var long = level != QUIC_APP
        var pn = self.pn[level]
        self.pn[level] += 1
        var pn_len = 4
        # Header, then room for payload and the tag.
        var frames = payload.copy()
        while len(frames) + pn_len < 4:
            frames.append(0)  # a sample needs four bytes after the pn start
        var header = List[UInt8]()
        if long:
            var kind = 0 if level == QUIC_INITIAL else 2
            header.append(UInt8(0xC0 | (kind << 4) | (pn_len - 1)))
            for b in [0, 0, 0, 1]:
                header.append(UInt8(b))
            header.append(UInt8(len(self.dcid)))
            for b in self.dcid:
                header.append(b)
            header.append(UInt8(len(self.scid)))
            for b in self.scid:
                header.append(b)
            if level == QUIC_INITIAL:
                header.append(0)  # token length 0
            _put_varint_list(header, pn_len + len(frames) + TAG_LEN, 2)
        else:
            header.append(UInt8(0x40 | (pn_len - 1)))
            for b in self.dcid:
                header.append(b)
        var header_len = len(header) + pn_len
        var total = header_len + len(frames) + TAG_LEN
        var pad = max(0, pad_to - total)
        var rec = List[UInt8](length=total + pad, fill=0)
        for i in range(len(header)):
            rec[i] = header[i]
        for i in range(pn_len):
            rec[len(header) + i] = UInt8((pn >> (8 * (pn_len - 1 - i))) & 0xFF)
        for i in range(len(frames)):
            rec[header_len + i] = frames[i]
        # Padding goes in the last (or only) coalesced packet's datagram, not
        # inside this packet; return the sealed packet and the pad separately
        # by appending zero bytes after the tag (they are a new, ignored
        # PADDING-only region only if they parse as a packet; here they are
        # just datagram tail the server stops reading at an unparsable byte).
        var base = Int(rec.unsafe_ptr())
        var sealed = self.keys[level].seal(base, header_len, pn_len, pn, len(frames))
        _ = frames^
        if sealed < 0:
            return List[UInt8]()
        var out = List[UInt8](capacity=sealed + pad)
        for i in range(sealed):
            out.append(rec[i])
        for _ in range(pad):
            out.append(0)
        _ = rec^
        return out^


def client_finished_message(conn_tls: Int) -> List[UInt8]:
    """The Finished the server expects from the client, as a handshake
    message (read from the server's TLS session: it computed it with the
    ClientHello)."""
    var t = _tls(conn_tls)
    var n = t[].s.hash_len
    var mac = List[UInt8](capacity=n)
    for i in range(n):
        mac.append(t[].expected_finished[i])
    return hs_message(HS_FINISHED, mac^)


def quic_echo(conn: Int):
    """An echo application: the client's bidirectional streams' bytes sent
    back, FIN once their side ends (tests/quic/quic_echo_server.mojo)."""
    var c = QConnPtr(unsafe_from_address=conn)
    for i in range(len(c[].streams)):
        if (c[].streams[i].id & 3) != 0:
            continue
        var n = c[].stream_readable(i)
        if n > 0:
            c[].stream_write(i, c[].stream_read_ptr(i), n)
            c[].stream_consume(i, n)
        if c[].stream_finished(i) and not c[].streams[i].send.fin:
            c[].stream_finish(i)


def drain(c: QConnPtr, now: Int) raises -> Int:
    """Every datagram the connection wants to send now, each into an
    allocation of exactly the room it is given (so a write past it is a
    heap-buffer-overflow). The total sent."""
    var total = 0
    var rounds = 0
    while rounds < 64:
        rounds += 1
        var room = max(c[].datagram_size(), 1)
        var zeros = List[UInt8](length=room, fill=0)
        var p = exact_new(zeros)
        _ = zeros^
        var n = c[].next_datagram(p, room, now)
        var sent = c[].bytes_sent
        var recv = c[].bytes_received
        var validated = c[].validated
        exact_free(p, room)
        if n < 0 or n > room:
            fail(String("next_datagram returned ", n, " for room ", room))
        if not validated and sent > 3 * recv:
            fail(String("sent ", sent, " before validation, over three times the ", recv, " received"))
        if n == 0:
            break
        total += n
    return total


def feed_datagram(c: QConnPtr, data: List[UInt8], now: Int) raises:
    """One datagram into the connection, in an allocation of exactly its
    size."""
    var p = exact_new(data)
    c[].on_datagram(p, len(data), Int(c[].peer.unsafe_ptr()), now)  # from the address it was made with
    exact_free(p, len(data))


def check_conn(c: QConnPtr) raises:
    if c[].state < STATE_HANDSHAKE or c[].state > STATE_CLOSED:
        fail(String("connection state ", c[].state))


def t_quic_conn(mut m: Mutator, cfg: Int) raises -> Int:
    """A QuicConn driven through a real handshake (a client built from the
    server's own secrets), then fed mutated and adversarial 1-RTT
    datagrams: stream frames within and past the limits, ACKs for packets
    never sent, duplicates, reordering, coalesced and truncated datagrams,
    and garbage. The connection must never crash or over-read, never send
    more than three times what it received before the client's address is
    proven, and stay in a valid state; every datagram it emits fits the
    room it was given."""
    var now = 1_000_000
    var odcid = unhex(_A2_DCID)
    var scid = List[UInt8](length=CID_LEN, fill=0)
    for i in range(CID_LEN):
        scid[i] = m.rng.byte()
    var client_scid = unhex(_A2_DCID)
    var conn = QuicConn(cfg, scid, odcid, client_scid, List[UInt8](length=PEER_SIZE, fill=0), now)
    var mem = alloc(Layout[QuicConn].single())
    mem.unsafe_ptr().unsafe_write(conn^)
    var addr = Int(mem^.unsafe_leak())
    var c = QConnPtr(unsafe_from_address=addr)
    var outcome = 1
    try:
        var peer = QuicPeer(odcid, scid, client_scid)
        # The ClientHello, in one Initial padded to 1200 bytes.
        var hello = unhex(A2_CLIENT_HELLO)
        var initial = peer.datagram(QUIC_INITIAL, crypto_frame(0, hello), MIN_INITIAL_DATAGRAM)
        feed_datagram(c, initial, now)
        check_conn(c)
        quic_echo(addr)
        _ = drain(c, now)
        # The client's Finished at the Handshake level: it validates the
        # path and completes the handshake. The 1-RTT keys come from the
        # same TLS session.
        var handshaked = False
        if c[].state == STATE_HANDSHAKE and peer.take_keys(c[].tls, QUIC_HANDSHAKE):
            var fin = client_finished_message(c[].tls)
            var hs = peer.datagram(QUIC_HANDSHAKE, crypto_frame(0, fin), 0)
            feed_datagram(c, hs, now)
            check_conn(c)
            quic_echo(addr)
            _ = drain(c, now)
            handshaked = c[].handshake_done and peer.take_keys(c[].tls, QUIC_APP)
        if not handshaked:
            # A clean handshake must go through; if the server didn't finish,
            # something changed under us.
            fail(String("the handshake didn't complete: state ", c[].state, " handshake_done ", c[].handshake_done))
        # The 1-RTT path. Most datagrams are well-formed, so the connection
        # lives on and its state machine runs over long sequences; some are
        # dropped (garbage, a failed AEAD, a short datagram), which must not
        # end it; a few carry an authentic but illegal frame, which must
        # (a close is the right answer). The `extra` datagram, when set, is a
        # separate datagram fed just before `dg`: out-of-order delivery.
        var next_stream = 0
        # The next fresh client bidirectional stream number (one frame each,
        # offset 0: never a flow-control or final-size error of its own).
        var rounds = 20 + m.rng.below(60)
        for _ in range(rounds):
            if c[].is_closed() or c[].state >= STATE_CLOSING:
                break
            now += m.rng.below(5_000_000)
            var kind = m.rng.below(100)
            var dg = List[UInt8]()
            var extra = List[UInt8]()
            if kind < 42:
                # A fresh stream within the limits: data at offset 0, mostly
                # with FIN, so the echo application answers it and it retires.
                var id = (next_stream % 100) << 2
                next_stream += 1
                var data = random_bytes_of(m.rng, m.rng.below(300))
                dg = peer.datagram(QUIC_APP, stream_frame(id, 0, data, m.rng.chance(80)), 0)
            elif kind < 54:
                # A fresh stream in two frames, the later half first: the
                # reassembly holds the gap until the opening bytes arrive.
                var id = (next_stream % 100) << 2
                next_stream += 1
                var half = 1 + m.rng.below(80)
                var data = random_bytes_of(m.rng, half + m.rng.below(80))
                extra = peer.datagram(QUIC_APP, stream_frame(id, half, run_of(data, half, len(data) - half), m.rng.chance(70)), 0)
                dg = peer.datagram(QUIC_APP, stream_frame(id, 0, run_of(data, 0, half), False), 0)
            elif kind < 60:
                # A valid ACK of packets we may have sent, a PING, or a
                # MAX_STREAM_DATA (a client may raise ours).
                if m.rng.chance(40):
                    dg = peer.datagram(QUIC_APP, ack_frame(m.rng.below(4), m.rng.below(2)), 0)
                elif m.rng.chance(50):
                    var ping = List[UInt8]()
                    _put_varint_list(ping, PING)
                    dg = peer.datagram(QUIC_APP, ping, 0)
                else:
                    var f = List[UInt8]()
                    _put_varint_list(f, MAX_STREAM_DATA)
                    _put_varint_list(f, (m.rng.below(next_stream + 1)) << 2)
                    _put_varint_list(f, 1 << 20)
                    dg = peer.datagram(QUIC_APP, f, 0)
            elif kind < 72:
                # Raw garbage, or a short header the keys can't open: dropped.
                dg = random_bytes_of(m.rng, 1 + m.rng.below(200))
                if len(dg) > 0 and m.rng.chance(50):
                    dg[0] = UInt8(0x40 | m.rng.below(4))  # looks like a 1-RTT packet
            elif kind < 84:
                # A well-formed packet, then damaged, or truncated: its AEAD
                # fails, so it is dropped.
                dg = peer.datagram(QUIC_APP, stream_frame((next_stream % 100) << 2, 0, random_bytes_of(m.rng, m.rng.below(60)), False), 0)
                if m.rng.chance(60) and len(dg) > 1:
                    var at = 1 + m.rng.below(len(dg) - 1)
                    dg[at] = dg[at] ^ UInt8(1 << m.rng.below(8))
                elif len(dg) > 0:
                    dg = run_of(dg, 0, m.rng.below(len(dg)))
            elif kind < 88:
                # A STREAM frame out of bounds: past the flow-control window,
                # or on a server-only stream id (a close is the right answer).
                var number = m.rng.below(110)
                var id = (number << 2) | (0 if m.rng.chance(70) else [1, 2, 3][m.rng.below(3)])
                var off = 1 << 20 if m.rng.chance(50) else (1 << 40) + m.rng.below(16)
                dg = peer.datagram(QUIC_APP, stream_frame(id, off, random_bytes_of(m.rng, m.rng.below(40)), m.rng.chance(30)), 0)
            elif kind < 92:
                # An ACK for a packet never sent (PROTOCOL_VIOLATION).
                var largest = 1000 + m.rng.below(1 << 30)
                dg = peer.datagram(QUIC_APP, ack_frame(largest, m.rng.below(largest + 1)), 0)
            elif kind < 96:
                # A frame type QUIC v1 doesn't define, in an authentic packet.
                var frames = List[UInt8]()
                _put_varint_list(frames, [0x20, 0x3f, 0x40][m.rng.below(3)])
                for b in random_bytes_of(m.rng, m.rng.below(20)):
                    frames.append(b)
                dg = peer.datagram(QUIC_APP, frames, 0)
            else:
                # A PING datagram, then a fresh stream datagram: two in a row.
                var p1 = List[UInt8]()
                _put_varint_list(p1, PING)
                extra = peer.datagram(QUIC_APP, p1, 0)
                dg = peer.datagram(QUIC_APP, stream_frame((next_stream % 100) << 2, 0, random_bytes_of(m.rng, m.rng.below(40)), m.rng.chance(50)), 0)
                next_stream += 1
            if len(extra) > 0:
                feed_datagram(c, extra, now)
                check_conn(c)
            if len(dg) > 0:
                feed_datagram(c, dg, now)
                check_conn(c)
                if m.rng.chance(25):
                    feed_datagram(c, dg, now)  # a duplicate datagram
            quic_echo(addr)
            _ = drain(c, now)
            var due = c[].deadline()
            if due != 0 and m.rng.chance(20):
                c[].on_timer(due + 1)
                check_conn(c)
                quic_echo(addr)
                _ = drain(c, now)
        if c[].state >= STATE_CLOSING:
            outcome = 2
    finally:
        c.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[QuicConn].single()))
    return outcome


# ------------------------------------------------------------ deflate


def deflate_of(data: List[UInt8], level: Int) -> List[UInt8]:
    var d = Deflater(level)
    var out = ByteBuf(256)
    var p = exact_new(data)
    d.compress(p, len(data), out, True)
    exact_free(p, len(data))
    var b = List[UInt8]()
    for i in range(out.start, out.end):
        b.append(_at(out.ptr(), i))
    return b^


def sample_text(mut rng: Rng) -> List[UInt8]:
    var words = List[String]()
    for w in ["the ", "quick ", "brown ", "fox ", "<td>", "</td>", "{\"id\":", "1234", ", ", "\n", "aaaa", "zzz"]:
        words.append(String(w))
    var out = List[UInt8]()
    var style = rng.below(3)
    for _ in range(rng.below(400)):
        if style == 0:
            out.append(rng.byte())
        elif style == 1:
            for c in words[rng.below(len(words))].as_bytes():
                out.append(c)
        else:
            var b = rng.byte()
            for _ in range(1 + rng.below(300)):
                out.append(b)
    return out^


def inflate_seeds(mut rng: Rng) -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for level in [0, 1, 3, 6, 9]:
        for _ in range(3):
            s.append(deflate_of(sample_text(rng), level))
    for h in ["0300", "010000ffff", "010500faff68656c6c6f", "cb48cdc9c90700"]:
        s.append(unhex(h))
    return s^


def t_inflate(data: List[UInt8], mut rng: Rng) raises -> Int:
    var p = exact_new(data)
    var inf = Inflater()
    var out = ByteBuf(64)
    var used = 0
    var limit = 1 << 20 if rng.chance(80) else rng.below(2000)
    var r = inf.inflate(p, len(data), out, limit, used)
    exact_free(p, len(data))
    if r != INFLATE_OK and r != INFLATE_TRUNCATED and r != INFLATE_MALFORMED and r != INFLATE_TOO_LARGE:
        fail(String("inflate returned ", r))
    if used < 0 or used > len(data):
        fail(String("inflate used ", used, " of ", len(data)))
    if out.end - out.start > limit:
        fail(String("inflated ", out.end - out.start, " past the limit ", limit))
    return 1 if r == INFLATE_OK else 2


def t_deflate_roundtrip(mut rng: Rng) raises -> Int:
    var src = sample_text(rng)
    var level = rng.below(10)
    var z = deflate_of(src, level)
    var p = exact_new(z)
    var inf = Inflater()
    var out = ByteBuf(64)
    var used = 0
    var r = inf.inflate(p, len(z), out, 1 << 22, used)
    exact_free(p, len(z))
    if r != INFLATE_OK:
        fail(String("our own level-", level, " stream refused: ", r, "\nsource: ", tohex(src), "\nstream: ", tohex(z)))
    if used != len(z):
        fail(String("inflate stopped at ", used, " of ", len(z)))
    if out.end - out.start != len(src):
        fail(String("inflated ", out.end - out.start, " bytes, sent ", len(src)))
    for i in range(len(src)):
        if _at(out.ptr(), out.start + i) != src[i]:
            fail(String("byte ", i, " came back different"))
    return 1


def payload_of(data: List[UInt8], level: Int, bits: Int) -> List[UInt8]:
    """`data` as the WebSocket server codes a message: a sync flush, its
    00 00 FF FF left on."""
    var d = Deflater(level)
    var out = ByteBuf(256)
    var p = exact_new(data)
    d.compress(p, len(data), out, False, bits)
    exact_free(p, len(data))
    var b = List[UInt8]()
    for i in range(out.start, out.end):
        b.append(_at(out.ptr(), i))
    return b^


def inflate_message_seeds(mut rng: Rng) -> List[List[UInt8]]:
    """Message payloads, their 00 00 FF FF dropped (the target appends it):
    ours at several levels and windows, and RFC 7692's examples."""
    var s = List[List[UInt8]]()
    for level in [1, 6, 9]:
        for bits in [8, 12, 15]:
            var z = payload_of(sample_text(rng), level, bits)
            for _ in range(4):
                _ = z.pop()
            s.append(z^)
    for h in ["f248cdc9c90700", "f200110000", "000500faff48656c6c6f00", "f348cdc9c9070000", "f24805000000ffffcac9c90700", "00"]:
        s.append(unhex(h))
    return s^


def t_inflate_message(data: List[UInt8], mut rng: Rng) raises -> Int:
    """A payload with the receiver's 00 00 FF FF appended, decoded against
    a dictionary of up to 32 KiB (the window kept between messages), the
    input and the dictionary each in an allocation of exactly its length."""
    var payload = data.copy()
    for b in [0x00, 0x00, 0xFF, 0xFF]:
        payload.append(UInt8(b))
    var dn = 0 if rng.chance(30) else 1 + rng.below(32768)
    var dict = List[UInt8](capacity=dn)
    for _ in range(dn):
        dict.append(rng.byte())
    var p = exact_new(payload)
    var dp = exact_new(dict)
    var inf = Inflater()
    var out = ByteBuf(64)
    var limit = 1 << 20 if rng.chance(80) else rng.below(2000)
    var r = inf.inflate_message(p, len(payload), out, limit, dp, dn)
    exact_free(p, len(payload))
    exact_free(dp, dn)
    if r != INFLATE_OK and r != INFLATE_TRUNCATED and r != INFLATE_MALFORMED and r != INFLATE_TOO_LARGE:
        fail(String("inflate_message returned ", r))
    if out.end - out.start > limit:
        fail(String("inflated ", out.end - out.start, " past the limit ", limit))
    return 1 if r == INFLATE_OK else 2


def t_message_roundtrip(mut rng: Rng) raises -> Int:
    """Random text at a random level and window, as the server codes it:
    the sync flush's 00 00 FF FF at the end, and the same bytes back
    through `inflate_message`."""
    var src = sample_text(rng)
    var level = rng.below(10)
    var bits = 8 + rng.below(8)
    var z = payload_of(src, level, bits)
    var n = len(z)
    if n < 4 or z[n - 4] != 0 or z[n - 3] != 0 or z[n - 2] != 0xFF or z[n - 1] != 0xFF:
        fail(String("no sync flush at the end: ", tohex(z)))
    var p = exact_new(z)
    var inf = Inflater()
    var out = ByteBuf(64)
    var r = inf.inflate_message(p, n, out, 1 << 22, 0, 0)
    exact_free(p, n)
    if r != INFLATE_OK:
        fail(String("level-", level, " ", bits, "-bit payload refused: ", r, "\nsource: ", tohex(src), "\nstream: ", tohex(z)))
    if out.end - out.start != len(src):
        fail(String("inflated ", out.end - out.start, " bytes, sent ", len(src)))
    for i in range(len(src)):
        if _at(out.ptr(), out.start + i) != src[i]:
            fail(String("byte ", i, " came back different"))
    return 1


# ------------------------------------------------------------ protobuf


def proto_seeds() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for h in ["08011002", "0a0568656c6c6f", "08ffffffffffffffffff01", "0d01020304", "0901020304050607081a00",
              "120a08011002180320042805", "f8ffffff0f01", "0b0c", "1a08414141414141414108a08d06127f"]:
        s.append(unhex(h))
    return s^


def t_proto(data: List[UInt8], mut rng: Rng) raises -> Int:
    var r = ProtoReader(Span(data))
    var fields = 0
    while r.next():
        fields += 1
        if r.wire == 0:
            _ = r.uint64()
            _ = r.sint64()
            _ = r.bool()
        elif r.wire == 1:
            _ = r.fixed64()
            _ = r.double()
        elif r.wire == 5:
            _ = r.fixed32()
            _ = r.float()
        elif r.wire == 2:
            var b = r.bytes()
            if len(b) > len(data):
                fail("a length-delimited field longer than the message")
            if len(b) > 0:
                var start = Int(b.unsafe_ptr()) - Int(data.unsafe_ptr())
                if start < 0 or start + len(b) > len(data):
                    fail("a length-delimited field outside the message")
            _ = r.text()
        if fields > len(data) + 1:
            fail("more fields than bytes")
    if r.bad:
        # A handler that reads on without asking what `next` said.
        if len(r.bytes()) != 0 or r.text().byte_length() != 0 or r.text_ok() or r.packed().more() or len(r.field_bytes()) != 0:
            fail("a field read after a malformed one")
        if r.uint64() != 0 or r.fixed32() != 0:
            fail("a number read after a malformed field")
    return 2 if r.bad else 1


# ------------------------------------------------------------ RESP


def resp_seeds() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for t in ["+OK\r\n", "-ERR no\r\n", ":42\r\n", ":-7\r\n", "$5\r\nhello\r\n", "$-1\r\n", "$0\r\n\r\n", "*-1\r\n",
              "*0\r\n", "*2\r\n$3\r\nfoo\r\n:1\r\n", "*3\r\n*1\r\n+a\r\n$-1\r\n-E x\r\n", "_\r\n"]:
        s.append(bytes_of(t))
    return s^


def resp_tokens() -> List[List[UInt8]]:
    var s = List[List[UInt8]]()
    for t in ["\r\n", "\r", "\n", "*", "$", "+", "-", ":", "-1", "99999999999999999999", "*1000000\r\n", "$1000000\r\n",
              "*1\r\n*1\r\n*1\r\n*1\r\n"]:
        s.append(bytes_of(t))
    return s^


def t_resp(data: List[UInt8], mut rng: Rng) raises -> Int:
    var n = len(data)
    var p = exact_new(data)
    var outcome = 0
    try:
        var whole = reply_length(p, n)
        if whole > n or whole < -1:
            fail(String("reply_length ", whole, " of ", n))
        if whole > 0:
            # Every prefix of a whole reply is incomplete, never malformed.
            for k in [0, 1, whole // 2, whole - 1]:
                if k >= 0 and k < whole:
                    var q = exact_new(run_of(data, 0, k))
                    var rk = reply_length(q, k)
                    exact_free(q, k)
                    if rk != 0:
                        fail(String("a ", k, "-byte prefix of a ", whole, "-byte reply measured ", rk))
            var reply = Reply.parse(p, whole)
            for i in range(len(reply.kinds)):
                var kind = reply.kinds[i]
                if kind != R_NIL and kind != R_STATUS and kind != R_ERROR and kind != R_INT and kind != R_BULK and kind != R_ARRAY:
                    fail(String("part ", i, " of kind ", kind))
            outcome = 1
        elif whole < 0:
            outcome = 2
    finally:
        exact_free(p, n)
    return outcome


# ------------------------------------------------------------ driver


def usage():
    print("usage: proto TARGET ITERATIONS SEED")
    print("targets: h1 chunked hpack hpack-roundtrip qpack quic-frames quic-header quic-params h3-settings")
    print("         hello inflate deflate-roundtrip inflate-message message-roundtrip proto resp")
    print("         tls-record tls-session client-response quic-conn")


def main() raises:
    var args = argv()
    if len(args) < 4:
        usage()
        exit(2)
    var target = String(args[1])
    var iterations = Int(String(args[2]))
    var seed = Int(String(args[3]))
    var rng = Rng(seed ^ 0x5DEECE66D)
    var corpus = List[List[UInt8]]()
    var tokens = List[List[UInt8]]()
    var generated = False
    if target == "h1":
        corpus = h1_seeds()
        tokens = h1_tokens()
    elif target == "chunked":
        corpus = chunked_seeds()
        tokens = chunked_tokens()
    elif target == "hpack":
        corpus = hpack_seeds()
        tokens = hpack_tokens()
    elif target == "qpack":
        corpus = qpack_seeds()
        tokens = hpack_tokens()
    elif target == "quic-frames":
        corpus = quic_frame_seeds()
        tokens = quic_tokens()
    elif target == "quic-header":
        corpus = quic_header_seeds()
        tokens = quic_tokens()
    elif target == "quic-params":
        corpus = quic_params_seeds()
        tokens = quic_tokens()
    elif target == "h3-settings":
        corpus = h3_settings_seeds()
        tokens = quic_tokens()
    elif target == "hello":
        corpus = hello_seeds()
        tokens = hello_tokens()
    elif target == "inflate":
        corpus = inflate_seeds(rng)
    elif target == "inflate-message":
        corpus = inflate_message_seeds(rng)
    elif target == "proto":
        corpus = proto_seeds()
        tokens = quic_tokens()
    elif target == "resp":
        corpus = resp_seeds()
        tokens = resp_tokens()
    elif target == "client-response":
        corpus = response_seeds()
        tokens = response_tokens()
    elif target == "hpack-roundtrip" or target == "deflate-roundtrip" or target == "message-roundtrip" or target == "tls-record" or target == "tls-session" or target == "quic-conn":
        generated = True
    elif target != "asan-control":
        usage()
        exit(2)
    if target == "asan-control":
        # The negative control (scripts/proto-fuzz.sh runs it first): one byte
        # past an exact allocation, which an instrumented build must report.
        var data = List[UInt8](length=16, fill=0)
        var p = exact_new(data)
        print(_at(p, 15 + len(args) - 3))
        exact_free(p, 16)
        return
    var m = Mutator(seed, tokens^)
    var ht = HpackTables()
    var qt = QpackTables()
    # The TLS sessions' server configuration and the client's trust in it
    # (kept to the end: their addresses are used, R3).
    var tls_config = TlsConfig(read_text("tests/tls/data/test_ecdsa_cert.pem"), read_text("tests/tls/data/test_ecdsa_key.pem"))
    var quic_config = TlsConfig(read_text("tests/tls/data/test_ecdsa_cert.pem"), read_text("tests/tls/data/test_ecdsa_key.pem"), "\x04alpn")
    var trust = TrustStore(String("tests/tls/data/test_ecdsa_cert.pem"))
    var counts = List[Int](length=3, fill=0)
    for it in range(iterations):
        var data = List[UInt8]() if generated else m.input(corpus)
        try:
            var outcome = 0
            if target == "h1":
                outcome = t_h1(data, m.rng)
            elif target == "chunked":
                outcome = t_chunked(data, m.rng)
            elif target == "hpack":
                outcome = t_hpack(data, m.rng, ht)
            elif target == "hpack-roundtrip":
                outcome = t_hpack_roundtrip(m.rng, ht)
            elif target == "qpack":
                outcome = t_qpack(data, m.rng, qt)
            elif target == "quic-frames":
                outcome = t_quic_frames(data, m.rng)
            elif target == "quic-header":
                outcome = t_quic_header(data, m.rng)
            elif target == "quic-params":
                outcome = t_quic_params(data, m.rng)
            elif target == "h3-settings":
                outcome = t_h3_settings(data, m.rng)
            elif target == "hello":
                outcome = t_hello(data, m.rng)
            elif target == "inflate":
                outcome = t_inflate(data, m.rng)
            elif target == "deflate-roundtrip":
                outcome = t_deflate_roundtrip(m.rng)
            elif target == "inflate-message":
                outcome = t_inflate_message(data, m.rng)
            elif target == "message-roundtrip":
                outcome = t_message_roundtrip(m.rng)
            elif target == "proto":
                outcome = t_proto(data, m.rng)
            elif target == "resp":
                outcome = t_resp(data, m.rng)
            elif target == "client-response":
                outcome = t_client_response(data, m.rng)
            elif target == "tls-record":
                outcome = t_tls_record(m.rng)
            elif target == "tls-session":
                outcome = t_tls_session(m, Int(Pointer(to=tls_config)), trust.store)
            elif target == "quic-conn":
                outcome = t_quic_conn(m, Int(Pointer(to=quic_config)))
            counts[outcome] += 1
        except e:
            print(String("FAIL ", target, " seed ", seed, " iteration ", it, ": ", e))
            print(String("input (", len(data), " bytes): ", tohex(data)))
            exit(1)
    print(String("ok   ", target, ": ", iterations, " inputs (", counts[1], " accepted, ", counts[2], " refused, ",
                 counts[0], " incomplete), seed ", seed))
    _ = tls_config^
    _ = quic_config^
    _ = trust^
