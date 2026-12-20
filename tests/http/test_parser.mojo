# Request-head parsing and chunked decoding (RFC 9112 framing rules).

from std.testing import assert_equal, assert_true, assert_false, TestSuite

from mojo_http.http.ascii import same_ascii
from mojo_http.http.parser import (
    ChunkedDecoder,
    RequestHead,
    _is_tchar,
    byte,
    eq_ignore_case,
    find_head_end,
    has_byte8,
    load8,
    word_is,
    parse_complete_head,
    parse_head,
    path_query_valid,
    printable8,
    query_value,
)


def parse(s: String, mut h: RequestHead) -> Int:
    var n = parse_head(Int(s.unsafe_ptr()), s.byte_length(), h)
    _ = s  # keep the bytes alive across the address-based call
    return n


def field(s: String, off: Int, n: Int) -> String:
    return String(s[byte=off : off + n])


def _query(s: StringSpan, key: StringSpan) -> String:
    var at = 0
    var n = 0
    if not query_value(Int(s.unsafe_ptr()), s.byte_length(), Int(key.unsafe_ptr()), key.byte_length(), at, n):
        return "absent"
    return String(s[byte=at : at + n])


def test_query_last_value_and_empty_fields() raises:
    assert_equal(_query("a=1&other&r=2&a=3&", "a"), "3")
    assert_equal(_query("a=1&a", "a"), "")
    assert_equal(_query("a=1&a=", "a"), "")
    assert_equal(_query("a=%26=%3D&aa=2&", "a"), "%26=%3D")
    assert_equal(_query("=1&", ""), "1")
    assert_equal(_query("=1&&", ""), "")
    assert_equal(_query("a&&b", ""), "")
    assert_equal(_query("", ""), "absent")
    assert_equal(_query("aaa&a=b", "aa"), "absent")


def test_ascii_comparison() raises:
    # Include punctuation and bytes with their top bit set. Folding by
    # setting bit 5 unconditionally would equate some distinct tokens.
    var a = List[UInt8](length=16, fill=0)
    var b = List[UInt8](length=16, fill=0)
    for x in range(256):
        a[7] = UInt8(x)
        var lower = x + 32 if 65 <= x <= 90 else x
        for y in range(256):
            b[7] = UInt8(y)
            var folded = y + 32 if 65 <= y <= 90 else y
            assert_equal(same_ascii(a.unsafe_ptr(), b.unsafe_ptr(), 16), lower == folded)
            assert_equal(same_ascii[True](a.unsafe_ptr(), b.unsafe_ptr(), 16), lower == y)
    assert_true(eq_ignore_case(0, 0, ""))
    for n in range(1, 50):
        var name = String()
        var other = String()
        for _ in range(n):
            name += "A"
            other += "a"
        assert_true(eq_ignore_case(Int(name.unsafe_ptr()), n, other))
        for i in range(n):
            a = List[UInt8](length=n, fill=65)
            a[i] = 66
            assert_false(eq_ignore_case(Int(a.unsafe_ptr()), n, other))
            _ = len(a)
        _ = name^
    _ = a^


def test_simple_get() raises:
    var h = RequestHead()
    var req = String("GET /index.html?x=1 HTTP/1.1\r\nHost: example.com\r\nAccept:   */*  \r\n\r\n")
    var n = parse(req, h)
    assert_equal(n, req.byte_length())
    assert_equal(field(req, h.method_off, h.method_len), "GET")
    assert_equal(field(req, h.target_off, h.target_len), "/index.html?x=1")
    assert_equal(h.version_minor, 1)
    assert_true(h.keep_alive)
    assert_false(h.has_body())
    assert_equal(h.header_count(), 2)
    # values are trimmed of optional whitespace
    assert_equal(field(req, h.headers[6], h.headers[7]), "*/*")


def test_incomplete_needs_more() raises:
    var h = RequestHead()
    assert_equal(parse("GET / HTTP/1.1\r\nHost: a\r\n", h), 0)
    assert_equal(parse("GET / HTTP/1.1\r\nHost: a\r\n\r", h), 0)
    assert_equal(parse("", h), 0)


def test_pipelined_head_length() raises:
    var h = RequestHead()
    var one = String("GET /a HTTP/1.1\r\nHost: a\r\n\r\n")
    var two = one + "GET /b HTTP/1.1\r\nHost: a\r\n\r\n"
    assert_equal(parse(two, h), one.byte_length())


