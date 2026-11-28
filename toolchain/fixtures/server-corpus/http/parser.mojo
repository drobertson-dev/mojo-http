"""Bounded scalar HTTP/1 request framing, independent of sockets and coroutines.

RFC 9112 sections 2, 3, 5, 6 and 7 define the byte grammar and framing;
RFC 9110 sections 5, 6.5, 7.2, 7.6.1 and 10.1.1 define field semantics.
https://www.rfc-editor.org/rfc/rfc9112.html
https://www.rfc-editor.org/rfc/rfc9110.html

HeadParser consumes an accumulated immutable prefix, storing only offsets. Its
caller retains that prefix until all request views are finished. BodyParser
consumes fresh fragments and returns at most one contiguous data range per call;
consume that range before reusing the input. Neither parser retains a pointer.
Strict local policy rejects duplicate Host/Content-Length/Transfer-Encoding,
CL+TE, obsolete folding, bare LF/CR and unsupported transfer codings. Unknown
trailers are validated and discarded; routing/framing/control trailers fail.
"""
from std.collections import Span
from .fields import valid_field_value

comptime NEED_MORE = 0
comptime COMPLETE = 1
comptime ERROR = 2
comptime DATA = 3
comptime BODY_NONE = 0
comptime BODY_LENGTH = 1
comptime BODY_CHUNKED = 2
comptime ORIGIN_FORM = 0
comptime ABSOLUTE_FORM = 1
comptime AUTHORITY_FORM = 2
comptime ASTERISK_FORM = 3
comptime MAX_FIELDS = 64
comptime MAX_BODY_LINE = 8192
comptime ERR_SYNTAX = 1
comptime ERR_VERSION = 2
comptime ERR_TARGET = 3
comptime ERR_HOST = 4
comptime ERR_DUPLICATE = 5
comptime ERR_LENGTH = 6
comptime ERR_TRANSFER = 7
comptime ERR_AMBIGUOUS = 8
comptime ERR_HEAD_LIMIT = 9
comptime ERR_LINE_LIMIT = 10
comptime ERR_FIELD_LIMIT = 11
comptime ERR_BODY_LIMIT = 12
comptime ERR_EXPECTATION = 13
comptime ERR_CHUNK = 14
comptime ERR_EXTENSION = 15
comptime ERR_TRAILER = 16
comptime ERR_TRAILER_LIMIT = 17
comptime ERR_INCOMPLETE = 18
comptime ERR_INPUT = 19
comptime ERR_CHUNK_LIMIT = 20
comptime ERR_LIMITS = 21


@always_inline
def _plain_run(address: Int, start: Int, count: Int) -> Int:
    """Bytes before CR/LF, with every vector load inside the supplied prefix."""
    var bytes = Pointer[UInt8, ImmUntrackedOrigin](
        unsafe_from_address=address + start
    )
    var at = 0
    while count - at >= 16:
        var block = bytes.unsafe_offset(at).unsafe_load[width=16, alignment=1]()
        if (block.eq(13) | block.eq(10)).reduce_or():
            break
        at += 16
    while at < count:
        var value = bytes[unsafe_offset=at]
        if value == 13 or value == 10:
            break
        at += 1
    return at


struct ByteRange(TrivialRegisterPassable):
    var start: Int
    var length: Int

    def __init__(out self, start: Int = 0, length: Int = 0):
        self.start = start
        self.length = length


struct HeaderField(TrivialRegisterPassable):
    var name: ByteRange
    var value: ByteRange

    def __init__(
        out self, name: ByteRange = ByteRange(), value: ByteRange = ByteRange()
    ):
        self.name = name
        self.value = value


struct Limits(ImplicitlyCopyable):
    var max_head: Int
    var max_line: Int
    var max_fields: Int
    var max_body: Int
    var max_chunk_line: Int
    var max_trailer_bytes: Int
    var max_trailers: Int
    var max_chunks: Int

    def __init__(
        out self,
        max_head: Int = 16384,
        max_line: Int = 8192,
        max_fields: Int = 64,
        max_body: Int = 16777216,
        max_chunk_line: Int = 1024,
        max_trailer_bytes: Int = 8192,
        max_trailers: Int = 32,
        max_chunks: Int = 65536,
    ):
        self.max_head = max_head
        self.max_line = max_line
        self.max_fields = max_fields
        self.max_body = max_body
        self.max_chunk_line = max_chunk_line
        self.max_trailer_bytes = max_trailer_bytes
        self.max_trailers = max_trailers
        self.max_chunks = max_chunks

    def valid(self) -> Bool:
        return (
            self.max_head >= 2
            and self.max_line >= 1
            and self.max_fields >= 1
            and self.max_fields <= MAX_FIELDS
            and self.max_body >= 0
            and self.max_chunk_line >= 1
            and self.max_chunk_line <= MAX_BODY_LINE
            and self.max_line <= MAX_BODY_LINE
            and self.max_trailer_bytes >= 2
            and self.max_trailers >= 0
            and self.max_chunks >= 1
        )


