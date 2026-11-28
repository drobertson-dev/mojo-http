"""Owned coroutine inputs must outlive a returning factory's stack frame.

The caller retains control, results and counters through completion. The owned
payload is transferred into the coroutine before the factory returns.
"""
from std.collections import Optional
from std.memory import OwnedPointer
from std.testing import assert_equal, assert_true
from runtime.coroutine_bridge import (
    CoroutineControl,
    ControlPtr,
    NativeRoot,
    ResultSlot,
    NativeAwait,
    resume,
)

comptime CounterPtr = Pointer[Int, MutUntrackedOrigin]


trait PayloadLike:
    def checksum(self) -> Int:
        ...


struct Payload(Movable, PayloadLike):
    var drops: CounterPtr
    var text: String
    var words: Array[Int, 256]

    def __init__(out self, drops: CounterPtr, seed: Int):
        self.drops = drops
        self.text = String("heap-backed owned payload beyond the factory stack")
        self.words = Array[Int, 256](fill=seed)

    def checksum(self) -> Int:
        var result = self.text.byte_length()
        for i in range(256):
            result += self.words[i]
        return result

    def __deinit__(deinit self):
        self.drops[] += 1


@no_inline
__async def consume(var value: Payload, control: ControlPtr) -> Int:
    var before = value.checksum()
    if not __await NativeAwait(control):
        return -1
    return before + value.checksum()


@always_inline
__async def consume_inline(var value: Payload, control: ControlPtr) -> Int:
    var before = value.checksum()
    if not __await NativeAwait(control):
        return -1
    return before + value.checksum()


@no_inline
__async def consume_generic[
    T: Movable & Deinitable & PayloadLike
](var value: T, control: ControlPtr,) -> Int:
    var before = value.checksum()
    if not __await NativeAwait(control):
        return -1
    return before + value.checksum()


@no_inline
__async def nested(var value: Payload, control: ControlPtr) -> Int:
    return __await consume(value^, control)


@no_inline
__async def fallible(var value: Payload, control: ControlPtr) raises -> Int:
    _ = __await NativeAwait(control)
    if value.checksum() > 0:
        raise Error("owned payload error")
    return 0


@no_inline
__async def catch_error(var value: Payload, control: ControlPtr) -> Int:
    try:
        return __await fallible(value^, control)
    except:
        return -2


@no_inline
def factory[
    mode: Int
](
    control: ControlPtr,
    result: CounterPtr,
    drops: CounterPtr,
    seed: Int,
) -> NativeRoot:
    var value = Payload(drops, seed)
    comptime if mode == 0 or mode == 5:
        return NativeRoot(consume(value^, control), control, result)
    elif mode == 1:
        return NativeRoot(consume_inline(value^, control), control, result)
    elif mode == 2:
        return NativeRoot(consume_generic(value^, control), control, result)
    elif mode == 3:
        return NativeRoot(nested(value^, control), control, result)
    else:
        return NativeRoot(catch_error(value^, control), control, result)


def test_mode[mode: Int]() raises:
    var drops = OwnedPointer(Int(0))
    var dp = drops.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    for i in range(500):
        var control = OwnedPointer(CoroutineControl())
        var cp = control.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        var result = ResultSlot[Int]()
        var root = factory[mode](cp, result.pointer(), dp, i + 1)
        assert_equal(drops[], i)
        resume(cp)
        assert_true(not cp[].completed)
        assert_equal(drops[], i)
        comptime if mode == 5:
            cp[].cancelled = True
        resume(cp)
        assert_true(cp[].completed)
        result.initialized = True
        comptime if mode == 4:
            assert_equal(result.take(), -2)
        elif mode == 5:
            assert_equal(result.take(), -1)
        else:
            assert_equal(result.take(), 2 * (50 + 256 * (i + 1)))
        assert_equal(drops[], i + 1)
        _ = root^
        _ = control^
    assert_equal(drops[], 500)
    _ = drops^
    print("PASS owned payload mode", mode)


@no_inline
__async def consume_string(var text: String, control: ControlPtr) -> Int:
    var before = text.byte_length()
    _ = __await NativeAwait(control)
    return before + text.byte_length()


@no_inline
def string_factory(
    control: ControlPtr, result: CounterPtr, large: Bool
) -> NativeRoot:
    var text = String("short")
    if large:
        text = String("heap-backed owned payload beyond the factory stack")
    return NativeRoot(consume_string(text^, control), control, result)


def test_strings() raises:
    for i in range(1000):
        var control = OwnedPointer(CoroutineControl())
        var cp = control.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        var result = ResultSlot[Int]()
        var large = i % 2 == 1
        var root = string_factory(cp, result.pointer(), large)
        resume(cp)
        assert_true(not cp[].completed)
        resume(cp)
        assert_true(cp[].completed)
        result.initialized = True
        assert_equal(result.take(), 100 if large else 10)
        _ = root^
        _ = control^
    print("PASS owned short and heap-backed strings")


@no_inline
__async def consume_optional(
    var value: Payload, control: ControlPtr, var limit: Optional[Int] = None
) -> Int:
    var before = value.checksum()
    if not __await NativeAwait(control):
        return -1
    return before + value.checksum() + (limit.value() if limit else 0)


@no_inline
__async def default_argument_parent(
    control: ControlPtr, drops: CounterPtr, seed: Int
) -> Int:
    # A default Optional is materialized between creation and awaiting the child.
    # The owned temporary must be copied before its stack lifetime ends.
    return __await consume_optional(Payload(drops, seed), control)


def test_default_argument() raises:
    var drops = OwnedPointer(Int(0))
    var dp = drops.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    for i in range(500):
        var control = OwnedPointer(CoroutineControl())
        var cp = control.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        var result = ResultSlot[Int]()
        var root = NativeRoot(
            default_argument_parent(cp, dp, i + 1), cp, result.pointer()
        )
        resume(cp)
        assert_true(not cp[].completed)
        assert_equal(drops[], i)
        resume(cp)
        assert_true(cp[].completed)
        result.initialized = True
        assert_equal(result.take(), 2 * (50 + 256 * (i + 1)))
        assert_equal(drops[], i + 1)
        _ = root^
        _ = control^
    _ = drops^
    print("PASS owned temporary with default async argument")


def main() raises:
    test_mode[0]()
    test_mode[1]()
    test_mode[2]()
    test_mode[3]()
    test_mode[4]()
    test_mode[5]()
    test_strings()
    test_default_argument()
