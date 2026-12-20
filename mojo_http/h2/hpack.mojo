"""HPACK (RFC 7541): header compression for HTTP/2.

Decoding turns a header block into field bytes appended to a `ByteBuf`, with
4 ints per field (name offset, name length, value offset, value length, from
the buffer's base: the layout of `RequestHead.headers`), and no allocation
per field. For the server's request heads only, a negative name offset
identifies a pseudo-header whose name was in the static table.
The dynamic table keeps its entries' bytes in one buffer, oldest
first, compacted when the end is reached; eviction drops from the front.
Huffman strings decode a byte at a time with a state table built
from the RFC's code (tables.mojo), once per process.

The response encoder uses the static and dynamic tables subject to the
peer's SETTINGS_HEADER_TABLE_SIZE. Strings are Huffman-coded when shorter.
"""


from std.bit import byte_swap
from std.ffi import _Global
from std.memory import bitcast
from std.os import abort

from mojo_http.http.ascii import lower_ascii, same_ascii
from mojo_http.http.buffer import ByteBuf, bytes_equal, copy_bytes

from .tables import HUFFMAN_CODES, HUFFMAN_SYMBOLS, STATIC_ENTRIES, STATIC_TABLE

comptime HPACK_OK = 0
comptime LIST_TOO_LARGE = -1
"""The block decoded (the table state is consistent) but its header list is
over the caller's limit: refuse the request, keep the connection."""
comptime LIST_ABUSIVE = -2
"""The decoded list passed the hard cap: fail the connection."""
comptime COMPRESSION_ERROR = 9
"""A malformed block (HTTP/2 error code COMPRESSION_ERROR)."""

comptime DEFAULT_TABLE_SIZE = 4096
comptime ENTRY_OVERHEAD = 32
comptime _HARD_CAP = 256 * 1024
"""Decoded bytes per block past which decoding stops (an "HPACK bomb":
small indexes repeating large table entries)."""

comptime _FAIL = UInt32(1 << 2)
comptime _ACCEPT = UInt32(1 << 3)