struct ParseResult(TrivialRegisterPassable):
    var status: Int
    var consumed: Int
    var error: Int

    def __init__(out self, status: Int, consumed: Int, error: Int = 0):
        self.status = status
        self.consumed = consumed
        self.error = error


struct BodyResult(TrivialRegisterPassable):
    var status: Int
    var consumed: Int
    var error: Int
    var data: ByteRange

    def __init__(
        out self,
        status: Int,
        consumed: Int,
        error: Int = 0,
        data: ByteRange = ByteRange(),
    ):
        self.status = status
        self.consumed = consumed
        self.error = error
        self.data = data


def error_status(error: Int) -> Int:
    if (
        error == ERR_HEAD_LIMIT
        or error == ERR_LINE_LIMIT
        or error == ERR_FIELD_LIMIT
    ):
        return 431
    if error == ERR_BODY_LIMIT:
        return 413
    if error == ERR_EXPECTATION:
        return 417
    if error == ERR_TRANSFER:
        return 501
    if error == ERR_VERSION:
        return 505
    return 400


@always_inline
def _byte(address: Int, i: Int) -> Int:
    return Int(
        Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=address)[
            unsafe_offset=i
        ]
    )


@always_inline
def _lower(c: Int) -> Int:
    return c + 32 if c >= 65 and c <= 90 else c


@always_inline
def _hex(c: Int) -> Int:
    if c >= 48 and c <= 57:
        return c - 48
    var lower = _lower(c)
    return lower - 87 if lower >= 97 and lower <= 102 else -1


@always_inline
def _token(c: Int) -> Bool:
    return (
        (c >= 48 and c <= 57)
        or (c >= 65 and c <= 90)
        or (c >= 97 and c <= 122)
        or c == 33
        or c == 35
        or c == 36
        or c == 37
        or c == 38
        or c == 39
        or c == 42
        or c == 43
        or c == 45
        or c == 46
        or c == 94
        or c == 95
        or c == 96
        or c == 124
        or c == 126
    )


@always_inline
def _unreserved(c: Int) -> Bool:
    return (
        (c >= 48 and c <= 57)
        or (c >= 65 and c <= 90)
        or (c >= 97 and c <= 122)
        or c == 45
        or c == 46
        or c == 95
        or c == 126
    )


@always_inline
def _subdelim(c: Int) -> Bool:
    return (
        c == 33
        or c == 36
        or c == 38
        or c == 39
        or c == 40
        or c == 41
        or c == 42
        or c == 43
        or c == 44
        or c == 59
        or c == 61
    )


def range_equal(
    address: Int, span: ByteRange, text: StringSlice, ignore_case: Bool = False
) -> Bool:
    if span.length != text.byte_length():
        return False
    var bytes = text.as_bytes()
    for i in range(span.length):
        var a = _byte(address, span.start + i)
        var b = Int(bytes[i])
        if (_lower(a) if ignore_case else a) != (
            _lower(b) if ignore_case else b
        ):
            return False
    return True


def _decimal(address: Int, start: Int, end: Int, maximum: Int) -> Int:
    if start == end:
        return -1
    var value = 0
    for i in range(start, end):
        var digit = _byte(address, i) - 48
        if (
            digit < 0
            or digit > 9
            or value > (maximum - digit) // 10
            or digit > maximum
        ):
            return -1
        value = value * 10 + digit
    return value


def _ipv4(address: Int, start: Int, end: Int) -> Bool:
    var begin = start
    var count = 0
    var i = start
    while i <= end:
        if i == end or _byte(address, i) == 46:
            if i == begin or (i - begin > 1 and _byte(address, begin) == 48):
                return False
            if _decimal(address, begin, i, 255) < 0:
                return False
            count += 1
            begin = i + 1
        i += 1
    return count == 4


