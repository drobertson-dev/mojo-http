"""HTTP/1.1 request-head parsing and message framing (RFC 9110 / 9112).

`parse_head` works on raw bytes and records *offsets* into them, so a request
is never copied: accessors turn offsets back into views of the connection
buffer. It is strict where leniency enables request smuggling or response
splitting:

- lines must end in CRLF (bare CR or LF is rejected);
- no whitespace between a field name and its colon; no obsolete line folding;
- field values may not contain control characters other than HTAB, nor
  DEL; obs-text (0x80-0xFF) is kept as bytes, UTF-8 or not;
- HTTP/1.1 requests need exactly one Host header, and a Host is a host and
  perhaps a port (`host_valid`): no userinfo, path, list, space, or
  nothing at all;
- Transfer-Encoding together with Content-Length is rejected, as is any
  Transfer-Encoding on HTTP/1.0; only `chunked` is supported (else 501);
- multiple Content-Length values must agree and be plain decimal digits.

Errors are returned as negative HTTP status codes (-400, -431, -501, -505).
"""

from std.bit import count_trailing_zeros
from std.memory import alloc, dealloc, Layout, unsafe_memcpy

from mojo_http.http.buffer import FIELDS_CAPACITY
from mojo_http.platform.socket import Ipv6, parse_ipv6

comptime CR = UInt8(13)
comptime LF = UInt8(10)
comptime SP = UInt8(32)
comptime HTAB = UInt8(9)
comptime COLON = UInt8(58)

comptime MAX_HEADERS = 100


@always_inline
def _byte(p: Int, i: Int) -> UInt8:
    return Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p)[unsafe_offset=i]


@always_inline
def utf8_valid(p: Int, n: Int) -> Bool:
    """Whether the `n` bytes at `p` are well-formed UTF-8 (RFC 3629: no
    overlong forms, surrogates or code points past U+10FFFF)."""
    var i = 0
    while i < n:
        if i + 8 <= n and load8(p + i) & _HIGHS == 0:
            i += 8  # ASCII, eight bytes at a time, after any other character too
            continue
        var c = Int(_byte(p, i))
        if c < 0x80:
            i += 1
            continue
        var need: Int
        var lo = 0x80
        var hi = 0xBF
        if c >= 0xC2 and c <= 0xDF:
            need = 1
        elif c >= 0xE0 and c <= 0xEF:
            need = 2
            if c == 0xE0:
                lo = 0xA0
            elif c == 0xED:
                hi = 0x9F
        elif c >= 0xF0 and c <= 0xF4:
            need = 3
            if c == 0xF0:
                lo = 0x90
            elif c == 0xF4:
                hi = 0x8F
        else:
            return False
        if i + need >= n:
            return False
        var k = 1
        while k <= need:
            var d = Int(_byte(p, i + k))
            if k == 1:
                if d < lo or d > hi:
                    return False
            elif d < 0x80 or d > 0xBF:
                return False
            k += 1
        i += need + 1
    return True


@always_inline
def byte[c: StaticString]() -> UInt8:
    """The ASCII byte `c` as a compile-time constant. On the release
    compiler, `byte[":"]()` stays a call into the standard library at
    run time, even on a literal; `byte[":"]()` is folded."""
    comptime v = UInt8(ord(c))
    return v


comptime _TCHAR_LO = UInt64(0x03FF6CFA00000000)
"""RFC 9110 token characters below 64, one bit each: ! # $ % & ' * + - .
and the digits."""
comptime _TCHAR_HI = UInt64(0x57FFFFFFC7FFFFFE)
"""Token characters from 64 to 127: letters, ^ _ ` | ~."""


comptime _CLASS = (
    "000000000000000000000000000000000?01?1??>>??>??2??????????6>0>02"
    "2??????????????????????????4041?1??????????????????????????010?0"
    "0000000000000000000000000000000000000000000000000000000000000000"
    "0000000000000000000000000000000000000000000000000000000000000000"
)
"""Each byte's classes, one character each ('0' plus bits): _TOKEN, _PATH, _HOST,
_REG. The same sets as the masks here (tests/http/test_parser.mojo checks every
byte): one load a byte instead of a mask chosen and shifted."""
comptime _TOKEN = 1
comptime _PATH = 2
"""Path and query bytes, "%" aside (_PQ_LO, _PQ_HI)."""
comptime _HOST = 4
"""Authority bytes, "%" aside (_AUTH_LO, _AUTH_HI)."""
comptime _REG = 8
"""A host name's bytes, "%" aside (_REG_LO, _REG_HI)."""


@always_inline
def byte_class(c: UInt8) -> Int:
    """The classes of byte `c` (`_CLASS`)."""
    return Int(_byte(Int(_CLASS.ptr()), Int(c))) - 48


@always_inline
def _is_tchar(c: UInt8) -> Bool:
    """RFC 9110 token character."""
    return (byte_class(c) & _TOKEN) != 0


comptime _PQ_LO = UInt64(0xAFFFFFD200000000)
"""RFC 3986 path and query bytes below 64 (pchar, "/", "?"), "%" aside:
! $ & ' ( ) * + , - . / the digits : ; = ?"""
comptime _PQ_HI = UInt64(0x47FFFFFE87FFFFFF)
"""Path and query bytes from 64 to 127: @, letters, _ ~."""
comptime _AUTH_LO = UInt64(0x2FFF7FD200000000)
"""Authority bytes below 64 (host and port), "%" aside: the sub-delims,
- . the digits :"""
comptime _AUTH_HI = UInt64(0x47FFFFFEAFFFFFFE)
"""Authority bytes from 64 to 127: letters, [ ] _ ~ (no userinfo)."""
comptime _REG_LO = UInt64(0x2BFF7FD200000000)
"""RFC 3986 reg-name bytes below 64, "%" aside: the authority's without
":", which ends the name."""
comptime _REG_HI = UInt64(0x47FFFFFE87FFFFFE)
"""reg-name bytes from 64 to 127: the authority's without "[" and "]",
which only hold an IP literal."""


