"""Enter Mojo from pthread, create/run/destroy the coroutine on that thread."""

from std.ffi import external_call
from std.testing import assert_equal, assert_true
from std.sys import CompilationTarget
from std.os import abort
from runtime.coroutine_bridge import Checkpoint, DriverState, drive


comptime VoidPtr = Optional[Pointer[NoneType, MutUntrackedOrigin]]


struct ThreadResult:
    var value: Int
    var suspensions: Int
    var thread: UInt

    def __init__(out self):
        self.value = 0
        self.suspensions = 0
        self.thread = 0


__async def worker_body(state: Pointer[DriverState, MutUntrackedOrigin]) -> Int:
    var text = String("native Mojo on pthread")
    _ = __await Checkpoint(state)
    return text.byte_length()


def worker(argument: VoidPtr) abi("C") -> VoidPtr:
    var result = argument.value().unsafe_bitcast[ThreadResult]()
    var state = DriverState()
    var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    result[].value = drive(worker_body(sp), state)
    result[].suspensions = state.suspensions
    result[].thread = external_call["pthread_self", UInt]()
    return VoidPtr()


def main() raises:
    comptime assert (
        CompilationTarget.is_macos() or CompilationTarget.is_linux()
    ), "64-bit macOS/Linux pthread_t binding"
    var result = ThreadResult()
    var thread = UInt(0)
    var rp = Pointer(to=result).unsafe_origin_cast[MutUntrackedOrigin]()
    var status = external_call["pthread_create", Int32](
        Pointer(to=thread), VoidPtr(), worker, rp.unsafe_bitcast[NoneType]()
    )
    assert_equal(status, Int32(0))
    var joined = external_call["pthread_join", Int32](thread, VoidPtr())
    if joined != 0:
        # Do not unwind stack-owned argument storage while a worker may use it.
        abort("pthread_join failed")
    assert_equal(result.value, 22)
    assert_equal(result.suspensions, 1)
    assert_true(result.thread != external_call["pthread_self", UInt]())
    print("PASS native pthread entered Mojo and drove a worker-local coroutine")