@always_inline
def _b(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


@always_inline
def _lower(c: Int) -> Int:
    return c + 32 if 65 <= c <= 90 else c


@always_inline
def prefixed_int(p: Int, n: Int, mut pos: Int, prefix: Int, mut value: Int, limit: Int = 0x7FFFFFFF) -> Bool:
    """An integer with an N-bit prefix (RFC 7541 5.1, which QPACK's RFC 9204
    4.1.1 uses too) at `pos`, at most `limit` (HPACK's 2^31 - 1 unless
    given): True with `value` set and `pos` past it, or False (cut short,
    or past the limit)."""
    if pos >= n:
        return False
    var mask = (1 << prefix) - 1
    var v = _b(p + pos) & mask
    pos += 1
    if v < mask:
        value = v
        return True
    var shift = 0
    while pos < n:
        var c = _b(p + pos)
        pos += 1
        # Checked before adding: past the limit (or nine continuation bytes)
        # it's a decoding error, never a wrapped or shifted-out value.
        var add = c & 127
        if shift > 56 or (add << shift) > limit - v:
            return False
        v += add << shift
        if c < 128:
            value = v
            return True
        shift += 7
    return False


struct _Huffman(Movable):
    """The RFC 7541 Appendix B code and the decoder built from it.
    The code never changes. There are no header values here."""

    var huff_code: List[UInt32]
    var huff_bits: List[Int]
    var huff_dec: List[UInt32]
    """A transition for each state and input byte. Bits 0..1 count
    symbols, bits 2..3 flag EOS and valid padding, bits 8..15 give the
    next state and bits 16..31 hold the symbols, low byte first."""

    def __init__(out self):
        self.huff_code = List[UInt32](capacity=HUFFMAN_SYMBOLS)
        self.huff_bits = List[Int](capacity=HUFFMAN_SYMBOLS)
        var hex = Int(HUFFMAN_CODES.ptr())
        for i in range(HUFFMAN_SYMBOLS):
            var code = 0
            for k in range(8):
                code = code * 16 + _hex(_b(hex + 10 * i + k))
            self.huff_code.append(UInt32(code))
            self.huff_bits.append(_hex(_b(hex + 10 * i + 8)) * 16 + _hex(_b(hex + 10 * i + 9)))
        self.huff_dec = List[UInt32]()
        self._build_decoder()

    def _build_decoder(mut self):
        # The code as a tree: internal nodes 0..255 (0 the root), children
        # 256 + symbol for leaves.
        var child = List[Int](length=512, fill=-1)
        var nodes = 1
        for sym in range(HUFFMAN_SYMBOLS):
            var code = Int(self.huff_code[sym])
            var bits = self.huff_bits[sym]
            var node = 0
            for k in range(bits - 1, 0, -1):
                var at = node * 2 + ((code >> k) & 1)
                if child[at] < 0:
                    child[at] = nodes
                    nodes += 1
                node = child[at]
            child[node * 2 + (code & 1)] = 256 + sym
        # Accepting states: the root, and the nodes reached from it by up to
        # seven 1 bits (valid padding is a prefix of EOS, all ones, < 8 bits).
        var accept = List[Bool](length=256, fill=False)
        accept[0] = True
        var node = 0
        for _ in range(7):
            var c = child[node * 2 + 1]
            if c >= 256:
                break
            accept[c] = True
            node = c
        # Build four-bit transitions first. Each can emit at most one
        # symbol (the shortest code takes five bits). Composing two
        # transitions saves a second dependent table load for each byte.
        var half = List[UInt32](capacity=256 * 16)
        for state in range(256):
            for nib in range(16):
                var at = state
                var entry = UInt32(0)
                for k in range(3, -1, -1):
                    var c = child[at * 2 + ((nib >> k) & 1)]
                    if c >= 256:
                        if c == 512:
                            entry |= _FAIL  # EOS in the data
                            break
                        entry |= 1 | (UInt32(c - 256) << 16)
                        at = 0
                    else:
                        at = c
                entry |= UInt32(at) << 8
                if accept[at]:
                    entry |= _ACCEPT
                half.append(entry)
        self.huff_dec = List[UInt32](unsafe_uninit_length=256 * 256)
        for i in range(len(half)):
            var hi = half[i]
            var base = Int((hi >> 8) & 255) * 16
            for k in range(16):
                var lo = half[base + k]
                var entry = lo
                if hi & 1:
                    entry = ((lo & 0xffff) + 1) | (hi & 0xff0000) | ((lo & 0xff0000) << 8)
                self.huff_dec[i * 16 + k] = entry | (hi & _FAIL)


def _make_huffman() -> _Huffman:
    return _Huffman()


struct HpackTables(Movable):
    """The static table and Huffman code, read only, shared by a worker's
    connections."""

    var static_base: Int
    var static_info: List[Int]
    """3 per entry (index i at 3 * (i - 1)): name offset from static_base,
    name length, value length; the value follows the name and a NUL."""
    var _huff: Pointer[_Huffman, ImmUntrackedOrigin]
    """The process owns the code until shutdown. Workers, client pools
    and QPACK readers all use it read-only."""

    def __init__(out self):
        self.static_base = Int(STATIC_TABLE.ptr())
        self.static_info = List[Int](capacity=3 * STATIC_ENTRIES)
        var at = 0
        for _ in range(STATIC_ENTRIES):
            var name = at
            while _b(self.static_base + at) != 0:
                at += 1
            var name_len = at - name
            at += 1
            var value = at
            while _b(self.static_base + at) != 0:
                at += 1
            self.static_info.append(name)
            self.static_info.append(name_len)
            self.static_info.append(at - value)
            at += 1
        comptime G = _Global["mojo_http.hpack.huffman", _make_huffman]
        try:
            self._huff = G.get_or_create_ptr()
        except:
            abort("could not initialize the HPACK Huffman code")

    @always_inline
    def static_entry(self, index: Int, mut name: Int, mut name_len: Int, mut value: Int, mut value_len: Int):
        var i = 3 * (index - 1)
        var p = self.static_info.unsafe_ptr()
        name = self.static_base + p[unsafe_offset=i]
        name_len = p[unsafe_offset=i + 1]
        value = name + name_len + 1
        value_len = p[unsafe_offset=i + 2]

    def huffman_decode(self, src: Int, n: Int, mut out: ByteBuf) -> Bool:
        """Append the decoded string; False if malformed (EOS, or padding
        that isn't a short run of 1 bits)."""
        if n == 0:
            return True
        # Always write both symbol slots, advancing only by the count.
        # Even before the last byte, k <= (n - 1) * 8 // 5.
        out.reserve(n * 8 // 5 + 1)
        var w = out.unsafe_tail()
        var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=src)
        var table = self._huff[].huff_dec.unsafe_ptr()
        var e = UInt32(0)
        var k = 0
        for i in range(n):
            var ix = (e & 0xff00) | UInt32(p[unsafe_offset=i])
            e = table[unsafe_offset=Int(ix)]
            if e & _FAIL:
                return False
            w[unsafe_offset=k] = UInt8((e >> 16) & 255)
            w[unsafe_offset=k + 1] = UInt8(e >> 24)
            k += Int(e & 3)
        out.commit(k)
        return (e & _ACCEPT) != 0

    def huffman_length(self, src: Int, n: Int, lower: Bool) -> Int:
        if n == 0:
            return 0
        var bits = 0
        var p = self._huff[].huff_bits.unsafe_ptr()
        var data = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=src)
        for i in range(n):
            var c = Int(data[unsafe_offset=i])
            bits += p[unsafe_offset=_lower(c) if lower else c]
        return (bits + 7) // 8

    def huffman_encode(self, src: Int, n: Int, lower: Bool, mut out: ByteBuf):
        self._encode(src, n, lower, out, self.huffman_length(src, n, lower))

    def _encode(self, src: Int, n: Int, lower: Bool, mut out: ByteBuf, size: Int):
        """Write the `size` bytes counted by huffman_length. Fewer than
        32 bits remain before each code, which adds at most 30 more."""
        if n == 0:
            return
        out.reserve(size)
        var written = self._write_huffman[False](src, n, lower, out.unsafe_tail())
        out.commit(written)

    @always_inline
    def _write_huffman[only_shorter: Bool](self, src: Int, n: Int, lower: Bool, dst: MutPointer[UInt8, ...]) -> Int:
        """There is space at dst for the encoded length. With only_shorter,
        space for n bytes suffices. Stop if the complete encoding cannot
        beat n and leave the partial result uncommitted."""
        var data = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=src)
        var codes = self._huff[].huff_code.unsafe_ptr()
        var lens = self._huff[].huff_bits.unsafe_ptr()
        var acc = UInt64(0)
        var bits = 0
        var k = 0
        for i in range(n):
            var c = Int(data[unsafe_offset=i])
            if lower:
                c = _lower(c)
            var length = lens[unsafe_offset=c]
            acc = (acc << UInt64(length)) | UInt64(codes[unsafe_offset=c])
            bits += length
            if bits >= 32:
                bits -= 32
                comptime if only_shorter:
                    if n - k <= 4:
                        return n
                var word = UInt32((acc >> UInt64(bits)) & 0xFFFFFFFF)
                dst.unsafe_store(k, bitcast[DType.uint8, 4](byte_swap(word)))
                k += 4
        comptime if only_shorter:
            if ((bits + 7) >> 3) >= n - k:
                return n
        while bits >= 8:
            bits -= 8
            dst[unsafe_offset=k] = UInt8((acc >> UInt64(bits)) & 255)
            k += 1
        if bits > 0:
            # Pad with the most significant bits of EOS (all ones).
            dst[unsafe_offset=k] = UInt8(((acc << UInt64(8 - bits)) | ((UInt64(1) << UInt64(8 - bits)) - 1)) & 255)
            k += 1
        return k

    def static_name_index(self, name: Int, n: Int) -> Int:
        """The first static entry with this name (compared in lowercase), or 0."""
        var p = self.static_info.unsafe_ptr()
        for i in range(STATIC_ENTRIES):
            if p[unsafe_offset=3 * i + 1] != n:
                continue
            var s = self.static_base + p[unsafe_offset=3 * i]
            var same = True
            for k in range(n):
                if _lower(_b(name + k)) != _b(s + k):
                    same = False
                    break
            if same:
                return i + 1
        return 0