@always_inline
def _uri_bytes(p: Int, n: Int, cls: Int) -> Bool:
    """Whether the `n` bytes at `p` are all in the class `cls` (_PATH, _HOST), each "%"
    starting a triplet with two hex digits. Escapes are only checked, never
    decoded: "%2F" stays three bytes and not a separator."""
    var i = 0
    while i < n:
        var c = _byte(p, i)
        if (byte_class(c) & cls) != 0:
            i += 1
            continue
        if c != byte["%"]() or i + 2 >= n or _hex_value(_byte(p, i + 1)) < 0 or _hex_value(_byte(p, i + 2)) < 0:
            return False
        i += 3
    return True


def is_token(p: Int, n: Int) -> Bool:
    """Whether the `n` bytes at `p` are an RFC 9110 token: a field name."""
    if n == 0:
        return False
    for i in range(n):
        if not _is_tchar(_byte(p, i)):
            return False
    return True


def field_value_ok(p: Int, n: Int) -> Bool:
    """Whether the `n` bytes at `p` may be a field value (RFC 9110 5.5):
    visible ASCII, SP, HTAB and obs-text; no other control byte, nor DEL."""
    var i = 0
    while i + 8 <= n and printable8(load8(p + i)):
        i += 8
    while i < n:
        var c = _byte(p, i)
        if (c < SP and c != HTAB) or c == UInt8(127):
            return False
        i += 1
    return True


def sendable_value(p: Int, n: Int) -> Bool:
    """Whether a core may send the `n` bytes at `p` as a field value:
    `field_value_ok`, without leading or trailing SP or HTAB (RFC 9113
    8.2.1 refuses those; HTTP/1.1 would strip them), on either protocol."""
    if n > 0:
        var first = _byte(p, 0)
        var last = _byte(p, n - 1)
        if first == SP or first == HTAB or last == SP or last == HTAB:
            return False
    return field_value_ok(p, n)


def path_query_valid(p: Int, n: Int) -> Bool:
    """Whether the `n` bytes at `p` are a URI path and query (RFC 3986):
    ASCII, with anything else percent-encoded. Raw UTF-8, a fragment, a
    backslash or a malformed escape fails, over HTTP/1.1 and HTTP/2 alike."""
    return _uri_bytes(p, n, _PATH)


@always_inline
def _same(p: Int, n: Int, lit: StringSpan) -> Bool:
    """Exact comparison with an ASCII literal (methods are case-sensitive)."""
    if n != lit.byte_length():
        return False
    var q = Int(lit.unsafe_ptr())
    for i in range(n):
        if _byte(p, i) != _byte(q, i):
            return False
    return True


def is_head_method(p: Int, n: Int) -> Bool:
    """Whether the `n`-byte method at `p` is HEAD, whose response has no
    body. Exactly that: methods are case-sensitive (RFC 9110 9.1), and to a
    proxy in front "head" is some other method, whose response has one."""
    return _same(p, n, "HEAD")


def target_valid(p: Int, n: Int, method_p: Int, method_n: Int) -> Bool:
    """Whether a request target (RFC 9112 3.2) is well formed for its
    method: origin-form ("/" path and query), absolute-form (http or https,
    an authority, then path and query), "*" for OPTIONS, or authority-form
    for CONNECT. Views of it are text: ASCII is valid UTF-8."""
    if n == 0:
        return False
    if _same(method_p, method_n, "CONNECT"):
        return _byte(p, 0) != byte["/"]() and _uri_bytes(p, n, _HOST)
    var c = _byte(p, 0)
    if c == byte["/"]():
        return path_query_valid(p, n)
    if c == byte["*"]() and n == 1:
        return _same(method_p, method_n, "OPTIONS")
    var skip: Int
    if n > 7 and eq_ignore_case(p, 7, "http://"):
        skip = 7
    elif n > 8 and eq_ignore_case(p, 8, "https://"):
        skip = 8
    else:
        return False
    var a = skip
    while a < n and _byte(p, a) != byte["/"]() and _byte(p, a) != byte["?"]():
        a += 1
    if a == skip or not host_valid(p + skip, a - skip):
        return False  # (a host and perhaps a port, as a Host field: `Request.host` hands it on)
    return path_query_valid(p + a, n - a)


def _ip_literal(p: Int, n: Int) -> Bool:
    """Whether the `n` bytes at `p`, what an IP literal's brackets hold, are
    an IPv6 address or RFC 3986's IPvFuture: "v", hex digits, ".", then
    unreserved bytes, sub-delims and colons."""
    if n > 0 and _lower(_byte(p, 0)) == byte["v"]():
        var i = 1
        while i < n and _hex_value(_byte(p, i)) >= 0:
            i += 1
        if i == 1 or i + 1 >= n or _byte(p, i) != byte["."]():
            return False
        i += 1
        while i < n:
            var c = _byte(p, i)
            if (byte_class(c) & _REG) == 0 and c != COLON:
                return False
            i += 1
        return True
    # An address is hex digits, colons and a dotted tail's dots (RFC 3986
    # 3.2.2). Field values may hold any byte, so that much is settled here,
    # on the bytes, before they are anything's text.
    for i in range(n):
        var c = _byte(p, i)
        if _hex_value(c) < 0 and c != COLON and c != byte["."]():
            return False
    var address = Ipv6(0, 0)
    return parse_ipv6(
        StringSpan[ImmUntrackedOrigin](
            unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
                unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p),
                length=n,
            )
        ),
        address,
    )


