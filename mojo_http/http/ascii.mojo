"""ASCII comparison of HTTP field names, tokens and media types."""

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
