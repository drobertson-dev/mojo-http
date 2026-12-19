"""Signal scope restores dispositions/masks and preserves interrupted errno."""
from std.ffi import external_call, get_errno, set_errno, ErrNo
from std.sys import CompilationTarget
from std.testing import assert_equal, assert_true
from platform.signals import StopSignals, SignalAction, SIGINT, SIGTERM

comptime SIG_BLOCK = 0 if CompilationTarget.is_linux() else 1
comptime SIG_SETMASK = 2 if CompilationTarget.is_linux() else 3
comptime STOP_BITS = (UInt64(1) << (SIGINT - 1)) | (UInt64(1) << (SIGTERM - 1))


def exercise() raises:
    var sentry = StopSignals()
    assert_true(not sentry.requested())
    var rejected = False
    try:
        var duplicate = StopSignals()
        _ = duplicate^
    except:
        rejected = True
    assert_true(rejected)
    assert_true(not sentry.requested())
    set_errno(ErrNo(11))
    assert_equal(external_call["raise", Int32](Int32(SIGINT)), 0)
    assert_equal(Int(get_errno().value), 11)
    assert_true(sentry.requested())
    _ = sentry^


def main() raises:
    var old_term = SignalAction()
    var old_int = SignalAction()
    assert_equal(
        external_call["sigaction", Int32](
            Int32(SIGTERM), Int(0), Int(Pointer(to=old_term))
        ),
        0,
    )
    assert_equal(
        external_call["sigaction", Int32](
            Int32(SIGINT), Int(0), Int(Pointer(to=old_int))
        ),
        0,
    )
    var old_mask = Array[UInt64, 16](fill=0)
    var blocked = Array[UInt64, 16](fill=0)
    blocked[0] = STOP_BITS
    var result = external_call["pthread_sigmask", Int32](
        Int32(SIG_BLOCK), Int(Pointer(to=blocked)), Int(Pointer(to=old_mask))
    )
    _ = blocked^
    assert_equal(result, 0)
    exercise()
    var mask = Array[UInt64, 16](fill=0)
    assert_equal(
        external_call["pthread_sigmask", Int32](
            Int32(SIG_SETMASK), Int(0), Int(Pointer(to=mask))
        ),
        0,
    )
    assert_equal(mask[0] & STOP_BITS, STOP_BITS)
    var term = SignalAction()
    var interrupt = SignalAction()
    assert_equal(
        external_call["sigaction", Int32](
            Int32(SIGTERM), Int(0), Int(Pointer(to=term))
        ),
        0,
    )
    assert_equal(
        external_call["sigaction", Int32](
            Int32(SIGINT), Int(0), Int(Pointer(to=interrupt))
        ),
        0,
    )
    assert_equal(term.handler(), old_term.handler())
    assert_equal(interrupt.handler(), old_int.handler())
    var restored = external_call["pthread_sigmask", Int32](
        Int32(SIG_SETMASK), Int(Pointer(to=old_mask)), Int(0)
    )
    _ = old_mask^
    assert_equal(restored, 0)
    print(
        "PASS stop-signal scope: disposition/mask restoration, duplicate"
        " rejection, errno"
    )
