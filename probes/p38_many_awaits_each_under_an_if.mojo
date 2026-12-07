# Probe 38: a coroutine with 120 awaits, each under its own `if` (this
# project's toolchain before its patch 0065: the build stops with "infinite
# loop"; found 2026-11-30 in a review of patches 0060 and 0061).
# STOCK: no build
# LEVELS: -O0 -O3
#
# The pass that numbers a coroutine's states walks every path through the
# function, and walks a block again when a path reaches it having passed
# more suspensions. With an await under each of many `if`s in a row the
# number of turns grows with the square of their count; the walk stopped at
# 20,000 turns, whatever the function, and called that an endless walk.
# About ninety such awaits were enough. The limit now follows the size of
# the function.
#
# Modular's 1.2.0 does not build an `await` of an `async def` called by name
# outside its own runtime.

from std.builtin._coroutine import _coro_resume_fn


@no_inline
__async def child(k: Int) -> Int:
    return k + 1


@no_inline
__async def many(k: Int) -> Int:
    var acc = 0
    if (k >> 0) & 1 == 1:
        acc += __await child(0)
        acc &= 0xFFFFFF
    if (k >> 1) & 1 == 1:
        acc += __await child(1)
        acc &= 0xFFFFFF
    if (k >> 2) & 1 == 1:
        acc += __await child(2)
        acc &= 0xFFFFFF
    if (k >> 3) & 1 == 1:
        acc += __await child(3)
        acc &= 0xFFFFFF
    if (k >> 4) & 1 == 1:
        acc += __await child(4)
        acc &= 0xFFFFFF
    if (k >> 5) & 1 == 1:
        acc += __await child(5)
        acc &= 0xFFFFFF
    if (k >> 6) & 1 == 1:
        acc += __await child(6)
        acc &= 0xFFFFFF
    if (k >> 7) & 1 == 1:
        acc += __await child(7)
        acc &= 0xFFFFFF
    if (k >> 8) & 1 == 1:
        acc += __await child(8)
        acc &= 0xFFFFFF
    if (k >> 0) & 1 == 1:
        acc += __await child(9)
        acc &= 0xFFFFFF
    if (k >> 1) & 1 == 1:
        acc += __await child(10)
        acc &= 0xFFFFFF
    if (k >> 2) & 1 == 1:
        acc += __await child(11)
        acc &= 0xFFFFFF
    if (k >> 3) & 1 == 1:
        acc += __await child(12)
        acc &= 0xFFFFFF
    if (k >> 4) & 1 == 1:
        acc += __await child(13)
        acc &= 0xFFFFFF
    if (k >> 5) & 1 == 1:
        acc += __await child(14)
        acc &= 0xFFFFFF
    if (k >> 6) & 1 == 1:
        acc += __await child(15)
        acc &= 0xFFFFFF
    if (k >> 7) & 1 == 1:
        acc += __await child(16)
        acc &= 0xFFFFFF
    if (k >> 8) & 1 == 1:
        acc += __await child(17)
        acc &= 0xFFFFFF
    if (k >> 0) & 1 == 1:
        acc += __await child(18)
        acc &= 0xFFFFFF
    if (k >> 1) & 1 == 1:
        acc += __await child(19)
        acc &= 0xFFFFFF
    if (k >> 2) & 1 == 1:
        acc += __await child(20)
        acc &= 0xFFFFFF
    if (k >> 3) & 1 == 1:
        acc += __await child(21)
        acc &= 0xFFFFFF
    if (k >> 4) & 1 == 1:
        acc += __await child(22)
        acc &= 0xFFFFFF
    if (k >> 5) & 1 == 1:
        acc += __await child(23)
        acc &= 0xFFFFFF
    if (k >> 6) & 1 == 1:
        acc += __await child(24)
        acc &= 0xFFFFFF
    if (k >> 7) & 1 == 1:
        acc += __await child(25)
        acc &= 0xFFFFFF
    if (k >> 8) & 1 == 1:
        acc += __await child(26)
        acc &= 0xFFFFFF
    if (k >> 0) & 1 == 1:
        acc += __await child(27)
        acc &= 0xFFFFFF
    if (k >> 1) & 1 == 1:
        acc += __await child(28)
        acc &= 0xFFFFFF
    if (k >> 2) & 1 == 1:
        acc += __await child(29)
        acc &= 0xFFFFFF
    if (k >> 3) & 1 == 1:
        acc += __await child(30)
        acc &= 0xFFFFFF
    if (k >> 4) & 1 == 1:
        acc += __await child(31)
        acc &= 0xFFFFFF
    if (k >> 5) & 1 == 1:
        acc += __await child(32)
        acc &= 0xFFFFFF
    if (k >> 6) & 1 == 1:
        acc += __await child(33)
        acc &= 0xFFFFFF
    if (k >> 7) & 1 == 1:
        acc += __await child(34)
        acc &= 0xFFFFFF
    if (k >> 8) & 1 == 1:
        acc += __await child(35)
        acc &= 0xFFFFFF
    if (k >> 0) & 1 == 1:
        acc += __await child(36)
        acc &= 0xFFFFFF
    if (k >> 1) & 1 == 1:
        acc += __await child(37)
        acc &= 0xFFFFFF
    if (k >> 2) & 1 == 1:
        acc += __await child(38)
        acc &= 0xFFFFFF
    if (k >> 3) & 1 == 1:
        acc += __await child(39)
        acc &= 0xFFFFFF
    if (k >> 4) & 1 == 1:
        acc += __await child(40)
        acc &= 0xFFFFFF
    if (k >> 5) & 1 == 1:
        acc += __await child(41)
        acc &= 0xFFFFFF
    if (k >> 6) & 1 == 1:
        acc += __await child(42)
        acc &= 0xFFFFFF
    if (k >> 7) & 1 == 1:
        acc += __await child(43)
        acc &= 0xFFFFFF
    if (k >> 8) & 1 == 1:
        acc += __await child(44)
        acc &= 0xFFFFFF
    if (k >> 0) & 1 == 1:
        acc += __await child(45)
        acc &= 0xFFFFFF
    if (k >> 1) & 1 == 1:
        acc += __await child(46)
        acc &= 0xFFFFFF
    if (k >> 2) & 1 == 1:
        acc += __await child(47)
        acc &= 0xFFFFFF
    if (k >> 3) & 1 == 1:
        acc += __await child(48)
        acc &= 0xFFFFFF
    if (k >> 4) & 1 == 1:
        acc += __await child(49)
        acc &= 0xFFFFFF
    if (k >> 5) & 1 == 1:
        acc += __await child(50)
        acc &= 0xFFFFFF
    if (k >> 6) & 1 == 1:
        acc += __await child(51)
        acc &= 0xFFFFFF
    if (k >> 7) & 1 == 1:
        acc += __await child(52)
        acc &= 0xFFFFFF
    if (k >> 8) & 1 == 1:
        acc += __await child(53)
        acc &= 0xFFFFFF
    if (k >> 0) & 1 == 1:
        acc += __await child(54)
        acc &= 0xFFFFFF
    if (k >> 1) & 1 == 1:
        acc += __await child(55)
        acc &= 0xFFFFFF
    if (k >> 2) & 1 == 1:
        acc += __await child(56)
        acc &= 0xFFFFFF
    if (k >> 3) & 1 == 1:
        acc += __await child(57)
        acc &= 0xFFFFFF
    if (k >> 4) & 1 == 1:
        acc += __await child(58)
        acc &= 0xFFFFFF
    if (k >> 5) & 1 == 1:
        acc += __await child(59)
        acc &= 0xFFFFFF
    if (k >> 6) & 1 == 1:
        acc += __await child(60)
        acc &= 0xFFFFFF
    if (k >> 7) & 1 == 1:
        acc += __await child(61)
        acc &= 0xFFFFFF
    if (k >> 8) & 1 == 1:
        acc += __await child(62)
        acc &= 0xFFFFFF
    if (k >> 0) & 1 == 1:
        acc += __await child(63)
        acc &= 0xFFFFFF
    if (k >> 1) & 1 == 1:
        acc += __await child(64)
        acc &= 0xFFFFFF
    if (k >> 2) & 1 == 1:
        acc += __await child(65)
        acc &= 0xFFFFFF
    if (k >> 3) & 1 == 1:
        acc += __await child(66)
        acc &= 0xFFFFFF
    if (k >> 4) & 1 == 1:
        acc += __await child(67)
        acc &= 0xFFFFFF
    if (k >> 5) & 1 == 1:
        acc += __await child(68)
        acc &= 0xFFFFFF
    if (k >> 6) & 1 == 1:
        acc += __await child(69)
        acc &= 0xFFFFFF
    if (k >> 7) & 1 == 1:
        acc += __await child(70)
        acc &= 0xFFFFFF
    if (k >> 8) & 1 == 1:
        acc += __await child(71)
        acc &= 0xFFFFFF
    if (k >> 0) & 1 == 1:
        acc += __await child(72)
        acc &= 0xFFFFFF
    if (k >> 1) & 1 == 1:
        acc += __await child(73)
        acc &= 0xFFFFFF
    if (k >> 2) & 1 == 1:
        acc += __await child(74)
        acc &= 0xFFFFFF
    if (k >> 3) & 1 == 1:
        acc += __await child(75)
        acc &= 0xFFFFFF
    if (k >> 4) & 1 == 1:
        acc += __await child(76)
        acc &= 0xFFFFFF
    if (k >> 5) & 1 == 1:
        acc += __await child(77)
        acc &= 0xFFFFFF
    if (k >> 6) & 1 == 1:
        acc += __await child(78)
        acc &= 0xFFFFFF
    if (k >> 7) & 1 == 1:
        acc += __await child(79)
        acc &= 0xFFFFFF
    if (k >> 8) & 1 == 1:
        acc += __await child(80)
        acc &= 0xFFFFFF
    if (k >> 0) & 1 == 1:
        acc += __await child(81)
        acc &= 0xFFFFFF
    if (k >> 1) & 1 == 1:
        acc += __await child(82)
        acc &= 0xFFFFFF
    if (k >> 2) & 1 == 1:
        acc += __await child(83)
        acc &= 0xFFFFFF
    if (k >> 3) & 1 == 1:
        acc += __await child(84)
        acc &= 0xFFFFFF
    if (k >> 4) & 1 == 1:
        acc += __await child(85)
        acc &= 0xFFFFFF
    if (k >> 5) & 1 == 1:
        acc += __await child(86)
        acc &= 0xFFFFFF
    if (k >> 6) & 1 == 1:
        acc += __await child(87)
        acc &= 0xFFFFFF
    if (k >> 7) & 1 == 1:
        acc += __await child(88)
        acc &= 0xFFFFFF
    if (k >> 8) & 1 == 1:
        acc += __await child(89)
        acc &= 0xFFFFFF
    if (k >> 0) & 1 == 1:
        acc += __await child(90)
        acc &= 0xFFFFFF
    if (k >> 1) & 1 == 1:
        acc += __await child(91)
        acc &= 0xFFFFFF
    if (k >> 2) & 1 == 1:
        acc += __await child(92)
        acc &= 0xFFFFFF
    if (k >> 3) & 1 == 1:
        acc += __await child(93)
        acc &= 0xFFFFFF
    if (k >> 4) & 1 == 1:
        acc += __await child(94)
        acc &= 0xFFFFFF
    if (k >> 5) & 1 == 1:
        acc += __await child(95)
        acc &= 0xFFFFFF
    if (k >> 6) & 1 == 1:
        acc += __await child(96)
        acc &= 0xFFFFFF
    if (k >> 7) & 1 == 1:
        acc += __await child(97)
        acc &= 0xFFFFFF
    if (k >> 8) & 1 == 1:
        acc += __await child(98)
        acc &= 0xFFFFFF
    if (k >> 0) & 1 == 1:
        acc += __await child(99)
        acc &= 0xFFFFFF
    if (k >> 1) & 1 == 1:
        acc += __await child(100)
        acc &= 0xFFFFFF
    if (k >> 2) & 1 == 1:
        acc += __await child(101)
        acc &= 0xFFFFFF
    if (k >> 3) & 1 == 1:
        acc += __await child(102)
        acc &= 0xFFFFFF
    if (k >> 4) & 1 == 1:
        acc += __await child(103)
        acc &= 0xFFFFFF
    if (k >> 5) & 1 == 1:
        acc += __await child(104)
        acc &= 0xFFFFFF
    if (k >> 6) & 1 == 1:
        acc += __await child(105)
        acc &= 0xFFFFFF
    if (k >> 7) & 1 == 1:
        acc += __await child(106)
        acc &= 0xFFFFFF
    if (k >> 8) & 1 == 1:
        acc += __await child(107)
        acc &= 0xFFFFFF
    if (k >> 0) & 1 == 1:
        acc += __await child(108)
        acc &= 0xFFFFFF
    if (k >> 1) & 1 == 1:
        acc += __await child(109)
        acc &= 0xFFFFFF
    if (k >> 2) & 1 == 1:
        acc += __await child(110)
        acc &= 0xFFFFFF
    if (k >> 3) & 1 == 1:
        acc += __await child(111)
        acc &= 0xFFFFFF
    if (k >> 4) & 1 == 1:
        acc += __await child(112)
        acc &= 0xFFFFFF
    if (k >> 5) & 1 == 1:
        acc += __await child(113)
        acc &= 0xFFFFFF
    if (k >> 6) & 1 == 1:
        acc += __await child(114)
        acc &= 0xFFFFFF
    if (k >> 7) & 1 == 1:
        acc += __await child(115)
        acc &= 0xFFFFFF
    if (k >> 8) & 1 == 1:
        acc += __await child(116)
        acc &= 0xFFFFFF
    if (k >> 0) & 1 == 1:
        acc += __await child(117)
        acc &= 0xFFFFFF
    if (k >> 1) & 1 == 1:
        acc += __await child(118)
        acc &= 0xFFFFFF
    if (k >> 2) & 1 == 1:
        acc += __await child(119)
        acc &= 0xFFFFFF
    return acc


def run(k: Int) -> Int:
    var result = -1
    var c = many(k)
    c._set_result_slot(Pointer(to=result))
    c._set_noop_callback()
    _coro_resume_fn(c._handle)
    c^._unsafe_force_deinit()
    return result


def main():
    var bad = 0
    var r0 = run(0)
    print("k = 0:", r0, "(expect 0)")
    if r0 != 0:
        bad += 1
    var r1 = run(1)
    print("k = 1:", r1, "(expect 833)")
    if r1 != 833:
        bad += 1
    var r341 = run(341)
    print("k = 341:", r341, "(expect 4073)")
    if r341 != 4073:
        bad += 1
    var r511 = run(511)
    print("k = 511:", r511, "(expect 7260)")
    if r511 != 7260:
        bad += 1
    if bad == 0:
        print("120 awaits, each under its own if -> OK")
    else:
        print("120 awaits, each under its own if -> BROKEN")
