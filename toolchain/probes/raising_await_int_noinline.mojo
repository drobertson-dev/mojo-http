"""Native raising-await success/error before/after suspension, Int result."""
from std.testing import assert_equal
from runtime.coroutine_bridge import Checkpoint, DriverState, drive

comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]

@no_inline
async def leaf(state: StatePtr, fail: Bool, suspend: Bool) raises -> Int:
    if suspend:
        _ = await Checkpoint(state)
    if fail:
        raise Error("expected nested error")
    return 42

@no_inline
async def middle(state: StatePtr, fail: Bool, suspend: Bool) raises -> Int:
    return 1 + await leaf(state, fail, suspend)

@no_inline
async def root(state: StatePtr, fail: Bool, suspend: Bool) -> Int:
    try:
        return await middle(state, fail, suspend)
    except error:
        if String(error) == "expected nested error":
            return 100
        return -1

def main() raises:
    for _ in range(1_000):
        for fail in range(2):
            for suspend in range(2):
                var state = DriverState()
                var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
                assert_equal(drive(root(sp, fail != 0, suspend != 0), state), 100 if fail else 43)
                assert_equal(state.suspensions, suspend)
    print("PASS 4,000 nested raising-await Int lifecycles")
