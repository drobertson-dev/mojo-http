"""QPACK (RFC 9204), without a dynamic table.

This server advertises SETTINGS_QPACK_MAX_TABLE_CAPACITY 0, so a client's
field sections may refer only to the static table (tables.mojo) or carry
literals. Its encoder can set the capacity to zero, and its decoder
can cancel streams. A field section that names a dynamic entry, or a
Required Insert Count other than 0, is QPACK_DECOMPRESSION_FAILED.

`qpack_decode` gives fields as HPACK's decoder does (h2/hpack.mojo): their
bytes onto a buffer, four Ints per field (offsets of name and value, and
lengths), so HTTP/2's request checks apply as they are. The encoder writes
a response's fields: exact static entries indexed, static names
referenced, the rest literal, each string Huffman-coded (HPACK's code)
when that is shorter.
"""

from mojo_http.h2.hpack import HpackTables
from mojo_http.http.buffer import ByteBuf

from .tables import STATIC_ENTRIES, STATIC_TABLE

comptime QPACK_OK = 0
comptime QPACK_TOO_LARGE = -1
"""Over the field section size limit (measured as RFC 9114 4.2.2 does:
name + value + 32 per field)."""
comptime QPACK_DECOMPRESSION_FAILED = 0x200
comptime QPACK_ENCODER_STREAM_ERROR = 0x201
comptime QPACK_DECODER_STREAM_ERROR = 0x202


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


def qpack_instructions(p: Int, n: Int, encoder: Bool) -> Int:
    """Bytes of complete instructions, or a negated connection error.
    Neither side uses a dynamic table (RFC 9204 4.3 and 4.4)."""
    var at = 0
    while at < n:
        var first = _b(p + at)
        if encoder:
            # Only Set Dynamic Table Capacity to zero is possible. Any
            # insertion would exceed the capacity, even an empty field.
            if first != 0x20:
                return -QPACK_ENCODER_STREAM_ERROR
            at += 1
        else:
            # We sent no inserts and no field sections referring to
            # any. Stream Cancellation is still permitted (2.2.2).
            if (first & 0xC0) != 0x40:
                return -QPACK_DECODER_STREAM_ERROR
            var start = at
            var id = 0
            if not _int(p, n, at, 6, id):
                # A 62-bit integer fits in the prefix plus nine more
                # bytes. Leave a split instruction in the QUIC buffer.
                if n - start < 10:
                    return start
                return -QPACK_DECODER_STREAM_ERROR
    return at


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
    var by_length: List[Int]
    """For `find`: each distinct name's first entry, by name length, from
    `length_start[n]` to `length_start[n + 1]`."""
    var length_start: List[Int]
    var same_name: List[Int]
    """Each entry's next with the same name, or -1."""
    var huff: HpackTables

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
        # Each distinct name once, by its length, and its entries chained.
        self.same_name = List[Int](length=STATIC_ENTRIES, fill=-1)
        self.by_length = List[Int]()
        self.length_start = List[Int]()
        self.huff = HpackTables()
        var heads = List[Int]()
        var longest = 0
        for i in range(STATIC_ENTRIES):
            longest = max(longest, self.info[3 * i + 1])
            var known = False
            for k in range(len(heads)):
                if self._same_name(heads[k], i):
                    var e = heads[k]
                    while self.same_name[e] >= 0:
                        e = self.same_name[e]
                    self.same_name[e] = i
                    known = True
                    break
            if not known:
                heads.append(i)
        self.length_start = List[Int](length=longest + 2, fill=0)
        self.by_length = List[Int](capacity=len(heads))
        for n in range(longest + 1):
            self.length_start[n] = len(self.by_length)
            for k in range(len(heads)):
                if self.info[3 * heads[k] + 1] == n:
                    self.by_length.append(heads[k])
        self.length_start[longest + 1] = len(self.by_length)

    def _same_name(self, a: Int, b: Int) -> Bool:
        var n = self.info[3 * a + 1]
        if self.info[3 * b + 1] != n:
            return False
        for k in range(n):
            if _b(self.base + self.info[3 * a] + k) != _b(self.base + self.info[3 * b] + k):
                return False
        return True

    def entry(self, index: Int, mut name: Int, mut name_len: Int, mut value: Int, mut value_len: Int):
        name = self.base + self.info[3 * index]
        name_len = self.info[3 * index + 1]
        value = name + name_len + 1
        value_len = self.info[3 * index + 2]

    def find(self, name: Int, n: Int, value: Int, vn: Int, mut name_index: Int) -> Int:
        """The static entry with this name (lowercase) and value, or -1;
        `name_index` gets the first entry with the name (or -1). Only the
        distinct names of this length are compared, then that name's values."""
        name_index = -1
        if n + 1 >= len(self.length_start):
            return -1
        for h in range(self.length_start[n], self.length_start[n + 1]):
            var head = self.by_length[h]
            var s = self.base + self.info[3 * head]
            var same = True
            for k in range(n):
                if _b(s + k) != _lower(_b(name + k)):
                    same = False
                    break
            if not same:
                continue
            name_index = head
            var i = head
            while i >= 0:
                if self.info[3 * i + 2] == vn:
                    var v = self.base + self.info[3 * i] + n + 1
                    var eq = True
                    for k in range(vn):
                        if _b(v + k) != _b(value + k):
                            eq = False
                            break
                    if eq:
                        return i
                i = self.same_name[i]
            return -1
        return -1


