"""Pydantic's `date`, `datetime`, `time`, `timedelta` and `UUID`: `Date`,
`DateTime`, `Time`, `TimeDelta` and `UUID`, read as Pydantic reads them and
written as it writes them.

How Pydantic reads them (pydantic-core over the speedate crate):
- **A date:** `YYYY-MM-DD`, or an integer Unix timestamp at a midnight (in
  milliseconds past 2e10). Otherwise it is read as a datetime, which must
  then have a zero time; its error is the datetime's.
- **A datetime:** RFC 3339 (`T`, `t`, `_` or a space between date and time,
  seconds and fraction optional, `Z` or an offset), or a Unix timestamp,
  integer or not. Otherwise it is read as a date, at midnight; its error is
  the date's.
- **A time:** `HH:MM`, seconds and their fraction optional, `Z` or an
  offset; or a number of seconds since midnight (below 86,400; then UTC).
- **A timedelta:** ISO 8601 (`P1DT2H3M4.5S`, a sign in front; a year is 365
  days and a month 30), `D days, H:MM:SS` as Python prints one, a clock
  alone (`H:MM[:SS[.ffffff]]`, any number of hours), or a number of
  seconds. Up to 999,999,999 days. Written in ISO 8601, as Pydantic does
  (`P1Y2DT3H4M5.5S`, years of 365 days).
- **A UUID:** 32 hex digits, or the hyphenated form, bare, in braces or
  after `urn:uuid:`, in any case. Written lowercase and hyphenated.

The parsers below follow speedate's (its `Date::parse_bytes`,
`DateTime::parse_bytes_with_config`, `Time::parse_bytes_offset`,
`Duration::parse_bytes`), and the error messages are its own;
tests/api/datetime_vectors.json and tests/api/time_vectors.json hold
Pydantic 2.14's answers for them."""

from std.math import floor


# ------------------------------------------------------------- the types


@fieldwise_init
struct Date(Copyable, Equatable, ImplicitlyCopyable, Writable):
    """A calendar date (Python's `date`): years 1 to 9999."""

    var year: Int
    var month: Int
    var day: Int

    def write_to(self, mut w: Some[Writer]):
        _digits(w, self.year, 4)
        w.write("-")
        _digits(w, self.month, 2)
        w.write("-")
        _digits(w, self.day, 2)


struct DateTime(Copyable, Equatable, ImplicitlyCopyable, Writable):
    """A date and time of day (Python's `datetime`), to the microsecond.
    `aware` when it has an offset from UTC (`utc_offset`, in seconds east);
    naive otherwise."""

    var year: Int
    var month: Int
    var day: Int
    var hour: Int
    var minute: Int
    var second: Int
    var microsecond: Int
    var utc_offset: Int
    var aware: Bool

    def __init__(
        out self,
        year: Int,
        month: Int,
        day: Int,
        hour: Int = 0,
        minute: Int = 0,
        second: Int = 0,
        microsecond: Int = 0,
        *,
        utc_offset: Int = 0,
        aware: Bool = False,
    ):
        self.year = year
        self.month = month
        self.day = day
        self.hour = hour
        self.minute = minute
        self.second = second
        self.microsecond = microsecond
        self.utc_offset = utc_offset
        self.aware = aware

    def date(self) -> Date:
        return Date(self.year, self.month, self.day)

    def write_to(self, mut w: Some[Writer]):
        """As Pydantic writes one: `2024-01-15T10:20:30`, with `.ffffff`
        when there are microseconds, and `Z` or `+HH:MM` when aware."""
        w.write(self.date(), "T")
        _clock(w, self.hour, self.minute, self.second, self.microsecond, self.aware, self.utc_offset)


@fieldwise_init
struct Time(Copyable, Equatable, ImplicitlyCopyable, Writable):
    """A time of day, as Python's `time`: naive, or aware with a UTC offset
    in seconds east. One read from a number of seconds is UTC."""

    var hour: Int
    var minute: Int
    var second: Int
    var microsecond: Int
    var utc_offset: Int
    var aware: Bool

    def __init__(out self, hour: Int, minute: Int, second: Int = 0, microsecond: Int = 0):
        self.hour = hour
        self.minute = minute
        self.second = second
        self.microsecond = microsecond
        self.utc_offset = 0
        self.aware = False

    def write_to(self, mut w: Some[Writer]):
        """As Pydantic writes one: `09:30:00`, with `.ffffff` when there are
        microseconds, and `Z` or `+HH:MM` when aware."""
        _clock(w, self.hour, self.minute, self.second, self.microsecond, self.aware, self.utc_offset)


