"""Bounded QPACK strings using the native HPACK decoder table.

All address arguments are synchronous borrows. The caller retains their
allocation; output growth is complete before an output pointer is obtained.
The caller must not pass an input view into the output allocation.
"""
from net.byte_queue import ByteBuf
from http.h2.tables import HUFFMAN_NIBBLES
from .huffman_codes import ENCODER


@always_inline
def _b(address: Int) -> Int:
    return Int(
        Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=address)[]
    )


@always_inline
def _lower(c: Int) -> Int:
    return c | 32 if 65 <= c <= 90 else c


struct HuffmanTables(Movable):
    var codes: Array[UInt32, 256]
    var bits: Array[UInt8, 256]

    def __init__(out self):
        self.codes = Array[UInt32, 256](fill=0)
        self.bits = Array[UInt8, 256](fill=0)
        var text = ENCODER.as_bytes()
        for i in range(256):
            var code = UInt32(0)
            for j in range(8):
                var c = Int(text[i * 10 + j])
                code = code * 16 + UInt32(c - 48 if c <= 57 else c - 87)
            self.codes[i] = code
            var a = Int(text[i * 10 + 8])
            var b = Int(text[i * 10 + 9])
            self.bits[i] = UInt8(
                (a - 48 if a <= 57 else a - 87) * 16
                + (b - 48 if b <= 57 else b - 87)
            )

    def huffman_decode(
        self, src: Int, n: Int, mut out: ByteBuf, limit: Int = 32768
    ) -> Int:
        if n < 0 or n > 32768 or (n and not src) or out.end > limit:
            return 0x200
        # Five bits is the shortest code. Bound allocation before decoding,
        # then check the real size at each emitted symbol.
        out.reserve(min(n * 8 // 5 + 1, limit - out.end))
        var node = 0
        var accepted = True
        var table = HUFFMAN_NIBBLES.as_bytes()
        var written = 0
        var target = Pointer[UInt8, MutUntrackedOrigin](
            unsafe_from_address=out.write_ptr()
        )
        for i in range(n):
            var b = _b(src + i)
            for shift in range(4, -1, -4):
                var at = (node * 16 + ((b >> shift) & 15)) * 4
                var flags = Int(table[at + 3])
                if flags & 4:
                    return 0x200
                if flags & 2:
                    if written >= limit - out.end:
                        return -1
                    target[unsafe_offset=written] = table[at + 2] | UInt8(
                        (flags & 1) << 7
                    )
                    written += 1
                node = Int(table[at]) | (Int(table[at + 1]) << 7)
                accepted = (flags & 8) != 0
        if accepted:
            out.commit(written)
        return 0 if accepted else 0x200

    def huffman_length(self, src: Int, n: Int, lower: Bool) -> Int:
        var count = 0
        for i in range(n):
            var c = _b(src + i)
            count += Int(self.bits[_lower(c) if lower else c])
        return (count + 7) // 8

    def huffman_encode(self, src: Int, n: Int, lower: Bool, mut out: ByteBuf):
        # RFC 7541 section 5.2. A partial final byte is padded with EOS bits.
        out.reserve(self.huffman_length(src, n, lower))
        var acc = UInt64(0)
        var count = 0
        for i in range(n):
            var c = _b(src + i)
            if lower:
                c = _lower(c)
            acc = (acc << UInt64(self.bits[c])) | UInt64(self.codes[c])
            count += Int(self.bits[c])
            while count >= 8:
                count -= 8
                out.append_byte(UInt8((acc >> UInt64(count)) & 255))
            acc &= (UInt64(1) << UInt64(count)) - 1
        if count:
            out.append_byte(
                UInt8(
                    (
                        (acc << UInt64(8 - count))
                        | ((UInt64(1) << UInt64(8 - count)) - 1)
                    )
                    & 255
                )
            )