def _string(t: QpackTables, p: Int, n: Int, mut pos: Int, prefix: Int, mut out: ByteBuf) -> Bool:
    """A string literal whose length has a `prefix`-bit integer and whose
    Huffman flag is the bit above it."""
    if pos >= n:
        return False
    var huffman = (_b(p + pos) & (1 << prefix)) != 0
    var length = 0
    if not _int(p, n, pos, prefix, length) or length > n - pos:
        return False
    if huffman:
        if not t.huff.huffman_decode(p + pos, length, out):
            return False
    else:
        out.append(p + pos, length)
    pos += length
    return True


@always_inline
def qpack_decode(t: QpackTables, p: Int, n: Int, mut out: ByteBuf, mut fields: List[Int], max_list: Int) -> Int:
    """Decode the field section at `p` (`n` bytes): field bytes onto `out`,
    four Ints per field onto `fields` (offsets from `out`'s base). QPACK_OK,
    QPACK_TOO_LARGE, or QPACK_DECOMPRESSION_FAILED."""
    var pos = 0
    var ric = 0
    var delta = 0
    if not _int(p, n, pos, 8, ric) or not _int(p, n, pos, 7, delta):
        return QPACK_DECOMPRESSION_FAILED
    if ric != 0:
        return QPACK_DECOMPRESSION_FAILED  # no dynamic table to have inserted
    var size = 0
    while pos < n:
        var first = _b(p + pos)
        var name_off: Int
        var name_len = 0
        var value_off: Int
        var value_len = 0
        var index = 0
        if (first & 0x80) != 0:
            # Indexed field line; T (0x40) says static.
            if (first & 0x40) == 0 or not _int(p, n, pos, 6, index) or index >= STATIC_ENTRIES:
                return QPACK_DECOMPRESSION_FAILED
            var sn = 0
            var sv = 0
            t.entry(index, sn, name_len, sv, value_len)
            name_off = out.end
            out.append(sn, name_len)
            value_off = out.end
            out.append(sv, value_len)
        elif (first & 0xC0) == 0x40:
            # Literal field line with a name reference; T (0x10) static.
            if (first & 0x10) == 0 or not _int(p, n, pos, 4, index) or index >= STATIC_ENTRIES:
                return QPACK_DECOMPRESSION_FAILED
            var sn = 0
            var sv = 0
            var svl = 0
            t.entry(index, sn, name_len, sv, svl)
            name_off = out.end
            out.append(sn, name_len)
            value_off = out.end
            if not _string(t, p, n, pos, 7, out):
                return QPACK_DECOMPRESSION_FAILED
            value_len = out.end - value_off
        elif (first & 0xE0) == 0x20:
            # Literal field line with a literal name (its Huffman flag 0x08).
            name_off = out.end
            if not _string(t, p, n, pos, 3, out):
                return QPACK_DECOMPRESSION_FAILED
            name_len = out.end - name_off
            value_off = out.end
            if not _string(t, p, n, pos, 7, out):
                return QPACK_DECOMPRESSION_FAILED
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
    mut out: ByteBuf, t: QpackTables, src: Int, n: Int, prefix: Int, flags: Int, lower: Bool, plain: Bool = False
):
    var coded = n if plain else t.huff.huffman_length(src, n, lower)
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
    mut out: ByteBuf, t: QpackTables, name: Int, name_len: Int, value: Int, value_len: Int, plain: Bool = False
):
    """One field; its name lowercased (HTTP/3's are, RFC 9114 4.2). `plain`: its
    value as it is, not Huffman-coded."""
    var name_index = -1
    var exact = t.find(name, name_len, value, value_len, name_index)
    if exact >= 0:
        _append_int(out, exact, 6, 0xC0)
        return
    if name_index >= 0:
        _append_int(out, name_index, 4, 0x50)
        _append_string(out, t, value, value_len, 7, 0, False, plain)
        return
    _append_string(out, t, name, name_len, 3, 0x20, True)
    _append_string(out, t, value, value_len, 7, 0, False)
