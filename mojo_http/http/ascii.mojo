"""Classifying and comparing ASCII bytes in request targets and fields."""

from std.bit import count_trailing_zeros
from std.memory import pack_bits
from std.sys.info import CompilationTarget


@always_inline
def lower_ascii[width: SIMDLength, //](v: SIMD[DType.uint8, width]) -> SIMD[DType.uint8, width]:
    """Only fold A-Z. In particular a token's ^ and ~ are distinct."""
    return (v - 65).lt(26).select(v + 32, v)


@always_inline
def _equal[width: SIMDLength, //, lowered: Bool](a: SIMD[DType.uint8, width], b: SIMD[DType.uint8, width]) -> Bool:
    comptime if lowered:
        return lower_ascii(a) == b
    else:
        return lower_ascii(a) == lower_ascii(b)


@always_inline
def _pair[width: Int, lowered: Bool](a: Pointer[UInt8, ...], b: Pointer[UInt8, ...], n: Int) -> Bool:
    var x = a.unsafe_load[width=width]().join(a.unsafe_load[width=width](n - width))
    var y = b.unsafe_load[width=width]().join(b.unsafe_load[width=width](n - width))
    return _equal[lowered](x, y)


@always_inline
def same_ascii[lowered: Bool = False](a: Pointer[UInt8, ...], b: Pointer[UInt8, ...], n: Int) -> Bool:
    """Compare n bytes, ignoring ASCII case. With `lowered`, b is already
    lowercase. The final two loads can overlap, both within n."""
    var i = 0
    while n - i > 16:
        if not _equal[lowered](a.unsafe_load[width=16](i), b.unsafe_load[width=16](i)):
            return False
        i += 16
    if n - i >= 8:
        return _pair[8, lowered](a.unsafe_offset(i), b.unsafe_offset(i), n - i)
    if n - i >= 4:
        return _pair[4, lowered](a.unsafe_offset(i), b.unsafe_offset(i), n - i)
    while i < n:
        if not _equal[lowered](a[unsafe_offset=i], b[unsafe_offset=i]):
            return False
        i += 1
    return True


def _columns[accept: def(UInt8) thin -> Bool]() -> SIMD[DType.uint8, 16]:
    """At column l, bit h says whether byte 16*h + l is allowed.
    Only the ASCII half of the byte range has a bit."""
    var table = SIMD[DType.uint8, 16](0)
    for i in range(128):
        if accept(UInt8(i)):
            table[i & 15] |= UInt8(1 << (i >> 4))
    for i in range(128, 256):
        assert not accept(UInt8(i))
    return table


@always_inline
def _bad[accept: def(UInt8) thin -> Bool](v: SIMD[DType.uint8, 16]) -> Int:
    comptime columns = _columns[accept]()
    comptime rows = SIMD[DType.uint8, 16](1, 2, 4, 8, 16, 32, 64, 128, 0, 0, 0, 0, 0, 0, 0, 0)
    var lo = columns._dynamic_shuffle(v & 15)
    var hi = rows._dynamic_shuffle(v >> 4)
    return Int(pack_bits((lo & hi).eq(0)))


@always_inline
def ascii_prefix[accept: def(UInt8) thin -> Bool](addr: Int, n: Int) -> Int:
    """Number of initial bytes passing a predicate that accepts only ASCII.
    The first and last loads may overlap. Both stay inside the span."""
    if n <= 0:
        return 0
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)
    comptime if CompilationTarget.has_sse4() or CompilationTarget.has_neon():
        if n >= 8:
            if n <= 16:
                var pair = p.unsafe_load[width=8]().join(p.unsafe_load[width=8](n - 8))
                var mask = _bad[accept](pair)
                if mask == 0:
                    return n
                var k = Int(count_trailing_zeros(mask))
                return k if k < 8 else n - 16 + k
            var i = 0
            while True:
                var mask = _bad[accept](p.unsafe_load[width=16](i))
                if mask != 0:
                    return i + Int(count_trailing_zeros(mask))
                if i == n - 16:
                    return n
                i = min(i + 16, n - 16)
    for i in range(n):
        var c = p[unsafe_offset=i]
        if not accept(c):
            return i
    return n
