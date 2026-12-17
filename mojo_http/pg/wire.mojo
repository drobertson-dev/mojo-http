"""PostgreSQL's frontend/backend protocol, version 3.0: the messages the
driver writes and the framing of those it reads (the PostgreSQL
documentation, "Frontend/Backend Protocol", chapters 55.2 and 55.7).

A backend message is a type byte, then an Int32 length that counts itself
and the payload, then the payload. Integers are big-endian; strings are
NUL-terminated. `message_header` reads a header; the `put_*` functions
append a whole frontend message to a byte list. Nothing here waits or
allocates beyond the list it's given.
"""

from mojo_http.http.buffer import copy_bytes

comptime PROTOCOL_3_0 = 196608
"""The startup message's protocol version: 3 << 16."""
comptime SSL_REQUEST_CODE = 80877103
"""An SSLRequest's code, in place of a version: 1234 << 16 | 5679."""

# Backend message types.
comptime MSG_AUTH = 82  # 'R'
comptime MSG_KEY_DATA = 75  # 'K'
comptime MSG_PARAMETER_STATUS = 83  # 'S'
comptime MSG_READY = 90  # 'Z'
comptime MSG_ERROR = 69  # 'E'
comptime MSG_NOTICE = 78  # 'N'
comptime MSG_NOTIFICATION = 65  # 'A'
comptime MSG_PARSE_COMPLETE = 49  # '1'
comptime MSG_BIND_COMPLETE = 50  # '2'
comptime MSG_CLOSE_COMPLETE = 51  # '3'
comptime MSG_PARAMETER_DESCRIPTION = 116  # 't'
comptime MSG_ROW_DESCRIPTION = 84  # 'T'
comptime MSG_NO_DATA = 110  # 'n'
comptime MSG_DATA_ROW = 68  # 'D'
comptime MSG_COMMAND_COMPLETE = 67  # 'C'
comptime MSG_EMPTY_QUERY = 73  # 'I'
comptime MSG_PORTAL_SUSPENDED = 115  # 's'
comptime MSG_NEGOTIATE_VERSION = 118  # 'v'
comptime MSG_COPY_IN = 71  # 'G'
comptime MSG_COPY_OUT = 72  # 'H'
comptime MSG_COPY_BOTH = 87  # 'W'

# Authentication requests (an 'R' message's first Int32).
comptime AUTH_OK = 0
comptime AUTH_CLEARTEXT = 3
comptime AUTH_MD5 = 5
comptime AUTH_SASL = 10
comptime AUTH_SASL_CONTINUE = 11
comptime AUTH_SASL_FINAL = 12

comptime HEADER = 5
"""A backend message's type and length."""


@always_inline
def get_u8(p: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)[])


@always_inline
def get_i16(p: Int) -> Int:
    """A big-endian Int16 (sign-extended: a column count, a format)."""
    var v = (get_u8(p) << 8) | get_u8(p + 1)
    return v - 65536 if v >= 32768 else v


@always_inline
def get_i32(p: Int) -> Int:
    """A big-endian Int32, sign-extended (-1 is a NULL column's length)."""
    var v = (get_u8(p) << 24) | (get_u8(p + 1) << 16) | (get_u8(p + 2) << 8) | get_u8(p + 3)
    return v - 4294967296 if v >= 2147483648 else v


def message_header(p: Int, n: Int, mut msg_type: Int, mut length: Int) -> Bool:
    """Whether `n` bytes at `p` hold a message's header: then its type and
    its payload's length (-1 for a length below 4, which is malformed)."""
    if n < HEADER:
        return False
    msg_type = get_u8(p)
    var l = get_i32(p + 1)
    length = l - 4 if l >= 4 else -1
    return True


def cstring_end(p: Int, n: Int) -> Int:
    """The offset of the NUL that ends the string at `p`, or -1 if none of
    the `n` bytes is one."""
    var i = 0
    while i < n:
        if get_u8(p + i) == 0:
            return i
        i += 1
    return -1


