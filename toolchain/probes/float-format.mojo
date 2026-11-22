"""Public scalar formatting paths, exponent boundaries and deterministic bits.

The Python runner checks the text independently. Runtime input is assembled from
bits so compiler folding and the decimal input parser cannot hide a failure.
"""
from std.memory import bitcast
from std.sys import argv
from std.testing import assert_equal


def emit[dtype: DType](bits: UInt64) raises:
    comptime carrier = DType.uint64 if dtype == .float64 else DType.uint32
    var f = bitcast[dtype](bits.cast[carrier]())
    var text = String(f)
    var written = String()
    written.write(f)
    var represented = String()
    f.write_repr_to(represented)
    assert_equal(written, text)
    assert_equal(
        represented,
        String("Float64(" if dtype == .float64 else "Float32(", text, ")"),
    )
    print(64 if dtype == .float64 else 32, bits, text)


def main() raises:
    var args = argv()
    var count = Int(args[1]) if len(args) > 1 else 10000
    var state = UInt64(Int(args[2])) if len(args) > 2 else UInt64(49)
    # Powers of two and both immediate neighbours, with both signs. Include
    # zero, subnormal/normal transitions, max finite, infinity and NaN.
    for e in range(2048):
        for delta in range(-1, 2):
            var bits = (UInt64(e) << 52) + UInt64(delta)
            emit[.float64](bits)
            emit[.float64](bits | 0x8000000000000000)
    for e in range(256):
        for delta in range(-1, 2):
            var bits = ((UInt64(e) << 23) + UInt64(delta)) & 0xFFFFFFFF
            emit[.float32](bits)
            emit[.float32](bits | 0x80000000)
    for _ in range(count):
        state = state * 6364136223846793005 + 1442695040888963407
        emit[.float64](state)
        # Concentrate on the original Float64 loss-of-a-digit range as well.
        emit[.float64](
            (state & 0x800FFFFFFFFFFFFF) | ((1062 + state % 35) << 52)
        )
        emit[.float32](state & 0xFFFFFFFF)
