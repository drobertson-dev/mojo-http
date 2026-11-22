# Adapted from mojo-http e3148e190811c89bab5d431c5fc279b2eb666a7d.
# Apache-2.0 WITH LLVM-exception; see licenses/mojo-http.txt.
"""QPACK (RFC 9204), without a dynamic table.

This server advertises SETTINGS_QPACK_MAX_TABLE_CAPACITY 0, so a client's
field sections may refer only to the static table (tables.mojo) or carry
literals, and the encoder and decoder streams carry nothing (they are
validated; insertions are forbidden at capacity zero). A field section that names a dynamic entry, or a
Required Insert Count other than 0, is QPACK_DECOMPRESSION_FAILED.

`qpack_decode` gives fields as HPACK's decoder does (h2/hpack.mojo): their
bytes onto a buffer, four Ints per field (offsets of name and value, and
lengths), so HTTP/2's request checks apply as they are. The encoder writes
a response's fields: exact static entries indexed, static names
referenced, the rest literal, each string Huffman-coded (HPACK's code)
when that is shorter.
"""

from .huffman import HuffmanTables
from http.h2.encoder import secret
from net.byte_queue import ByteBuf

from .tables import STATIC_ENTRIES, STATIC_TABLE

comptime QPACK_OK = 0
comptime QPACK_TOO_LARGE = -1
"""Over the field section size limit (measured as RFC 9114 4.2.2 does:
name + value + 32 per field)."""
comptime QPACK_DECOMPRESSION_FAILED = 0x200


