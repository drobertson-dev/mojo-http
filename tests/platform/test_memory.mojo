# The memory gauge (mojo_http/platform/memory.mojo): a cgroup's memory.stat summed to what
# cannot be reclaimed, and the gauge on this machine, whatever it finds to read.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.platform.memory import MemoryGauge, automatic_budget, stat_sum

comptime _MIB = 1024 * 1024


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


def test_the_automatic_budget_in_a_container_the_server_has_to_itself() raises:
    # A quarter of the limit is kept back; 256 MiB where a quarter is less; never more
    # than half.
    assert_equal(automatic_budget(4096 * _MIB, False), 3072 * _MIB)
    assert_equal(automatic_budget(1024 * _MIB, False), 768 * _MIB)
    assert_equal(automatic_budget(768 * _MIB, False), 512 * _MIB)
    assert_equal(automatic_budget(512 * _MIB, False), 256 * _MIB)
    assert_equal(automatic_budget(256 * _MIB, False), 128 * _MIB)
    # With no limit but the machine: half of it, for the process alone.
    assert_equal(automatic_budget(24576 * _MIB, True), 12288 * _MIB)


def test_the_automatic_budget_keeps_its_reserve_out_of_what_the_application_leaves() raises:
    # An application holding 3.2 GiB of 4 before the first connection: counted from
    # the limit alone the budget would be 3 GiB, passed already. The reserve is taken
    # from the 896 MiB it leaves: 256 MiB, a quarter being less.
    assert_equal(automatic_budget(4096 * _MIB, False, 3200 * _MIB), 3840 * _MIB)
    # 300 MiB of 512: half of the 212 left.
    assert_equal(automatic_budget(512 * _MIB, False, 300 * _MIB), 406 * _MIB)
    # Half of a large container: a quarter of the other half.
    assert_equal(automatic_budget(16384 * _MIB, False, 8192 * _MIB), 14336 * _MIB)
    # What a server alone holds as it starts moves the budget by a quarter of it.
    assert_equal(automatic_budget(4096 * _MIB, False, 16 * _MIB), 3076 * _MIB)
    # The budget is never under what is held already, and never past the limit: an
    # application that has all of it leaves no room to keep a reserve in.
    for base in [0, 100, 300, 500, 511]:
        var b = automatic_budget(512 * _MIB, False, base * _MIB)
        assert_true(b >= base * _MIB and b <= 512 * _MIB, String(base, ": ", b))
    assert_equal(automatic_budget(512 * _MIB, False, 512 * _MIB), 512 * _MIB)
    assert_equal(automatic_budget(512 * _MIB, False, 600 * _MIB), 512 * _MIB)
    assert_equal(automatic_budget(512 * _MIB, False, -5), 256 * _MIB)
    # The machine: halfway from what the process holds to all of it.
    assert_equal(automatic_budget(24576 * _MIB, True, 8192 * _MIB), 16384 * _MIB)
    assert_equal(automatic_budget(24576 * _MIB, True, 30000 * _MIB), 24576 * _MIB)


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
    # What is held before the first connection never moves the automatic budget down
    # (in a container of 1 GiB or less the reserve can stay at 256 MiB, and the budget
    # where it was), keeps it inside the limit, and moves no other.
    assert_true(g.budget(0, held) >= g.budget(0) and g.budget(0, held) < g.limit)
    assert_equal(g.budget(0, held), automatic_budget(g.limit, g.machine, held))
    assert_equal(g.budget(123456, held), 123456)
    assert_equal(g.budget(-1, held), 0)
    # Holding more is seen: 64 MiB touched.
    var block = List[UInt8](length=64 * 1024 * 1024, fill=1)
    var more = g.held()
    assert_true(more >= held + 48 * 1024 * 1024, String(held, " then ", more))
    _ = block^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