def test_host_rules() raises:
    var h = RequestHead()
    assert_equal(parse("GET / HTTP/1.1\r\n\r\n", h), -400)  # 1.1 needs Host
    assert_equal(parse("GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n", h), -400)
    assert_true(parse("GET / HTTP/1.0\r\n\r\n", h) > 0)  # 1.0 may omit it


def test_host_values() raises:
    """A Host is `uri-host [ ":" port ]` (RFC 9110 7.2): a name, an IPv4
    address or a bracketed IP literal, then perhaps a colon and digits.
    Anything else is answered 400 (RFC 9112 3.2)."""
    var h = RequestHead()
    for good in [
        "a", "example.com", "EXAMPLE.com", "example.com:8080", "localhost:8080", "example.com:",
        "127.0.0.1", "127.0.0.1:80", "a-b.c_d~e", "xn--bcher-kva.example", "caf%C3%A9.example", "a!$&'()*+,;=b",
        "[::1]", "[::1]:8080", "[2001:db8::1]:443", "[::ffff:192.0.2.1]", "[v1.fe80::a+en1]",
    ]:
        assert_true(parse(String("GET / HTTP/1.1\r\nHost: ", good, "\r\n\r\n"), h) > 0, good)
    for bad in [
        "", "one two", "exa mple.com", "a, b", "a,\tb", "user@example.com", "example.com/path", "http://example.com",
        "example.com:bad", "example.com:80:80", "example.com:8 0", ":80", "::1",
        "[invalid", "[::1", "[::1]x", "[::1]:x", "[]", "[:::1]", "[1.2.3.4]", "[fe80::1%25eth0]", "[v1.]", "[v.a]", "[vz.a]",
        "a%", "a%2", "a%zz", "café.example", "a\\b", "a#b", "a?b", 'a"b', "<a>",
    ]:
        assert_equal(parse(String("GET / HTTP/1.1\r\nHost: ", bad, "\r\n\r\n"), h), -400, bad)
    # HTTP/1.0 may leave it out, but one that is there is held to the same rule.
    assert_equal(parse("GET / HTTP/1.0\r\nHost: one two\r\n\r\n", h), -400)
    assert_true(parse("GET / HTTP/1.0\r\nHost: example.com\r\n\r\n", h) > 0)


def test_host_literal_of_any_bytes() raises:
    """What a Host's brackets hold is a field value's bytes: any of them
    (RFC 9110 5.5 lets a value carry obs-text). Every byte in each place of
    an address is answered, and none that isn't an address's is taken."""
    var h = RequestHead()
    var refused = 0
    var taken = 0
    for x in range(256):
        if x == 0x0A or x == 0x0D or x == 0x5D:
            continue  # the line's end, and the bracket's
        for shape in range(5):
            var req = List[UInt8]()
            req.extend("GET / HTTP/1.1\r\nHost: [".as_bytes())
            if shape == 0:
                req.append(UInt8(x))
                req.extend(".]".as_bytes())
            elif shape == 1:
                req.extend("::".as_bytes())
                req.append(UInt8(x))
                req.extend(".1]".as_bytes())
            elif shape == 2:
                req.extend("1:".as_bytes())
                req.append(UInt8(x))
                req.extend(".2.3.4]:80".as_bytes())
            elif shape == 3:
                req.extend("::ffff:1.2.3.".as_bytes())
                req.append(UInt8(x))
                req.extend("]".as_bytes())
            else:
                req.extend("::".as_bytes())
                req.append(UInt8(x))
                req.extend("]".as_bytes())
            req.extend("\r\n\r\n".as_bytes())
            var n = parse_head(Int(req.unsafe_ptr()), len(req), h)
            if n == -400:
                refused += 1
            else:
                assert_equal(n, len(req), String("byte ", x, " shape ", shape))
                taken += 1
                # Only a digit ends an IPv4 tail, only a hex digit a group.
                assert_true(x < 0x80, String("byte ", x, " shape ", shape))
            _ = len(req)  # keep the bytes alive across the address-based call
    # Shape 3 takes the ten digits; shape 4 the twenty-two hex digits; shape
    # 1 the digits too ("::7.1" is no address: three numbers short).
    assert_equal(taken, 10 + 22)
    assert_equal(refused, 253 * 5 - 32)


