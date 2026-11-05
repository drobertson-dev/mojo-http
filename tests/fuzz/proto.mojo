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
from std.sys import argv, exit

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
from mojo_http.http.parser import MAX_HEADERS, ChunkedDecoder, RequestHead, find_head_end, parse_head
from mojo_http.quic.frames import ACK, ACK_ECN, Frame, next_ack_range, read_frame
from mojo_http.quic.packet import HEADER_INVALID, HEADER_OK, HEADER_SHORT, VERSION_NEGOTIATION, Header, parse_header
from mojo_http.quic.params import TransportParams, read_params, write_params
from mojo_http.redis.resp import R_ARRAY, R_BULK, R_ERROR, R_INT, R_NIL, R_STATUS, Reply, reply_length
from mojo_http.tls.messages import ClientHello, parse_client_hello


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
    var p = Int(alloc(Layout[UInt8](count=max(n, 1))).unsafe_leak())
    for i in range(n):
        _put(p, i, data[i])
    return p


def exact_free(p: Int, n: Int):
    var ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p)
    dealloc(ThinAllocation(unsafe_owned_ptr=ptr).unsafe_with_layout(Layout[UInt8](count=max(n, 1))))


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


def t_qpack(data: List[UInt8], mut rng: Rng, t: QpackTables) raises -> Int:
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
              "120a08011002180320042805", "f8ffffff0f01", "0b0c"]:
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
    elif target == "hpack-roundtrip" or target == "deflate-roundtrip" or target == "message-roundtrip":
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
            counts[outcome] += 1
        except e:
            print(String("FAIL ", target, " seed ", seed, " iteration ", it, ": ", e))
            print(String("input (", len(data), " bytes): ", tohex(data)))
            exit(1)
    print(String("ok   ", target, ": ", iterations, " inputs (", counts[1], " accepted, ", counts[2], " refused, ",
                 counts[0], " incomplete), seed ", seed))