@no_inline
def host_valid(p: Int, n: Int) -> Bool:
    """Whether the `n` bytes at `p` are a Host field's value, or an
    `:authority` (RFC 9110 7.2: `uri-host [ ":" port ]`): a name of
    unreserved bytes, sub-delims and escapes (an IPv4 address reads as
    one), or an IP literal in brackets; then perhaps a colon and digits.
    So no userinfo, path, list or space. Nor is it empty: an "http" URI has
    a host (RFC 9110 4.2.1), and a server with no name of its own has none
    to put in an empty one's place (RFC 9112 3.3). (The one empty Host the
    parser takes is beside an absolute-form target, whose authority is the
    request's host: `Request.host`.)

    Every request has one, nearly always a plain name and perhaps a port:
    that much is decided here, a table load a byte; an escape, a bracket or
    anything else goes to `_host_valid_rest`. Not inlined: in the parser's
    own frame these loops keep their pointers in memory and take twice the
    instructions a byte (bench/parse_cost.mojo)."""
    var i = 0
    while i < n and (byte_class(_byte(p, i)) & _REG) != 0:
        i += 1
    if i == n:
        return n > 0
    if i == 0 or _byte(p, i) != COLON:
        return _host_valid_rest(p, n, i)
    return _port_valid(p, n, i)


@always_inline
def _port_valid(p: Int, n: Int, at: Int) -> Bool:
    """Whether what follows the host, from `at`, is nothing, or a colon and
    digits (RFC 3986 3.2.3: `*DIGIT`, so perhaps none)."""
    if at == n:
        return True
    if _byte(p, at) != COLON:
        return False
    var i = at + 1
    while i < n:
        if _byte(p, i) - byte["0"]() > 9:
            return False
        i += 1
    return True


@no_inline
def _host_valid_rest(p: Int, n: Int, at: Int) -> Bool:
    """`host_valid`, for a value whose first `at` bytes are a name's and
    whose next is not: an escape in the name, or an IP literal."""
    var i = at
    if n > 0 and _byte(p, 0) == byte["["]():
        var close = 1
        while close < n and _byte(p, close) != byte["]"]():
            close += 1
        if close == n or not _ip_literal(p + 1, close - 1):
            return False
        i = close + 1
    else:
        while i < n:
            var c = _byte(p, i)
            if (byte_class(c) & _REG) != 0:
                i += 1
            elif c == byte["%"]() and i + 2 < n and _hex_value(_byte(p, i + 1)) >= 0 and _hex_value(_byte(p, i + 2)) >= 0:
                i += 3
            else:
                break
        if i == 0:
            return False
    return _port_valid(p, n, i)


def path_start(p: Int, n: Int, method_p: Int, method_n: Int) -> Int:
    """Where the path of an accepted target (`target_valid`) begins: 0 in
    origin-form and "*", after the authority in absolute-form, or -1 in
    CONNECT's authority-form, which has no path or query."""
    if n == 0 or _byte(p, 0) == byte["/"]():
        return 0
    if _same(method_p, method_n, "CONNECT"):
        return -1
    if _byte(p, 0) == byte["*"]():
        return 0
    var a = 7 if _byte(p, 4) == byte[":"]() else 8  # "http://" or "https://"
    while a < n and _byte(p, a) != byte["/"]() and _byte(p, a) != byte["?"]():
        a += 1
    return a


comptime _ONES = UInt64(0x0101010101010101)
comptime _HIGHS = UInt64(0x8080808080808080)


@always_inline
def load8(addr: Int) -> UInt64:
    """Eight bytes at `addr`, any alignment (one load once compiled)."""
    var w = UInt64(0)
    unsafe_memcpy(
        dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=w))),
        src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
        count=8,
    )
    return w


@always_inline
def load4(addr: Int) -> UInt32:
    """Four bytes at `addr`, any alignment."""
    var w = UInt32(0)
    unsafe_memcpy(
        dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=w))),
        src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
        count=4,
    )
    return w


@always_inline
def word_is(p: Int, n: Int, lit: StaticString) -> Bool:
    """Whether the `n` bytes at `p` are `lit` in any case. `lit` is lowercase letters
    and "-", four bytes or more; the bytes are a field's name or its value as the
    parser has passed them: no CR among them.

    Compared a word at a time with each byte's 0x20 bit set. That turns a capital into
    its small letter and no other byte into a letter, so a letter of `lit` is matched
    by its two cases alone; the one other byte it turns into "-" is CR."""
    if n != lit.byte_length():
        return False
    var q = Int(lit.unsafe_ptr())
    if n < 8:
        comptime case4 = UInt32(0x20202020)
        return (load4(p) | case4) == load4(q) and (load4(p + n - 4) | case4) == load4(q + n - 4)
    comptime case8 = UInt64(0x2020202020202020)
    var i = 0
    while i + 8 < n:
        if (load8(p + i) | case8) != load8(q + i):
            return False
        i += 8
    return (load8(p + n - 8) | case8) == load8(q + n - 8)


@always_inline
def _unprintable8(w: UInt64) -> UInt64:
    """The high bit of each of the eight bytes that isn't printable ASCII (0x20-0x7E):
    a control character (CR and LF among them), DEL, or a byte above 127. Word-at-a-time
    tests for a byte below 0x20, a byte equal to 0x7F, and a high bit. The lowest bit
    set is exact; a borrow can set one above it for a byte that is printable."""
    var below = (w - 0x20 * _ONES) & ~w
    var x = w ^ (0x7F * _ONES)
    var del_ = (x - _ONES) & ~x
    return (below | del_ | w) & _HIGHS


@always_inline
def printable8(w: UInt64) -> Bool:
    """Whether all eight bytes are printable ASCII (`_unprintable8` finds none)."""
    return _unprintable8(w) == 0


@always_inline
def has_byte8(w: UInt64, b: UInt8) -> Bool:
    """Whether any of the eight bytes equals `b`."""
    var x = w ^ (UInt64(b) * _ONES)
    return ((x - _ONES) & ~x & _HIGHS) != 0


@always_inline
def _lower(c: UInt8) -> UInt8:
    return c + 32 if c - byte["A"]() < 26 else c


def eq_ignore_case(p: Int, n: Int, lit: StringSpan) -> Bool:
    """Compare bytes at `p` (length `n`) to an ASCII literal, ignoring case."""
    if n != lit.byte_length():
        return False
    var l = lit.unsafe_ptr()
    var i = 0
    while i < n:
        if _lower(_byte(p, i)) != _lower(l[unsafe_offset=i]):
            return False
        i += 1
    return True


