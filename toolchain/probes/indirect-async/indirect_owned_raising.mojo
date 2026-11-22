"""Deferred indirect calls own large inputs and reclaim inputs/results once.

All untracked counter/control pointers are owned by the test until the root
has completed and been destroyed. The factory returns before the first resume.
"""
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from runtime.coroutine_bridge import CoroutineControl, ControlPtr, NativeRoot, ResultSlot, NativeAwait, resume

comptime CounterPtr = Pointer[Int, MutUntrackedOrigin]

struct Payload(Movable):
    var drops: CounterPtr
    var words: Array[Int, 256]
    var text: String

    def __init__(out self, drops: CounterPtr, seed: Int):
        self.drops = drops
        self.words = Array[Int, 256](fill=seed)
        self.text = String("payload")

    def checksum(self) -> Int:
        var total = self.text.byte_length()
        for i in range(256):
            total += self.words[i]
        return total

    def __deinit__(deinit self):
        self.drops[] += 1

comptime Handler = __async def(var Payload, ControlPtr, Bool) thin raises -> Payload

@no_inline
__async def immediate(var value: Payload, control: ControlPtr, fail: Bool) raises -> Payload:
    if fail:
        raise Error("indirect expected")
    return value^

@no_inline
__async def suspended(var value: Payload, control: ControlPtr, fail: Bool) raises -> Payload:
    _ = __await NativeAwait(control)
    if fail:
        raise Error("indirect expected")
    return value^

@no_inline
__async def invoke(h: Handler, var value: Payload, control: ControlPtr, fail: Bool) -> Int:
    try:
        var result = __await h(value^, control, fail)
        return result.checksum()
    except error:
        if String(error) != "indirect expected":
            return -999
        return -1

@no_inline
def factory(h: Handler, control: ControlPtr, result: CounterPtr, drops: CounterPtr, seed: Int, fail: Bool) -> NativeRoot:
    var value = Payload(drops, seed)
    return NativeRoot(invoke(h, value^, control, fail), control, result)

def main() raises:
    var table = List[Handler]()
    table.append(immediate)
    table.append(suspended)
    var drops = OwnedPointer(Int(0))
    var dp = drops.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    for i in range(2000):
        var control = OwnedPointer(CoroutineControl())
        var cp = control.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        var result = ResultSlot[Int]()
        var suspended_case = i % 2 == 1
        var fail = i % 4 >= 2
        var root = factory(table.unsafe_get(i % 2), cp, result.pointer(), dp, i + 1, fail)
        assert_equal(drops[], i)
        resume(cp)
        if suspended_case:
            assert_true(not cp[].completed)
            assert_equal(drops[], i)
            resume(cp)
        assert_true(cp[].completed)
        result.initialized = True
        assert_equal(result.take(), -1 if fail else 7 + 256 * (i + 1))
        assert_equal(drops[], i + 1)
        _ = root^
        _ = control^
    assert_equal(drops[], 2000)
    _ = drops^
    print("PASS indirect owned raising: 2000 immediate/suspended success/error calls")
