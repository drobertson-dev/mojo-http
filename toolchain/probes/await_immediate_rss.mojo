"""Normal-allocator fixed-depth ready/alternating child high-water evidence.

This process high-water measurement is not a live-allocation count. Child
results and cleanup are checked by the same owned-response probe used by ASAN.
"""
from std.sys import argv
from std.testing import assert_true
from probes.await_immediate_owned import run
from probes.await_child_rss_noinline import high_water_rss_bytes

def main() raises:
    var arguments = argv()
    var count = 1_000_000 if len(arguments) < 2 else Int(arguments[1])
    assert_true(count >= 100_000 and count <= 4_000_000 and count % 2 == 0)
    for mode in range(3):
        run(50_000, mode, -1, True)
        var before = high_water_rss_bytes()
        run(count, mode, -1, True)
        var after = high_water_rss_bytes()
        print("rss mode", mode, "count", count, "before", before, "after", after,
              "delta", after - before)
    print("PASS fixed-depth child memory samples with owned cleanup")