@always_inline
def _head_end_in(p: Int, at: Int, first: Int) -> Int:
    """The index just past a CRLFCRLF that starts at `first` or later and has both its
    LFs among the eight bytes at `at`; -1 if there's none.

    An LF with another two bytes on is all but unique to a terminator, so a line's own
    ending doesn't stop the search: the word is tested for that pair, and only a pair
    found is looked at byte by byte. (The test can flag a byte after an LF that isn't
    one; the bytes are compared before anything is returned.)"""
    var x = load8(p + at) ^ (UInt64(LF) * _ONES)
    var lf = (x - _ONES) & ~x & _HIGHS
    var pairs = lf & (lf >> 16)
    while pairs != 0:
        var k = at + (Int(count_trailing_zeros(pairs)) >> 3)  # LF here and at k + 2?
        if (
            k > first
            and _byte(p, k) == LF
            and _byte(p, k + 2) == LF
            and _byte(p, k - 1) == CR
            and _byte(p, k + 1) == CR
        ):
            return k + 3
        pairs &= pairs - 1
    return -1


@no_inline
def find_head_end(p: Int, len: Int, from_pos: Int) -> Int:
    """Index just past the first CRLFCRLF at or after `from_pos`, else -1.
    Callers pass the previous length minus 3 so bytes are scanned once."""
    var first = from_pos if from_pos > 0 else 0
    var i = first
    # Words six bytes apart: each holds every pair of LFs that begins in its first six.
    while i + 8 <= len:
        var end = _head_end_in(p, i, first)
        if end >= 0:
            return end
        i += 6
    if len >= 8 and len - 8 >= first:
        return _head_end_in(p, len - 8, first)  # the last word, over bytes already seen
    while i + 3 < len:
        if _byte(p, i) == CR and _byte(p, i + 1) == LF and _byte(p, i + 2) == CR and _byte(p, i + 3) == LF:
            return i + 4
        i += 1
    return -1


@no_inline
def _run_end(p: Int, i: Int, end: Int, cls: Int) -> Int:
    """The first index from `i` whose byte isn't in the class `cls`, or `end`.

    This and `_value_end` are functions of their own, never inlined, for their loops'
    sake: the head's parser has more values alive than the processor has registers,
    and a loop written inside it kept its counter in memory, read and written again
    for every byte (13 instructions a byte of a field's name on x86-64; here, 6)."""
    var table = Int(_CLASS.ptr())
    var k = i
    # The table's characters are "0" plus the class bits, and "0" has none of them.
    while k < end and (Int(_byte(table, Int(_byte(p, k)))) & cls) != 0:
        k += 1
    return k


@no_inline
def _value_end(p: Int, i: Int, end: Int) -> Int:
    """Where the field value from `i` ends: the index of its CR, `end` if it has none,
    or -1 at a byte no value may hold (a control other than HTAB, or DEL). Eight bytes
    at a time while they're plainly printable, then straight to the first that isn't,
    which is the CR unless the value has a tab or a byte above 127 in it."""
    var k = i
    while k + 8 <= end:
        var odd = _unprintable8(load8(p + k))
        if odd != 0:
            k += Int(count_trailing_zeros(odd)) >> 3
            break
        k += 8
    while k < end:
        var c = _byte(p, k)
        if c == CR:
            return k
        if (c < SP and c != HTAB) or c == UInt8(127):
            return -1
        k += 1
    return end


struct RequestHead(Movable):
    """Offsets (relative to the head's first byte) of a parsed request head."""

    var method_off: Int
    var method_len: Int
    var target_off: Int
    var target_len: Int
    var query_mark: Int
    """Where the target's `?` is, or its length if it has none; -1 until `Request` first
    needs it, since a path and each query parameter would otherwise look for it again."""
    var version_minor: Int
    var head_len: Int
    var headers: List[Int]
    """4 ints per field: name_off, name_len, value_off, value_len. Without storage
    until a head is parsed (`ready`, or the worker's pool: `BufPool.take_fields`),
    and again once the pool has it back: a connection waiting for a request holds
    none."""
    var content_length: Int
    """-1 if absent."""
    var chunked: Bool
    var keep_alive: Bool
    var expect_continue: Bool
    var upgrade_field: Bool
    """An Upgrade field came: `websocket.is_upgrade` looks no further without one."""

    def __init__(out self):
        self.method_off = 0
        self.method_len = 0
        self.target_off = 0
        self.target_len = 0
        self.query_mark = -1
        self.version_minor = 1
        self.head_len = 0
        self.headers = List[Int]()
        self.content_length = -1
        self.chunked = False
        self.keep_alive = True
        self.expect_continue = False
        self.upgrade_field = False

    @always_inline
    def reset(mut self):
        self.method_off = 0
        self.method_len = 0
        self.target_off = 0
        self.target_len = 0
        self.query_mark = -1
        self.version_minor = 1
        self.head_len = 0
        self.headers.clear()
        self.content_length = -1
        self.chunked = False
        self.keep_alive = True
        self.expect_continue = False
        self.upgrade_field = False

    @always_inline
    def ready(mut self):
        """Room for a head's fields before they are added: sixteen without growing."""
        if self.headers.capacity() == 0:
            self.headers.reserve(FIELDS_CAPACITY)

    @always_inline
    def header_count(self) -> Int:
        return len(self.headers) // 4

    def has_body(self) -> Bool:
        return self.chunked or self.content_length > 0


def _parse_decimal(p: Int, n: Int) -> Int:
    """Non-negative decimal of 1..18 digits, else -1."""
    if n == 0 or n > 18:
        return -1
    var v = 0
    var i = 0
    while i < n:
        var c = _byte(p, i)
        if c < byte["0"]() or c > byte["9"]():
            return -1
        v = v * 10 + Int(c - byte["0"]())
        i += 1
    return v


@always_inline
def _ows(c: UInt8) -> Bool:
    """Optional whitespace (RFC 9110 5.6.3): SP or HTAB."""
    return c == SP or c == HTAB