@always_inline
def put_u8(mut out: List[UInt8], v: Int):
    out.append(UInt8(v & 0xFF))


@always_inline
def put_i16(mut out: List[UInt8], v: Int):
    out.append(UInt8((v >> 8) & 0xFF))
    out.append(UInt8(v & 0xFF))


@always_inline
def put_i32(mut out: List[UInt8], v: Int):
    out.append(UInt8((v >> 24) & 0xFF))
    out.append(UInt8((v >> 16) & 0xFF))
    out.append(UInt8((v >> 8) & 0xFF))
    out.append(UInt8(v & 0xFF))


def put_bytes(mut out: List[UInt8], p: Int, n: Int):
    if n <= 0:
        return
    var at = len(out)
    out.resize(at + n, 0)
    copy_bytes(Int(out.unsafe_ptr()) + at, p, n)


def put_cstr(mut out: List[UInt8], s: StringSpan):
    out.extend(s.as_bytes())
    out.append(0)


def begin(mut out: List[UInt8], msg_type: Int) -> Int:
    """Start a message: its type, then room for its length. Returns where
    the length goes, for `finish`."""
    put_u8(out, msg_type)
    var at = len(out)
    put_i32(out, 0)
    return at


def finish(mut out: List[UInt8], at: Int):
    """Fill in the length of the message `begin` started at `at`."""
    var n = len(out) - at
    out[at] = UInt8((n >> 24) & 0xFF)
    out[at + 1] = UInt8((n >> 16) & 0xFF)
    out[at + 2] = UInt8((n >> 8) & 0xFF)
    out[at + 3] = UInt8(n & 0xFF)


def put_startup(mut out: List[UInt8], user: StringSpan, database: StringSpan, application: StringSpan):
    """The StartupMessage (no type byte): protocol 3.0, the user, the
    database, the application's name, and UTF-8 for text."""
    var at = len(out)
    put_i32(out, 0)
    put_i32(out, PROTOCOL_3_0)
    put_cstr(out, "user")
    put_cstr(out, user)
    if database.byte_length() > 0:
        put_cstr(out, "database")
        put_cstr(out, database)
    if application.byte_length() > 0:
        put_cstr(out, "application_name")
        put_cstr(out, application)
    put_cstr(out, "client_encoding")
    put_cstr(out, "UTF8")
    out.append(0)
    finish(out, at)


def put_ssl_request(mut out: List[UInt8]):
    """An SSLRequest: the client asks for TLS before its startup message."""
    put_i32(out, 8)
    put_i32(out, SSL_REQUEST_CODE)


def put_password(mut out: List[UInt8], password: StringSpan):
    """A PasswordMessage: cleartext, or MD5's hashed form."""
    var at = begin(out, 112)  # 'p'
    put_cstr(out, password)
    finish(out, at)


def put_sasl_initial(mut out: List[UInt8], mechanism: StringSpan, data: StringSpan):
    var at = begin(out, 112)  # 'p': SASLInitialResponse
    put_cstr(out, mechanism)
    put_i32(out, data.byte_length())
    out.extend(data.as_bytes())
    finish(out, at)


def put_sasl_response(mut out: List[UInt8], data: StringSpan):
    var at = begin(out, 112)  # 'p': SASLResponse
    out.extend(data.as_bytes())
    finish(out, at)


def put_parse(mut out: List[UInt8], name: StringSpan, sql: StringSpan):
    """Parse, with no parameter types given: the server infers them."""
    var at = begin(out, 80)  # 'P'
    put_cstr(out, name)
    put_cstr(out, sql)
    put_i16(out, 0)
    finish(out, at)


def put_describe(mut out: List[UInt8], kind: Int, name: StringSpan):
    """Describe a statement (`kind` 'S', 83) or a portal ('P', 80)."""
    var at = begin(out, 68)  # 'D'
    put_u8(out, kind)
    put_cstr(out, name)
    finish(out, at)