@always_inline
def _hex(c: Int) -> Int:
    return c - 48 if c <= 57 else c - 87


# HPACK and QPACK can identify request pseudo-headers directly from
# their static tables. Use the name offset for this while building the
# request head. Values still belong to the request and both lengths
# still count towards its size. INDEXED means the value was static too.
# These markers never appear in RequestHead.headers or in trailers.
comptime PSEUDO_METHOD = -1
comptime PSEUDO_PATH = -2
comptime PSEUDO_SCHEME = -3
comptime PSEUDO_AUTHORITY = -4
comptime INDEXED_METHOD = -5
comptime INDEXED_SCHEME = -6
comptime INDEXED_PATH = -7
comptime PSEUDO_PROTOCOL = -8  # classified from a literal name


@always_inline
def _pseudo[indexed: Bool](index: Int) -> Int:
    """HPACK static indices 1 through 7. A literal uses just the name."""
    if index == 1:
        return PSEUDO_AUTHORITY
    if index < 4:
        return INDEXED_METHOD if indexed else PSEUDO_METHOD
    if index < 6:
        return INDEXED_PATH if indexed else PSEUDO_PATH
    return INDEXED_SCHEME if indexed else PSEUDO_SCHEME


struct HpackDecoder(Movable):
    """One connection's decoding state: the dynamic table."""

    var max_size: Int
    """The limit we advertise (SETTINGS_HEADER_TABLE_SIZE)."""
    var size: Int
    """The current limit, set by the peer's size updates (<= max_size)."""
    var used: Int
    """Sum of the entries' sizes (name + value + 32)."""
    var data: List[UInt8]
    var start: Int
    var end: Int
    var ring: List[Int]
    """3 per slot: offset in data, name length, value length."""
    var slots: Int
    var oldest: Int
    var count: Int

    def __init__(out self, max_size: Int = DEFAULT_TABLE_SIZE):
        self.max_size = max_size
        self.size = max_size
        self.used = 0
        self.data = List[UInt8](unsafe_uninit_length=2 * max_size + 64)
        self.start = 0
        self.end = 0
        self.slots = max_size // ENTRY_OVERHEAD + 1
        self.ring = List[Int](unsafe_uninit_length=3 * self.slots)
        self.oldest = 0
        self.count = 0

    @always_inline
    def _slot(self, i: Int) -> Int:
        """Ring slot of dynamic entry i (1 = newest)."""
        var slot = self.oldest + self.count - i
        return slot - self.slots if slot >= self.slots else slot

    def _evict_to(mut self, limit: Int):
        var r = self.ring.unsafe_ptr()
        while self.used > limit and self.count > 0:
            var s = self.oldest
            var n = r[unsafe_offset=3 * s + 1] + r[unsafe_offset=3 * s + 2]
            self.used -= n + ENTRY_OVERHEAD
            self.start = r[unsafe_offset=3 * s] + n
            self.oldest = (self.oldest + 1) % self.slots
            self.count -= 1
        if self.count == 0:
            self.start = 0
            self.end = 0

    def _insert(mut self, name: Int, name_len: Int, value: Int, value_len: Int):
        var n = name_len + value_len
        var size = n + ENTRY_OVERHEAD
        if size > self.size:
            self._evict_to(0)  # too big for the table: it empties it
            return
        self._evict_to(self.size - size)
        var base = Int(self.data.unsafe_ptr())
        var r = self.ring.unsafe_ptr()
        if self.end + n > len(self.data):
            # Compact: live bytes to the front, offsets with them.
            var live = self.end - self.start
            for k in range(live):
                self.data[k] = self.data[self.start + k]
            for i in range(self.count):
                var s = (self.oldest + i) % self.slots
                r[unsafe_offset=3 * s] -= self.start
            self.start = 0
            self.end = live
        var at = self.end
        copy_bytes(base + at, name, name_len)
        copy_bytes(base + at + name_len, value, value_len)
        self.end += n
        var s = (self.oldest + self.count) % self.slots
        r[unsafe_offset=3 * s] = at
        r[unsafe_offset=3 * s + 1] = name_len
        r[unsafe_offset=3 * s + 2] = value_len
        self.count += 1
        self.used += size

    def _lookup(
        self, t: HpackTables, index: Int, mut name: Int, mut name_len: Int, mut value: Int, mut value_len: Int
    ) -> Bool:
        if index >= 1 and index <= STATIC_ENTRIES:
            t.static_entry(index, name, name_len, value, value_len)
            return True
        var i = index - STATIC_ENTRIES
        if i < 1 or i > self.count:
            return False
        var s = self._slot(i)
        var r = self.ring.unsafe_ptr()
        name = Int(self.data.unsafe_ptr()) + r[unsafe_offset=3 * s]
        name_len = r[unsafe_offset=3 * s + 1]
        value = name + name_len
        value_len = r[unsafe_offset=3 * s + 2]
        return True

    def _string(self, t: HpackTables, p: Int, n: Int, mut pos: Int, mut out: ByteBuf) -> Bool:
        """Decode a string literal (5.2) onto the end of `out`."""
        if pos >= n:
            return False
        var huffman = (_b(p + pos) & 128) != 0
        var length = 0
        if not prefixed_int(p, n, pos, 7, length) or length > n - pos:
            return False
        if huffman:
            if not t.huffman_decode(p + pos, length, out):
                return False
        else:
            out.append(p + pos, length)
        pos += length
        return True

    def decode[request: Bool = False](
        mut self, t: HpackTables, p: Int, n: Int, mut out: ByteBuf, mut fields: List[Int], max_list: Int
    ) -> Int:
        """Decode the header block at `p` (n bytes): field bytes onto `out`,
        4 ints per field onto `fields` (offsets from `out`'s base, so `out`
        must have no consumed bytes: growing it would compact them away).
        With `request`, a pseudo-header can have a negative name offset
        for `build_request_head`. An incremental literal always needs
        the name bytes for the dynamic table.
        HPACK_OK, LIST_TOO_LARGE (consistent; over `max_list`, measured as
        RFC 9113 does: name + value + 32 per field), LIST_ABUSIVE or
        COMPRESSION_ERROR."""
        var pos = 0
        var list_size = 0
        var updates_allowed = True
        var hard = max(_HARD_CAP, 4 * max_list)
        while pos < n:
            var first = _b(p + pos)
            var index = 0
            if (first & 0xE0) == 0x20:
                # Dynamic table size update: only at the start of a block.
                if not updates_allowed or not prefixed_int(p, n, pos, 5, index) or index > self.max_size:
                    return COMPRESSION_ERROR
                self.size = index
                self._evict_to(index)
                continue
            updates_allowed = False
            var mark = out.end
            var name_off: Int
            var name_len = 0
            var value_off: Int
            var value_len = 0
            if first & 0x80:
                var name = 0
                var value = 0
                if not prefixed_int(p, n, pos, 7, index) or not self._lookup(t, index, name, name_len, value, value_len):
                    return COMPRESSION_ERROR
                name_off = out.end
                value_off = name_off + name_len
                if index > STATIC_ENTRIES:
                    # Dynamic entries store the name immediately before
                    # the value, so the two can go in as one span.
                    out.append(name, name_len + value_len)
                elif request and index <= 7:
                    name_off = _pseudo[True](index)
                    value_off = out.end
                    out.append(value, value_len)
                else:
                    out.reserve(name_len + value_len)
                    out.append(name, name_len)
                    out.append(value, value_len)
            else:
                var incremental = (first & 0x40) != 0
                if not prefixed_int(p, n, pos, 6 if incremental else 4, index):
                    return COMPRESSION_ERROR
                name_off = out.end
                if index > 0:
                    var name = 0
                    var value = 0
                    if not self._lookup(t, index, name, name_len, value, value_len):
                        return COMPRESSION_ERROR
                    if request and index <= 7 and not incremental:
                        name_off = _pseudo[False](index)
                    else:
                        out.append(name, name_len)
                else:
                    if not self._string(t, p, n, pos, out):
                        return COMPRESSION_ERROR
                    name_len = out.end - name_off
                value_off = out.end
                if not self._string(t, p, n, pos, out):
                    return COMPRESSION_ERROR
                value_len = out.end - value_off
                if incremental:
                    self._insert(out.ptr() + name_off, name_len, out.ptr() + value_off, value_len)
            list_size += name_len + value_len + ENTRY_OVERHEAD
            if list_size > hard:
                out.end = mark
                return LIST_ABUSIVE
            if list_size > max_list:
                out.end = mark  # keep decoding for the table; drop the bytes
            else:
                var row: Array[Int, 4] = [name_off, name_len, value_off, value_len]
                fields.extend(Span(row))
        return LIST_TOO_LARGE if list_size > max_list else HPACK_OK


