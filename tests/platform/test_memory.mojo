# The memory gauge (mojo_http/platform/memory.mojo): a cgroup's memory.stat summed to what
# cannot be reclaimed, and the gauge on this machine, whatever it finds to read.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.platform.memory import MemoryGauge, stat_sum


def test_what_cannot_be_reclaimed_is_anon_kernel_and_sock() raises:
    var text = String(
        "anon 1480589312\nfile 3219456\nkernel 50331648\nkernel_stack 32768\npagetables 4096\n"
        "sec_pagetables 0\npercpu 1024\nsock 1179648000\nvmalloc 0\nshmem 0\nanon_thp 7\nsocket 9\n"
    )
    assert_equal(stat_sum(Int(text.unsafe_ptr()), text.byte_length()), 1480589312 + 50331648 + 1179648000)
    # A file cut short, or one that says nothing, adds what it has.
    assert_equal(stat_sum(Int(text.unsafe_ptr()), 15), 1480589312)
    assert_equal(stat_sum(Int(text.unsafe_ptr()), 0), 0)
    var other = String("file 5\nanonymous 9\n")
    assert_equal(stat_sum(Int(other.unsafe_ptr()), other.byte_length()), 0)
    _ = text^
    _ = other^


def test_the_gauge_here() raises:
    var g = MemoryGauge()
    if g.limit == 0:
        # Nothing to read on this platform: no budget, nothing in use that is known.
        assert_equal(g.budget(0), 0)
        assert_equal(g.used(), 0)
        return
    assert_true(g.limit >= 64 * 1024 * 1024, String(g.limit))
    var used = g.used()
    var held = g.held()
    assert_true(held > 0 and used > 0, String(used, " ", held))
    assert_true(held <= g.limit, String(held, " of ", g.limit))
    # The automatic budget is inside the limit; one that is given is taken as given; a
    # negative one is none.
    assert_true(0 < g.budget(0) and g.budget(0) < g.limit)
    if g.machine:
        assert_equal(g.budget(0), g.limit // 2)
    else:
        assert_true(g.budget(0) >= g.limit // 2 and g.budget(0) <= g.limit // 4 * 3)
    assert_equal(g.budget(123456), 123456)
    assert_equal(g.budget(-1), 0)
    # Holding more is seen: 64 MiB touched.
    var block = List[UInt8](length=64 * 1024 * 1024, fill=1)
    var more = g.held()
    assert_true(more >= held + 48 * 1024 * 1024, String(held, " then ", more))
    _ = block^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