def _trim(p: Int, mut off: Int, mut n: Int):
    """Strip SP/HTAB from both ends of [off, off+n)."""
    while n > 0 and (_byte(p, off) == SP or _byte(p, off) == HTAB):
        off += 1
        n -= 1
    while n > 0 and (_byte(p, off + n - 1) == SP or _byte(p, off + n - 1) == HTAB):
        n -= 1


def _content_length_field(p: Int, off: Int, n: Int) -> Int:
    """Content-Length value; a comma list of identical values is accepted.
    Returns -1 if invalid or inconsistent."""
    var result = -1
    var i = 0
    while i <= n:
        var j = i
        while j < n and _byte(p, off + j) != byte[","]():
            j += 1
        var s = off + i
        var l = j - i
        _trim(p, s, l)
        var v = _parse_decimal(p + s, l)
        if v < 0 or (result >= 0 and v != result):
            return -1
        result = v
        i = j + 1
    return result


def _has_token(p: Int, off: Int, n: Int, token: StringSpan) -> Bool:
    """Whether a comma-separated field value contains `token` (any case)."""
    var i = 0
    while i <= n:
        var j = i
        while j < n and _byte(p, off + j) != byte[","]():
            j += 1
        var s = off + i
        var l = j - i
        _trim(p, s, l)
        if eq_ignore_case(p + s, l, token):
            return True
        i = j + 1
    return False


def _has_empty_element(p: Int, off: Int, n: Int) -> Bool:
    """Whether a comma-separated list has an element with nothing in it
    but white space: a leading or trailing comma, two in a row, or no
    element at all."""
    var blank = True
    for i in range(n):
        var c = _byte(p, off + i)
        if c == byte[","]():
            if blank:
                return True
            blank = True
        elif c != SP and c != HTAB:
            blank = False
    return blank


def _last_token_is(p: Int, off: Int, n: Int, token: StringSpan) -> Bool:
    """Whether the last element of a comma-separated list is `token`."""
    var j = n
    var i = n - 1
    while i >= 0 and _byte(p, off + i) != byte[","]():
        i -= 1
    var s = off + i + 1
    var l = j - (i + 1)
    _trim(p, s, l)
    return eq_ignore_case(p + s, l, token)


def parse_head(p: Int, len: Int, mut h: RequestHead) -> Int:
    """Parse a request head in [p, p+len).

    Returns the head length (> 0) when complete, 0 if more bytes are needed,
    or a negative HTTP status for a malformed request.
    """
    var end = find_head_end(p, len, 0)
    if end < 0:
        return 0
    return parse_complete_head(p, end, h)


comptime HeadPtr = Pointer[RequestHead, MutUntrackedOrigin]


def parse_complete_head(p: Int, end: Int, mut h: RequestHead) -> Int:
    """Parse the head at `p`, given that a CRLFCRLF ends at `end`: the head's
    own, or a later one (a caller that saw the bytes end with one needn't have
    looked for the first). The head ends at its blank line, wherever before
    `end` that is. Its length, or a negative status."""
    var n = parse_head_at(p, end, HeadPtr(unsafe_from_address=Int(Pointer(to=h))))
    _ = h.head_len  # the head is read after the call that wrote it (rule 8)
    return n


