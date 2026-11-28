"""Independent HTTP framing tests: fragmentation, exact boundaries and mutations."""

from std.collections import List
from std.memory import Layout, alloc, dealloc
from std.testing import assert_equal, assert_true
from http.parser import (
    HeadParser,
    BodyParser,
    Limits,
    ByteRange,
    ParseResult,
    BodyResult,
    NEED_MORE,
    COMPLETE,
    ERROR,
    DATA,
    BODY_NONE,
    BODY_LENGTH,
    BODY_CHUNKED,
    ABSOLUTE_FORM,
    AUTHORITY_FORM,
    ASTERISK_FORM,
    range_equal,
    error_status,
    ERR_SYNTAX,
    ERR_VERSION,
    ERR_TARGET,
    ERR_HOST,
    ERR_DUPLICATE,
    ERR_LENGTH,
    ERR_TRANSFER,
    ERR_AMBIGUOUS,
    ERR_HEAD_LIMIT,
    ERR_LINE_LIMIT,
    ERR_FIELD_LIMIT,
    ERR_BODY_LIMIT,
    ERR_EXPECTATION,
    ERR_CHUNK,
    ERR_EXTENSION,
    ERR_TRAILER,
    ERR_TRAILER_LIMIT,
    ERR_INCOMPLETE,
    ERR_INPUT,
    ERR_CHUNK_LIMIT,
    ERR_LIMITS,
)


@fieldwise_init
struct HeadObservation(TrivialRegisterPassable):
    var status: Int
    var consumed: Int
    var error: Int
    var fingerprint: UInt64


def parse_head_mode(
    address: Int, length: Int, split: Int, mode: Int, limits: Limits = Limits()
) -> HeadObservation:
    var parser = HeadParser(limits)
    var result = parser.parse(address, 0)
    var available = 0
    var random = UInt64(12345)
    while available < length and result.status == NEED_MORE:
        if mode == 0:
            available = length
        elif mode == 1:
            available = split if available < split else length
        elif mode == 2:
            available += 1
        else:
            random = random * UInt64(6364136223846793005) + 1
            available = min(length, available + 1 + Int(random % 17))
        result = parser.parse(address, available)
    if result.status == NEED_MORE:
        result = parser.finish()
    var fingerprint = UInt64(parser.head.version_minor)
    fingerprint = fingerprint * 131 + UInt64(parser.head.framing)
    fingerprint = fingerprint * 131 + UInt64(parser.head.content_length)
    fingerprint = fingerprint * 131 + UInt64(Int(parser.head.keep_alive))
    fingerprint = fingerprint * 131 + UInt64(Int(parser.head.expect_continue))
    fingerprint = fingerprint * 131 + UInt64(parser.head.target_form)
    var ranges: Array[ByteRange, 6] = [
        parser.head.method,
        parser.head.target,
        parser.head.path,
        parser.head.query,
        parser.head.authority,
        parser.head.host,
    ]
    for span in ranges:
        fingerprint = fingerprint * 131 + UInt64(span.start)
        fingerprint = fingerprint * 131 + UInt64(span.length)
    fingerprint = fingerprint * 131 + UInt64(parser.head.count)
    for i in range(parser.head.count):
        var field = parser.head.headers[i]
        fingerprint = fingerprint * 131 + UInt64(field.name.start)
        fingerprint = fingerprint * 131 + UInt64(field.name.length)
        fingerprint = fingerprint * 131 + UInt64(field.value.start)
        fingerprint = fingerprint * 131 + UInt64(field.value.length)
    return HeadObservation(
        result.status, result.consumed, result.error, fingerprint
    )


