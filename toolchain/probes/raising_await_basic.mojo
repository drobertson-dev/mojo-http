"""Immediate raising-await success/error repeated through scoped driver."""
from std.testing import assert_equal
from runtime.coroutine_bridge import DriverState, drive

async def child(fail: Bool) raises -> Int:
    if fail:
        raise Error("probe")
    return 23

async def root(fail: Bool) -> Int:
    try:
        return await child(fail)
    except:
        return 42

def main() raises:
    for i in range(10_000):
        var state = DriverState()
        var fail = i % 2 != 0
        assert_equal(drive(root(fail), state), 42 if fail else 23)
    print("PASS 10,000 immediate raising-await success/error lifecycles")