def _ip_literal(address: Int, start: Int, end: Int) -> Bool:
    if start >= end:
        return False
    # RFC 3986 IPvFuture: "v" 1*HEXDIG "." 1*(unreserved/sub-delims/":").
    if _lower(_byte(address, start)) == 118:
        var i = start + 1
        while i < end and _hex(_byte(address, i)) >= 0:
            i += 1
        if i == start + 1 or i >= end or _byte(address, i) != 46:
            return False
        i += 1
        if i == end:
            return False
        while i < end:
            var c = _byte(address, i)
            if not (_unreserved(c) or _subdelim(c) or c == 58):
                return False
            i += 1
        return True
    var i = start
    var groups = 0
    var compressed = False
    if _byte(address, i) == 58:
        if i + 1 >= end or _byte(address, i + 1) != 58:
            return False
        compressed = True
        i += 2
    while i < end:
        var begin = i
        while i < end and _byte(address, i) != 58:
            i += 1
        var dotted = False
        for j in range(begin, i):
            dotted = dotted or _byte(address, j) == 46
        if dotted:
            if i != end or not _ipv4(address, begin, end):
                return False
            groups += 2
        else:
            if i == begin or i - begin > 4:
                return False
            for j in range(begin, i):
                if _hex(_byte(address, j)) < 0:
                    return False
            groups += 1
        if i == end:
            break
        i += 1
        if i < end and _byte(address, i) == 58:
            if compressed:
                return False
            compressed = True
            i += 1
        elif i == end:
            return False
    return groups < 8 if compressed else groups == 8


def _authority(
    address: Int, span: ByteRange, require_port: Bool = False
) -> Bool:
    var start = span.start
    var end = start + span.length
    if start == end:
        return False
    var i = start
    if _byte(address, i) == 91:
        i += 1
        var begin = i
        while i < end and _byte(address, i) != 93:
            i += 1
        if i == end or not _ip_literal(address, begin, i):
            return False
        i += 1
    else:
        while i < end and _byte(address, i) != 58:
            var c = _byte(address, i)
            if c == 37:
                if (
                    i + 2 >= end
                    or _hex(_byte(address, i + 1)) < 0
                    or _hex(_byte(address, i + 2)) < 0
                ):
                    return False
                i += 3
                continue
            # Comma-separated Host values are ambiguous with combined duplicate
            # fields. This origin-server policy excludes comma from reg-name.
            if not (_unreserved(c) or (_subdelim(c) and c != 44)):
                return False
            i += 1
        if i == start:
            return False
    if i == end:
        return not require_port
    if _byte(address, i) != 58:
        return False
    # Strict service policy: an explicit port must contain digits in 0..65535.
    return _decimal(address, i + 1, end, 65535) >= 0


def _path_query(address: Int, start: Int, end: Int) -> Int:
    """Validate URI path/query bytes; return the first '?' or end, -1 on error.

    The caller owns the bytes for this synchronous scan. Non-ASCII data must
    use percent triplets. Validate their spelling without decoding: escaped
    delimiters must not become path separators or trigger a second decode.
    H1 and H2 keep their own target-form and protocol-error handling.
    """
    var query = end
    var i = start
    while i < end:
        var c = _byte(address, i)
        if c == 37:
            if (
                i + 2 >= end
                or _hex(_byte(address, i + 1)) < 0
                or _hex(_byte(address, i + 2)) < 0
            ):
                return -1
            i += 3
            continue
        if c == 63 and query == end:
            query = i
        if not (
            _unreserved(c)
            or _subdelim(c)
            or c == 58
            or c == 64
            or c == 47
            or c == 63
        ):
            return -1
        i += 1
    return query


def _field(address: Int, start: Int, end: Int) -> HeaderField:
    var colon = start
    while colon < end and _token(_byte(address, colon)):
        colon += 1
    if colon == start or colon == end or _byte(address, colon) != 58:
        return HeaderField()
    var begin = colon + 1
    while begin < end and (
        _byte(address, begin) == 32 or _byte(address, begin) == 9
    ):
        begin += 1
    var finish = end
    while finish > begin and (
        _byte(address, finish - 1) == 32 or _byte(address, finish - 1) == 9
    ):
        finish -= 1
    var value = Span[UInt8, ImmUntrackedOrigin](
        unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](
            unsafe_from_address=address + begin
        ),
        length=finish - begin,
    )
    if not valid_field_value(value):
        return HeaderField()
    return HeaderField(
        ByteRange(start, colon - start), ByteRange(begin, finish - begin)
    )