def test_connection_semantics() raises:
    var h = RequestHead()
    _ = parse("GET / HTTP/1.0\r\n\r\n", h)
    assert_false(h.keep_alive)
    _ = parse("GET / HTTP/1.0\r\nConnection: Keep-Alive\r\n\r\n", h)
    assert_true(h.keep_alive)
    _ = parse("GET / HTTP/1.1\r\nHost: a\r\nConnection: upgrade, close\r\n\r\n", h)
    assert_false(h.keep_alive)
    _ = parse("GET / HTTP/1.1\r\nHost: a\r\n\r\n", h)
    assert_true(h.keep_alive)
    # One option alone, in any case and with space about it; near misses are neither.
    _ = parse("GET / HTTP/1.1\r\nHost: a\r\nConnection:  CLOSE \t\r\n\r\n", h)
    assert_false(h.keep_alive)
    _ = parse("GET / HTTP/1.0\r\nConnection: KEEP-alive\r\n\r\n", h)
    assert_true(h.keep_alive)
    _ = parse("GET / HTTP/1.0\r\nConnection: keep_alive\r\n\r\n", h)
    assert_false(h.keep_alive)
    _ = parse("GET / HTTP/1.0\r\nConnection: keep-alive, close\r\n\r\n", h)
    assert_false(h.keep_alive)
    _ = parse("GET / HTTP/1.1\r\nHost: a\r\nConnection: closed\r\n\r\n", h)
    assert_true(h.keep_alive)
    _ = parse("GET / HTTP/1.1\r\nHost: a\r\nConnection: clos\x45\r\n\r\n", h)
    assert_false(h.keep_alive)


def test_malformed_lines() raises:
    var h = RequestHead()
    # whitespace between field name and colon
    assert_equal(parse("GET / HTTP/1.1\r\nHost : a\r\n\r\n", h), -400)
    # obsolete line folding
    assert_equal(parse("GET / HTTP/1.1\r\nHost: a\r\nX: 1\r\n  2\r\n\r\n", h), -400)
    # bare LF inside the head
    assert_equal(parse("GET / HTTP/1.1\r\nHost: a\nX: 1\r\n\r\n", h), -400)
    # bare CR inside a value
    assert_equal(parse("GET / HTTP/1.1\r\nHost: a\rb\r\n\r\n", h), -400)
    # control character in a value
    assert_equal(parse("GET / HTTP/1.1\r\nHost: a\x01\r\n\r\n", h), -400)
    # bad method / missing parts
    assert_equal(parse("G(T / HTTP/1.1\r\nHost: a\r\n\r\n", h), -400)
    assert_equal(parse("GET  HTTP/1.1\r\nHost: a\r\n\r\n", h), -400)
    assert_equal(parse("GET /\r\nHost: a\r\n\r\n", h), -400)
    assert_equal(parse("GET / HTTX/1.1\r\nHost: a\r\n\r\n", h), -400)


def target_ok(method: String, target: String) -> Bool:
    var h = RequestHead()
    return parse(String(method, " ", target, " HTTP/1.1\r\nHost: a\r\n\r\n"), h) > 0


def test_target_forms() raises:
    # Origin-form: ASCII path and query (RFC 3986), valid percent triplets.
    assert_true(target_ok("GET", "/a/b;c=d?x=1&y=/?:@!$'()*+,~"))
    assert_true(target_ok("GET", "/caf%C3%A9%2f"))
    assert_false(target_ok("GET", "/a%2"))
    assert_false(target_ok("GET", "/a%g0"))
    for bad in ["/a#b", "/a\\b", "/[x]", "/a|b", "/a{b}", "/a^b", "/a`b", '/a"b', "/a<b>"]:
        assert_false(target_ok("GET", bad), bad)
    # Absolute-form: http or https, a host and port, then path and query.
    assert_true(target_ok("GET", "http://example.test/a?b"))
    assert_true(target_ok("GET", "HTTPS://[::1]:8443"))
    assert_false(target_ok("GET", "http:///a"))
    assert_false(target_ok("GET", "http://user@example.test/"))
    assert_false(target_ok("GET", "ftp://example.test/"))
    assert_false(target_ok("GET", "a/b"))
    # "*" is for OPTIONS; authority-form for CONNECT. Methods are exact.
    assert_true(target_ok("OPTIONS", "*"))
    assert_false(target_ok("GET", "*"))
    assert_false(target_ok("options", "*"))
    assert_false(target_ok("OPTIONS", "**"))
    assert_true(target_ok("CONNECT", "example.test:443"))
    assert_false(target_ok("CONNECT", "/example.test:443"))
    assert_false(target_ok("CONNECT", "example.test/a"))