@no_inline
def parse_head_at(p: Int, end: Int, h: HeadPtr) -> Int:
    """`parse_complete_head` into the head at `h`: for one in a record of its own,
    as a connection's is. By its address, because Mojo 1.2 hands a struct
    that a function changes over one field at a time and takes it back the same way:
    fifteen values each way for a head, on both sides of the call, every request."""
    h[].reset()
    h[].ready()
    h[].head_len = end
    # ---- request line: method SP target SP HTTP/x.y CRLF
    var i = _run_end(p, 0, end, _TOKEN)
    if i == 0 or i >= end or _byte(p, i) != SP:
        return -400
    h[].method_off = 0
    h[].method_len = i
    i += 1
    var t0 = i
    # A path and query with no escape, as nearly every target is, is judged as it's
    # passed: path bytes from a "/" to the space. Anything else (an escape, another
    # form, CONNECT or OPTIONS with their own) is found first and judged whole.
    var judged = False
    if h[].method_len != 7 and i < end and _byte(p, i) == byte["/"]():
        i = _run_end(p, i, end, _PATH)
        judged = i < end and _byte(p, i) == SP
    if not judged:
        i = t0
        while i < end and _byte(p, i) != SP:
            i += 1
        if i == t0 or i >= end:
            return -400
        if not target_valid(p + t0, i - t0, p, h[].method_len):
            return -400
    h[].target_off = t0
    h[].query_mark = -1
    h[].target_len = i - t0
    i += 1
    # "HTTP/" DIGIT "." DIGIT CRLF
    if i + 10 > end:
        return -400
    if not (
        _byte(p, i) == byte["H"]() and _byte(p, i + 1) == byte["T"]()
        and _byte(p, i + 2) == byte["T"]() and _byte(p, i + 3) == byte["P"]()
        and _byte(p, i + 4) == byte["/"]() and _byte(p, i + 6) == byte["."]()
    ):
        return -400
    var major = _byte(p, i + 5)
    var minor = _byte(p, i + 7)
    if major < byte["0"]() or major > byte["9"]() or minor < byte["0"]() or minor > byte["9"]():
        return -400
    if _byte(p, i + 8) != CR or _byte(p, i + 9) != LF:
        return -400
    if major != byte["1"]():
        return -505
    h[].version_minor = 0 if minor == byte["0"]() else 1
    h[].keep_alive = h[].version_minor == 1
    i += 10

    # ---- header fields
    var host_count = 0
    var te_seen = False
    var te_chunked_last = False
    var cl_seen = False
    var conn_close = False
    var conn_keep_alive = False
    while i < end - 2:
        if _byte(p, i) == CR and _byte(p, i + 1) == LF:
            break  # the blank line, with more behind it
        # name
        var n0 = i
        i = _run_end(p, i, end, _TOKEN)
        if i == n0 or i >= end or _byte(p, i) != COLON:
            # Covers empty names, whitespace before the colon and folding.
            return -400
        var name_len = i - n0
        i += 1
        # value up to CRLF
        var v0 = i
        i = _value_end(p, i, end)
        if i < 0 or i + 1 >= end or _byte(p, i + 1) != LF:
            return -400
        var v_off = v0
        var v_len = i - v0
        # The one space after the colon, as nearly every field has; `_trim` for more.
        if v_len > 0 and _byte(p, v_off) == SP:
            v_off += 1
            v_len -= 1
        if v_len > 0 and (_ows(_byte(p, v_off)) or _ows(_byte(p, v_off + v_len - 1))):
            _trim(p, v_off, v_len)
        i += 2
        if h[].header_count() >= MAX_HEADERS:
            return -431
        h[].headers.append(n0)
        h[].headers.append(name_len)
        h[].headers.append(v_off)
        h[].headers.append(v_len)
        # framing / connection semantics
        # A length compared first, then a word or two (`word_is`): most
        # fields are none of these.
        if word_is(p + n0, name_len, "host"):
            host_count += 1
            var t = p + h[].target_off
            var after = 0
            if _byte(t, 0) != byte["/"]():  # (nearly never: one byte's test for the rest)
                after = path_start(t, h[].target_len, p + h[].method_off, h[].method_len)
            if after > 0:
                # An absolute-form target carries the authority, and a server
                # ignores the Host field it came with for it (RFC 9112
                # 3.2.2): the field reads as the target's authority from
                # here on, whichever host it named (none, often: it may be
                # empty here). So what reads the field, a handler or an
                # application behind the ASGI bridge, is told the host that
                # `TrustedHost` and the rest judged, never another. A value
                # that is no host at all is still an invalid field (3.2).
                if v_len != 0 and not host_valid(p + v_off, v_len):
                    return -400
                var scheme = 7 if _byte(t, 4) == byte[":"]() else 8
                var last = len(h[].headers)
                h[].headers[last - 2] = h[].target_off + scheme
                h[].headers[last - 1] = after - scheme
            elif not host_valid(p + v_off, v_len):
                return -400
        elif word_is(p + n0, name_len, "content-length"):
            var v = _content_length_field(p, v_off, v_len)
            if v < 0 or (cl_seen and v != h[].content_length):
                return -400
            cl_seen = True
            h[].content_length = v
        elif word_is(p + n0, name_len, "transfer-encoding"):
            if te_seen:
                return -400  # repeated field: chunked applied twice, or worse
            te_seen = True
            if _has_empty_element(p, v_off, v_len):
                # ", chunked" or "chunked,": a list a recipient may read as
                # "chunked" (RFC 9110 5.6.1) and a stricter one as nothing it
                # knows. A message's framing can't hang on that.
                return -400
            te_chunked_last = _last_token_is(p, v_off, v_len, "chunked")
            if te_chunked_last and not _only_token_is(p, v_off, v_len, "chunked"):
                return -501  # e.g. "gzip, chunked": we do not decode gzip
        elif word_is(p + n0, name_len, "connection"):
            # One option alone, as nearly always; a list is searched for each.
            if word_is(p + v_off, v_len, "keep-alive"):
                conn_keep_alive = True
            elif word_is(p + v_off, v_len, "close"):
                conn_close = True
            else:
                if _has_token(p, v_off, v_len, "close"):
                    conn_close = True
                if _has_token(p, v_off, v_len, "keep-alive"):
                    conn_keep_alive = True
        elif word_is(p + n0, name_len, "upgrade"):
            h[].upgrade_field = True
        elif word_is(p + n0, name_len, "expect"):
            if eq_ignore_case(p + v_off, v_len, "100-continue"):
                h[].expect_continue = True
            else:
                return -417
    if i > end - 2:
        return -400
    var stop = i + 2
    h[].head_len = stop

    if h[].version_minor == 1 and host_count != 1:
        return -400
    if te_seen:
        if cl_seen or h[].version_minor == 0:
            return -400
        if not te_chunked_last:
            return -501 if _looks_like_coding(p) else -400
        h[].chunked = True
        h[].content_length = -1
    if conn_close:
        h[].keep_alive = False
    elif h[].version_minor == 0 and conn_keep_alive:
        h[].keep_alive = True
    return stop


def _only_token_is(p: Int, off: Int, n: Int, token: StringSpan) -> Bool:
    var s = off
    var l = n
    _trim(p, s, l)
    return eq_ignore_case(p + s, l, token)


def _looks_like_coding(p: Int) -> Bool:
    # A Transfer-Encoding whose final coding is not chunked leaves the request
    # length undeterminable: 400 per RFC 9112 6.3. (Kept as a hook in case a
    # future version wants 501 for specific known codings.)
    return False


# --------------------------------------------------------------------------
# Chunked transfer coding (request bodies)
# --------------------------------------------------------------------------

comptime _CH_SIZE = 0
comptime _CH_SIZE_LF = 2
comptime _CH_DATA = 3
comptime _CH_DATA_CR = 4
comptime _CH_DATA_LF = 5
comptime _CH_TRAILER_START = 6
comptime _CH_TRAILER_LINE = 7
comptime _CH_TRAILER_LF = 8
comptime _CH_FINAL_LF = 9
comptime _CH_DONE = 10