# --------------------------------------------------------------------------
# Encoding (responses)
# --------------------------------------------------------------------------


@always_inline
def append_prefixed_int(mut out: ByteBuf, value: Int, prefix: Int, flags: Int):
    """`value` with an N-bit prefix (RFC 7541 5.1), `flags` in the first
    byte's bits above the prefix."""
    var mask = (1 << prefix) - 1
    if value < mask:
        out.append_byte(UInt8(flags | value))
        return
    _append_long(out, flags | mask, value - mask)


def _append_long(mut out: ByteBuf, first: Int, var rest: Int):
    out.append_byte(UInt8(first))
    while rest >= 128:
        out.append_byte(UInt8((rest & 127) | 128))
        rest >>= 7
    out.append_byte(UInt8(rest))


@always_inline
def append_string_literal(
    mut out: ByteBuf, huff: HpackTables, src: Int, n: Int, prefix: Int, flags: Int, lower: Bool, var plain: Bool = False
):
    """`n` bytes at `src` as a string literal (RFC 7541 5.2; RFC 9204 4.1.2):
    its length with a `prefix`-bit prefix, the Huffman flag just above it,
    `flags` above that; Huffman coded when that is shorter and not `plain`,
    and lowercased if `lower`."""
    # Each symbol takes at least five bits. Fewer than three bytes
    # cannot shrink. When both lengths fit in the prefix, leave one
    # byte for it and try the encoded form without counting first.
    if not plain and n >= 3 and n < (1 << prefix) - 1:
        out.reserve(n + 1)
        var p = out.unsafe_tail()
        var size = huff._write_huffman[True](src, n, lower, p.unsafe_offset(1))
        if size < n:
            p[] = UInt8(flags | (1 << prefix) | size)
            out.commit(size + 1)
            return
        plain = True
    var coded = n if plain or n < 3 else huff.huffman_length(src, n, lower)
    if coded < n:
        append_prefixed_int(out, coded, prefix, flags | (1 << prefix))
        huff._encode(src, n, lower, out, coded)
        return
    append_prefixed_int(out, n, prefix, flags)
    if not lower:
        out.append(src, n)
        return
    out.reserve(n)
    var p = out.unsafe_tail()
    for i in range(n):
        p[unsafe_offset=i] = UInt8(_lower(_b(src + i)))
    out.commit(n)