def test_a_target_judged_as_it_is_scanned_is_judged_as_whole() raises:
    # Every byte in a path: the request is taken exactly when the target is a valid
    # path and query, whichever way the parser came to judge it (a seven-letter
    # method's is found first, then judged).
    for method in ["GET", "OPTIONS"]:
        for c in range(256):
            var req = List[UInt8]()
            req.extend(method.as_bytes())
            req.extend(" /a".as_bytes())
            req.append(UInt8(c))
            req.extend("z HTTP/1.1\r\nHost: a\r\n\r\n".as_bytes())
            var at = method.byte_length() + 1
            var want = path_query_valid(Int(req.unsafe_ptr()) + at, 4)
            var h = RequestHead()
            var got = parse_head(Int(req.unsafe_ptr()), len(req), h)
            assert_equal(got > 0, want, String(method, " byte ", c))
            if got > 0:
                assert_equal(h.target_off, at)
                assert_equal(h.target_len, 4)
            _ = req^  # alive until here: the parser was given its address
    assert_true(target_ok("OPTIONS", "/a?b"))
    assert_true(target_ok("GET", "/a%41z"))
    assert_false(target_ok("GET", "/a%4"))
    assert_false(target_ok("GET", "/a z"))


def _name_cases(lit: StaticString) raises:
    var n = lit.byte_length()
    var l = lit.unsafe_ptr()
    var buf = List[UInt8](length=n + 1, fill=UInt8(0x61))
    for i in range(n):
        buf[i] = l[unsafe_offset=i]
    var p = Int(buf.unsafe_ptr())
    assert_true(word_is(p, n, lit), lit)
    assert_false(word_is(p, n - 1, lit), lit)
    assert_false(word_is(p, n + 1, lit), lit)
    # Every token character in every place: only the letter's own two cases match.
    for i in range(n):
        var own = Int(l[unsafe_offset=i])
        for c in range(256):
            if not _is_tchar(UInt8(c)):
                continue
            buf[i] = UInt8(c)
            var lower = c + 32 if c >= 0x41 and c <= 0x5A else c
            assert_equal(word_is(p, n, lit), lower == own, String(lit, " place ", i, " byte ", c))
        buf[i] = UInt8(own)
    for i in range(n):
        var c = Int(buf[i])
        buf[i] = UInt8(c - 32 if c >= 0x61 and c <= 0x7A else c)
    assert_true(word_is(p, n, lit), lit)
    _ = buf^  # alive until here: `p` is its address


def test_framing_fields_are_known_in_any_case_and_nothing_else_is() raises:
    _name_cases("host")
    _name_cases("expect")
    _name_cases("upgrade")
    _name_cases("connection")
    _name_cases("content-length")
    _name_cases("transfer-encoding")
    var h = RequestHead()
    assert_true(parse("GET / HTTP/1.1\r\nHOST: a\r\n\r\n", h) > 0)
    assert_equal(parse("GET / HTTP/1.1\r\nhOsT: a\r\nHoSt: b\r\n\r\n", h), -400)
    assert_true(parse("POST / HTTP/1.1\r\nHost: a\r\nCONTENT-LENGTH: 5\r\n\r\n", h) > 0)
    assert_equal(h.content_length, 5)
    assert_true(parse("POST / HTTP/1.1\r\nHost: a\r\ntransfer-ENCODING: chunked\r\n\r\n", h) > 0)
    assert_true(h.chunked)
    assert_true(parse("GET / HTTP/1.1\r\nHost: a\r\nCONNECTION: close\r\n\r\n", h) > 0)
    assert_false(h.keep_alive)
    assert_true(parse("GET / HTTP/1.1\r\nHost: a\r\nUPGRADE: x\r\n\r\n", h) > 0)
    assert_true(h.upgrade_field)
    assert_equal(parse("POST / HTTP/1.1\r\nHost: a\r\nEXPECT: teapot\r\n\r\n", h), -417)
    # A name that only looks like one is another field: no length, no body.
    assert_true(parse("POST / HTTP/1.1\r\nHost: a\r\nContent_Length: 5\r\n\r\n", h) > 0)
    assert_equal(h.content_length, -1)
    assert_false(h.has_body())
    assert_true(parse("POST / HTTP/1.1\r\nHost: a\r\nTransfer.Encoding: chunked\r\n\r\n", h) > 0)
    assert_false(h.chunked)


def test_versions() raises:
    var h = RequestHead()
    assert_equal(parse("GET / HTTP/2.0\r\nHost: a\r\n\r\n", h), -505)
    assert_true(parse("GET / HTTP/1.9\r\nHost: a\r\n\r\n", h) > 0)
    assert_equal(h.version_minor, 1)