def _forbidden_trailer(address: Int, name: ByteRange) -> Bool:
    return (
        range_equal(address, name, "content-length", True)
        or range_equal(address, name, "transfer-encoding", True)
        or range_equal(address, name, "host", True)
        or range_equal(address, name, "connection", True)
        or range_equal(address, name, "trailer", True)
        or range_equal(address, name, "expect", True)
        or range_equal(address, name, "upgrade", True)
        or range_equal(address, name, "authorization", True)
        or range_equal(address, name, "proxy-authorization", True)
        or range_equal(address, name, "content-encoding", True)
        or range_equal(address, name, "content-type", True)
        or range_equal(address, name, "content-range", True)
    )


def _transfer_coding(address: Int, span: ByteRange) -> Int:
    """Distinguish unsupported coding from invalid request framing."""
    var i = span.start
    var end = i + span.length
    var unknown = False
    var chunked = False
    while i < end:
        while i < end and (_byte(address, i) == 32 or _byte(address, i) == 9):
            i += 1
        var begin = i
        while i < end and _token(_byte(address, i)):
            i += 1
        if i == begin:
            return ERR_AMBIGUOUS
        chunked = range_equal(
            address, ByteRange(begin, i - begin), "chunked", True
        )
        unknown = unknown or not chunked
        while i < end and (_byte(address, i) == 32 or _byte(address, i) == 9):
            i += 1
        if i == end:
            break
        # Chunked must be final, unique, and have no transfer parameters.
        if chunked or _byte(address, i) != 44:
            return ERR_AMBIGUOUS
        i += 1
        if i == end:
            return ERR_AMBIGUOUS
    if not chunked:
        return ERR_AMBIGUOUS
    return ERR_TRANSFER if unknown else 0


def _trailer_declaration(address: Int, span: ByteRange) -> Int:
    var i = span.start
    var end = i + span.length
    while i < end:
        while i < end and (
            _byte(address, i) == 32
            or _byte(address, i) == 9
            or _byte(address, i) == 44
        ):
            i += 1
        var begin = i
        while i < end and _token(_byte(address, i)):
            i += 1
        if i == begin:
            return 0 if i == end else ERR_TRAILER
        if _forbidden_trailer(address, ByteRange(begin, i - begin)):
            return ERR_TRAILER
        while i < end and (_byte(address, i) == 32 or _byte(address, i) == 9):
            i += 1
        if i < end and _byte(address, i) != 44:
            return ERR_TRAILER
    return 0


struct RequestHead(Movable):
    var method: ByteRange
    var target: ByteRange
    var path: ByteRange
    var query: ByteRange
    var authority: ByteRange
    var host: ByteRange
    var headers: Array[HeaderField, MAX_FIELDS]
    var count: Int
    var version_minor: Int
    var framing: Int
    var content_length: Int
    var keep_alive: Bool
    var expect_continue: Bool
    var head_bytes: Int
    var target_form: Int

    def __init__(out self):
        self.method = ByteRange()
        self.target = ByteRange()
        self.path = ByteRange()
        self.query = ByteRange()
        self.authority = ByteRange()
        self.host = ByteRange()
        self.headers = Array[HeaderField, MAX_FIELDS](fill=HeaderField())
        self.count = 0
        self.version_minor = 1
        self.framing = BODY_NONE
        self.content_length = 0
        self.keep_alive = True
        self.expect_continue = False
        self.head_bytes = 0
        self.target_form = ORIGIN_FORM

    def reset(mut self):
        # Only headers[0:count] is part of the parsed head. Resetting count
        # invalidates the old ranges; new fields overwrite those slots before
        # publishing them. Do not clear 2 KiB of unused slots per request.
        self.method = ByteRange()
        self.target = ByteRange()
        self.path = ByteRange()
        self.query = ByteRange()
        self.authority = ByteRange()
        self.host = ByteRange()
        self.count = 0
        self.version_minor = 1
        self.framing = BODY_NONE
        self.content_length = 0
        self.keep_alive = True
        self.expect_continue = False
        self.head_bytes = 0
        self.target_form = ORIGIN_FORM