# In a chunk extension, states of their own (`>= _X_BWS`), where its grammar
# is (RFC 9112 7.1.1):
#   chunk-ext = *( BWS ";" BWS chunk-ext-name [ BWS "=" BWS chunk-ext-val ] )
# a name is a token and a value a token or a quoted string. An extension is
# dropped, but only one that reads as one: a size line two parsers could cut
# differently (a bare ";", a byte no token has, white space with nothing
# after it) is refused.
comptime _X_BWS = 11
"""White space after the size, a name's value or a quoted string: more of
it, or the ";" it must lead to."""
comptime _X_NAME0 = 12
"""After ";": white space, then a name must start."""
comptime _X_NAME = 13
comptime _X_NAME_BWS = 14
"""White space after a name: "=" or ";" follows."""
comptime _X_VAL0 = 15
"""After "=": white space, then a token or a quoted string must start."""
comptime _X_VAL = 16
comptime _X_QUOTED = 17
comptime _X_QPAIR = 18
"""In a quoted string, after a backslash."""
comptime _X_AFTER = 19
"""After a quoted string's closing quote."""
comptime _X_LOOSE = 20
"""A response's extension (`unfold`: the client's and the proxy's decoder):
dropped up to the line's end whatever it holds but a control character. A
request's is held to the grammar because another server may read the same
bytes; a response is read by this code alone, and servers are not all strict."""


@always_inline
def _hex_value(c: UInt8) -> Int:
    if c >= byte["0"]() and c <= byte["9"]():
        return Int(c - byte["0"]())
    var l = _lower(c)
    if l >= byte["a"]() and l <= byte["f"]():
        return Int(l - byte["a"]()) + 10
    return -1


comptime _MAX_TRAILERS = 32
comptime _MAX_SIZE_DIGITS = 15
comptime _MAX_CHUNK_EXT = 8192
"""The most bytes of extension one chunk's size line may carry. They are
read and dropped; a line with no limit is one that need never end."""


comptime _FORBIDDEN_TRAILERS: List[StaticString] = [
    "content-length", "transfer-encoding", "host", "connection", "trailer", "expect", "upgrade",
    "authorization", "proxy-authorization", "content-encoding", "content-type", "content-range",
]
"""Fields that may not be trailers (RFC 9110 6.5.1: framing, routing,
control, authentication and content fields)."""


def _forbidden_trailer(name: List[UInt8]) -> Bool:
    for f in materialize[_FORBIDDEN_TRAILERS]():
        if len(name) == f.byte_length():
            var same = True
            for i in range(len(name)):
                if name[i] != f.as_bytes()[i]:
                    same = False
                    break
            if same:
                return True
    return False