def put_bind(mut out: List[UInt8], statement: StringSpan, data: List[UInt8], lens: List[Int]):
    """Bind the unnamed portal to `statement`: every parameter and every
    result column as text. `lens[i]` is parameter i's length in `data`
    (they follow one another), or -1 for NULL."""
    var at = begin(out, 66)  # 'B'
    out.append(0)  # the unnamed portal
    put_cstr(out, statement)
    put_i16(out, 0)  # no parameter formats: all text
    put_i16(out, len(lens))
    var off = 0
    for i in range(len(lens)):
        var n = lens[i]
        put_i32(out, n)
        if n > 0:
            put_bytes(out, Int(data.unsafe_ptr()) + off, n)
            off += n
    put_i16(out, 0)  # no result formats: all text
    finish(out, at)


def put_execute(mut out: List[UInt8]):
    """Execute the unnamed portal, every row."""
    var at = begin(out, 69)  # 'E'
    out.append(0)
    put_i32(out, 0)
    finish(out, at)


def put_sync(mut out: List[UInt8]):
    put_u8(out, 83)  # 'S'
    put_i32(out, 4)


def put_close_statement(mut out: List[UInt8], name: StringSpan):
    var at = begin(out, 67)  # 'C'
    put_u8(out, 83)  # 'S'
    put_cstr(out, name)
    finish(out, at)


def put_terminate(mut out: List[UInt8]):
    put_u8(out, 88)  # 'X'
    put_i32(out, 4)


struct PgError(Copyable, Defaultable, Movable):
    """An ErrorResponse's (or NoticeResponse's) fields that matter to a
    caller: severity (not localized), SQLSTATE, message, detail, hint."""

    var severity: String
    var code: String
    var message: String
    var detail: String
    var hint: String

    def __init__(out self):
        self.severity = String()
        self.code = String()
        self.message = String()
        self.detail = String()
        self.hint = String()

    def is_fatal(self) -> Bool:
        """FATAL or PANIC: the server ends the session after it."""
        return self.severity == "FATAL" or self.severity == "PANIC"

    def text(self) -> String:
        """`SQLSTATE message`, then the detail and hint if any: how a
        failed query's outcome carries it."""
        var s = String(self.code, " ", self.message)
        if self.detail.byte_length() > 0:
            s += String(" (", self.detail, ")")
        if self.hint.byte_length() > 0:
            s += String(" hint: ", self.hint)
        return s^


@always_inline
def text_at(p: Int, n: Int) -> StringSpan[ImmUntrackedOrigin]:
    """A view of `n` bytes at `p` (UTF-8: the session's client_encoding)."""
    return StringSpan[ImmUntrackedOrigin](
        unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p),
            length=n,
        )
    )


def _field(p: Int, n: Int) -> String:
    """A field of the server's as text: U+FFFD for what isn't UTF-8 (it is
    printed, compared and sliced as text from here on)."""
    return String(from_utf8_lossy=text_at(p, n).as_bytes())


def parse_error(p: Int, n: Int) -> PgError:
    """An ErrorResponse's payload: fields, each a code byte and a string,
    then a NUL."""
    var e = PgError()
    var i = 0
    while i < n:
        var code = get_u8(p + i)
        if code == 0:
            break
        i += 1
        var end = cstring_end(p + i, n - i)
        if end < 0:
            break
        if code == 86:  # 'V': severity, not localized
            e.severity = _field(p + i, end)
        elif code == 83 and e.severity.byte_length() == 0:  # 'S'
            e.severity = _field(p + i, end)
        elif code == 67:  # 'C'
            e.code = _field(p + i, end)
        elif code == 77:  # 'M'
            e.message = _field(p + i, end)
        elif code == 68:  # 'D'
            e.detail = _field(p + i, end)
        elif code == 72:  # 'H'
            e.hint = _field(p + i, end)
        i += end + 1
    return e^
