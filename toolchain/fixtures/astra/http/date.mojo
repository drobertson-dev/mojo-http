"""Worker-local IMF-fixdate cache, refreshed once per wall-clock second.

Civil-date arithmetic follows the user's parallel mojo-http DateCache, itself
using Howard Hinnant's civil-from-days algorithm. This uses bounded storage.
"""

from std.ffi import external_call
from std.os import abort
from std.sys import CompilationTarget
from platform.events import TimeSpec
from http.storage import BoundedBuffer


struct DateCache:
    var line: BoundedBuffer
    var second: Int
    var next_check: Int

    def __init__(out self):
        self.line = BoundedBuffer(64)
        self.second = -1
        self.next_check = 0

    def two(mut self, value: Int):
        _ = self.line.byte(48 + value // 10)
        _ = self.line.byte(48 + value % 10)

    def refresh(mut self, monotonic_ns: Int = -1):
        # A caller that already read the monotonic clock can reuse this Date
        # until the next wall-second boundary. Recheck at least once a second
        # so wall-clock adjustments do not leave a permanently stale header.
        if monotonic_ns >= 0 and monotonic_ns < self.next_check:
            return
        var now = Int(0)
        var fraction = Int(0)
        comptime if CompilationTarget.is_linux():
            var stamp = TimeSpec(0, 0)
            # CLOCK_REALTIME; match std.time's native C declaration.
            var error = external_call["clock_gettime", Int32](
                Int32(0), Pointer(to=stamp)
            )
            if error != 0:
                abort("clock_gettime for HTTP Date failed")
            now = Int(stamp.sec)
            fraction = Int(stamp.nsec)
        else:
            var stamp = Int(
                external_call["clock_gettime_nsec_np", Int64](Int32(0))
            )
            now = stamp // 1_000_000_000
            fraction = stamp % 1_000_000_000
        if monotonic_ns >= 0:
            self.next_check = monotonic_ns + 1_000_000_000 - fraction
        if now == self.second:
            return
        self.second = now
        var days = now // 86400
        var secs = now % 86400
        var z = days + 719468
        var era = z // 146097
        var doe = z - era * 146097
        var yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
        var year = yoe + era * 400
        var doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
        var mp = (5 * doy + 2) // 153
        var day = doy - (153 * mp + 2) // 5 + 1
        var month = mp + 3 if mp < 10 else mp - 9
        if month <= 2:
            year += 1
        comptime WEEKDAYS = "SunMonTueWedThuFriSat"
        comptime MONTHS = "JanFebMarAprMayJunJulAugSepOctNovDec"
        self.line.clear()
        _ = self.line.append("Date: ")
        _ = self.line.append_raw(Int(WEEKDAYS.ptr()) + ((days + 4) % 7) * 3, 3)
        _ = self.line.append(", ")
        self.two(day)
        _ = self.line.byte(32)
        _ = self.line.append_raw(Int(MONTHS.ptr()) + (month - 1) * 3, 3)
        _ = self.line.byte(32)
        _ = self.line.number(year)
        _ = self.line.byte(32)
        self.two(secs // 3600)
        _ = self.line.byte(58)
        self.two((secs // 60) % 60)
        _ = self.line.byte(58)
        self.two(secs % 60)
        _ = self.line.append(" GMT\r\n")


def reason(code: Int) -> StaticString:
    if code == 200:
        return "OK"
    if code == 204:
        return "No Content"
    if code == 304:
        return "Not Modified"
    if code == 400:
        return "Bad Request"
    if code == 404:
        return "Not Found"
    if code == 408:
        return "Request Timeout"
    if code == 413:
        return "Content Too Large"
    if code == 414:
        return "URI Too Long"
    if code == 417:
        return "Expectation Failed"
    if code == 426:
        return "Upgrade Required"
    if code == 431:
        return "Request Header Fields Too Large"
    if code == 500:
        return "Internal Server Error"
    if code == 501:
        return "Not Implemented"
    if code == 505:
        return "HTTP Version Not Supported"
    return "Unknown"