def test_content_length_rules() raises:
    var h = RequestHead()
    assert_true(parse("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\n", h) > 0)
    assert_equal(h.content_length, 5)
    assert_true(h.has_body())
    assert_true(parse("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\n", h) > 0)
    assert_true(parse("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5, 5\r\n\r\n", h) > 0)
    assert_equal(parse("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\n", h), -400)
    assert_equal(parse("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5, 6\r\n\r\n", h), -400)
    assert_equal(parse("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: +5\r\n\r\n", h), -400)
    assert_equal(parse("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: -1\r\n\r\n", h), -400)
    assert_equal(parse("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 0x10\r\n\r\n", h), -400)
    assert_equal(parse("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 99999999999999999999\r\n\r\n", h), -400)


def test_transfer_encoding_rules() raises:
    var h = RequestHead()
    assert_true(parse("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: Chunked\r\n\r\n", h) > 0)
    assert_true(h.chunked)
    assert_equal(h.content_length, -1)
    # smuggling vectors
    assert_equal(parse("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n", h), -400)
    assert_equal(parse("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n", h), -400)
    assert_equal(parse("POST / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n", h), -400)
    # codings we do not implement / cannot frame
    assert_equal(parse("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip, chunked\r\n\r\n", h), -501)
    # A list with an empty element is no framing to act on, with or without a length beside it.
    for value in [", chunked", "chunked,", "chunked, ", ",chunked", "gzip,, chunked", " , ", ","]:
        assert_equal(parse(String("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: ", value, "\r\n\r\n"), h), -400, value)
        assert_equal(parse(String("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: ", value, "\r\nContent-Length: 23\r\n\r\n"), h), -400, value)
    assert_true(parse("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding:  chunked \r\n\r\n", h) > 0)
    assert_equal(parse("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip\r\n\r\n", h), -400)


def test_expect() raises:
    var h = RequestHead()
    _ = parse("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\nExpect: 100-continue\r\n\r\n", h)
    assert_true(h.expect_continue)
    assert_equal(parse("POST / HTTP/1.1\r\nHost: a\r\nExpect: teapot\r\n\r\n", h), -417)


def test_too_many_headers() raises:
    var h = RequestHead()
    var req = String("GET / HTTP/1.1\r\nHost: a\r\n")
    var i = 0
    while i < 120:
        req += "X-" + String(i) + ": v\r\n"
        i += 1
    req += "\r\n"
    assert_equal(parse(req, h), -431)


# ------------------------------------------------------------ chunked

def decode(s: String, step: Int) -> String:
    """Feed `s` in slices of `step` bytes; return the body, or 'ERR<status>'."""
    # A private, writable copy: decoding is in place, and a String built from
    # a literal may point at read-only static storage.
    var buf = List[UInt8](capacity=s.byte_length())
    for b in s.as_bytes():
        buf.append(b)
    var total = len(buf)
    var p = Int(buf.unsafe_ptr())
    var d = ChunkedDecoder()
    var pos = 0
    var avail = 0
    while not d.done():
        if avail >= total:
            return "INCOMPLETE"
        avail = avail + step if avail + step < total else total
        var r = d.feed(p, 0, pos, avail, 1 << 20)
        if r < 0:
            return String("ERR", -r)
        pos = r
    return String(unsafe_from_utf8=Span(unsafe_ptr=buf.unsafe_ptr(), length=d.body_len))


def test_chunked_basic() raises:
    var s = String("5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n")
    assert_equal(decode(s, 1_000), "hello world")
    assert_equal(decode(s, 1), "hello world")  # byte by byte
    assert_equal(decode(s, 4), "hello world")


def test_chunked_extensions_and_trailers() raises:
    assert_equal(decode("5;name=val\r\nhello\r\n0\r\nX-Trailer: 1\r\n\r\n", 3), "hello")
    assert_equal(decode("A\r\n0123456789\r\n0\r\n\r\n", 2), "0123456789")


