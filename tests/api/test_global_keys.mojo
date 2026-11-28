# A process-wide global whose name is built from a parameter must not
# allocate on each lookup. On Mojo 1.2, `_Global["prefix:" + name, ...]`
# materializes the joined name at every use and never frees it (64 bytes a
# lookup, finding R17); `get_static_string` keeps it in static memory. The
# regex cache and the body plan are looked up per request, so either would
# grow a server's memory without bound.

from std.ffi import external_call
from std.os import getenv
from std.sys.info import CompilationTarget
from std.testing import assert_true, TestSuite

from mojo_http.api import Query, Route
from mojo_http.api.api import _embedded
from mojo_http.api.rules import matches

comptime LOOKUPS = 400_000
comptime ALLOWED = 4 * 1024 * 1024  # the old keys grew it by about 25 MB


struct Probe(Route):
    comptime Out = String
    var q: Query[Optional[Int]]

    def handle(self) raises -> String:
        return "ok"


def _peak_rss() -> Int:
    """The process's peak resident size in bytes (getrusage's ru_maxrss:
    bytes on macOS, KiB on Linux)."""
    var usage = List[Int](length=18, fill=0)
    _ = external_call["getrusage", Int32](Int32(0), usage.unsafe_ptr())
    comptime if CompilationTarget.is_macos():
        return usage[4]
    return usage[4] * 1024


def under_asan() -> Bool:
    """The sanitize lane runs with ASAN_OPTIONS set. ASAN keeps freed memory
    out of use for a while (its quarantine), so peak RSS grows by design."""
    return getenv("ASAN_OPTIONS").byte_length() > 0


def test_regex_cache_lookups_do_not_grow() raises:
    assert_true(matches["^[a-z]+[0-9]{3}$"]("abc123"))
    var before = _peak_rss()
    var hits = 0
    for _ in range(LOOKUPS):
        if matches["^[a-z]+[0-9]{3}$"]("abc123"):
            hits += 1
    assert_true(hits == LOOKUPS)
    var grew = _peak_rss() - before
    assert_true(under_asan() or grew < ALLOWED, String("peak RSS grew ", grew, " bytes"))


def test_body_plan_lookups_do_not_grow() raises:
    _ = _embedded[Probe]()
    var before = _peak_rss()
    var embedded = 0
    for _ in range(LOOKUPS):
        if _embedded[Probe]():
            embedded += 1
    assert_true(embedded == 0)
    var grew = _peak_rss() - before
    assert_true(under_asan() or grew < ALLOWED, String("peak RSS grew ", grew, " bytes"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