struct ChunkedDecoder(Movable):
    """Incremental in-place decoder: data bytes are moved down to form one
    contiguous body starting at `dst`; framing bytes are dropped.

    Trailer lines are checked as field lines, then dropped. A line
    beginning with white space, an obsolete fold, is refused, unless
    `unfold` (the outbound client's responses: RFC 9112 5.2 asks a user
    agent to unfold). Then it continues the field before it, checked as
    part of its value."""

    var state: Int
    var remaining: Int
    var size_line: Int
    """How much of the current chunk's size line has been read: its digits,
    as many as there are; and once past them, `_MAX_SIZE_DIGITS` and its
    extension's bytes."""
    var body_len: Int
    var trailer_bytes: Int
    var trailer_name: Int
    """The current trailer line's name length so far; -1 past its colon."""
    var name: List[UInt8]
    """That name, in lower case (checked against `_FORBIDDEN_TRAILERS`)."""
    var trailers: Int
    var unfold: Bool

    def __init__(out self, unfold: Bool = False):
        self.state = _CH_SIZE
        self.remaining = 0
        self.size_line = 0
        self.body_len = 0
        self.trailer_bytes = 0
        self.trailer_name = 0
        self.name = List[UInt8]()
        self.trailers = 0
        self.unfold = unfold

    def reset(mut self):
        self.state = _CH_SIZE
        self.remaining = 0
        self.size_line = 0
        self.body_len = 0
        self.trailer_bytes = 0
        self.trailer_name = 0
        self.name.clear()
        self.trailers = 0

    @always_inline
    def done(self) -> Bool:
        return self.state == _CH_DONE

    def feed(mut self, p: Int, dst: Int, from_pos: Int, end: Int, max_body: Int) -> Int:
        """Decode bytes [from_pos, end) of the buffer at `p`, writing data to
        `p + dst + body_len`. Returns the new read position, or a negative
        HTTP status (-400 malformed, -413 too large). `dst` must not be ahead
        of the read position (in-place decoding only moves bytes down)."""
        var i = from_pos
        var bp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p)
        while i < end and self.state != _CH_DONE:
            var c = bp[unsafe_offset=i]
            if self.state == _CH_SIZE:
                var v = _hex_value(c)
                if v >= 0:
                    self.size_line += 1
                    if self.size_line > _MAX_SIZE_DIGITS:
                        # Sixteen hex digits name no chunk anyone sends (an
                        # exabyte and up): the line is malformed. A size that
                        # fits and passes the body's limit is the 413, below.
                        return -400
                    self.remaining = self.remaining * 16 + v
                    i += 1
                elif self.size_line == 0:
                    return -400
                elif c == byte[";"]() or c == SP or c == HTAB:
                    if self.unfold:
                        self.state = _X_LOOSE
                    else:
                        self.state = _X_NAME0 if c == byte[";"]() else _X_BWS
                    self.size_line = _MAX_SIZE_DIGITS
                    i += 1
                elif c == CR:
                    self.state = _CH_SIZE_LF
                    i += 1
                else:
                    return -400
            elif self.state >= _X_BWS:
                # A chunk extension is read as its grammar has it and dropped;
                # it may not go on for ever.
                var x = self.state
                var ws = c == SP or c == HTAB
                if c == CR and (x == _X_NAME or x == _X_VAL or x == _X_AFTER or x == _X_LOOSE):
                    self.state = _CH_SIZE_LF  # after a name, a value or a quoted string
                elif x == _X_LOOSE:
                    if (c < SP and c != HTAB) or c == UInt8(127):
                        return -400
                elif x == _X_BWS:
                    if c == byte[";"]():
                        self.state = _X_NAME0
                    elif not ws:
                        return -400
                elif x == _X_NAME0:
                    if _is_tchar(c):
                        self.state = _X_NAME
                    elif not ws:
                        return -400  # (a bare ";" ends here, at the CR)
                elif x == _X_NAME or x == _X_NAME_BWS:
                    if c == byte["="]():
                        self.state = _X_VAL0
                    elif c == byte[";"]():
                        self.state = _X_NAME0
                    elif ws:
                        self.state = _X_NAME_BWS
                    elif x == _X_NAME_BWS or not _is_tchar(c):
                        return -400
                elif x == _X_VAL0:
                    if c == byte['"']():
                        self.state = _X_QUOTED
                    elif _is_tchar(c):
                        self.state = _X_VAL
                    elif not ws:
                        return -400
                elif x == _X_VAL:
                    if c == byte[";"]():
                        self.state = _X_NAME0
                    elif ws:
                        self.state = _X_BWS
                    elif not _is_tchar(c):
                        return -400
                elif x == _X_QUOTED:
                    if c == byte['"']():
                        self.state = _X_AFTER
                    elif c == byte["\\"]():
                        self.state = _X_QPAIR
                    elif (c < SP and c != HTAB) or c == UInt8(127):
                        return -400
                elif x == _X_QPAIR:
                    if (c < SP and c != HTAB) or c == UInt8(127):
                        return -400
                    self.state = _X_QUOTED
                elif c == byte[";"]():  # _X_AFTER
                    self.state = _X_NAME0
                elif ws:
                    self.state = _X_BWS
                else:
                    return -400
                if self.state != _CH_SIZE_LF:  # (the line's CR is not the extension's)
                    self.size_line += 1
                    if self.size_line > _MAX_SIZE_DIGITS + _MAX_CHUNK_EXT:
                        return -400
                i += 1
            elif self.state == _CH_SIZE_LF:
                if c != LF:
                    return -400
                i += 1
                if self.remaining == 0:
                    self.state = _CH_TRAILER_START
                else:
                    if self.body_len + self.remaining > max_body:
                        return -413
                    self.state = _CH_DATA
            elif self.state == _CH_DATA:
                var n = end - i
                if n > self.remaining:
                    n = self.remaining
                var to = dst + self.body_len
                if to != i:
                    var k = 0
                    while k < n:
                        bp[unsafe_offset=to + k] = bp[unsafe_offset=i + k]
                        k += 1
                self.body_len += n
                self.remaining -= n
                i += n
                if self.remaining == 0:
                    self.state = _CH_DATA_CR
            elif self.state == _CH_DATA_CR:
                if c != CR:
                    return -400
                self.state = _CH_DATA_LF
                i += 1
            elif self.state == _CH_DATA_LF:
                if c != LF:
                    return -400
                self.state = _CH_SIZE
                self.size_line = 0
                i += 1
            elif self.state == _CH_TRAILER_START:
                # Either the final CRLF or a trailer field line: checked as
                # a field line (a token, a colon, a value), then ignored.
                if c == CR:
                    self.state = _CH_FINAL_LF
                    i += 1
                elif self.unfold and (c == SP or c == HTAB):
                    if self.trailers == 0:
                        return -400  # a continuation of nothing
                    self.state = _CH_TRAILER_LINE
                    self.trailer_name = -1  # more of the last field's value
                else:
                    self.trailers += 1
                    if self.trailers > _MAX_TRAILERS:
                        return -431
                    self.state = _CH_TRAILER_LINE
                    self.trailer_name = 0
                    self.name.clear()
            elif self.state == _CH_TRAILER_LINE:
                self.trailer_bytes += 1
                if self.trailer_bytes > 8192:
                    return -431
                if c == CR:
                    if self.trailer_name >= 0:
                        return -400  # no colon
                    self.state = _CH_TRAILER_LF
                elif self.trailer_name >= 0:
                    if c == COLON and self.trailer_name > 0:
                        if _forbidden_trailer(self.name):
                            return -400
                        self.trailer_name = -1
                    elif _is_tchar(c):
                        self.trailer_name += 1
                        self.name.append(_lower(c))
                    else:
                        return -400
                elif (c < SP and c != HTAB) or c == UInt8(127):
                    return -400
                i += 1
            elif self.state == _CH_TRAILER_LF:
                if c != LF:
                    return -400
                self.state = _CH_TRAILER_START
                i += 1
            elif self.state == _CH_FINAL_LF:
                if c != LF:
                    return -400
                self.state = _CH_DONE
                i += 1
        return i


def parse_decimal(p: Int, n: Int, mut ok: Bool) -> Int:
    """The decimal integer in the `n` bytes at `p`, with an optional minus sign and
    any spaces around it; `ok` false if that isn't what's there, or it's over 18 digits."""
    var bp = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)
    var i = 0
    var j = n
    while i < j and _is_blank(bp[unsafe_offset=i]):
        i += 1
    while j > i and _is_blank(bp[unsafe_offset=j - 1]):
        j -= 1
    var negative = i < j and bp[unsafe_offset=i] == byte["-"]()
    if negative:
        i += 1
    ok = i < j and j - i <= 18
    if not ok:
        return 0
    var value = 0
    while i < j:
        var d = Int(bp[unsafe_offset=i]) - 48
        if d < 0 or d > 9:
            ok = False
            return 0
        value = value * 10 + d
        i += 1
    return -value if negative else value


@always_inline
def _is_blank(b: UInt8) -> Bool:
    return b == 32 or b == 9 or b == 13 or b == 10


def query_value(p: Int, n: Int, name: Int, name_len: Int, mut at: Int, mut length: Int) -> Bool:
    """The last value of the parameter `name` in the `n`-byte query at `p`, as it came:
    its offset and length, or False if it isn't there."""
    var bp = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)
    var np = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=name)
    var found = False
    var i = 0
    while i < n:
        var start = i
        while i < n and bp[unsafe_offset=i] != byte["&"]():
            i += 1
        var value = start + name_len
        if i >= value and (i == value or bp[unsafe_offset=value] == byte["="]()):
            var same = True
            for k in range(name_len):
                if bp[unsafe_offset=start + k] != np[unsafe_offset=k]:
                    same = False
                    break
            if same:
                found = True
                at = value + 1 if i > value else value
                length = i - at
        i += 1
    return found