struct HeadParser(Movable):
    var limits: Limits
    var head: RequestHead
    var cursor: Int
    var scan_bytes: Int
    var error: Int
    var _line_start: Int
    var _cr: Bool
    var _request_line: Bool
    var _done: Bool
    var _host_seen: Bool
    var _length_seen: Bool
    var _transfer_seen: Bool
    var _expect_seen: Bool
    var _close: Bool
    var _keep: Bool

    def __init__(out self, limits: Limits = Limits()):
        self.limits = limits
        self.head = RequestHead()
        self.cursor = 0
        self.scan_bytes = 0
        self.error = 0 if limits.valid() else ERR_LIMITS
        self._line_start = 0
        self._cr = False
        self._request_line = False
        self._done = False
        self._host_seen = False
        self._length_seen = False
        self._transfer_seen = False
        self._expect_seen = False
        self._close = False
        self._keep = False

    def reset(mut self):
        self.head.reset()
        self.cursor = 0
        self.scan_bytes = 0
        self.error = 0 if self.limits.valid() else ERR_LIMITS
        self._line_start = 0
        self._cr = False
        self._request_line = False
        self._done = False
        self._host_seen = False
        self._length_seen = False
        self._transfer_seen = False
        self._expect_seen = False
        self._close = False
        self._keep = False

    def _target(mut self, address: Int) -> Int:
        var start = self.head.target.start
        var end = start + self.head.target.length
        var connect = range_equal(address, self.head.method, "CONNECT")
        if connect:
            if not _authority(address, self.head.target, True):
                return ERR_TARGET
            self.head.target_form = AUTHORITY_FORM
            self.head.authority = self.head.target
            return 0
        if range_equal(address, self.head.target, "*"):
            if not range_equal(address, self.head.method, "OPTIONS"):
                return ERR_TARGET
            self.head.target_form = ASTERISK_FORM
            self.head.path = self.head.target
            return 0
        var path = start
        if _byte(address, start) != 47:
            var prefix: Int
            if end - start >= 7 and range_equal(
                address, ByteRange(start, 7), "http://", True
            ):
                prefix = 7
            elif end - start >= 8 and range_equal(
                address, ByteRange(start, 8), "https://", True
            ):
                prefix = 8
            else:
                return ERR_TARGET
            var i = start + prefix
            path = i
            while (
                path < end
                and _byte(address, path) != 47
                and _byte(address, path) != 63
            ):
                path += 1
            self.head.authority = ByteRange(i, path - i)
            if not _authority(address, self.head.authority):
                return ERR_TARGET
            self.head.target_form = ABSOLUTE_FORM
        var query = _path_query(address, path, end)
        if query < 0:
            return ERR_TARGET
        self.head.path = ByteRange(path, query - path)
        self.head.query = ByteRange(
            query + 1, end - query - 1
        ) if query < end else ByteRange(end, 0)
        return 0

    def _request(mut self, address: Int, start: Int, end: Int) -> Int:
        var space = start
        while space < end and _token(_byte(address, space)):
            space += 1
        if space == start or space == end or _byte(address, space) != 32:
            return ERR_SYNTAX
        var second = space + 1
        while second < end and _byte(address, second) != 32:
            second += 1
        if second == space + 1 or second == end:
            return ERR_SYNTAX
        var version = ByteRange(second + 1, end - second - 1)
        if range_equal(address, version, "HTTP/1.1"):
            self.head.version_minor = 1
        elif range_equal(address, version, "HTTP/1.0"):
            self.head.version_minor = 0
        else:
            if (
                version.length == 8
                and range_equal(address, ByteRange(version.start, 5), "HTTP/")
                and _byte(address, version.start + 5) >= 48
                and _byte(address, version.start + 5) <= 57
                and _byte(address, version.start + 6) == 46
                and _byte(address, version.start + 7) >= 48
                and _byte(address, version.start + 7) <= 57
            ):
                return ERR_VERSION
            return ERR_SYNTAX
        self.head.method = ByteRange(start, space - start)
        self.head.target = ByteRange(space + 1, second - space - 1)
        return self._target(address)

    def _connection(mut self, address: Int, span: ByteRange) -> Int:
        var i = span.start
        var end = i + span.length
        var tokens = 0
        while i < end:
            while i < end and (
                _byte(address, i) == 32
                or _byte(address, i) == 9
                or _byte(address, i) == 44
            ):
                i += 1
            var begin = i
            while i < end and _token(_byte(address, i)):
                i += 1
            if i == begin:
                break
            tokens += 1
            var name = ByteRange(begin, i - begin)
            self._close = self._close or range_equal(
                address, name, "close", True
            )
            self._keep = self._keep or range_equal(
                address, name, "keep-alive", True
            )
            # Connection cannot nominate fields necessary for framing/routing.
            if (
                range_equal(address, name, "content-length", True)
                or range_equal(address, name, "transfer-encoding", True)
                or range_equal(address, name, "host", True)
            ):
                return ERR_AMBIGUOUS
            while i < end and (
                _byte(address, i) == 32 or _byte(address, i) == 9
            ):
                i += 1
            if i < end and _byte(address, i) != 44:
                return ERR_SYNTAX
        return 0 if i == end and tokens > 0 else ERR_SYNTAX

    def _header(mut self, address: Int, start: Int, end: Int) -> Int:
        var field = _field(address, start, end)
        if field.name.length == 0:
            return ERR_SYNTAX
        if self.head.count >= self.limits.max_fields:
            return ERR_FIELD_LIMIT
        self.head.headers[self.head.count] = field
        self.head.count += 1
        if range_equal(address, field.name, "host", True):
            if self._host_seen:
                return ERR_DUPLICATE
            self._host_seen = True
            if not _authority(address, field.value):
                return ERR_HOST
            self.head.host = field.value
        elif range_equal(address, field.name, "content-length", True):
            if self._length_seen:
                return ERR_DUPLICATE
            self._length_seen = True
            if self._transfer_seen:
                return ERR_AMBIGUOUS
            var length = _decimal(
                address,
                field.value.start,
                field.value.start + field.value.length,
                (1 << 63) - 1,
            )
            if length < 0:
                return ERR_LENGTH
            if length > self.limits.max_body:
                return ERR_BODY_LIMIT
            self.head.content_length = length
            self.head.framing = BODY_LENGTH
        elif range_equal(address, field.name, "transfer-encoding", True):
            if self._transfer_seen:
                return ERR_DUPLICATE
            self._transfer_seen = True
            if self._length_seen:
                return ERR_AMBIGUOUS
            if self.head.version_minor == 0:
                return ERR_AMBIGUOUS
            var coding_error = _transfer_coding(address, field.value)
            if coding_error != 0:
                return coding_error
            self.head.framing = BODY_CHUNKED
        elif range_equal(address, field.name, "trailer", True):
            return _trailer_declaration(address, field.value)
        elif range_equal(address, field.name, "connection", True):
            return self._connection(address, field.value)
        elif range_equal(address, field.name, "expect", True):
            if self._expect_seen:
                return ERR_EXPECTATION
            self._expect_seen = True
            if not range_equal(address, field.value, "100-continue", True):
                return ERR_EXPECTATION
            self.head.expect_continue = self.head.version_minor == 1
        return 0

    def parse(mut self, address: Int, available: Int) -> ParseResult:
        if self.error != 0:
            return ParseResult(ERROR, self.cursor, self.error)
        if self._done:
            return ParseResult(COMPLETE, self.cursor)
        if available < self.cursor or (available > 0 and address == 0):
            self.error = ERR_INPUT
            return ParseResult(ERROR, self.cursor, self.error)
        while self.cursor < available:
            if not self._cr and available - self.cursor >= 16:
                var bound = min(
                    available,
                    min(
                        self.limits.max_head,
                        self._line_start + self.limits.max_line,
                    ),
                )
                var run = _plain_run(
                    address, self.cursor, max(0, bound - self.cursor)
                )
                self.cursor += run
                self.scan_bytes += run
                if self.cursor == available:
                    break
            if self.cursor >= self.limits.max_head:
                self.error = ERR_HEAD_LIMIT
                break
            var c = _byte(address, self.cursor)
            self.cursor += 1
            self.scan_bytes += 1
            if self._cr:
                self._cr = False
                if c != 10:
                    self.error = ERR_SYNTAX
                    break
                var end = self.cursor - 2
                if not self._request_line:
                    self.error = self._request(address, self._line_start, end)
                    self._request_line = True
                elif end == self._line_start:
                    if self.head.version_minor == 1 and not self._host_seen:
                        self.error = ERR_HOST
                    else:
                        if self.head.authority.length == 0:
                            self.head.authority = self.head.host
                        self.head.keep_alive = not self._close and (
                            self.head.version_minor == 1 or self._keep
                        )
                        self.head.head_bytes = self.cursor
                        self._done = True
                else:
                    self.error = self._header(address, self._line_start, end)
                self._line_start = self.cursor
                if self.error != 0 or self._done:
                    break
            elif c == 13:
                self._cr = True
            elif c == 10:
                self.error = ERR_SYNTAX
                break
            elif self.cursor - self._line_start > self.limits.max_line:
                self.error = ERR_LINE_LIMIT
                break
        return ParseResult(
            ERROR if self.error else COMPLETE if self._done else NEED_MORE,
            self.cursor,
            self.error,
        )

    def finish(mut self) -> ParseResult:
        if not self._done and self.error == 0:
            self.error = ERR_INCOMPLETE
        return ParseResult(
            ERROR if self.error else COMPLETE, self.cursor, self.error
        )