def valid_head(
    raw: StringSlice,
    method: StringSlice,
    path: StringSlice,
    framing: Int = BODY_NONE,
    length: Int = 0,
    keep: Bool = True,
) raises:
    var bytes = String(raw)
    var address = Int(bytes.unsafe_ptr())
    var size = bytes.byte_length()
    var whole = parse_head_mode(address, size, 0, 0)
    assert_equal(whole.status, COMPLETE)
    for split in range(1, size):
        var result = parse_head_mode(address, size, split, 1)
        assert_equal(result.status, whole.status)
        assert_equal(result.consumed, whole.consumed)
        assert_equal(result.error, 0)
        assert_equal(result.fingerprint, whole.fingerprint)
    for mode in range(2, 4):
        var result = parse_head_mode(address, size, 0, mode)
        assert_equal(result.status, whole.status)
        assert_equal(result.consumed, whole.consumed)
        assert_equal(result.fingerprint, whole.fingerprint)
    var parser = HeadParser()
    _ = parser.parse(address, size)
    assert_equal(parser.cursor, whole.consumed)
    assert_equal(parser.scan_bytes, whole.consumed)
    assert_equal(parser.head.head_bytes, whole.consumed)
    assert_true(range_equal(address, parser.head.method, method))
    assert_true(range_equal(address, parser.head.path, path))
    assert_equal(parser.head.framing, framing)
    assert_equal(parser.head.content_length, length)
    assert_equal(parser.head.keep_alive, keep)
    # Repeated calls after completion neither consume nor inspect pipeline bytes.
    var repeated = parser.parse(address, size)
    assert_equal(repeated.consumed, whole.consumed)
    assert_equal(parser.scan_bytes, whole.consumed)
    for i in range(parser.head.count):
        var field = parser.head.headers[i]
        assert_true(field.name.length > 0)
        assert_true(field.name.start + field.name.length <= whole.consumed)
        assert_true(field.value.start + field.value.length <= whole.consumed)
    parser.reset()
    assert_equal(parser.scan_bytes, 0)
    assert_equal(parser.parse(address, size).consumed, whole.consumed)
    _ = bytes^


