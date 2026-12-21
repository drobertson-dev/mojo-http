"""Response fields, status reasons and the HTTP `Date` header."""

from std.bit import count_trailing_zeros
from std.ffi import external_call
from std.memory import pack_bits

from .buffer import ByteBuf


@always_inline
def _until[delimiter: UInt8](p: Pointer[UInt8, ...], var i: Int, end: Int) -> Int:
    """Index of the first delimiter in [i, end), or end."""
    while end - i >= 16:
        var hits = Int(pack_bits(p.unsafe_load[width=16](i).eq(SIMD[DType.uint8, 16](delimiter))))
        if hits != 0:
            return i + Int(count_trailing_zeros(hits))
        i += 16
    while i < end and p[unsafe_offset=i] != delimiter:
        i += 1
    return i


struct ResponseFields(Movable):
    """Read the lines that Response.header or trailer already checked and
    wrote. The buffer must stay alive and unchanged during the scan."""

    var start: Int
    var end: Int
    var pos: Int
    var name: Int
    var name_len: Int
    var value: Int
    var value_len: Int

    def __init__(out self, base: Int, n: Int):
        self.start = base
        self.end = n
        self.pos = 0
        self.name = 0
        self.name_len = 0
        self.value = 0
        self.value_len = 0

    @always_inline
    def next[strip_ows: Bool = True](mut self) -> Bool:
        """For HPACK and QPACK strip all surrounding spaces and tabs.
        For a lookup in the original lines skip just the leading spaces."""
        if self.pos >= self.end:
            return False
        var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=self.start)
        var colon = _until[58](p, self.pos, self.end)
        if colon == self.end:
            return False
        var v = colon + 1
        while v < self.end and (p[unsafe_offset=v] == 32 or (strip_ows and p[unsafe_offset=v] == 9)):
            v += 1
        var cr = _until[13](p, v, self.end)
        var ve = cr
        comptime if strip_ows:
            while ve > v and (p[unsafe_offset=ve - 1] == 32 or p[unsafe_offset=ve - 1] == 9):
                ve -= 1
        self.name = self.start + self.pos
        self.name_len = colon - self.pos
        self.value = self.start + v
        self.value_len = ve - v
        self.pos = cr + 2
        return True


def reason_phrase(code: Int) -> StaticString:
    if code == 100:
        return "Continue"
    if code == 101:
        return "Switching Protocols"
    if code == 200:
        return "OK"
    if code == 201:
        return "Created"
    if code == 202:
        return "Accepted"
    if code == 204:
        return "No Content"
    if code == 206:
        return "Partial Content"
    if code == 301:
        return "Moved Permanently"
    if code == 302:
        return "Found"
    if code == 303:
        return "See Other"
    if code == 304:
        return "Not Modified"
    if code == 307:
        return "Temporary Redirect"
    if code == 308:
        return "Permanent Redirect"
    if code == 400:
        return "Bad Request"
    if code == 401:
        return "Unauthorized"
    if code == 403:
        return "Forbidden"
    if code == 404:
        return "Not Found"
    if code == 405:
        return "Method Not Allowed"
    if code == 408:
        return "Request Timeout"
    if code == 409:
        return "Conflict"
    if code == 411:
        return "Length Required"
    if code == 413:
        return "Content Too Large"
    if code == 414:
        return "URI Too Long"
    if code == 415:
        return "Unsupported Media Type"
    if code == 417:
        return "Expectation Failed"
    if code == 422:
        return "Unprocessable Content"
    if code == 426:
        return "Upgrade Required"
    if code == 429:
        return "Too Many Requests"
    if code == 431:
        return "Request Header Fields Too Large"
    if code == 500:
        return "Internal Server Error"
    if code == 501:
        return "Not Implemented"
    if code == 502:
        return "Bad Gateway"
    if code == 503:
        return "Service Unavailable"
    if code == 505:
        return "HTTP Version Not Supported"
    return "Unknown"


def unix_time_seconds() -> Int:
    return Int(external_call["time", Int](Int(0)))


def _two(mut out: ByteBuf, v: Int):
    out.append_byte(UInt8(ord("0")) + UInt8(v // 10))
    out.append_byte(UInt8(ord("0")) + UInt8(v % 10))


def append_http_date(mut out: ByteBuf, unix_seconds: Int):
    """IMF-fixdate, e.g. `Sun, 06 Nov 1994 08:49:37 GMT` (RFC 9110 5.6.7).

    Civil date from days since the epoch (Howard Hinnant's algorithm), so no
    libc time formatting is involved."""
    var days = unix_seconds // 86400
    var secs = unix_seconds % 86400
    var z = days + 719468
    var era = z // 146097
    var doe = z - era * 146097
    var yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    var y = yoe + era * 400
    var doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    var mp = (5 * doy + 2) // 153
    var d = doy - (153 * mp + 2) // 5 + 1
    var m = mp + 3 if mp < 10 else mp - 9
    if m <= 2:
        y += 1
    var wd = (days + 4) % 7  # 1970-01-01 was a Thursday; 0 = Sunday
    comptime WEEKDAYS = "SunMonTueWedThuFriSat"
    comptime MONTHS = "JanFebMarAprMayJunJulAugSepOctNovDec"
    out.append(Int(WEEKDAYS.ptr()) + wd * 3, 3)
    out.append_str(", ")
    _two(out, d)
    out.append_byte(UInt8(ord(" ")))
    out.append(Int(MONTHS.ptr()) + (m - 1) * 3, 3)
    out.append_byte(UInt8(ord(" ")))
    out.append_int(y)
    out.append_byte(UInt8(ord(" ")))
    _two(out, secs // 3600)
    out.append_byte(UInt8(ord(":")))
    _two(out, (secs // 60) % 60)
    out.append_byte(UInt8(ord(":")))
    _two(out, secs % 60)
    out.append_str(" GMT")


comptime DATE_CHECK_NS = 10_000_000
"""How often `DateCache.update` reads the wall clock: at most every 10 ms
of the executor's cached monotonic clock, not once per response."""


struct DateCache(Movable):
    """`Date: ...\r\n` line, recomputed at most once per second (per worker),
    and `ok_head`: the status line of a 200 with that Date line after it, the
    start of most responses, copied in one piece."""

    var line: ByteBuf
    var ok_head: ByteBuf
    var second: Int
    var next_check: Int
    var enabled: Bool
    """`ServerConfig.date_header`. Without it `line` stays empty: HTTP/1.1's two uses of
    it append nothing, with no test of their own."""

    def __init__(out self, enabled: Bool = True):
        self.line = ByteBuf(64)
        self.ok_head = ByteBuf(64)
        self.second = -1
        self.next_check = 0
        self.enabled = enabled

    def refresh(mut self, now_seconds: Int):
        if now_seconds == self.second:
            return
        self.second = now_seconds
        self.line.clear()
        if self.enabled:
            self.line.append_str("Date: ")
            append_http_date(self.line, now_seconds)
            self.line.append_str("\r\n")
        self.ok_head.clear()
        self.ok_head.append_str("HTTP/1.1 200 OK\r\n")
        self.ok_head.append(self.line.read_ptr(), self.line.readable())

    def update(mut self, monotonic_ns: Int):
        """Refresh from the wall clock if `DATE_CHECK_NS` have passed since
        the last read. The Date may lag the second by that much, which RFC
        9110 allows (it is the time the message was generated, to the
        second)."""
        if monotonic_ns < self.next_check:
            return
        self.refresh(unix_time_seconds())
        self.next_check = monotonic_ns + DATE_CHECK_NS
