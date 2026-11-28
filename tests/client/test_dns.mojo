# The outbound client's lookups (mojo_http/client/dns.mojo): getaddrinfo on
# a thread of its own, its addresses read after the notice; a name that
# can't resolve; and a deadline that passes first, the lookup freeing itself
# when its thread is done.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.client.dns import (
    lookup_count,
    lookup_failed,
    lookup_ip,
    lookup_notice,
    lookup_v6,
    release_lookup,
    start_lookup,
)
from mojo_http.runtime import Runtime, Status, now_ns, sleep_ms, wait_notice_until


__async def look(lk: Int, ms: Int, out_addr: Int) -> Int:
    """Wait for the lookup; write how many addresses, and whether 127.0.0.1
    or ::1 is among them, to the two Ints at `out_addr`. The wait's
    status."""
    var st = __await wait_notice_until(lookup_notice(lk), now_ns() + ms * 1_000_000)
    record(lk, st.code, out_addr)
    return st.code


@no_inline
def record(lk: Int, code: Int, out_addr: Int):
    var out = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=out_addr)
    var loop = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=out_addr + 8)
    if code == Status.OK.code:
        out[] = lookup_count(lk) if lookup_failed(lk) == 0 else -1
        for i in range(lookup_count(lk)):
            var ip = lookup_ip(lk, i)
            var v6 = lookup_v6(lk, i)
            if ip == 0x7F000001 or (ip == -2 and v6.hi == 0 and v6.lo == 1):
                loop[] = 1
    release_lookup(lk)


def run(name: String, ms: Int) -> Tuple[Int, Int, Int]:
    var out: List[Int] = [0, 0]
    var rt = Runtime()
    var lk = start_lookup(name)
    var st = rt.block_on(look(lk, ms, Int(out.unsafe_ptr())))
    return (st, out[0], out[1])


def test_localhost() raises:
    var r = run("localhost", 5000)
    assert_equal(r[0], Status.OK.code)
    assert_true(r[1] >= 1, String(r[1]))
    assert_equal(r[2], 1)  # the loopback address, IPv4 or IPv6


def test_name_that_cant_resolve() raises:
    var r = run("no-such-host.invalid", 10000)
    assert_equal(r[0], Status.OK.code)
    assert_equal(r[1], -1)


def test_deadline_first() raises:
    # A deadline already past: TIMED_OUT at once; the lookup's thread
    # finishes later and frees it (no leak, no use after free under ASAN).
    var r = run("localhost", -1)
    assert_equal(r[0], Status.TIMED_OUT.code)
    var rt = Runtime()
    _ = rt.block_on(pause())


__async def pause() -> Int:
    _ = __await sleep_ms(200)
    return 0


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
