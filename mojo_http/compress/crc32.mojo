"""CRC-32 as gzip and zlib use it (the reflected polynomial 0xEDB88320),
eight bytes at a time: with ARM64's CRC32 instructions when the build's
target has them, else with slicing-by-8 tables that `Crc32` builds once (a
worker's compressor keeps one).

Every ARMv8.1 core and later has the instructions, but a build for a
generic ARMv8 target doesn't enable them, and LLVM then can't select the
intrinsic at all. That's the default where the compiler doesn't recognise
the host: Linux in a VM on Apple silicon. So the check is the target's
`crc` feature, at compile time, not the architecture."""

from std.sys import llvm_intrinsic
from std.sys.info import CompilationTarget

from .bytes import byte_at, load64


comptime _POLY = UInt32(0xEDB88320)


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
                t[unsafe_offset=k * 256 + i] = (prev >> 8) ^ t[unsafe_offset=Int(prev & 0xFF)]

    def update(self, crc: UInt32, src: Int, n: Int) -> UInt32:
        """`crc` (0 to start) carried over the `n` bytes at `src`."""
        comptime if CompilationTarget.is_arm() and CompilationTarget._has_feature["crc"]():
            var h = ~crc
            var j = 0
            while j + 8 <= n:
                h = llvm_intrinsic["llvm.aarch64.crc32x", UInt32](h, load64(src + j))
                j += 8
            while j < n:
                h = llvm_intrinsic["llvm.aarch64.crc32b", UInt32](h, UInt32(byte_at(src + j)))
                j += 1
            return ~h
        var t = self.table.unsafe_ptr()
        var c = ~crc
        var i = 0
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
            c = t[unsafe_offset=Int((c ^ UInt32(byte_at(src + i))) & 0xFF)] ^ (c >> 8)
            i += 1
        return ~c