@always_inline
def _b(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


@always_inline
def _lower(c: Int) -> Int:
    return c | 32 if c >= 65 and c <= 90 else c


comptime _INT_LIMIT = (1 << 62) - 1
"""The largest prefix integer read: RFC 9204 4.1.1 asks for 62 bits."""


def _int(p: Int, n: Int, mut pos: Int, prefix: Int, mut value: Int) -> Bool:
    """An N-bit prefix integer (RFC 9204 4.1.1, as HPACK's) at `pos`."""
    if pos >= n:
        return False
    var mask = (1 << prefix) - 1
    var v = _b(p + pos) & mask
    pos += 1
    if v < mask:
        value = v
        return True
    var shift = 0
    while True:
        if pos >= n or shift > 56:
            return False
        var c = _b(p + pos)
        pos += 1
        # Checked before adding, so a long run can't wrap into the sign bit.
        var add = c & 127
        if (add << shift) > _INT_LIMIT - v:
            return False
        v += add << shift
        shift += 7
        if (c & 128) == 0:
            break
    value = v
    return True


def _append_int(mut out: ByteBuf, value: Int, prefix: Int, flags: Int):
    var mask = (1 << prefix) - 1
    if value < mask:
        out.append_byte(UInt8(flags | value))
        return
    out.append_byte(UInt8(flags | mask))
    var rest = value - mask
    while rest >= 128:
        out.append_byte(UInt8((rest & 127) | 128))
        rest >>= 7
    out.append_byte(UInt8(rest))


struct QpackTables(Movable):
    """The static table, indexed, and HPACK's Huffman code."""

    var base: Int
    var info: List[Int]
    """3 per entry: name offset from `base`, name length, value length (the
    value follows the name and a NUL)."""
    # Open-addressed names, with each name's entries in static-table order.
    var names: Array[Int16, 128]
    var next_value: Array[Int16, STATIC_ENTRIES]
    var huff: HuffmanTables

    def __init__(out self):
        self.base = Int(STATIC_TABLE.ptr())
        self.info = List[Int](capacity=3 * STATIC_ENTRIES)
        var at = 0
        for _ in range(STATIC_ENTRIES):
            var name = at
            while _b(self.base + at) != 0:
                at += 1
            var name_len = at - name
            at += 1
            var value = at
            while _b(self.base + at) != 0:
                at += 1
            self.info.append(name)
            self.info.append(name_len)
            self.info.append(at - value)
            at += 1
        self.huff = HuffmanTables()
        self.names = Array[Int16, 128](fill=-1)
        self.next_value = Array[Int16, STATIC_ENTRIES](fill=-1)
        comptime assert STATIC_ENTRIES < 128
        for j in range(STATIC_ENTRIES):
            var i = STATIC_ENTRIES - 1 - j
            var slot = self._name_slot(
                self.base + self.info[3 * i], self.info[3 * i + 1]
            )
            self.next_value[i] = self.names[slot]
            self.names[slot] = Int16(i)

    def entry(
        self,
        index: Int,
        mut name: Int,
        mut name_len: Int,
        mut value: Int,
        mut value_len: Int,
    ):
        name = self.base + self.info[3 * index]
        name_len = self.info[3 * index + 1]
        value = name + name_len + 1
        value_len = self.info[3 * index + 2]

    def _name_slot(self, name: Int, n: Int) -> Int:
        # All static names are nonempty ASCII. Length and the two end bytes
        # choose a starting slot; compare the complete folded name on collision.
        var slot = (n ^ (_lower(_b(name)) << 2) ^ _lower(_b(name + n - 1))) & 127
        while self.names[slot] >= 0:
            var i = Int(self.names[slot])
            if self.info[3 * i + 1] == n:
                var other = self.base + self.info[3 * i]
                var k = 0
                while k < n and _b(other + k) == _lower(_b(name + k)):
                    k += 1
                if k == n:
                    break
            slot = (slot + 1) & 127
        return slot

    def find(
        self, name: Int, n: Int, value: Int, vn: Int, mut name_index: Int
    ) -> Int:
        """The static entry with this name (lowercase) and value, or -1;
        `name_index` gets the first entry with the name (or -1)."""
        name_index = -1
        if n <= 0:
            return -1
        name_index = Int(self.names[self._name_slot(name, n)])
        var i = name_index
        while i >= 0:
            if self.info[3 * i + 2] == vn:
                var v = self.base + self.info[3 * i] + n + 1
                var k = 0
                while k < vn and _b(v + k) == _b(value + k):
                    k += 1
                if k == vn:
                    return i
            i = Int(self.next_value[i])
        return -1


def _string(
    t: QpackTables,
    p: Int,
    n: Int,
    mut pos: Int,
    prefix: Int,
    mut out: ByteBuf,
    limit: Int,
) -> Int:
    """A string literal whose length has a `prefix`-bit integer and whose
    Huffman flag is the bit above it."""
    if pos >= n:
        return QPACK_DECOMPRESSION_FAILED
    var huffman = (_b(p + pos) & (1 << prefix)) != 0
    var length = 0
    if not _int(p, n, pos, prefix, length) or length > n - pos:
        return QPACK_DECOMPRESSION_FAILED
    if huffman:
        var error = t.huff.huffman_decode(p + pos, length, out, limit)
        if error:
            return error
    else:
        if length > limit - out.end:
            return QPACK_TOO_LARGE
        out.append(p + pos, length)
    pos += length
    return QPACK_OK


def qpack_decode(
    t: QpackTables,
    p: Int,
    n: Int,
    mut out: ByteBuf,
    mut fields: List[Int],
    max_list: Int,
) -> Int:
    """Decode the field section at `p` (`n` bytes): field bytes onto `out`,
    four Ints per field onto `fields` (offsets from `out`'s base). QPACK_OK,
    QPACK_TOO_LARGE, or QPACK_DECOMPRESSION_FAILED."""
    var pos = 0
    var ric = 0
    var delta = 0
    if n < 2 or n > 32768 or max_list < 0 or not p:
        return QPACK_DECOMPRESSION_FAILED
    if (
        not _int(p, n, pos, 8, ric)
        or pos >= n
        or (_b(p + pos) & 128)
        or not _int(p, n, pos, 7, delta)
    ):
        return QPACK_DECOMPRESSION_FAILED
    if ric != 0:
        return QPACK_DECOMPRESSION_FAILED  # no dynamic table to have inserted
    var size = 0
    while pos < n:
        if max_list - size < 32:
            return QPACK_TOO_LARGE
        var limit = out.end + max_list - size - 32
        var first = _b(p + pos)
        var name_off: Int
        var name_len = 0
        var value_off: Int
        var value_len = 0
        var index = 0
        if (first & 0x80) != 0:
            # Indexed field line; T (0x40) says static.
            if (
                (first & 0x40) == 0
                or not _int(p, n, pos, 6, index)
                or index >= STATIC_ENTRIES
            ):
                return QPACK_DECOMPRESSION_FAILED
            var sn = 0
            var sv = 0
            t.entry(index, sn, name_len, sv, value_len)
            if name_len + value_len > limit - out.end:
                return QPACK_TOO_LARGE
            name_off = out.end
            out.append(sn, name_len)
            value_off = out.end
            out.append(sv, value_len)
        elif (first & 0xC0) == 0x40:
            # Literal field line with a name reference; T (0x10) static.
            if (
                (first & 0x10) == 0
                or not _int(p, n, pos, 4, index)
                or index >= STATIC_ENTRIES
            ):
                return QPACK_DECOMPRESSION_FAILED
            var sn = 0
            var sv = 0
            var svl = 0
            t.entry(index, sn, name_len, sv, svl)
            if name_len > limit - out.end:
                return QPACK_TOO_LARGE
            name_off = out.end
            out.append(sn, name_len)
            value_off = out.end
            var error = _string(t, p, n, pos, 7, out, limit)
            if error:
                return error
            value_len = out.end - value_off
        elif (first & 0xE0) == 0x20:
            # Literal field line with a literal name (its Huffman flag 0x08).
            name_off = out.end
            var error = _string(t, p, n, pos, 3, out, limit)
            if error:
                return error
            name_len = out.end - name_off
            value_off = out.end
            error = _string(t, p, n, pos, 7, out, limit)
            if error:
                return error
            value_len = out.end - value_off
        else:
            return QPACK_DECOMPRESSION_FAILED  # post-base: the dynamic table
        size += name_len + value_len + 32
        if size > max_list:
            return QPACK_TOO_LARGE
        fields.append(name_off)
        fields.append(name_len)
        fields.append(value_off)
        fields.append(value_len)
    return QPACK_OK


def _append_string(
    mut out: ByteBuf,
    t: QpackTables,
    src: Int,
    n: Int,
    prefix: Int,
    flags: Int,
    lower: Bool,
):
    var coded = t.huff.huffman_length(src, n, lower)
    if coded < n:
        _append_int(out, coded, prefix, flags | (1 << prefix))
        t.huff.huffman_encode(src, n, lower, out)
        return
    _append_int(out, n, prefix, flags)
    for i in range(n):
        var c = _b(src + i)
        out.append_byte(UInt8(_lower(c) if lower else c))


def qpack_begin(mut out: ByteBuf):
    """A field section's prefix: Required Insert Count 0, Base 0."""
    out.append_byte(0)
    out.append_byte(0)


def qpack_status(mut out: ByteBuf, t: QpackTables, status: Int):
    var index = -1
    if status == 200:
        index = 25
    elif status == 304:
        index = 26
    elif status == 404:
        index = 27
    elif status == 503:
        index = 28
    elif status == 103:
        index = 24
    elif status == 100:
        index = 63
    elif status == 204:
        index = 64
    elif status == 206:
        index = 65
    elif status == 302:
        index = 66
    elif status == 400:
        index = 67
    elif status == 403:
        index = 68
    elif status == 421:
        index = 69
    elif status == 425:
        index = 70
    elif status == 500:
        index = 71
    if index >= 0:
        _append_int(out, index, 6, 0xC0)
        return
    _append_int(out, 24, 4, 0x50)  # the name :status, by reference
    _append_int(out, 3, 7, 0)
    out.append_byte(UInt8(48 + status // 100 % 10))
    out.append_byte(UInt8(48 + status // 10 % 10))
    out.append_byte(UInt8(48 + status % 10))


def qpack_field(
    mut out: ByteBuf,
    t: QpackTables,
    name: Int,
    name_len: Int,
    value: Int,
    value_len: Int,
    never_index: Bool = False,
):
    """One field; its name lowercased (HTTP/3's are, RFC 9114 4.2)."""
    var name_index = -1
    var exact = t.find(name, name_len, value, value_len, name_index)
    var private = never_index or secret(name, name_len)
    if exact >= 0 and not private:
        _append_int(out, exact, 6, 0xC0)
        return
    if name_index >= 0:
        _append_int(out, name_index, 4, 0x70 if private else 0x50)
        _append_string(out, t, value, value_len, 7, 0, False)
        return
    _append_string(out, t, name, name_len, 3, 0x30 if private else 0x20, True)
    _append_string(out, t, value, value_len, 7, 0, False)
