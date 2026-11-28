"""Native RSS growth during repeated awaits in one root coroutine.

RSS is getrusage(RUSAGE_SELF).ru_maxrss: a process high-water mark in bytes,
not a live-allocation count. Run each variant/size in a fresh process without
ASAN; the ordinary Mojo allocator and the ASAN allocator are different.
"""
from std.ffi import external_call
from std.sys import argv, CompilationTarget
from std.testing import assert_equal, assert_true
from runtime.coroutine_bridge import Checkpoint, DriverState, drive
comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]

@no_inline
def high_water_rss_bytes() raises -> Int:
    comptime assert CompilationTarget.is_macos() or CompilationTarget.is_linux(), "macOS/Linux 64-bit getrusage binding"
    # macOS/Linux LP64: two 16-byte timevals followed by fourteen 8-byte longs.
    # ru_maxrss is the first long at byte offset 32. Typed storage stays live
    # through the foreign call and the following read; no pointer-to-Int cast.
    var usage = Array[Int64, 18](fill=0)
    var status = external_call["getrusage", Int32](Int32(0), usage.unsafe_ptr())
    assert_equal(status, Int32(0))
    var result = Int(usage[4])
    _ = usage^
    return result * (1024 if CompilationTarget.is_linux() else 1)

@always_inline
async def child(state: StatePtr, value: Int) -> Int:
    if not await Checkpoint(state):
        return -1
    return value + 1

@no_inline
async def repeated_awaits(state: StatePtr, count: Int) -> Int:
    var i = 0
    var total = 0
    while True:
        # Return inside the loop: do not mix this memory experiment with the
        # separate defect involving two modified variables used after a loop.
        if i >= count:
            return total
        var value = await child(state, i)
        if value < 0:
            return -1
        total += value
        i += 1

@no_inline
def run(count: Int) raises:
    var state = DriverState()
    var pointer = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var result = drive(repeated_awaits(pointer, count), state, count + 16)
    assert_equal(result, count * (count + 1) // 2)
    assert_equal(state.suspensions, count)
    assert_equal(state.resumes, count + 1)
    assert_true(state.done)
    assert_true(not state.next)
    assert_true(not state.cancelled)

def main() raises:
    var count = 2_000_000
    var arguments = argv()
    if len(arguments) > 1:
        count = Int(arguments[1])
    assert_true(count > 0 and count <= 4_000_000)
    run(10_000)
    var before = high_water_rss_bytes()
    run(count)
    var after = high_water_rss_bytes()
    print("variant forced-inline")
    print("awaits", count)
    print("expected_result", count * (count + 1) // 2)
    print("rss_high_water_before_bytes", before)
    print("rss_high_water_after_bytes", after)
    print("rss_high_water_delta_bytes", after - before)
    print("rss_high_water_delta_bytes_per_await", Float64(after - before) / Float64(count))
    print("PASS exact result, suspension, resume, completion assertions")