def encode_status(mut out: ByteBuf, t: HpackTables, status: Int):
    var index = 0
    if status == 200:
        index = 8
    elif status == 204:
        index = 9
    elif status == 206:
        index = 10
    elif status == 304:
        index = 11
    elif status == 400:
        index = 12
    elif status == 404:
        index = 13
    elif status == 500:
        index = 14
    if index:
        append_prefixed_int(out, index, 7, 0x80)
        return
    # Literal without indexing, name :status, three raw digits.
    append_prefixed_int(out, 8, 4, 0)
    append_prefixed_int(out, 3, 7, 0)
    out.append_byte(UInt8(48 + status // 100 % 10))
    out.append_byte(UInt8(48 + status // 10 % 10))
    out.append_byte(UInt8(48 + status % 10))


def encode_field(mut out: ByteBuf, t: HpackTables, name: Int, name_len: Int, value: Int, value_len: Int):
    """A literal field without indexing; the name is lowercased (HTTP/2
    field names are lowercase)."""
    var index = t.static_name_index(name, name_len)
    append_prefixed_int(out, index, 4, 0)
    if index == 0:
        append_string_literal(out, t, name, name_len, 7, 0, True)
    append_string_literal(out, t, value, value_len, 7, 0, False)


# --------------------------------------------------------------------------
# Encoding with a dynamic table (responses)
# --------------------------------------------------------------------------


def _never_indexed(name: Int, n: Int) -> Bool:
    """Fields whose values are secrets: kept out of the compression state
    (RFC 7541 7.1.3)."""
    return (
        _eq_lower(name, n, "set-cookie")
        or _eq_lower(name, n, "cookie")
        or _eq_lower(name, n, "authorization")
        or _eq_lower(name, n, "proxy-authorization")
    )


@always_inline
def _eq_lower(p: Int, n: Int, lit: StringSpan) -> Bool:
    if n != lit.byte_length():
        return False
    return n == 0 or same_ascii[True](Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p), lit.unsafe_ptr(), n)


struct HpackEncoder(Movable):
    """One connection's encoding state: a dynamic table of the fields sent
    so far (RFC 7541 2.3.2), so that a field repeated in a later response
    (the date within a second, a content type, a length) costs one byte.
    Names are stored lowercased. Secrets (`_never_indexed`) and values
    larger than a quarter of the table aren't added, so one large field
    can't push everything else out."""

    var cap: Int
    """The most this encoder will use, whatever the peer allows."""
    var limit: Int
    """The table size in effect: min(cap, the peer's
    SETTINGS_HEADER_TABLE_SIZE)."""
    var used: Int
    var data: List[UInt8]
    var start: Int
    var end: Int
    var ring: List[Int]
    """3 per slot: offset in data, name length, value length."""
    var slots: Int
    var oldest: Int
    var count: Int
    var update_low: Int
    """Size updates owed at the start of the next block (RFC 7541 4.2):
    the smallest limit since the last block, and the current one; -1 if
    none is owed."""
    var update_to: Int
    var version: Int
    """Counts changes to the table, including size updates."""
    var inserted: Int
    """Entries ever inserted: the k-th (from 0) sits in slot k % slots, and
    the live ones are the last `count`."""
    var hashes: List[UInt64]
    """Each slot's entry's hash (lowercased name, value)."""
    var index: List[Int]
    """Open addressing by that hash: an entry's insertion number + 1, or 0.
    An entry evicted since stays (stale, skipped) until `_reindex`, which
    also doubles it when the live entries need that (most connections send
    a few fields, so this stays small)."""
    var direct: Array[Int, 32]
    """A first probe into the dynamic table. An absolute entry number
    (plus one), never field bytes. A collision or eviction costs the
    ordinary full lookup."""
    var stale: Int

    def __init__(out self, cap: Int = DEFAULT_TABLE_SIZE):
        self.cap = cap
        self.limit = min(cap, DEFAULT_TABLE_SIZE)
        self.used = 0
        self.data = List[UInt8](unsafe_uninit_length=2 * cap + 64)
        self.start = 0
        self.end = 0
        self.slots = cap // ENTRY_OVERHEAD + 1
        self.ring = List[Int](unsafe_uninit_length=3 * self.slots)
        self.oldest = 0
        self.count = 0
        self.update_low = -1
        self.update_to = -1
        self.version = 0
        self.inserted = 0
        self.hashes = List[UInt64](unsafe_uninit_length=self.slots)
        self.index = List[Int](length=32, fill=0)
        self.direct = Array[Int, 32](fill=0)
        self.stale = 0

    def set_peer_limit(mut self, peer: Int):
        """The peer's SETTINGS_HEADER_TABLE_SIZE changed."""
        var n = min(self.cap, peer)
        if n == self.limit:
            return
        self.limit = n
        self.version += 1
        self._evict_to(n)
        self.update_low = n if self.update_low < 0 else min(self.update_low, n)
        self.update_to = n

    def begin_block(mut self, mut out: ByteBuf):
        """Start a header block: any size updates owed come first."""
        if self.update_to < 0:
            return
        self.version += 1
        if self.update_low < self.update_to:
            append_prefixed_int(out, self.update_low, 5, 0x20)
        append_prefixed_int(out, self.update_to, 5, 0x20)
        self.update_low = -1
        self.update_to = -1

    @always_inline
    def field(
        mut self,
        mut out: ByteBuf,
        t: HpackTables,
        name: Int,
        name_len: Int,
        value: Int,
        value_len: Int,
        static_name: Int = -1,
    ):
        """Encode one field: an index if this name and value were sent
        before, else a literal (added to the table when it fits).
        `static_name`, if known, is the name's static index (0: none),
        which saves looking it up."""
        if _never_indexed(name, name_len):
            var si = t.static_name_index(name, name_len) if static_name < 0 else static_name
            append_prefixed_int(out, si, 4, 0x10)
            if si == 0:
                append_string_literal(out, t, name, name_len, 7, 0, True)
            append_string_literal(out, t, value, value_len, 7, 0, False)
            return
        # Equal-length values are common. Sample one byte to separate them,
        # then verify the complete name and value against a live entry.
        var bucket = (name_len * 5 + value_len) & 31
        if value_len > 0:
            bucket = (bucket ^ _b(value + (value_len >> 1))) & 31
        var delta = self.inserted - self.direct[bucket] + 1
        if delta <= self.count and self._matches(self._slot(delta), name, name_len, value, value_len):
            append_prefixed_int(out, STATIC_ENTRIES + delta, 7, 0x80)
            return
        self._field_after_miss(out, t, name, name_len, value, value_len, static_name, bucket)

    @no_inline
    def _field_after_miss(
        mut self,
        mut out: ByteBuf,
        t: HpackTables,
        name: Int,
        name_len: Int,
        value: Int,
        value_len: Int,
        static_name: Int,
        bucket: Int,
    ):
        # Sent before? The index finds the entry by (name, value) without
        # scanning the table (most fields a response repeats, and most it
        # doesn't, like a file's ETag, decided in one probe or a few).
        var h = _field_hash(name, name_len, value, value_len)
        var found = self._lookup(h, name, name_len, value, value_len)
        if found > 0:
            append_prefixed_int(out, STATIC_ENTRIES + found, 7, 0x80)  # indexed
            return
        # A literal. Prefer the static name index, then a dynamic one.
        var name_index = t.static_name_index(name, name_len) if static_name < 0 else static_name
        if name_index == 0:
            var k = self._name_only(name, name_len)
            if k > 0:
                name_index = STATIC_ENTRIES + k
        var size = name_len + value_len + ENTRY_OVERHEAD
        if size > self.limit // 4:
            # Literal without indexing.
            append_prefixed_int(out, name_index, 4, 0)
            if name_index == 0:
                append_string_literal(out, t, name, name_len, 7, 0, True)
            append_string_literal(out, t, value, value_len, 7, 0, False)
            return
        # Literal with incremental indexing, then the same entry here.
        append_prefixed_int(out, name_index, 6, 0x40)
        if name_index == 0:
            append_string_literal(out, t, name, name_len, 7, 0, True)
        append_string_literal(out, t, value, value_len, 7, 0, False)
        self._insert(name, name_len, value, value_len, h)
        self.direct[bucket] = self.inserted

    def _evict_to(mut self, limit: Int):
        var r = self.ring.unsafe_ptr()
        while self.used > limit and self.count > 0:
            var s = self.oldest
            var n = r[unsafe_offset=3 * s + 1] + r[unsafe_offset=3 * s + 2]
            self.used -= n + ENTRY_OVERHEAD
            self.start = r[unsafe_offset=3 * s] + n
            self.oldest = (self.oldest + 1) % self.slots
            self.count -= 1
            self.stale += 1
        if self.count == 0:
            self.start = 0
            self.end = 0

    @always_inline
    def _slot(self, delta: Int) -> Int:
        """Slot of a live dynamic index (1 is newest)."""
        var sl = self.oldest + self.count - delta
        return sl - self.slots if sl >= self.slots else sl

    @always_inline
    def _matches(self, sl: Int, name: Int, name_len: Int, value: Int, value_len: Int) -> Bool:
        var r = self.ring.unsafe_ptr()
        if r[unsafe_offset=3 * sl + 1] != name_len or r[unsafe_offset=3 * sl + 2] != value_len:
            return False
        var at = Int(self.data.unsafe_ptr()) + r[unsafe_offset=3 * sl]
        return _same_lower(name, at, name_len) and bytes_equal(value, at + name_len, value_len)

    def _lookup(self, h: UInt64, name: Int, name_len: Int, value: Int, value_len: Int) -> Int:
        """The live entry with this name and value: its dynamic index (1:
        the newest), else 0."""
        var mask = len(self.index) - 1
        var i = Int(h) & mask
        var first_live = self.inserted - self.count
        while True:
            var e = self.index[i]
            if e == 0:
                return 0
            var id = e - 1
            if id >= first_live:
                var sl = self._slot(self.inserted - id)
                if self.hashes[sl] == h and self._matches(sl, name, name_len, value, value_len):
                    return self.inserted - id
            i = (i + 1) & mask

    def _name_only(self, name: Int, name_len: Int) -> Int:
        """A live entry with this name (any value): its dynamic index, else
        0. A scan, for names the static table hasn't (rare in responses)."""
        var r = self.ring.unsafe_ptr()
        var base = Int(self.data.unsafe_ptr())
        for i in range(1, self.count + 1):
            var sl = self._slot(i)
            if r[unsafe_offset=3 * sl + 1] == name_len and _same_lower(name, base + r[unsafe_offset=3 * sl], name_len):
                return i
        return 0

    def _reindex(mut self):
        """The index rebuilt from the live entries (stale ones dropped),
        larger if one more would leave it over a quarter full."""
        var n = len(self.index)
        while n < 4 * (self.count + 1):
            n *= 2
        if n != len(self.index):
            self.index = List[Int](length=n, fill=0)
        else:
            for i in range(n):
                self.index[i] = 0
        var mask = n - 1
        for id in range(self.inserted - self.count, self.inserted):
            var j = Int(self.hashes[id % self.slots]) & mask
            while self.index[j] != 0:
                j = (j + 1) & mask
            self.index[j] = id + 1
        self.stale = 0

    def _insert(mut self, name: Int, name_len: Int, value: Int, value_len: Int, h: UInt64):
        self.version += 1
        var n = name_len + value_len
        self._evict_to(self.limit - n - ENTRY_OVERHEAD)
        if self.stale + self.count + 1 >= len(self.index) // 2:
            self._reindex()  # before this one goes in
        var r = self.ring.unsafe_ptr()
        if self.end + n > len(self.data):
            # Compact: live bytes to the front, offsets with them.
            var live = self.end - self.start
            for k in range(live):
                self.data[k] = self.data[self.start + k]
            for i in range(self.count):
                var s = (self.oldest + i) % self.slots
                r[unsafe_offset=3 * s] -= self.start
            self.start = 0
            self.end = live
        var base = Int(self.data.unsafe_ptr())
        var at = self.end
        var d = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=base + at)
        for k in range(name_len):
            d[unsafe_offset=k] = UInt8(_lower(_b(name + k)))
        copy_bytes(base + at + name_len, value, value_len)
        self.end += n
        var s = (self.oldest + self.count) % self.slots
        r[unsafe_offset=3 * s] = at
        r[unsafe_offset=3 * s + 1] = name_len
        r[unsafe_offset=3 * s + 2] = value_len
        self.count += 1
        self.used += n + ENTRY_OVERHEAD
        # (s is self.inserted % slots: insertions fill the slots in order.)
        self.hashes[s] = h
        var mask = len(self.index) - 1
        var j = Int(h) & mask
        while self.index[j] != 0:
            j = (j + 1) & mask
        self.index[j] = self.inserted + 1
        self.inserted += 1


@always_inline
def _word[fold: Bool](v: SIMD[DType.uint8, 8]) -> UInt64:
    comptime if fold:
        return bitcast[DType.uint64, 1](lower_ascii(v))
    return bitcast[DType.uint64, 1](v)


@always_inline
def _hash_bytes[fold: Bool](addr: Int, n: Int) -> UInt64:
    """Mix the whole name or value, including its length. The last
    load may overlap the preceding one. Both stay within the field."""
    if n == 0:
        return 0
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)
    var h = UInt64(n) * 0x9E3779B97F4A7C15
    if n >= 8:
        var i = 0
        while i < n - 8:
            h = (h ^ _word[fold](p.unsafe_load[width=8](i))) * 0x100000001B3
            i += 8
        return h ^ _word[fold](p.unsafe_load[width=8](n - 8))
    if n >= 4:
        var pair = p.unsafe_load[width=4]().join(p.unsafe_load[width=4](n - 4))
        return h ^ _word[fold](pair)
    for i in range(n):
        var v = Int(p[unsafe_offset=i])
        h = (h ^ UInt64(_lower(v) if fold else v)) * 0x100000001B3
    return h


@always_inline
def _field_hash(name: Int, name_len: Int, value: Int, value_len: Int) -> UInt64:
    """An index hint only. Every match is checked against both strings."""
    var a = _hash_bytes[True](name, name_len)
    var b = _hash_bytes[False](value, value_len)
    var h = (a * 0x9E3779B97F4A7C15) ^ (b * 0xC2B2AE3D27D4EB4F)
    return h ^ (h >> 32)


@always_inline
def _same_lower(a: Int, lowered: Int, n: Int) -> Bool:
    return n == 0 or same_ascii[True](
        Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=a),
        Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=lowered),
        n,
    )