def test_a_chunk_extension_has_a_length() raises:
    # Extensions are read and dropped: up to 8192 bytes to a chunk.
    var most = String("5;") + "e" * 8192 + "\r\nhello\r\n"
    assert_equal(decode(most + "0\r\n\r\n", 1_000_000), "hello")
    assert_equal(decode(most + "0\r\n\r\n", 7), "hello")
    # The limit is each chunk's own, the last chunk's too.
    assert_equal(decode(most + most + "0;" + "e" * 8192 + "\r\n\r\n", 1000), "hellohello")
    assert_equal(decode(String("5 ;") + "e" * 8191 + "\r\nhello\r\n0\r\n\r\n", 1000), "hello")
    var over = String("5;") + "e" * 8193 + "\r\nhello\r\n0\r\n\r\n"
    assert_equal(decode(over, 1_000_000), "ERR400")
    assert_equal(decode(over, 1), "ERR400")
    assert_equal(decode(most + "0;" + "e" * 8193 + "\r\n\r\n", 1000), "ERR400")
    # One that never ends is refused once it is too long, not when it ends.
    assert_equal(decode(String("5;") + "e" * 100000, 4096), "ERR400")
    # The digits before it have their own limit, as before.
    assert_equal(decode(String("00000000000005;") + "e" * 8192 + "\r\nhello\r\n0\r\n\r\n", 1000), "hello")


def test_chunk_extensions() raises:
    # Read as RFC 9112 7.1.1 has them, and dropped.
    for ext in [";a", ";a=b", ";a=b;c", " ;a", "\t ; a = b ; c", ';a="q s"', ';a="x\\"y";b', ';a="";b=1', ";a;b;c=d"]:
        assert_equal(decode(String("5", ext, "\r\nhello\r\n0\r\n\r\n"), 100), "hello", ext)
        assert_equal(decode(String("5", ext, "\r\nhello\r\n0", ext, "\r\n\r\n"), 1), "hello", ext)
    # What two parsers could cut differently is refused.
    for ext in [";", " ", "\t", ";;a", ";a=", ";a= ", ";=b", ";bad[=x", ";a=b[", ";a b", ";a=b c", ';a="q', ';a="q"x', ";a ", ";a=b ", ';a="q" ', ";a\x01", ';a="\x01"', ";a=\x7f", " a"]:
        assert_equal(decode(String("5", ext, "\r\nhello\r\n0\r\n\r\n"), 100), "ERR400", ext)
        assert_equal(decode(String("5", ext, "\r\nhello\r\n0\r\n\r\n"), 1), "ERR400", ext)


def decode_response(s: String) -> String:
    """As `decode`, with the decoder a client or the proxy reads a response with."""
    var buf = List[UInt8](capacity=s.byte_length())
    for b in s.as_bytes():
        buf.append(b)
    var d = ChunkedDecoder(unfold=True)
    var r = d.feed(Int(buf.unsafe_ptr()), 0, 0, len(buf), 1 << 20)
    if r < 0:
        return String("ERR", -r)
    if not d.done():
        return "INCOMPLETE"
    return String(unsafe_from_utf8=Span(unsafe_ptr=buf.unsafe_ptr(), length=d.body_len))


def test_a_responses_chunk_extensions_are_dropped_whatever_they_hold() raises:
    # A server's reply is read by this code alone: what a request is refused for is let pass.
    for ext in [";", " ", ";bad[=x", ";a b", ';a="q', " a", ";a=b ", ";a=b;c"]:
        assert_equal(decode_response(String("5", ext, "\r\nhello\r\n0\r\n\r\n")), "hello", ext)
    assert_equal(decode_response("5;a\x01\r\nhello\r\n0\r\n\r\n"), "ERR400")
    assert_equal(decode_response(String("5;") + "e" * 8193 + "\r\nhello\r\n0\r\n\r\n"), "ERR400")


def test_chunked_errors() raises:
    assert_equal(decode("5\r\nhelloX\r\n0\r\n\r\n", 100), "ERR400")  # missing CRLF after data
    assert_equal(decode("\r\nhello\r\n", 100), "ERR400")  # missing size
    assert_equal(decode("5\nhello\r\n0\r\n\r\n", 100), "ERR400")  # bare LF
    assert_equal(decode("z\r\n", 100), "ERR400")
    assert_equal(decode("ffffffffffffffff\r\n", 100), "ERR400")  # more digits than a size has
    assert_equal(decode("0000000000000001\r\n", 100), "ERR400")
    assert_equal(decode("fffffffffffffff\r\n", 100), "ERR413")  # a size, past the body's limit
    assert_equal(decode("100001\r\n", 100), "ERR413")  # one byte past the megabyte `decode` allows
    assert_equal(decode("100000\r\n", 100), "INCOMPLETE")
    assert_equal(decode("5\r\nhel", 100), "INCOMPLETE")