def bad_head(raw: StringSlice, error: Int, limits: Limits = Limits()) raises:
    var bytes = String(raw)
    var address = Int(bytes.unsafe_ptr())
    var size = bytes.byte_length()
    for mode in range(4):
        var result = parse_head_mode(
            address, size, max(1, size // 2), mode, limits
        )
        assert_equal(result.status, ERROR)
        assert_equal(result.error, error)
        assert_true(result.consumed <= size)
    _ = bytes^


def test_heads() raises:
    valid_head(
        "GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\nNEXT", "GET", "/hello"
    )
    valid_head(
        (
            "POST /echo?x=%2F HTTP/1.1\r\nHost:"
            " example.com:8080\r\nContent-Length: 0005\r\nConnection:"
            " keep-alive, close\r\n\r\nabcdeNEXT"
        ),
        "POST",
        "/echo",
        BODY_LENGTH,
        5,
        False,
    )
    valid_head(
        (
            "GET http://example.org/a?b?c HTTP/1.1\r\nHost:"
            " ignored.example\r\n\r\n"
        ),
        "GET",
        "/a",
    )
    valid_head(
        "GET https://[2001:db8::1]:443 HTTP/1.1\r\nHost: example.com\r\n\r\n",
        "GET",
        "",
    )
    valid_head(
        "OPTIONS * HTTP/1.1\r\nHost: [::ffff:192.0.2.1]\r\n\r\n", "OPTIONS", "*"
    )
    valid_head(
        "CONNECT [2001:db8::1]:443 HTTP/1.1\r\nHost: [2001:db8::1]:443\r\n\r\n",
        "CONNECT",
        "",
    )
    valid_head("GET / HTTP/1.0\r\n\r\n", "GET", "/", keep=False)
    valid_head(
        (
            "GET / HTTP/1.0\r\nConnection: keep-alive\r\nContent-Length:"
            " 0\r\nExpect: 100-continue\r\n\r\n"
        ),
        "GET",
        "/",
        BODY_LENGTH,
        0,
    )
    valid_head(
        (
            "POST /echo HTTP/1.1\r\nHost: [v1.host:part]\r\nTransfer-Encoding:"
            " ChUnKeD\r\nExpect: 100-continue\r\nX-Empty:\r\nX-Tab:\t one\t two"
            " \t\r\n\r\n"
        ),
        "POST",
        "/echo",
        BODY_CHUNKED,
    )
    var bytes = String(
        "GET HTTP://Example.org:81/a?b HTTP/1.1\r\nHost: other.org\r\n\r\n"
    )
    var parser = HeadParser()
    assert_equal(
        parser.parse(Int(bytes.unsafe_ptr()), bytes.byte_length()).status,
        COMPLETE,
    )
    assert_equal(parser.head.target_form, ABSOLUTE_FORM)
    assert_true(
        range_equal(
            Int(bytes.unsafe_ptr()), parser.head.authority, "Example.org:81"
        )
    )
    assert_true(range_equal(Int(bytes.unsafe_ptr()), parser.head.query, "b"))
    assert_true(
        range_equal(Int(bytes.unsafe_ptr()), parser.head.host, "other.org")
    )
    _ = bytes^


def test_bad_heads() raises:
    bad_head("GET / NOT-HTTP\r\nHost: a\r\n\r\n", ERR_SYNTAX)
    bad_head("GET / HTTP/1.1 \r\nHost: a\r\n\r\n", ERR_SYNTAX)
    bad_head("GET / HTTP/1.1\r\nHost: a,b\r\n\r\n", ERR_HOST)
    bad_head(
        (
            "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked,"
            " gzip\r\n\r\n"
        ),
        ERR_AMBIGUOUS,
    )
    bad_head(
        (
            "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked,"
            " chunked\r\n\r\n"
        ),
        ERR_AMBIGUOUS,
    )
    bad_head(
        "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip\r\n\r\n",
        ERR_AMBIGUOUS,
    )
    bad_head(
        (
            "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding:"
            " chunked;foo=bar\r\n\r\n"
        ),
        ERR_AMBIGUOUS,
    )
    bad_head(
        "POST / HTTP/1.1\r\nHost: a\r\nTrailer: Content-Length\r\n\r\n",
        ERR_TRAILER,
    )
    bad_head("GET / HTTP/1.1\r\n\r\n", ERR_HOST)
    bad_head("GET / HTTP/1.1\r\nHost: a\r\nHost: a\r\n\r\n", ERR_DUPLICATE)
    bad_head("GET / HTTP/1.1\r\nHost:\r\n\r\n", ERR_HOST)
    bad_head("GET / HTTP/1.1\r\nHost: a b\r\n\r\n", ERR_HOST)
    bad_head("GET / HTTP/1.1\r\nHost: a:65536\r\n\r\n", ERR_HOST)
    bad_head("GET / HTTP/1.1\r\nHost: a:\r\n\r\n", ERR_HOST)
    bad_head("GET / HTTP/1.1\r\nHost: a/b\r\n\r\n", ERR_HOST)
    bad_head("GET / HTTP/1.1\r\nHost: user@host\r\n\r\n", ERR_HOST)
    bad_head("GET / HTTP/1.1\r\nHost: [1:2:3:4:5:6:7:8:9]\r\n\r\n", ERR_HOST)
    bad_head("GET / HTTP/1.1\r\nHost: [1::2::3]\r\n\r\n", ERR_HOST)
    bad_head("GET / HTTP/1.1\r\nHost: [::ffff:999.0.0.1]\r\n\r\n", ERR_HOST)
    bad_head("GET / HTTP/1.1\r\nHost: [12345::]\r\n\r\n", ERR_HOST)
    bad_head("GET / HTTP/1.1\r\nHost : a\r\n\r\n", ERR_SYNTAX)
    bad_head("GET / HTTP/1.1\r\n Host: a\r\n\r\n", ERR_SYNTAX)
    bad_head("GET / HTTP/1.1\r\nHost: a\r\n folded\r\n\r\n", ERR_SYNTAX)
    bad_head("GET / HTTP/1.1\nHost: a\n\n", ERR_SYNTAX)
    bad_head("GET / HTTP/1.1\rX", ERR_SYNTAX)
    bad_head("GET / HTTP/1.1\r\nHost: a\r\nX: a\x00b\r\n\r\n", ERR_SYNTAX)
    bad_head("GET / HTTP/2.0\r\nHost: a\r\n\r\n", ERR_VERSION)
    bad_head("GET  / HTTP/1.1\r\nHost: a\r\n\r\n", ERR_SYNTAX)
    bad_head("GET /bad#fragment HTTP/1.1\r\nHost: a\r\n\r\n", ERR_TARGET)
    bad_head("GET /bad%1 HTTP/1.1\r\nHost: a\r\n\r\n", ERR_TARGET)
    bad_head("GET /bad%xy HTTP/1.1\r\nHost: a\r\n\r\n", ERR_TARGET)
    bad_head("GET /bad\\path HTTP/1.1\r\nHost: a\r\n\r\n", ERR_TARGET)
    bad_head("GET * HTTP/1.1\r\nHost: a\r\n\r\n", ERR_TARGET)
    bad_head("CONNECT /path HTTP/1.1\r\nHost: a\r\n\r\n", ERR_TARGET)
    bad_head("CONNECT a HTTP/1.1\r\nHost: a\r\n\r\n", ERR_TARGET)
    bad_head("GET http://user@a/ HTTP/1.1\r\nHost: a\r\n\r\n", ERR_TARGET)
    bad_head("GET ftp://a/ HTTP/1.1\r\nHost: a\r\n\r\n", ERR_TARGET)
    bad_head(
        (
            "GET / HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\nContent-Length:"
            " 1\r\n\r\n"
        ),
        ERR_DUPLICATE,
    )
    bad_head(
        "GET / HTTP/1.1\r\nHost: a\r\nContent-Length: 1,1\r\n\r\n", ERR_LENGTH
    )
    bad_head(
        "GET / HTTP/1.1\r\nHost: a\r\nContent-Length: +1\r\n\r\n", ERR_LENGTH
    )
    bad_head(
        (
            "GET / HTTP/1.1\r\nHost: a\r\nContent-Length:"
            " 9223372036854775808\r\n\r\n"
        ),
        ERR_LENGTH,
    )
    bad_head(
        "GET / HTTP/1.1\r\nHost: a\r\nContent-Length: 16777217\r\n\r\n",
        ERR_BODY_LIMIT,
    )
    bad_head(
        (
            "GET / HTTP/1.1\r\nHost: a\r\nContent-Length:"
            " 0\r\nTransfer-Encoding: chunked\r\n\r\n"
        ),
        ERR_AMBIGUOUS,
    )
    bad_head(
        (
            "GET / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding:"
            " chunked\r\nContent-Length: 0\r\n\r\n"
        ),
        ERR_AMBIGUOUS,
    )
    bad_head(
        (
            "GET / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding:"
            " chunked\r\nTransfer-Encoding: chunked\r\n\r\n"
        ),
        ERR_DUPLICATE,
    )
    bad_head(
        "GET / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip, chunked\r\n\r\n",
        ERR_TRANSFER,
    )
    bad_head(
        "GET / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n", ERR_AMBIGUOUS
    )
    bad_head(
        "GET / HTTP/1.1\r\nHost: a\r\nExpect: fancy\r\n\r\n", ERR_EXPECTATION
    )
    bad_head(
        "GET / HTTP/1.1\r\nHost: a\r\nConnection: content-length\r\n\r\n",
        ERR_AMBIGUOUS,
    )
    bad_head(
        "GET / HTTP/1.1\r\nHost: a\r\nConnection: close junk\r\n\r\n",
        ERR_SYNTAX,
    )
    bad_head("GET / HTTP/1.1\r\nHost: a\r\n", ERR_INCOMPLETE)


def test_head_limits_and_linear_scan() raises:
    var bytes = String("GET / HTTP/1.1\r\nHost: a\r\n\r\nNEXT")
    var address = Int(bytes.unsafe_ptr())
    var full = HeadParser()
    var boundary = full.parse(address, bytes.byte_length()).consumed
    var exact = HeadParser(Limits(max_head=boundary))
    assert_equal(exact.parse(address, bytes.byte_length()).status, COMPLETE)
    bad_head(StringSlice(bytes), ERR_HEAD_LIMIT, Limits(max_head=boundary - 1))
    bad_head(StringSlice(bytes), ERR_LINE_LIMIT, Limits(max_line=4))
    bad_head(
        "GET / HTTP/1.1\r\nHost: a\r\nX: b\r\n\r\n",
        ERR_FIELD_LIMIT,
        Limits(max_fields=1),
    )
    bad_head(StringSlice(bytes), ERR_LIMITS, Limits(max_fields=65))
    var linear = HeadParser()
    for i in range(boundary + 1):
        _ = linear.parse(address, i)
        assert_equal(linear.scan_bytes, i)
        _ = linear.parse(address, i)
        assert_equal(linear.scan_bytes, i)
    assert_equal(linear.scan_bytes, boundary)
    var input = HeadParser()
    _ = input.parse(address, 5)
    assert_equal(input.parse(address, 4).error, ERR_INPUT)
    # A retained prefix may move; earlier bytes must remain identical. Free the
    # first allocation after a partial header, then finish from a new address.
    var prefix = alloc(Layout[UInt8](count=20))
    var original = Pointer[UInt8, ImmUntrackedOrigin](
        unsafe_from_address=address
    )
    for i in range(20):
        prefix.unsafe_ptr()[unsafe_offset=i] = original[unsafe_offset=i]
    var moved = HeadParser()
    var prefix_status = moved.parse(Int(prefix.unsafe_ptr()), 20).status
    dealloc(prefix^)
    assert_equal(prefix_status, NEED_MORE)
    assert_equal(moved.parse(address, bytes.byte_length()).status, COMPLETE)
    assert_true(range_equal(address, moved.head.host, "a"))
    assert_equal(moved.scan_bytes, boundary)
    _ = bytes^


struct Decoded(Movable):
    var bytes: List[UInt8]
    var status: Int
    var error: Int
    var consumed: Int

    def __init__(out self):
        self.bytes = List[UInt8]()
        self.status = NEED_MORE
        self.error = 0
        self.consumed = 0


def decode_mode(
    address: Int,
    length: Int,
    framing: Int,
    body_length: Int,
    split: Int,
    mode: Int,
    limits: Limits = Limits(),
) raises -> Decoded:
    var parser = BodyParser(framing, body_length, limits)
    return decode_body(parser, address, length, split, mode)


def decode_body(
    mut parser: BodyParser, address: Int, length: Int, split: Int, mode: Int
) raises -> Decoded:
    var output = Decoded()
    var available = 0
    var cursor = 0
    var random = UInt64(7766)
    while output.status != COMPLETE and output.status != ERROR:
        if cursor == available:
            if available == length:
                var ended = parser.parse(address + cursor, 0)
                if ended.status != COMPLETE and ended.status != ERROR:
                    ended = parser.finish()
                output.status = ended.status
                output.error = ended.error
                break
            if mode == 0:
                available = length
            elif mode == 1:
                available = split if available < split else length
            elif mode == 2:
                available += 1
            else:
                random = random * UInt64(6364136223846793005) + 1
                available = min(length, available + 1 + Int(random % 13))
        var result = parser.parse(address + cursor, available - cursor)
        assert_true(
            result.consumed >= 0 and result.consumed <= available - cursor
        )
        if result.status == DATA:
            assert_true(result.data.length > 0)
            assert_true(
                result.data.start >= 0
                and result.data.start + result.data.length <= result.consumed
            )
            var pointer = Pointer[UInt8, ImmUntrackedOrigin](
                unsafe_from_address=address + cursor
            )
            for i in range(result.data.length):
                output.bytes.append(
                    pointer[unsafe_offset=result.data.start + i]
                )
        elif result.status == NEED_MORE:
            assert_equal(result.consumed, available - cursor)
            assert_true(result.consumed > 0)
        cursor += result.consumed
        output.status = result.status
        output.error = result.error
    output.consumed = cursor
    assert_equal(parser.total, len(output.bytes))
    return output^


def valid_body(
    raw: StringSlice,
    expected: StringSlice,
    consumed: Int,
    framing: Int = BODY_CHUNKED,
    body_length: Int = 0,
) raises:
    var bytes = String(raw)
    var address = Int(bytes.unsafe_ptr())
    var size = bytes.byte_length()
    var wanted = expected.as_bytes()
    for mode in range(4):
        var result = decode_mode(
            address, size, framing, body_length, max(1, size // 2), mode
        )
        assert_equal(result.status, COMPLETE)
        assert_equal(result.error, 0)
        assert_equal(result.consumed, consumed)
        assert_equal(len(result.bytes), len(wanted))
        for i in range(len(wanted)):
            assert_equal(result.bytes[i], wanted[i])
    for split in range(1, size):
        var result = decode_mode(address, size, framing, body_length, split, 1)
        assert_equal(result.status, COMPLETE)
        assert_equal(result.consumed, consumed)
        assert_equal(len(result.bytes), len(wanted))
        for i in range(len(wanted)):
            assert_equal(result.bytes[i], wanted[i])
    _ = bytes^


def bad_body(raw: StringSlice, error: Int, limits: Limits = Limits()) raises:
    var bytes = String(raw)
    for mode in range(4):
        var result = decode_mode(
            Int(bytes.unsafe_ptr()),
            bytes.byte_length(),
            BODY_CHUNKED,
            0,
            max(1, bytes.byte_length() // 2),
            mode,
            limits,
        )
        assert_equal(result.status, ERROR)
        assert_equal(result.error, error)
    _ = bytes^


def test_bodies() raises:
    valid_body("NEXT", "", 0, BODY_NONE)
    valid_body("NEXT", "", 0, BODY_LENGTH, 0)
    valid_body("abcdeNEXT", "abcde", 5, BODY_LENGTH, 5)
    valid_body("0\r\n\r\nNEXT", "", 5)
    valid_body("3\r\nabc\r\n2\r\nde\r\n0\r\n\r\nNEXT", "abcde", 20)
    var extended = String(
        '3 ; foo = "a\\"b";flag\r\nabc\r\n000; final=yes\r\nX-Checksum:'
        " 42\r\n\r\n"
    )
    valid_body(StringSlice(extended), "abc", extended.byte_length())
    var parser = BodyParser(BODY_LENGTH, 2)
    assert_equal(parser.finish().error, ERR_INCOMPLETE)
    parser.reset(BODY_NONE, 0)
    assert_equal(parser.finish().status, COMPLETE)
    _ = extended^


def test_bad_bodies() raises:
    bad_body("g\r\n", ERR_CHUNK)
    bad_body("8000000000000000\r\n", ERR_CHUNK)
    bad_body("1\n", ERR_CHUNK)
    bad_body("1\rX", ERR_CHUNK)
    bad_body("1\r\naX", ERR_CHUNK)
    bad_body("1\r\na\rX", ERR_CHUNK)
    bad_body("1;\r\n", ERR_EXTENSION)
    bad_body("1;foo=\r\n", ERR_EXTENSION)
    bad_body('1;foo="unterminated\r\n', ERR_EXTENSION)
    bad_body('1;foo="x"junk\r\n', ERR_EXTENSION)
    bad_body("1 \r\n", ERR_EXTENSION)
    bad_body("0\r\nContent-Length: 1\r\n\r\n", ERR_TRAILER)
    bad_body("0\r\nHost: a\r\n\r\n", ERR_TRAILER)
    bad_body("0\r\nAuthorization: x\r\n\r\n", ERR_TRAILER)
    bad_body("0\r\n folded\r\n\r\n", ERR_TRAILER)
    bad_body("0\r\nX : y\r\n\r\n", ERR_TRAILER)
    bad_body("0\r\nX: a\x00b\r\n\r\n", ERR_TRAILER)
    bad_body("0\r\nX: y\n", ERR_TRAILER)
    bad_body("2\r\na", ERR_INCOMPLETE)
    bad_body("0\r\n", ERR_INCOMPLETE)
    bad_body("6\r\n", ERR_BODY_LIMIT, Limits(max_body=5))
    bad_body("3\r\nabc\r\n3\r\n", ERR_BODY_LIMIT, Limits(max_body=5))
    bad_body("0;foo=12345\r\n\r\n", ERR_EXTENSION, Limits(max_chunk_line=5))
    bad_body(
        "0\r\nX: a\r\n\r\n", ERR_TRAILER_LIMIT, Limits(max_trailer_bytes=7)
    )
    bad_body("0\r\nX: a\r\n\r\n", ERR_TRAILER_LIMIT, Limits(max_trailers=0))
    bad_body("1\r\na\r\n0\r\n\r\n", ERR_CHUNK_LIMIT, Limits(max_chunks=1))
    var limited = BodyParser(BODY_LENGTH, 6, Limits(max_body=5))
    assert_equal(limited.parse(0, 0).error, ERR_BODY_LIMIT)


def test_body_reuse() raises:
    # Reset from every prefix of a body that exercises extension, data, CR/LF
    # and trailer state. Include failures and completed parses, then compare
    # the next body against a newly constructed parser, byte for byte.
    var prior = String("2;foo=bar\r\nab\r\n0\r\nX-Old: long-value\r\n\r\n")
    var next: List[String] = [
        "NEXT", "abcdNEXT", "0\r\n\r\nNEXT",
        "1\r\nz\r\n0\r\nX: y\r\n\r\nNEXT", "g\r\n", "1\r\n",
        "0\r\nX: y\r\n folded\r\n\r\n", "NEXT", "NEXT", "NEXT",
    ]
    var framings: List[Int] = [
        BODY_NONE, BODY_LENGTH, BODY_CHUNKED, BODY_CHUNKED, BODY_CHUNKED,
        BODY_CHUNKED, BODY_CHUNKED, BODY_LENGTH, BODY_LENGTH, 99,
    ]
    var lengths: List[Int] = [0, 4, 0, 0, 0, 0, 0, -1, 9, 0]
    var limits = Limits(max_body=8, max_trailers=2, max_chunks=3)
    for folds in range(2):
        for prefix in range(prior.byte_length() + 1):
            for i in range(len(next)):
                var reused = BodyParser(
                    BODY_CHUNKED, 0, limits, allow_response_folds=Bool(folds)
                )
                _ = decode_body(reused, Int(prior.unsafe_ptr()), prefix, 1, 2)
                reused.reset(framings[i], lengths[i])
                var fresh = BodyParser(
                    framings[i], lengths[i], limits,
                    allow_response_folds=Bool(folds),
                )
                var actual = decode_body(
                    reused, Int(next[i].unsafe_ptr()), next[i].byte_length(), 1, 2
                )
                var expected = decode_body(
                    fresh, Int(next[i].unsafe_ptr()), next[i].byte_length(), 1, 2
                )
                assert_equal(actual.status, expected.status)
                assert_equal(actual.error, expected.error)
                assert_equal(actual.consumed, expected.consumed)
                assert_equal(len(actual.bytes), len(expected.bytes))
                for j in range(len(actual.bytes)):
                    assert_equal(actual.bytes[j], expected.bytes[j])
                assert_equal(reused.scan_bytes, fresh.scan_bytes)
                assert_equal(reused.complete(), fresh.complete())
    # Reset revalidates retained limits instead of assuming construction's
    # result is still applicable.
    var parser = BodyParser()
    parser.limits.max_chunks = 0
    parser.reset(BODY_NONE, 0)
    assert_equal(parser.parse(0, 0).error, ERR_LIMITS)
    _ = prior^
    _ = next^


def next_random(mut seed: UInt64) -> UInt64:
    seed = seed * UInt64(6364136223846793005) + UInt64(1442695040888963407)
    return seed


def test_mutation_fragmentation() raises:
    var head = String(
        "POST /echo?x=1 HTTP/1.1\r\nHost: localhost\r\nContent-Length:"
        " 5\r\nX-Value: abc\r\n\r\nHELLO"
    )
    var body = String(
        '3;foo="abc"\r\nabc\r\n2\r\nde\r\n0\r\nX-Checksum: yes\r\n\r\nNEXT'
    )
    var bytes = Array[UInt8, 512](fill=0)
    var seed = UInt64(234567)
    for trial in range(1_000):
        var source_address = Int(head.unsafe_ptr()) if trial % 2 == 0 else Int(
            body.unsafe_ptr()
        )
        var length = (
            head.byte_length() if trial % 2 == 0 else body.byte_length()
        )
        var source = Pointer[UInt8, ImmUntrackedOrigin](
            unsafe_from_address=source_address
        )
        for i in range(length):
            bytes[i] = source[unsafe_offset=i]
        var edits = 1 + Int(next_random(seed) % 4)
        for _ in range(edits):
            var index = Int(next_random(seed) % UInt64(length))
            bytes[index] = UInt8(next_random(seed) % 256)
        if trial % 7 == 0:
            length = Int(next_random(seed) % UInt64(length + 1))
        var address = Int(bytes.unsafe_ptr())
        if trial % 2 == 0:
            var whole = parse_head_mode(address, length, 0, 0)
            var fragmented = parse_head_mode(address, length, 0, 3)
            var one = parse_head_mode(address, length, 0, 2)
            assert_equal(whole.status, fragmented.status)
            assert_equal(whole.error, fragmented.error)
            assert_equal(whole.consumed, fragmented.consumed)
            assert_equal(whole.status, one.status)
            assert_equal(whole.error, one.error)
            assert_equal(whole.consumed, one.consumed)
        else:
            var whole = decode_mode(address, length, BODY_CHUNKED, 0, 0, 0)
            var fragmented = decode_mode(address, length, BODY_CHUNKED, 0, 0, 3)
            assert_equal(whole.status, fragmented.status)
            assert_equal(whole.error, fragmented.error)
            assert_equal(whole.consumed, fragmented.consumed)
            assert_equal(len(whole.bytes), len(fragmented.bytes))
            for i in range(len(whole.bytes)):
                assert_equal(whole.bytes[i], fragmented.bytes[i])
    _ = bytes^
    _ = body^
    _ = head^


def test_exact_allocation_boundaries() raises:
    # Right-sized allocations give ASAN a redzone at the available-byte bound,
    # unlike String's spare capacity or the mutation harness's fixed array.
    var input = String(
        "POST /echo HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n"
    )
    var chunk = String("1;flag\r\na\r\n0\r\nX: y\r\n\r\n")
    for mode in range(2):
        var address = Int(input.unsafe_ptr()) if mode == 0 else Int(
            chunk.unsafe_ptr()
        )
        var length = input.byte_length() if mode == 0 else chunk.byte_length()
        var original = Pointer[UInt8, ImmUntrackedOrigin](
            unsafe_from_address=address
        )
        for size in range(1, length + 1):
            var allocation = alloc(Layout[UInt8](count=size))
            var pointer = allocation.unsafe_ptr()
            for i in range(size):
                pointer[unsafe_offset=i] = original[unsafe_offset=i]
            var status: Int
            try:
                if mode == 0:
                    status = parse_head_mode(Int(pointer), size, 0, 2).status
                else:
                    status = decode_mode(
                        Int(pointer), size, BODY_CHUNKED, 0, 0, 2
                    ).status
            except:
                dealloc(allocation^)
                raise Error("exact-allocation parser check failed")
            dealloc(allocation^)
            assert_equal(status, COMPLETE if size == length else ERROR)
    _ = chunk^
    _ = input^


def main() raises:
    test_heads()
    test_bad_heads()
    test_head_limits_and_linear_scan()
    test_bodies()
    test_bad_bodies()
    test_body_reuse()
    test_mutation_fragmentation()
    test_exact_allocation_boundaries()
    assert_equal(error_status(ERR_BODY_LIMIT), 413)
    assert_equal(error_status(ERR_HEAD_LIMIT), 431)
    assert_equal(error_status(ERR_EXPECTATION), 417)
    assert_equal(error_status(ERR_AMBIGUOUS), 400)
    print(
        "PASS 8 HTTP parser groups; all split points, bytewise/random"
        " fragments, 1000 mutations"
    )
