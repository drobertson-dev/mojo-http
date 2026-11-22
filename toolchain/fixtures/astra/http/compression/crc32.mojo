# Adapted from mojo-http 00fb68d.
# Apache-2.0 WITH LLVM-exception; see licenses/mojo-http.txt.
"""CRC-32 as gzip and zlib use it (the reflected polynomial 0xEDB88320),
with ARM64's CRC32 instructions or x86's carry-less multiplication when the
build's target has them, else eight bytes at a time with slicing-by-8 tables that
`Crc32` builds once (a worker's compressor keeps one).

Every ARMv8.1 core and later has the instructions, but a build for a
generic ARMv8 target doesn't enable them, and LLVM then can't select the
intrinsic at all. That's the default where the compiler doesn't recognise
the host: Linux in a VM on Apple silicon. So the check is the target's
`crc` feature, at compile time, not the architecture. x86's `pclmul` is checked the
same way.

The carry-less path folds 64 bytes at a time down to one 128-bit value, then reduces
that to 32 bits (Intel's "Fast CRC Computation for Generic Polynomials Using PCLMULQDQ
Instruction"; these are its constants for this polynomial). The fallback handles small inputs and the remaining tail."""

from std.sys import llvm_intrinsic
from std.sys.info import CompilationTarget

from .bytes import byte_at, load64


comptime _POLY = UInt32(0xEDB88320)
comptime _CLMUL_MIN = 64
"""Below this the tables are as quick, and the folding needs that many anyway."""

comptime _V2 = SIMD[DType.uint64, 2]


@always_inline
def _clmul[imm: Int](a: _V2, b: _V2) -> _V2:
    return llvm_intrinsic["llvm.x86.pclmulqdq", _V2](a, b, Int8(imm))


@always_inline
def _load16(addr: Int) -> _V2:
    return _V2(load64(addr), load64(addr + 8))


def _fold(state: UInt32, src: Int, n: Int) -> UInt32:
    """`state` (the CRC, inverted) carried over the `n` bytes at `src`: at least 64,
    and a multiple of 16."""
    var k1k2 = _V2(0x154442BD4, 0x1C6E41596)
    var k3k4 = _V2(0x1751997D0, 0x0CCAA009E)
    var k5 = _V2(0x163CD6124, 0)
    var poly = _V2(0x1DB710641, 0x1F7011641)
    var low32 = _V2(0xFFFFFFFF, 0xFFFFFFFF)
    var x1 = _load16(src) ^ _V2(UInt64(state), 0)
    var x2 = _load16(src + 16)
    var x3 = _load16(src + 32)
    var x4 = _load16(src + 48)
    var at = 64
    while n - at >= 64:
        var a1 = _clmul[0x00](x1, k1k2)
        var a2 = _clmul[0x00](x2, k1k2)
        var a3 = _clmul[0x00](x3, k1k2)
        var a4 = _clmul[0x00](x4, k1k2)
        x1 = _clmul[0x11](x1, k1k2) ^ a1 ^ _load16(src + at)
        x2 = _clmul[0x11](x2, k1k2) ^ a2 ^ _load16(src + at + 16)
        x3 = _clmul[0x11](x3, k1k2) ^ a3 ^ _load16(src + at + 32)
        x4 = _clmul[0x11](x4, k1k2) ^ a4 ^ _load16(src + at + 48)
        at += 64
    # The four folded into one, then what's left, 16 bytes at a time.
    x1 = _clmul[0x11](x1, k3k4) ^ _clmul[0x00](x1, k3k4) ^ x2
    x1 = _clmul[0x11](x1, k3k4) ^ _clmul[0x00](x1, k3k4) ^ x3
    x1 = _clmul[0x11](x1, k3k4) ^ _clmul[0x00](x1, k3k4) ^ x4
    while n - at >= 16:
        x1 = _clmul[0x11](x1, k3k4) ^ _clmul[0x00](x1, k3k4) ^ _load16(src + at)
        at += 16
    # 128 bits to 64.
    x1 = _V2(x1[1], 0) ^ _clmul[0x10](x1, k3k4)
    var rest = _V2((x1[0] >> 32) | (x1[1] << 32), x1[1] >> 32)
    x1 = _clmul[0x00](x1 & low32, k5) ^ rest
    # And to 32, by Barrett reduction.
    var t = _clmul[0x10](x1 & low32, poly) & low32
    x1 = x1 ^ _clmul[0x00](t, poly)
    return UInt32(x1[0] >> 32)


struct Crc32(Movable):
    var table: List[UInt32]
    """8 x 256: table k is the CRC of a byte followed by k zero bytes."""

    def __init__(out self):
        self.table = List[UInt32](length=8 * 256, fill=0)
        var t = self.table.unsafe_ptr()
        for i in range(256):
            var c = UInt32(i)
            for _ in range(8):
                c = (c >> 1) ^ (_POLY if (c & 1) != 0 else UInt32(0))
            t[unsafe_offset=i] = c
        for k in range(1, 8):
            for i in range(256):
                var prev = t[unsafe_offset=(k - 1) * 256 + i]
                t[unsafe_offset=k * 256 + i] = (prev >> 8) ^ t[
                    unsafe_offset=Int(prev & 0xFF)
                ]

    def update(self, crc: UInt32, src: Int, n: Int) -> UInt32:
        """`crc` (0 to start) carried over the `n` bytes at `src`."""
        comptime if CompilationTarget.is_arm() and CompilationTarget._has_feature[
            "crc"
        ]():
            var h = ~crc
            var j = 0
            while j + 8 <= n:
                h = llvm_intrinsic["llvm.aarch64.crc32x", UInt32](
                    h, load64(src + j)
                )
                j += 8
            while j < n:
                h = llvm_intrinsic["llvm.aarch64.crc32b", UInt32](
                    h, UInt32(byte_at(src + j))
                )
                j += 1
            return ~h
        var t = self.table.unsafe_ptr()
        var c = ~crc
        var i = 0
        comptime if CompilationTarget.is_x86() and CompilationTarget._has_feature[
            "pclmul"
        ]():
            if n >= _CLMUL_MIN:
                i = n & ~15
                c = _fold(c, src, i)
        while i + 8 <= n:
            var w = load64(src + i) ^ UInt64(c)
            c = (
                t[unsafe_offset=7 * 256 + Int(w & 0xFF)]
                ^ t[unsafe_offset=6 * 256 + Int((w >> 8) & 0xFF)]
                ^ t[unsafe_offset=5 * 256 + Int((w >> 16) & 0xFF)]
                ^ t[unsafe_offset=4 * 256 + Int((w >> 24) & 0xFF)]
                ^ t[unsafe_offset=3 * 256 + Int((w >> 32) & 0xFF)]
                ^ t[unsafe_offset=2 * 256 + Int((w >> 40) & 0xFF)]
                ^ t[unsafe_offset=256 + Int((w >> 48) & 0xFF)]
                ^ t[unsafe_offset=Int(w >> 56)]
            )
            i += 8
        while i < n:
            c = t[unsafe_offset=Int((c ^ UInt32(byte_at(src + i))) & 0xFF)] ^ (
                c >> 8
            )
            i += 1
        return ~c