def test_token_characters() raises:
    # The bitmask matches RFC 9110's tchar for every byte value.
    var punct = String("!#$%&'*+-.^_`|~")
    for c in range(256):
        var want = (
            (c >= 0x30 and c <= 0x39)
            or (c >= 0x41 and c <= 0x5A)
            or (c >= 0x61 and c <= 0x7A)
            or (c < 128 and chr(c) in punct)
        )
        assert_equal(_is_tchar(UInt8(c)), want, String("byte ", c))
    assert_equal(byte[":"](), UInt8(58))
    assert_equal(byte["~"](), UInt8(126))


def test_word_at_a_time_checks() raises:
    # Every byte value at every position of an otherwise printable word.
    var buf = List[UInt8](length=8, fill=UInt8(0x61))
    var addr = Int(buf.unsafe_ptr())
    for pos in range(8):
        for b in range(256):
            buf[pos] = UInt8(b)
            var w = load8(addr)
            assert_equal(printable8(w), b >= 0x20 and b <= 0x7E, String("printable8 byte ", b, " at ", pos))
            assert_equal(has_byte8(w, 10), b == 10, String("has_byte8 byte ", b, " at ", pos))
        buf[pos] = UInt8(0x61)
    # Unaligned loads read the right bytes.
    var s = String("0123456789abcdef")
    assert_true(has_byte8(load8(Int(s.unsafe_ptr()) + 3), byte["a"]()))
    assert_false(has_byte8(load8(Int(s.unsafe_ptr()) + 1), byte["a"]()))
    _ = s.byte_length()  # keep `s` alive until its bytes have been read


def test_head_end_at_every_offset() raises:
    for k in range(48):
        var head = String()
        for _ in range(k):
            head += "x"
        head += "\r\n\r\nrest"
        var p = Int(head.unsafe_ptr())
        assert_equal(find_head_end(p, head.byte_length(), 0), k + 4, String("offset ", k))
        # Fed in two pieces, as the server rescans: from the old length - 3.
        var cut = k // 2 + 1
        assert_equal(find_head_end(p, cut, 0), -1)
        assert_equal(find_head_end(p, head.byte_length(), max(cut - 3, 0)), k + 4)
        _ = head.byte_length()  # keep `head` alive until its bytes have been read
    # Near misses: CR LF CR x, LF LF.
    var miss = String("aaaaaaaaaa\r\n\rxbbbbbbbbbb\n\ncccccccc")
    assert_equal(find_head_end(Int(miss.unsafe_ptr()), miss.byte_length(), 0), -1)
    _ = miss.byte_length()


def _in(lo: UInt64, hi: UInt64, c: Int) -> Bool:
    if c >= 128:
        return False
    var bits = lo if c < 64 else hi
    return (bits >> UInt64(c & 63)) & 1 != 0


comptime _TCHAR_LO = UInt64(0x03FF6CFA00000000)
"""RFC 9110 token characters below 64, one bit each: ! # $ % & ' * + - .
and the digits."""
comptime _TCHAR_HI = UInt64(0x57FFFFFFC7FFFFFE)
"""Token characters from 64 to 127: letters, ^ _ ` | ~."""


def test_ascii_prefix_at_each_window_boundary() raises:
    from mojo_http.http.ascii import ascii_prefix
    from mojo_http.http.parser import _PATH, _REG, _in_class, byte_class, host_valid

    # Exercise the overlapping ends, unaligned input, multiple windows
    # and every possible reason for the first window to stop.
    for n in range(1, 42):
        var data = List[UInt8](length=n + 1, fill=97)
        var p = Int(data.unsafe_ptr()) + 1
        assert_equal(ascii_prefix[_in_class[_REG]](p, n), n)
        for i in range(n):
            for x in range(256):
                var c = UInt8(x)
                data[i + 1] = c
                var k = byte_class(c)
                assert_equal(ascii_prefix[_in_class[_REG]](p, n), n if k & _REG else i)
                assert_equal(ascii_prefix[_in_class[_PATH]](p, n), n if k & _PATH else i)
            data[i + 1] = 97
        _ = data^
    for n in range(1, 40):
        var base = String("a") * n
        var good = base + "%20"
        var short = base + "%a"
        var port = base + ":123"
        var bad = base + ":9s"
        assert_true(path_query_valid(Int(good.unsafe_ptr()), good.byte_length()))
        assert_false(path_query_valid(Int(short.unsafe_ptr()), short.byte_length()))
        assert_true(host_valid(Int(port.unsafe_ptr()), port.byte_length()))
        assert_false(host_valid(Int(bad.unsafe_ptr()), bad.byte_length()))
        _ = good^
        _ = short^
        _ = port^
        _ = bad^