@fieldwise_init
struct TimeDelta(Copyable, Equatable, ImplicitlyCopyable, Writable):
    """A duration, as Python's `timedelta`, kept as a sign and a size:
    `days`, `seconds` (below 86,400) and `microseconds` (below a million)
    are never negative, and `negative` says which way it runs. (Python
    keeps `-PT5M` as -1 day and 86,100 seconds; this is the form Pydantic
    writes.) Up to 999,999,999 days."""

    var days: Int
    var seconds: Int
    var microseconds: Int
    var negative: Bool

    def __init__(out self, days: Int = 0, seconds: Int = 0, microseconds: Int = 0):
        """A duration of whole parts, any of them past its unit's size or
        negative (`TimeDelta(seconds=-90)`), as `timedelta(...)`'s."""
        var micro = microseconds % 1_000_000
        var sec = seconds + (microseconds - micro) // 1_000_000
        var rest = sec % 86_400
        var day = days + (sec - rest) // 86_400
        # Python's form (day any sign, the rest positive), then as a size.
        self.negative = day < 0
        if day < 0:
            var total = rest * 1_000_000 + micro
            day = -day
            if total > 0:
                day -= 1
                total = 86_400_000_000 - total
            rest = total // 1_000_000
            micro = total % 1_000_000
        self.days = day
        self.seconds = rest
        self.microseconds = micro

    def total_seconds(self) -> Float64:
        var t = Float64(self.days) * 86_400.0 + Float64(self.seconds) + Float64(self.microseconds) / 1_000_000.0
        return -t if self.negative else t

    def write_to(self, mut w: Some[Writer]):
        """As Pydantic writes one, in ISO 8601: `P1Y2DT3H4M5.5S` (a year is
        365 days), `-PT5M`, `PT0S`."""
        if self.days == 0 and self.seconds == 0 and self.microseconds == 0:
            w.write("PT0S")
            return
        if self.negative:
            w.write("-")
        w.write("P")
        if self.days >= 365:
            w.write(self.days // 365, "Y")
        if self.days % 365 != 0:
            w.write(self.days % 365, "D")
        if self.seconds == 0 and self.microseconds == 0:
            return
        w.write("T")
        if self.seconds >= 3600:
            w.write(self.seconds // 3600, "H")
        if (self.seconds % 3600) // 60 != 0:
            w.write((self.seconds % 3600) // 60, "M")
        var sec = self.seconds % 60
        if sec != 0 or self.microseconds != 0:
            w.write(sec)
            if self.microseconds != 0:
                # The fraction, without its trailing zeros.
                var us = self.microseconds
                var width = 6
                while us % 10 == 0:
                    us //= 10
                    width -= 1
                w.write(".")
                _digits(w, us, width)
            w.write("S")


@fieldwise_init
struct UUID(Copyable, Equatable, ImplicitlyCopyable, Writable):
    """A UUID's 128 bits (Python's `uuid.UUID`): `hi` the first 8 bytes,
    `lo` the last, big-endian. Written lowercase and hyphenated."""

    var hi: UInt64
    var lo: UInt64

    def write_to(self, mut w: Some[Writer]):
        var hex = String()
        _hex(hex, self.hi, 16)
        _hex(hex, self.lo, 16)
        w.write(hex[byte=0:8], "-", hex[byte=8:12], "-", hex[byte=12:16], "-", hex[byte=16:20], "-", hex[byte=20:32])


def _clock(mut w: Some[Writer], hour: Int, minute: Int, second: Int, microsecond: Int, aware: Bool, utc_offset: Int):
    """`HH:MM:SS[.ffffff]`, then `Z` or `+HH:MM[:SS]` when aware."""
    _digits(w, hour, 2)
    w.write(":")
    _digits(w, minute, 2)
    w.write(":")
    _digits(w, second, 2)
    if microsecond != 0:
        w.write(".")
        _digits(w, microsecond, 6)
    if aware:
        if utc_offset == 0:
            w.write("Z")
        else:
            var off = utc_offset
            w.write("-" if off < 0 else "+")
            off = -off if off < 0 else off
            _digits(w, off // 3600, 2)
            w.write(":")
            _digits(w, (off % 3600) // 60, 2)
            if off % 60 != 0:
                w.write(":")
                _digits(w, off % 60, 2)


def _digits(mut w: Some[Writer], v: Int, width: Int):
    var s = String(v)
    var pad = width - s.byte_length()
    while pad > 0:
        w.write("0")
        pad -= 1
    w.write(s)


def _hex(mut out: String, v: UInt64, n: Int):
    comptime DIGITS = "0123456789abcdef"
    var shift = (n - 1) * 4
    while shift >= 0:
        var d = Int((v >> UInt64(shift)) & 0xF)
        out += String(DIGITS[byte = d : d + 1])
        shift -= 4


# ------------------------------------------------------ speedate's errors

comptime _OK = 0
comptime _TOO_SHORT = 1
comptime _EXTRA = 2
comptime _DATETIME_SEP = 3
comptime _DATE_SEP = 4
comptime _NOT_EXACT = 5
comptime _YEAR = 6
comptime _MONTH = 7
comptime _DAY = 8
comptime _TIME_SEP = 9
comptime _HOUR = 10
comptime _MINUTE = 11
comptime _SECOND = 12
comptime _TZ_SIGN = 13
comptime _TZ_HOUR = 14
comptime _TZ_MINUTE = 15
comptime _RANGE_TZ_MINUTE = 16
comptime _RANGE_TZ = 17
comptime _RANGE_MONTH = 18
comptime _RANGE_DAY = 19
comptime _RANGE_HOUR = 20
comptime _RANGE_MINUTE = 21
comptime _RANGE_SECOND = 22
comptime _FRACTION_MISSING = 23
comptime _TOO_SMALL = 24
comptime _TOO_LARGE = 25
comptime _TIME_TOO_LARGE = 26
comptime _TIME_NEGATIVE = 27
comptime _D_NUMBER = 28
comptime _D_T_REPEATED = 29
comptime _D_FRACTION = 30
comptime _D_TIME_UNIT = 31
comptime _D_DATE_UNIT = 32
comptime _D_DAYS = 33
comptime _D_VALUE = 34
comptime _D_HOURS = 35
comptime _D_TOO_LARGE = 36


def _message(code: Int) -> StaticString:
    """speedate's message for an error (its `get_documentation`)."""
    if code == _TOO_SHORT:
        return "input is too short"
    if code == _EXTRA:
        return "unexpected extra characters at the end of the input"
    if code == _DATETIME_SEP:
        return "invalid datetime separator, expected `T`, `t`, `_` or space"
    if code == _DATE_SEP:
        return "invalid date separator, expected `-`"
    if code == _NOT_EXACT:
        return "Timestamp is not an exact date"
    if code == _YEAR:
        return "invalid character in year"
    if code == _MONTH:
        return "invalid character in month"
    if code == _DAY:
        return "invalid character in day"
    if code == _TIME_SEP:
        return "invalid time separator, expected `:`"
    if code == _HOUR:
        return "invalid character in hour"
    if code == _MINUTE:
        return "invalid character in minute"
    if code == _SECOND:
        return "invalid character in second"
    if code == _TZ_SIGN:
        return "invalid timezone sign"
    if code == _TZ_HOUR:
        return "invalid timezone hour"
    if code == _TZ_MINUTE:
        return "invalid timezone minute"
    if code == _RANGE_TZ_MINUTE:
        return "timezone minute value is outside expected range of 0-59"
    if code == _RANGE_TZ:
        return "timezone offset must be less than 24 hours"
    if code == _RANGE_MONTH:
        return "month value is outside expected range of 1-12"
    if code == _RANGE_DAY:
        return "day value is outside expected range"
    if code == _RANGE_HOUR:
        return "hour value is outside expected range of 0-23"
    if code == _RANGE_MINUTE:
        return "minute value is outside expected range of 0-59"
    if code == _RANGE_SECOND:
        return "second value is outside expected range of 0-59"
    if code == _FRACTION_MISSING:
        return "second fraction digits missing after `.`"
    if code == _TOO_SMALL:
        return "dates before 0000 are not supported as unix timestamps"
    if code == _TOO_LARGE:
        return "dates after 9999 are not supported as unix timestamps"
    if code == _TIME_TOO_LARGE:
        return "numeric times may not exceed 86,399 seconds"
    if code == _TIME_NEGATIVE:
        return "time in seconds should be positive"
    if code == _D_NUMBER:
        return "invalid digit in duration"
    if code == _D_T_REPEATED:
        return "`t` character repeated in duration"
    if code == _D_FRACTION:
        return "quantity fraction invalid in duration"
    if code == _D_TIME_UNIT:
        return "quantity invalid in time part of duration"
    if code == _D_DATE_UNIT:
        return "quantity invalid in date part of duration"
    if code == _D_DAYS:
        return '"day" identifier in duration not correctly formatted'
    if code == _D_VALUE:
        return "a numeric value in the duration is too large"
    if code == _D_HOURS:
        return "durations may not exceed 999,999,999 hours"
    if code == _D_TOO_LARGE:
        return "durations may not exceed 999,999,999 days"
    return ""


# ------------------------------------------------------ speedate's parsers

comptime _MS_WATERSHED = 20_000_000_000
comptime _UNIX_0000 = -62_167_219_200  # 0000-01-01T00:00:00
comptime _UNIX_9999 = 253_402_300_799  # 9999-12-31T23:59:59


def _at(b: Span[Byte, _], i: Int) -> Int:
    """The byte at `i`, or -1 past the end."""
    return Int(b[i]) if i < len(b) else -1


def _digit(b: Span[Byte, _], i: Int) -> Int:
    """The digit at `i`, or -1 (another byte, or past the end)."""
    var c = _at(b, i)
    return c - 0x30 if c >= 0x30 and c <= 0x39 else -1


def _leap(year: Int) -> Bool:
    return year % 400 == 0 if year % 100 == 0 else year % 4 == 0


def _date_partial(b: Span[Byte, _], mut d: Date) -> Int:
    """A date at the start of `b` (speedate's `Date::parse_bytes_partial`)."""
    if len(b) < 10:
        return _TOO_SHORT
    var y = 0
    for i in range(4):
        var v = _digit(b, i)
        if v < 0:
            return _YEAR
        y = y * 10 + v
    if b[4] != 0x2D:
        return _DATE_SEP
    var m1 = _digit(b, 5)
    var m2 = _digit(b, 6)
    if m1 < 0 or m2 < 0:
        return _MONTH
    if b[7] != 0x2D:
        return _DATE_SEP
    var d1 = _digit(b, 8)
    var d2 = _digit(b, 9)
    if d1 < 0 or d2 < 0:
        return _DAY
    var m = m1 * 10 + m2
    var day = d1 * 10 + d2
    var most: Int
    if m == 1 or m == 3 or m == 5 or m == 7 or m == 8 or m == 10 or m == 12:
        most = 31
    elif m == 4 or m == 6 or m == 9 or m == 11:
        most = 30
    elif m == 2:
        most = 29 if _leap(y) else 28
    else:
        return _RANGE_MONTH
    if day < 1 or day > most:
        return _RANGE_DAY
    d = Date(y, m, day)
    return _OK


def _int_text(b: Span[Byte, _], mut v: Int) -> Int:
    """speedate's `int_parse_bytes`: an optional sign and digits. 0, or the
    first byte that isn't a digit (`.` sends a number to the float parser),
    or -2 for an overflow, -3 for nothing."""
    var n = len(b)
    if n == 0:
        return -3
    var i = 0
    var neg = False
    if n >= 2 and (b[0] == 0x2D or b[0] == 0x2B):
        neg = b[0] == 0x2D
        i = 1
    var acc = UInt64(0)
    var count = 0
    var over = False
    while i < n:
        var c = Int(b[i])
        if c < 0x30 or c > 0x39:
            return c
        var dv = UInt64(c - 0x30)
        if count >= 19:
            # Past 19 digits, overflow is checked (speedate's long loop).
            if acc > (UInt64.MAX - dv) // 10:
                over = True
        if not over:
            acc = acc * 10 + dv
        count += 1
        i += 1
    if over:
        return -2
    if neg:
        if acc > UInt64(9223372036854775808):
            return -2
        v = -Int(acc) if acc < UInt64(9223372036854775808) else Int.MIN
    else:
        if acc > UInt64(9223372036854775807):
            return -2
        v = Int(acc)
    return 0


def _float_syntax(b: Span[Byte, _]) -> Bool:
    """A float as lexical's standard format reads one: a sign, digits, a
    `.` and digits (one digit at least, either side), an exponent."""
    var n = len(b)
    var i = 0
    if i < n and (b[i] == 0x2D or b[i] == 0x2B):
        i += 1
    var digits = 0
    while i < n and b[i] >= 0x30 and b[i] <= 0x39:
        i += 1
        digits += 1
    if i < n and b[i] == 0x2E:
        i += 1
        while i < n and b[i] >= 0x30 and b[i] <= 0x39:
            i += 1
            digits += 1
    if digits == 0:
        return False
    if i < n and (b[i] == 0x65 or b[i] == 0x45):
        i += 1
        if i < n and (b[i] == 0x2D or b[i] == 0x2B):
            i += 1
        var e = 0
        while i < n and b[i] >= 0x30 and b[i] <= 0x39:
            i += 1
            e += 1
        if e == 0:
            return False
    return i == n


def _number_text(b: Span[Byte, _], mut int_value: Int, mut float_value: Float64) -> Int:
    """speedate's `float_parse_bytes`: 1 an integer, 2 a float, 0 neither.
    A float only when the integer parser stopped at a `.` (or overflowed
    with one in the text)."""
    var r = _int_text(b, int_value)
    if r == 0:
        return 1
    var dot = False
    for c in b:
        dot = dot or c == 0x2E
    if r != 0x2E and not (r == -2 and dot):
        return 0
    if not _float_syntax(b):
        return 0
    try:
        float_value = atof(StringSlice(unsafe_from_utf8=b))
        return 2
    except:
        return 0


def _calc(second: Int, mut d: Date, mut rem: Int) -> Int:
    """The date of a Unix time in seconds, and the seconds into that day
    (speedate's `Date::from_timestamp_calc`)."""
    if second < _UNIX_0000:
        return _TOO_SMALL
    if second > _UNIX_9999:
        return _TOO_LARGE
    var days = second // 86400
    rem = second - days * 86400
    # Howard Hinnant's civil_from_days, with Mojo's flooring division.
    var z = days + 719468
    var era = z // 146097
    var doe = z - era * 146097
    var yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    var y = yoe + era * 400
    var doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    var mp = (5 * doy + 2) // 153
    var day = doy - (153 * mp + 2) // 5 + 1
    var m = mp + 3 if mp < 10 else mp - 9
    d = Date(y + 1 if m <= 2 else y, m, day)
    return _OK


comptime _SECONDS = 0
comptime _MILLISECONDS = 1
comptime _INFER = 2


def _seconds_micros(ts: Int, unit: Int, mut seconds: Int, mut micros: Int) -> Int:
    """speedate's `timestamp_to_seconds_micros`: past 2e10 (`_INFER`), a
    timestamp is in milliseconds."""
    if unit == _SECONDS:
        seconds = ts
        micros = 0
        return _OK
    if unit == _INFER:
        if ts == Int.MIN:
            return _TOO_SMALL
        if (ts if ts >= 0 else -ts) <= _MS_WATERSHED:
            seconds = ts
            micros = 0
            return _OK
    # Floor division: Rust's truncation, then its borrow for a negative rest.
    seconds = ts // 1000
    micros = (ts - seconds * 1000) * 1000
    return _OK


def _from_timestamp(ts: Int, micro_in: Int, unit: Int, mut dt: DateTime) -> Int:
    """speedate's `DateTime::from_timestamp_with_unit`, UTC."""
    var second = 0
    var extra = 0
    var code = _seconds_micros(ts, unit, second, extra)
    if code != _OK:
        return code
    var micro = micro_in + extra
    if micro >= 1_000_000:
        second += micro // 1_000_000
        micro %= 1_000_000
    var d = Date(0, 0, 0)
    var rem = 0
    code = _calc(second, d, rem)
    if code != _OK:
        return code
    dt = DateTime(d.year, d.month, d.day, rem // 3600, (rem % 3600) // 60, rem % 60, micro, utc_offset=0, aware=True)
    return _OK


def _saturate(f: Float64) -> Int:
    """Rust's `f as i64`: saturating, NaN to 0."""
    if f != f:
        return 0
    if f >= 9.2233720368547758e18:
        return Int.MAX
    if f <= -9.2233720368547758e18:
        return Int.MIN
    return Int(f)


def _from_float(ts: Float64, mut dt: DateTime) -> Int:
    """speedate's float timestamp: the unit by the watershed, the fraction
    to the nearest microsecond (`from_float_with_unit`)."""
    var unit = _MILLISECONDS if (ts if ts >= 0 else -ts) > Float64(_MS_WATERSHED) else _SECONDS
    var whole = floor(ts)
    var fraction = ts - whole
    var micro = fraction * (1_000.0 if unit == _MILLISECONDS else 1_000_000.0)
    return _from_timestamp(_saturate(whole), Int(floor(micro + 0.5)), unit, dt)


def _date_text(b: Span[Byte, _], mut d: Date) -> Int:
    """speedate's `Date::parse_bytes`: RFC 3339, else an integer timestamp
    at a midnight."""
    var code = _date_partial(b, d)
    if code == _OK and len(b) > 10:
        code = _EXTRA
    if code == _OK:
        return _OK
    var ts = 0
    if _int_text(b, ts) != 0:
        return code
    var second = 0
    var micro = 0
    var c = _seconds_micros(ts, _INFER, second, micro)
    if c != _OK:
        return c
    var rem = 0
    c = _calc(second, d, rem)
    if c != _OK:
        return c
    if rem != 0 or micro != 0:
        return _NOT_EXACT
    return _OK


def _time_text(b: Span[Byte, _], at: Int, mut dt: DateTime) -> Int:
    """The time from `at` to the end (speedate's `Time::parse_bytes_offset`
    over `PureTime::parse`), into dt's time fields."""
    if len(b) - at < 5:
        return _TOO_SHORT
    var h1 = _digit(b, at)
    var h2 = _digit(b, at + 1)
    if h1 < 0 or h2 < 0:
        return _HOUR
    if b[at + 2] != 0x3A:
        return _TIME_SEP
    var mi1 = _digit(b, at + 3)
    var mi2 = _digit(b, at + 4)
    if mi1 < 0 or mi2 < 0:
        return _MINUTE
    var hour = h1 * 10 + h2
    var minute = mi1 * 10 + mi2
    if hour > 23:
        return _RANGE_HOUR
    if minute > 59:
        return _RANGE_MINUTE
    var length = 5
    var second = 0
    var micro = 0
    if _at(b, at + 5) == 0x3A:
        var s1 = _digit(b, at + 6)
        if s1 < 0:
            return _SECOND
        var s2 = _digit(b, at + 7)
        if s2 < 0:
            return _SECOND
        second = s1 * 10 + s2
        if second > 59:
            return _RANGE_SECOND
        length = 8
        var sep = _at(b, at + 8)
        if sep == 0x2E or sep == 0x2C:
            length = 9
            var i = 0
            while True:
                var c = _digit(b, at + length + i)
                if c < 0:
                    break
                if i < 6:
                    micro = micro * 10 + c
                i += 1
            if i == 0:
                return _FRACTION_MISSING
            var k = i
            while k < 6:
                micro *= 10
                k += 1
            length += i
    var pos = at + length
    var aware = False
    var offset = 0
    var next = _at(b, pos)
    if next >= 0:
        pos += 1
        if next == 0x5A or next == 0x7A:
            aware = True
        else:
            var sign: Int
            if next == 0x2B:
                sign = 1
            elif next == 0x2D:
                sign = -1
            elif next == 226:
                # U+2212 MINUS SIGN, as ISO 8601 allows.
                if _at(b, pos) != 136 or _at(b, pos + 1) != 146:
                    return _TZ_SIGN
                pos += 2
                sign = -1
            else:
                return _TZ_SIGN
            var th1 = _digit(b, pos)
            if th1 < 0:
                return _TZ_HOUR
            var th2 = _digit(b, pos + 1)
            if th2 < 0:
                return _TZ_HOUR
            var tm1: Int
            var c = _at(b, pos + 2)
            if c == 0x3A:
                pos += 3
                tm1 = _digit(b, pos)
                if tm1 < 0:
                    return _TZ_MINUTE
            elif c >= 0x30 and c <= 0x39:
                pos += 2
                tm1 = c - 0x30
            else:
                return _TZ_MINUTE
            var tm2 = _digit(b, pos + 1)
            if tm2 < 0:
                return _TZ_MINUTE
            var minute_seconds = tm1 * 600 + tm2 * 60
            if minute_seconds >= 3600:
                return _RANGE_TZ_MINUTE
            offset = sign * (th1 * 36000 + th2 * 3600 + minute_seconds)
            if (offset if offset >= 0 else -offset) >= 86400:
                return _RANGE_TZ
            aware = True
            pos += 2
    if len(b) > pos:
        return _EXTRA
    dt.hour = hour
    dt.minute = minute
    dt.second = second
    dt.microsecond = micro
    dt.utc_offset = offset
    dt.aware = aware
    return _OK


def _datetime_text(b: Span[Byte, _], mut dt: DateTime) -> Int:
    """speedate's `DateTime::parse_bytes_with_config`: RFC 3339, else a
    timestamp, integer or not."""
    var d = Date(0, 0, 0)
    var code = _date_partial(b, d)
    if code == _OK:
        var sep = _at(b, 10)
        if sep != 0x54 and sep != 0x74 and sep != 0x20 and sep != 0x5F:
            code = _DATETIME_SEP
        else:
            dt = DateTime(d.year, d.month, d.day)
            code = _time_text(b, 11, dt)
    if code == _OK:
        return _OK
    var i = 0
    var f = Float64(0)
    var form = _number_text(b, i, f)
    if form == 1:
        return _from_timestamp(i, 0, _INFER, dt)
    if form == 2:
        return _from_float(f, dt)
    return code


# ------------------------------------------------------ Pydantic's errors


struct Invalid(Copyable):
    """Why a value isn't a date, datetime or UUID, as Pydantic says: its
    error type, and speedate's (or the uuid crate's) words, its context."""

    var type: StaticString
    var detail: String

    def __init__(out self):
        self.type = ""
        self.detail = String()

    def set(mut self, type: StaticString, detail: StringSpan):
        self.type = type
        self.detail = String(detail)

    def message(self) -> String:
        """Pydantic's `msg`."""
        if self.type == "date_parsing":
            return String("Input should be a valid date in the format YYYY-MM-DD, ", self.detail)
        if self.type == "date_from_datetime_parsing":
            return String("Input should be a valid date or datetime, ", self.detail)
        if self.type == "date_from_datetime_inexact":
            return "Datetimes provided to dates should have zero time - e.g. be exact dates"
        if self.type == "date_type":
            return "Input should be a valid date"
        if self.type == "datetime_parsing":
            return String("Input should be a valid datetime, ", self.detail)
        if self.type == "datetime_from_date_parsing":
            return String("Input should be a valid datetime or date, ", self.detail)
        if self.type == "datetime_type":
            return "Input should be a valid datetime"
        if self.type == "time_parsing":
            return String("Input should be in a valid time format, ", self.detail)
        if self.type == "time_type":
            return "Input should be a valid time"
        if self.type == "time_delta_parsing":
            return String("Input should be a valid timedelta, ", self.detail)
        if self.type == "time_delta_type":
            return "Input should be a valid timedelta"
        if self.type == "uuid_parsing":
            return String("Input should be a valid UUID, ", self.detail)
        return "UUID input should be a string, bytes or UUID object"


comptime _YEAR_0 = "year 0 is out of range"


def _zero_time(dt: DateTime) -> Bool:
    return dt.hour == 0 and dt.minute == 0 and dt.second == 0 and dt.microsecond == 0


def date_from_text(text: StringSpan, mut d: Date, mut why: Invalid) -> Bool:
    """A date from text (a query parameter, a JSON string): its own form,
    else a datetime with a zero time (pydantic-core's lax `date`)."""
    var b = text.as_bytes()
    if _date_text(b, d) == _OK:
        if d.year == 0:
            why.set("date_parsing", _YEAR_0)
            return False
        return True
    var dt = DateTime(0, 0, 0)
    var code = _datetime_text(b, dt)
    if code != _OK:
        why.set("date_from_datetime_parsing", _message(code))
        return False
    return _date_of(dt, d, why)


def _date_of(dt: DateTime, mut d: Date, mut why: Invalid) -> Bool:
    if dt.year == 0:
        why.set("date_parsing", _YEAR_0)
        return False
    if not _zero_time(dt):
        why.set("date_from_datetime_inexact", "")
        return False
    d = dt.date()
    return True


def date_past_64_bits(negative: Bool, mut why: Invalid):
    """A JSON integer past 64 bits: FastAPI hands Pydantic a Python int,
    which it reads as a timestamp out of range."""
    why.set("date_from_datetime_parsing", _message(_TOO_SMALL if negative else _TOO_LARGE))


def datetime_past_64_bits(negative: Bool, mut why: Invalid):
    why.set("datetime_parsing", _message(_TOO_SMALL if negative else _TOO_LARGE))


def date_from_int(ts: Int, mut d: Date, mut why: Invalid) -> Bool:
    """A JSON integer, as a datetime with a zero time."""
    var dt = DateTime(0, 0, 0)
    var code = _from_timestamp(ts, 0, _INFER, dt)
    if code != _OK:
        why.set("date_from_datetime_parsing", _message(code))
        return False
    return _date_of(dt, d, why)


def date_from_float(ts: Float64, mut d: Date, mut why: Invalid) -> Bool:
    """A JSON number with a fraction or an exponent, as a datetime with a
    zero time."""
    var dt = DateTime(0, 0, 0)
    var code = _from_float(ts, dt)
    if code != _OK:
        why.set("date_from_datetime_parsing", _message(code))
        return False
    return _date_of(dt, d, why)


def datetime_from_text(text: StringSpan, mut dt: DateTime, mut why: Invalid) -> Bool:
    """A datetime from text: its own form or a timestamp, else a date, at
    midnight, naive (pydantic-core's lax `datetime`)."""
    var b = text.as_bytes()
    if _datetime_text(b, dt) == _OK:
        if dt.year == 0:
            why.set("datetime_parsing", _YEAR_0)
            return False
        return True
    var d = Date(0, 0, 0)
    var code = _date_text(b, d)
    if code != _OK:
        why.set("datetime_from_date_parsing", _message(code))
        return False
    if d.year == 0:
        why.set("datetime_parsing", _YEAR_0)
        return False
    dt = DateTime(d.year, d.month, d.day)
    return True


def datetime_from_int(ts: Int, mut dt: DateTime, mut why: Invalid) -> Bool:
    var code = _from_timestamp(ts, 0, _INFER, dt)
    if code != _OK:
        why.set("datetime_parsing", _message(code))
        return False
    if dt.year == 0:
        why.set("datetime_parsing", _YEAR_0)
        return False
    return True


def datetime_from_float(ts: Float64, mut dt: DateTime, mut why: Invalid) -> Bool:
    var code = _from_float(ts, dt)
    if code != _OK:
        why.set("datetime_parsing", _message(code))
        return False
    if dt.year == 0:
        why.set("datetime_parsing", _YEAR_0)
        return False
    return True


# ------------------------------------------------------- times of day


def _round_half_away(x: Float64) -> Int:
    """A non-negative x to the nearest integer, a half going up (Rust's
    `f64::round`, which speedate uses)."""
    var whole = floor(x)
    var r = Int(whole)
    if x - whole >= 0.5:
        r += 1
    return r


def time_from_text(text: StringSpan, mut t: Time, mut why: Invalid) -> Bool:
    """A time from text (a query parameter, a JSON string):
    `HH:MM[:SS[.ffffff]]`, then `Z` or an offset."""
    var dt = DateTime(1970, 1, 1)
    var code = _time_text(text.as_bytes(), 0, dt)
    if code != _OK:
        why.set("time_parsing", _message(code))
        return False
    t = Time(dt.hour, dt.minute, dt.second, dt.microsecond, dt.utc_offset, dt.aware)
    return True


def time_from_int(seconds: Int, mut t: Time, mut why: Invalid) -> Bool:
    """A JSON integer: seconds since midnight, UTC."""
    if seconds < 0:
        why.set("time_parsing", _message(_TIME_NEGATIVE))
        return False
    if seconds > 86_399:
        why.set("time_parsing", _message(_TIME_TOO_LARGE))
        return False
    t = Time(seconds // 3600, (seconds % 3600) // 60, seconds % 60, 0, 0, True)
    return True


def time_past_64_bits(negative: Bool, mut why: Invalid):
    why.set("time_parsing", _message(_TIME_NEGATIVE if negative else _TIME_TOO_LARGE))


def time_from_float(seconds: Float64, mut t: Time, mut why: Invalid) -> Bool:
    """A JSON number with a fraction or an exponent: seconds since
    midnight, to the microsecond, UTC."""
    if seconds < 0.0:
        why.set("time_parsing", _message(_TIME_NEGATIVE))
        return False
    if not (seconds < 86_400.0):
        why.set("time_parsing", _message(_TIME_TOO_LARGE))
        return False
    var whole = Int(floor(seconds))
    var micro = _round_half_away((seconds - floor(seconds)) * 1_000_000.0)
    if micro >= 1_000_000:
        whole += 1
        micro -= 1_000_000
    if whole > 86_399:
        why.set("time_parsing", _message(_TIME_TOO_LARGE))
        return False
    t = Time(whole // 3600, (whole % 3600) // 60, whole % 60, micro, 0, True)
    return True


# ---------------------------------------------------------- durations

comptime _U32_MAX = 4_294_967_295
comptime _MAX_DAYS = 999_999_999
comptime _CLOCK_HOURS = 2_400_000_000
"""The most hours a clock alone may say (speedate's limit)."""


def _d_number(b: Span[Byte, _], mut pos: Int, mut value: Int) -> Int:
    """Digits from `pos` (at least one), as a 32-bit number."""
    var start = pos
    var v = 0
    while True:
        var c = _digit(b, pos)
        if c < 0:
            break
        if v <= _U32_MAX:
            v = v * 10 + c
        pos += 1
    if pos == start:
        return _D_NUMBER
    if v > _U32_MAX:
        return _D_VALUE
    value = v
    return _OK


def _d_iso(b: Span[Byte, _], start: Int, mut day: Int, mut second: Int, mut micro: Int) -> Int:
    """What follows `P`: quantities with their units, a `T` before those of
    the clock; only the last may have a fraction."""
    var pos = start
    var got_t = False
    var last_fraction = False
    var quantities = 0
    while pos < len(b):
        if b[pos] == 0x54:  # 'T'
            if got_t:
                return _D_T_REPEATED
            got_t = True
            pos += 1
            continue
        var value = 0
        var code = _d_number(b, pos, value)
        if code != _OK:
            return code
        var has_fraction = False
        var fraction = 0.0
        var sep = _at(b, pos)
        if sep == 0x2E or sep == 0x2C:
            has_fraction = True
            var decimal = 0.0
            var denominator = 1.0
            pos += 1
            var kept = 0
            while True:
                var c = _digit(b, pos)
                if c < 0:
                    break
                # Digits past the 18th change nothing a microsecond can show;
                # past the 308th both numbers were infinite, their quotient
                # not a number, and its conversion to an integer anything.
                if kept < 18:
                    decimal = decimal * 10.0 + Float64(c)
                    denominator *= 10.0
                    kept += 1
                pos += 1
            fraction = decimal / denominator
        if last_fraction:
            return _D_FRACTION
        last_fraction = has_fraction
        var unit = _at(b, pos)
        if got_t:
            var mult: Int
            if unit == 0x48:  # 'H'
                mult = 3600
            elif unit == 0x4D:  # 'M'
                mult = 60
            elif unit == 0x53:  # 'S'
                mult = 1
            else:
                return _D_TIME_UNIT
            if mult * value > _U32_MAX:
                return _D_VALUE
            second += mult * value
            if has_fraction:
                var extra = fraction * Float64(mult)
                var whole = floor(extra)
                second += Int(whole)
                micro += _round_half_away((extra - whole) * 1_000_000.0)
            if second > _U32_MAX or micro > _U32_MAX:
                return _D_VALUE
        else:
            var mult: Int
            if unit == 0x59:  # 'Y'
                mult = 365
            elif unit == 0x4D:  # 'M'
                mult = 30
            elif unit == 0x57:  # 'W'
                mult = 7
            elif unit == 0x44:  # 'D'
                mult = 1
            else:
                return _D_DATE_UNIT
            if mult * value > _U32_MAX:
                return _D_VALUE
            day += mult * value
            if has_fraction:
                var extra_days = fraction * Float64(mult)
                var whole_days = floor(extra_days)
                day += Int(whole_days)
                var extra = (extra_days - whole_days) * 86_400.0
                var whole = floor(extra)
                second += Int(whole)
                micro += _round_half_away((extra - whole) * 1_000_000.0)
            if day > _U32_MAX or second > _U32_MAX or micro > _U32_MAX:
                return _D_VALUE
        quantities += 1
        pos += 1
    if quantities == 0:
        return _TOO_SHORT
    return _OK


def _d_clock(b: Span[Byte, _], at: Int, most_hours: Int, mut day: Int, mut second: Int, mut micro: Int) -> Int:
    """`H:MM[:SS[.ffffff]]` from `at` to the end, the hours any number of
    digits up to `most_hours` (a day's 23 after a count of days)."""
    if len(b) - at < 5:
        return _TOO_SHORT
    var pos = at
    var hour = 0
    var over = False
    while True:
        var c = _at(b, pos)
        if c == 0x3A:
            break
        if c < 0x30 or c > 0x39:
            return _HOUR
        if hour <= most_hours:
            hour = hour * 10 + (c - 0x30)
        else:
            over = True
        pos += 1
    if pos == at:
        return _HOUR
    if over or hour > most_hours:
        return _D_HOURS
    if len(b) - pos < 3:
        return _TOO_SHORT
    var m1 = _digit(b, pos + 1)
    var m2 = _digit(b, pos + 2)
    if m1 < 0 or m2 < 0:
        return _MINUTE
    var minute = m1 * 10 + m2
    if minute > 59:
        return _RANGE_MINUTE
    pos += 3
    var sec = 0
    var us = 0
    if _at(b, pos) == 0x3A:
        var s1 = _digit(b, pos + 1)
        if s1 < 0:
            return _SECOND
        var s2 = _digit(b, pos + 2)
        if s2 < 0:
            return _SECOND
        sec = s1 * 10 + s2
        if sec > 59:
            return _RANGE_SECOND
        pos += 3
        var sep = _at(b, pos)
        if sep == 0x2E or sep == 0x2C:
            pos += 1
            var i = 0
            while True:
                var c = _digit(b, pos + i)
                if c < 0:
                    break
                if i < 6:
                    us = us * 10 + c
                i += 1
            if i == 0:
                return _FRACTION_MISSING
            var k = i
            while k < 6:
                us *= 10
                k += 1
            pos += i
    if len(b) > pos:
        return _EXTRA
    day += hour // 24
    second += (hour % 24) * 3600 + minute * 60 + sec
    micro += us
    return _OK


def _d_days(b: Span[Byte, _], start: Int, mut day: Int, mut second: Int, mut micro: Int) -> Int:
    """`N d`, `N day[s]` (`D`, `DAY[S]`, `Day[s]`), a space allowed before
    the word, then `,` and a space, each optional, and a clock."""
    var pos = start
    var value = 0
    var code = _d_number(b, pos, value)
    if code != _OK:
        return code
    if _at(b, pos) == 0x20:
        pos += 1
    var c = _at(b, pos)
    if c != 0x64 and c != 0x44:  # 'd', 'D'
        return _D_DAYS
    pos += 1
    var next = _at(b, pos)
    if next == 0x61:  # "ay", then "s"
        if _at(b, pos + 1) != 0x79:
            return _D_DAYS
        pos += 2
        if _at(b, pos) == 0x73:
            pos += 1
    elif next == 0x41:  # "AY", then "S"
        if _at(b, pos + 1) != 0x59:
            return _D_DAYS
        pos += 2
        if _at(b, pos) == 0x53:
            pos += 1
    if _at(b, pos) == 0x2C:
        pos += 1
    if _at(b, pos) == 0x20:
        pos += 1
    day = value
    if pos >= len(b):
        return _OK
    return _d_clock(b, pos, 23, day, second, micro)


def _d_settle(negative: Bool, day_in: Int, second_in: Int, micro_in: Int, mut d: TimeDelta) -> Int:
    """Seconds and microseconds carried up; no more than 999,999,999
    days."""
    var second = second_in + micro_in // 1_000_000
    var micro = micro_in % 1_000_000
    var day = day_in + second // 86_400
    second = second % 86_400
    if day > _MAX_DAYS:
        return _D_TOO_LARGE
    d = TimeDelta(day, second, micro, negative and (day != 0 or second != 0 or micro != 0))
    return _OK


def _duration_text(b: Span[Byte, _], mut d: TimeDelta) -> Int:
    """speedate's `Duration::parse_bytes`."""
    if len(b) == 0:
        return _TOO_SHORT
    var negative = b[0] == 0x2D
    var offset = 1 if (negative or b[0] == 0x2B) else 0
    var day = 0
    var second = 0
    var micro = 0
    var code: Int
    if _at(b, offset) == 0x50:  # 'P'
        code = _d_iso(b, offset + 1, day, second, micro)
    else:
        var days_form = len(b) < 5
        for c in b:
            if c == 0x64 or c == 0x44:
                days_form = True
        if days_form:
            code = _d_days(b, offset, day, second, micro)
        else:
            code = _d_clock(b, offset, _CLOCK_HOURS, day, second, micro)
    if code != _OK:
        return code
    return _d_settle(negative, day, second, micro, d)


def timedelta_from_text(text: StringSpan, mut d: TimeDelta, mut why: Invalid) -> Bool:
    """A timedelta from text (a query parameter, a JSON string): ISO 8601,
    `D days, H:MM:SS`, or a clock alone."""
    var code = _duration_text(text.as_bytes(), d)
    if code != _OK:
        why.set("time_delta_parsing", _message(code))
        return False
    return True


comptime _MOST_SECONDS = 86_399_999_913_600
"""999,999,999 days, in seconds."""


def timedelta_from_int(seconds: Int, mut d: TimeDelta, mut why: Invalid) -> Bool:
    """A JSON integer: that many seconds. (Past 999,999,999 days Python's
    own range ends, a second sooner going back than forward, as its
    `timedelta` keeps a negative one.)"""
    var negative = seconds < 0
    if seconds == Int.MIN or (negative and -seconds > _MOST_SECONDS) or seconds >= _MOST_SECONDS + 86_400:
        why.set("time_delta_parsing", _message(_D_TOO_LARGE))
        return False
    var size = -seconds if negative else seconds
    d = TimeDelta(size // 86_400, size % 86_400, 0, negative)
    return True


def timedelta_past_64_bits(mut why: Invalid):
    why.set("time_delta_parsing", _message(_D_TOO_LARGE))


def timedelta_from_float(seconds: Float64, mut d: TimeDelta, mut why: Invalid) -> Bool:
    """A JSON number with a fraction or an exponent: seconds, to the
    microsecond."""
    var negative = seconds < 0.0
    var size = -seconds if negative else seconds
    if not (size < Float64(_MOST_SECONDS + 86_400)):
        why.set("time_delta_parsing", _message(_D_TOO_LARGE))
        return False
    var whole = Int(floor(size))
    var micro = _round_half_away((size - floor(size)) * 1_000_000.0)
    if micro >= 1_000_000:
        whole += 1
        micro -= 1_000_000
    if whole >= _MOST_SECONDS + 86_400 or (negative and (whole > _MOST_SECONDS or (whole == _MOST_SECONDS and micro > 0))):
        why.set("time_delta_parsing", _message(_D_TOO_LARGE))
        return False
    d = TimeDelta(whole // 86_400, whole % 86_400, micro, negative and (whole != 0 or micro != 0))
    return True


# ------------------------------------------------------------------ UUIDs


def _nibble(c: Int) -> Int:
    if c >= 0x30 and c <= 0x39:
        return c - 0x30
    if c >= 0x61 and c <= 0x66:
        return c - 0x61 + 10
    if c >= 0x41 and c <= 0x46:
        return c - 0x41 + 10
    return -1


def _hex_run(b: Span[Byte, _], start: Int, n: Int, mut hi: UInt64, mut lo: UInt64, mut count: Int) -> Bool:
    """Append `n` hex digits from `start` to the 128 bits (`count` so far)."""
    for i in range(n):
        var v = _nibble(Int(b[start + i]))
        if v < 0:
            return False
        if count < 16:
            hi = (hi << 4) | UInt64(v)
        else:
            lo = (lo << 4) | UInt64(v)
        count += 1
    return True


def _hyphenated(b: Span[Byte, _], at: Int, mut u: UUID) -> Bool:
    """The 36 bytes from `at`: 8-4-4-4-12 hex digits."""
    var hi = UInt64(0)
    var lo = UInt64(0)
    var count = 0
    var starts = [0, 9, 14, 19, 24]
    var lens = [8, 4, 4, 4, 12]
    for g in range(5):
        if g > 0 and b[at + starts[g] - 1] != 0x2D:
            return False
        if not _hex_run(b, at + starts[g], lens[g], hi, lo, count):
            return False
    u = UUID(hi, lo)
    return True


def _uuid_error(text: StringSpan, hyphenated: Bool = False) -> String:
    """Why `text` isn't a UUID, in the words Pydantic gives (the uuid
    crate's `InvalidUuid::into_err`): the first bad character, else the
    length, the number of groups, or a group's length. The 36 bytes a
    hyphenated parse failed on (`hyphenated`) are explained as they are,
    braces or `urn:uuid:` included."""
    var b = text.as_bytes()
    var n = len(b)
    var start = 0
    var simple = not hyphenated
    if hyphenated:
        pass
    elif n >= 2 and b[0] == 0x7B and b[n - 1] == 0x7D:
        start = 1
        n -= 1
        simple = False
    elif n >= 9 and text.startswith("urn:uuid:"):
        start = 9
        simple = False
    var hyphens = 0
    var bounds = [0, 0, 0, 0]
    var i = start
    while i < n:
        var c = Int(b[i])
        if c >= 0x80:
            # A character of several bytes: never a hex digit.
            var w = 2 if c < 0xE0 else (3 if c < 0xF0 else 4)
            return String("invalid character: found `", StringSlice(unsafe_from_utf8=b[i : min(i + w, len(b))]), "` at ", i)
        if c == 0x2D:
            if hyphens < 4:
                bounds[hyphens] = i - start
            hyphens += 1
        elif _nibble(c) < 0:
            return String("invalid character: found `", chr(c), "` at ", i)
        i += 1
    if hyphens == 0 and simple:
        return String("invalid length: found ", len(b))
    if hyphens != 4:
        return String("invalid group count: expected 5, found ", hyphens + 1)
    var starts = [0, 9, 14, 19, 24]
    var lens = [8, 4, 4, 4, 12]
    for g in range(4):
        if bounds[g] != starts[g + 1] - 1:
            return String("invalid group length in group ", g, ": expected ", lens[g], ", found ", bounds[g] - starts[g])
    # The last group is too long or short: measured, as the crate does,
    # from the whole input's length.
    return String("invalid group length in group 4: expected 12, found ", len(b) - starts[4])


def uuid_from_text(text: StringSpan, mut u: UUID, mut why: Invalid) -> Bool:
    """A UUID from text (the uuid crate's `try_parse`, as Pydantic uses
    it)."""
    var b = text.as_bytes()
    var n = len(b)
    if n > 45:
        # Longer than any form (`urn:uuid:` and 36): the crate says so first.
        why.set("uuid_parsing", String("invalid length: found ", n))
        return False
    if n == 32:
        var hi = UInt64(0)
        var lo = UInt64(0)
        var count = 0
        if _hex_run(b, 0, 32, hi, lo, count):
            u = UUID(hi, lo)
            return True
        why.set("uuid_parsing", _uuid_error(text))
        return False
    if n == 36:
        if _hyphenated(b, 0, u):
            return True
        why.set("uuid_parsing", _uuid_error(text, hyphenated=True))
        return False
    if (n == 38 and b[0] == 0x7B and b[37] == 0x7D) or (n == 45 and text.startswith("urn:uuid:")):
        var at = 1 if n == 38 else 9
        if _hyphenated(b, at, u):
            return True
        # The crate explains the inner 36 bytes, without the wrapping.
        why.set("uuid_parsing", _uuid_error(StringSlice(unsafe_from_utf8=b[at : at + 36]), hyphenated=True))
        return False
    why.set("uuid_parsing", _uuid_error(text))
    return False