struct BodyParser(Movable):
    var limits: Limits
    var total: Int
    var scan_bytes: Int
    var error: Int
    var _state: Int
    var _remaining: Int
    var _line: Array[UInt8, MAX_BODY_LINE]
    var _line_size: Int
    var _cr: Bool
    var _trailer_bytes: Int
    var _trailers: Int
    var _chunks: Int
    var _allow_response_folds: Bool

    # States: 0 complete, 1 fixed data, 2 size line, 3 chunk data,
    # 4 chunk CR, 5 chunk LF, 6 trailer lines.
    def __init__(
        out self,
        framing: Int = BODY_NONE,
        length: Int = 0,
        limits: Limits = Limits(),
        *,
        allow_response_folds: Bool = False,
    ):
        self.limits = limits
        self.total = 0
        self.scan_bytes = 0
        self.error = 0 if limits.valid() else ERR_LIMITS
        self._state = 0
        self._remaining = length
        self._line = Array[UInt8, MAX_BODY_LINE](fill=0)
        self._line_size = 0
        self._cr = False
        self._trailer_bytes = 0
        self._trailers = 0
        self._chunks = 0
        self._allow_response_folds = allow_response_folds
        if framing == BODY_CHUNKED:
            self._state = 2
        elif framing == BODY_LENGTH:
            if length < 0 or length > limits.max_body:
                self.error = ERR_BODY_LIMIT
            elif length > 0:
                self._state = 1
        elif framing != BODY_NONE:
            self.error = ERR_INPUT

    def reset(mut self, framing: Int, length: Int):
        # Only _line[0:_line_size] is live scratch. Reset its length instead
        # of constructing and clearing the full 8 KiB array on every request.
        # Parsing overwrites each byte before including it in that prefix.
        self.total = 0
        self.scan_bytes = 0
        self.error = 0 if self.limits.valid() else ERR_LIMITS
        self._state = 0
        self._remaining = length
        self._line_size = 0
        self._cr = False
        self._trailer_bytes = 0
        self._trailers = 0
        self._chunks = 0
        if framing == BODY_CHUNKED:
            self._state = 2
        elif framing == BODY_LENGTH:
            if length < 0 or length > self.limits.max_body:
                self.error = ERR_BODY_LIMIT
            elif length > 0:
                self._state = 1
        elif framing != BODY_NONE:
            self.error = ERR_INPUT

    def complete(self) -> Bool:
        return not self.error and self._state == 0

    def _size(mut self) -> Int:
        var address = Int(self._line.unsafe_ptr())
        var end = self._line_size
        var i = 0
        var size = 0
        while i < end and _hex(_byte(address, i)) >= 0:
            var digit = _hex(_byte(address, i))
            if size > (((1 << 63) - 1) - digit) // 16:
                return ERR_CHUNK
            size = size * 16 + digit
            i += 1
        if i == 0:
            return ERR_CHUNK
        # Extensions follow BWS ";" BWS token [BWS "=" BWS (token/quoted)].
        while i < end:
            while i < end and (
                _byte(address, i) == 32 or _byte(address, i) == 9
            ):
                i += 1
            if i == end or _byte(address, i) != 59:
                return ERR_EXTENSION
            i += 1
            while i < end and (
                _byte(address, i) == 32 or _byte(address, i) == 9
            ):
                i += 1
            var begin = i
            while i < end and _token(_byte(address, i)):
                i += 1
            if i == begin:
                return ERR_EXTENSION
            var after_name = i
            while i < end and (
                _byte(address, i) == 32 or _byte(address, i) == 9
            ):
                i += 1
            if i < end and _byte(address, i) == 61:
                i += 1
                while i < end and (
                    _byte(address, i) == 32 or _byte(address, i) == 9
                ):
                    i += 1
                if i < end and _byte(address, i) == 34:
                    i += 1
                    var closed = False
                    while i < end:
                        var c = _byte(address, i)
                        i += 1
                        if c == 34:
                            closed = True
                            break
                        if c == 92:
                            if i == end:
                                return ERR_EXTENSION
                            c = _byte(address, i)
                            i += 1
                            if not (
                                c == 9
                                or c == 32
                                or (c >= 33 and c <= 126)
                                or c >= 128
                            ):
                                return ERR_EXTENSION
                        elif not (
                            c == 9
                            or c == 32
                            or c == 33
                            or (c >= 35 and c <= 91)
                            or (c >= 93 and c <= 126)
                            or c >= 128
                        ):
                            return ERR_EXTENSION
                    if not closed:
                        return ERR_EXTENSION
                else:
                    begin = i
                    while i < end and _token(_byte(address, i)):
                        i += 1
                    if i == begin:
                        return ERR_EXTENSION
            else:
                # Whitespace belongs to the next extension; don't consume it
                # when no '=' follows, so a trailing bare BWS is rejected.
                i = after_name
        if size > self.limits.max_body - self.total:
            return ERR_BODY_LIMIT
        self._chunks += 1
        if self._chunks > self.limits.max_chunks:
            return ERR_CHUNK_LIMIT
        self._remaining = size
        self._state = 6 if size == 0 else 3
        return 0

    def _trailer(mut self) -> Int:
        if self._line_size == 0:
            self._state = 0
            return 0
        if self._allow_response_folds and Int(self._line[0]) in (9, 32):
            # Response trailer values are discarded, so no unfolded storage is
            # needed. A continuation belongs to the preceding validated field;
            # it cannot introduce a name. Wire bytes still count toward limits.
            if self._trailers == 0:
                return ERR_TRAILER
            for i in range(self._line_size):
                var c = Int(self._line[i])
                if (c < 32 and c != 9) or c == 127:
                    return ERR_TRAILER
            return 0
        self._trailers += 1
        if self._trailers > self.limits.max_trailers:
            return ERR_TRAILER_LIMIT
        var address = Int(self._line.unsafe_ptr())
        var field = _field(address, 0, self._line_size)
        if field.name.length == 0 or _forbidden_trailer(address, field.name):
            return ERR_TRAILER
        return 0

    def parse(mut self, address: Int, available: Int) -> BodyResult:
        if self.error != 0:
            return BodyResult(ERROR, 0, self.error)
        if available < 0 or (available > 0 and address == 0):
            self.error = ERR_INPUT
            return BodyResult(ERROR, 0, self.error)
        var i = 0
        while self._state != 0 and i < available:
            if self._state == 1 or self._state == 3:
                var size = min(self._remaining, available - i)
                var start = i
                self._remaining -= size
                self.total += size
                i += size
                if self._remaining == 0:
                    self._state = 0 if self._state == 1 else 4
                return BodyResult(DATA, i, 0, ByteRange(start, size))
            var c = _byte(address, i)
            i += 1
            self.scan_bytes += 1
            if self._state == 4 or self._state == 5:
                if c != (13 if self._state == 4 else 10):
                    self.error = ERR_CHUNK
                    break
                self._state = 5 if self._state == 4 else 2
                continue
            if self._state == 6:
                self._trailer_bytes += 1
                if self._trailer_bytes > self.limits.max_trailer_bytes:
                    self.error = ERR_TRAILER_LIMIT
                    break
            if self._cr:
                self._cr = False
                if c != 10:
                    self.error = ERR_CHUNK if self._state == 2 else ERR_TRAILER
                    break
                self.error = (
                    self._size() if self._state == 2 else self._trailer()
                )
                self._line_size = 0
                if self.error != 0:
                    break
            elif c == 13:
                self._cr = True
            elif c == 10:
                self.error = ERR_CHUNK if self._state == 2 else ERR_TRAILER
                break
            else:
                var bound = (
                    self.limits.max_chunk_line if self._state
                    == 2 else self.limits.max_line
                )
                if self._line_size >= bound:
                    self.error = (
                        ERR_EXTENSION if self._state == 2 else ERR_TRAILER_LIMIT
                    )
                    break
                self._line[self._line_size] = UInt8(c)
                self._line_size += 1
        return BodyResult(
            ERROR if self.error else COMPLETE if self._state
            == 0 else NEED_MORE,
            i,
            self.error,
        )

    def finish(mut self) -> BodyResult:
        if self._state != 0 and self.error == 0:
            self.error = ERR_INCOMPLETE
        return BodyResult(ERROR if self.error else COMPLETE, 0, self.error)
