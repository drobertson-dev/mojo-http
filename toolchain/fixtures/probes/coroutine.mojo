from std.testing import assert_equal
from runtime.coroutine_bridge import Checkpoint, DriverState, drive


async def child(state: Pointer[DriverState, MutUntrackedOrigin]) -> Int:
    _ = await Checkpoint(state)
    return 21


async def root(state: Pointer[DriverState, MutUntrackedOrigin]) -> Int:
    return 2 * await child(state)


def main() raises:
    var state = DriverState()
    var pointer = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var result = drive(root(pointer), state)
    assert_equal(result, 42)
    assert_equal(state.suspensions, 1)
    assert_equal(state.resumes, 2)
    print("PASS nested coroutine: result=42, suspensions=1, resumes=2")