def test_the_byte_class_table_matches_the_masks() raises:
    from mojo_http.http.parser import (
        _AUTH_HI,
        _AUTH_LO,
        _HOST,
        _PATH,
        _PQ_HI,
        _PQ_LO,
        _REG,
        _REG_HI,
        _REG_LO,
        _TOKEN,
        byte_class,
    )

    for c in range(256):
        var k = byte_class(UInt8(c))
        assert_equal((k & _TOKEN) != 0, _in(_TCHAR_LO, _TCHAR_HI, c), String("token ", c))
        assert_equal((k & _PATH) != 0, _in(_PQ_LO, _PQ_HI, c), String("path ", c))
        assert_equal((k & _HOST) != 0, _in(_AUTH_LO, _AUTH_HI, c), String("host ", c))
        assert_equal((k & _REG) != 0, _in(_REG_LO, _REG_HI, c), String("reg-name ", c))
        # A host name's bytes are the authority's, less the three that give it its shape.
        assert_equal((k & _REG) != 0, (k & _HOST) != 0 and c != 58 and c != 91 and c != 93, String("reg-name of host ", c))


def _fields(h: RequestHead) -> String:
    """What a parse left in `h`, for comparing two."""
    var s = String(
        h.head_len, "|", h.method_len, "|", h.target_off, "|", h.target_len, "|", h.version_minor, "|",
        h.content_length, "|", h.chunked, "|", h.keep_alive, "|", h.expect_continue, "|", h.upgrade_field, "|",
    )
    for v in h.headers:
        s += String(v, ",")
    return s


def _same_either_way(text: String) raises:
    """`text` ends with a blank line. Parsed with that last one named as where a
    CRLFCRLF ends (as the server does when the bytes end with one), it must come
    out as when the head's own end is found first."""
    var p = Int(text.unsafe_ptr())
    var n = text.byte_length()
    var found = RequestHead()
    var first = parse_head(p, n, found)
    var given = RequestHead()
    var last = parse_complete_head(p, n, given)
    assert_equal(last, first, text)
    if first > 0:
        assert_equal(_fields(given), _fields(found), text)
    _ = text


def test_a_head_ends_at_its_blank_line_wherever_the_bytes_do() raises:
    var one = String("GET /a?x=1 HTTP/1.1\r\nHost: h\r\nAccept: */*\r\n\r\n")
    _same_either_way(one)
    # Requests behind it, a body that ends like a head, blank lines of its own.
    _same_either_way(one + one + one)
    _same_either_way(String("POST /p HTTP/1.1\r\nHost: h\r\nContent-Length: 8\r\n\r\nab\r\n\r\nxy\r\n\r\n"))
    _same_either_way(String("GET / HTTP/1.1\r\nHost: h\r\n\r\n\r\n\r\n"))
    _same_either_way(String("GET / HTTP/1.0\r\n\r\nGET /2 HTTP/1.1\r\nHost: h\r\n\r\n"))
    # Refused either way: the blank line where a line should be, bare LFs, a CR alone.
    _same_either_way(String("GET /\r\n\r\nHTTP/1.1\r\nHost: h\r\n\r\n"))
    _same_either_way(String("GET / HTTP/1.1\r\nHost: h\n\nX: y\r\n\r\n"))
    _same_either_way(String("GET / HTTP/1.1\r\nHost: h\r\nX: a\rb\r\n\r\n"))
    _same_either_way(String("GET / HTTP/1.1\r\nHost: h\r\n\rX: y\r\n\r\n"))
    _same_either_way(String("GET / HTTP/1.1\r\nHost: h\r\nX\r\n\r\n: y\r\n\r\n"))
    _same_either_way(String("GET / HTTP/1.1\r\nHost: h\r\n : folded\r\n\r\n"))
    # Every head the cases above make when a byte of one is changed to CR, LF,
    # a space or a colon, with a clean request behind it.
    var base = one.as_bytes()
    var swaps = [UInt8(13), UInt8(10), UInt8(32), UInt8(58)]
    for at in range(len(base)):
        for b in swaps:
            var changed = List[UInt8](capacity=len(base))
            for k in range(len(base)):
                changed.append(b if k == at else base[k])
            _same_either_way(String(unsafe_from_utf8=changed) + one)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
