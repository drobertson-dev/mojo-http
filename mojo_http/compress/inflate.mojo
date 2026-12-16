"""Inflate (RFC 1951): a deflate stream decoded into a `ByteBuf`, up to a
limit, since a small body can expand without bound.

Canonical Huffman codes are decoded by counting the codes of each length,
as zlib's puff does: compact, and every malformed stream is refused (an
over-subscribed or incomplete code, a distance before the output's start,
a length or distance code past the tables, a stored block whose lengths
don't match). A bit at a time: 150 to 400 MB/s of output on an M4, from
a 200-byte message to 64 KiB of text (zlib: 0.3 to 1.9 GB/s).
The tables, and a dynamic block's code lengths as they're read, are the
decoder's own, so decoding allocates nothing but output.

`Inflater.inflate_message` decodes a WebSocket message's payload
(permessage-deflate, RFC 7692): blocks up to the end of the input, with
the last messages' output as a dictionary when the window is kept between
messages."""

from mojo_http.http.buffer import ByteBuf, copy_bytes

from .bytes import byte_at
from .codes import CODELEN_CODES, DIST_CODES, END_BLOCK, LENGTH_CODES, LITLEN_CODES, DeflateCodes

comptime INFLATE_OK = 0
comptime INFLATE_TRUNCATED = -1
"""The input ended inside the stream."""
comptime INFLATE_MALFORMED = -2
comptime INFLATE_TOO_LARGE = -3
"""The output would pass the limit."""

comptime _MAXBITS = 15
comptime _FIXED_LITLEN = 288


struct _Huff(Movable):
    var count: List[Int]
    """Codes of each length, 0 to _MAXBITS."""
    var symbol: List[Int]
    """The symbols, in canonical order."""
    var offs: List[Int]
    """Where each length's symbols start in `symbol` (while building)."""

    def __init__(out self, n: Int):
        self.count = List[Int](length=_MAXBITS + 1, fill=0)
        self.symbol = List[Int](length=n, fill=0)
        self.offs = List[Int](length=_MAXBITS + 1, fill=0)

    def build(mut self, lengths: List[Int], start: Int, n: Int) -> Int:
        """The code for the `n` lengths from `start`: 0 if complete, more if
        incomplete (that many codes left over), negative if
        over-subscribed."""
        for k in range(_MAXBITS + 1):
            self.count[k] = 0
        for s in range(n):
            self.count[lengths[start + s]] += 1
        if self.count[0] == n:
            return 0  # no codes: decoding with it fails
        var left = 1
        for k in range(1, _MAXBITS + 1):
            left <<= 1
            left -= self.count[k]
            if left < 0:
                return left
        self.offs[1] = 0
        for k in range(1, _MAXBITS):
            self.offs[k + 1] = self.offs[k] + self.count[k]
        for s in range(n):
            var l = lengths[start + s]
            if l != 0:
                self.symbol[self.offs[l]] = s
                self.offs[l] += 1
        return left


@fieldwise_init
struct _In(Movable):
    var src: Int
    var n: Int
    var pos: Int
    var bitbuf: Int
    var bitcnt: Int
    var err: Int


def _bits(mut s: _In, need: Int) -> Int:
    var val = s.bitbuf
    while s.bitcnt < need:
        if s.pos == s.n:
            s.err = INFLATE_TRUNCATED
            return 0
        val |= byte_at(s.src + s.pos) << s.bitcnt
        s.pos += 1
        s.bitcnt += 8
    s.bitbuf = val >> need
    s.bitcnt -= need
    return val & ((1 << need) - 1)


def _decode(mut s: _In, h: _Huff) -> Int:
    """The next symbol, or -1 (an error in `s.err`, or no such code)."""
    var code = 0
    var first = 0
    var index = 0
    for l in range(1, _MAXBITS + 1):
        code |= _bits(s, 1)
        if s.err != 0:
            return -1
        var count = h.count[l]
        if code - count < first:
            return h.symbol[index + (code - first)]
        index += count
        first += count
        first <<= 1
        code <<= 1
    return -1


def _fail(s: _In) -> Int:
    return s.err if s.err != 0 else INFLATE_MALFORMED


def _stored(mut s: _In, mut out: ByteBuf, base: Int, limit: Int) -> Int:
    s.bitbuf = 0
    s.bitcnt = 0
    if s.pos + 4 > s.n:
        return INFLATE_TRUNCATED
    var len = byte_at(s.src + s.pos) | (byte_at(s.src + s.pos + 1) << 8)
    var nlen = byte_at(s.src + s.pos + 2) | (byte_at(s.src + s.pos + 3) << 8)
    if len != (~nlen & 0xFFFF):
        return INFLATE_MALFORMED
    s.pos += 4
    if s.pos + len > s.n:
        return INFLATE_TRUNCATED
    if out.readable() - base + len > limit:
        return INFLATE_TOO_LARGE
    out.append(s.src + s.pos, len)
    s.pos += len
    return INFLATE_OK


def _codes(
    mut s: _In, mut out: ByteBuf, base: Int, limit: Int, lc: _Huff, dc: _Huff, t: DeflateCodes, dict: Int, dict_len: Int
) -> Int:
    """A Huffman-coded block's symbols. Distances may reach `dict_len`
    bytes before the output's start, into the end of the `dict_len` bytes
    at `dict`."""
    while True:
        var sym = _decode(s, lc)
        if sym < 0:
            return _fail(s)
        if sym < 256:
            if out.readable() - base >= limit:
                return INFLATE_TOO_LARGE
            out.append_byte(UInt8(sym))
        elif sym == END_BLOCK:
            return INFLATE_OK
        else:
            sym -= 257
            if sym >= LENGTH_CODES:
                return INFLATE_MALFORMED
            var len = t.len_base[sym] + _bits(s, t.len_extra[sym])
            var ds = _decode(s, dc)
            if ds < 0:
                return _fail(s)
            if ds >= DIST_CODES:
                return INFLATE_MALFORMED
            var dist = t.dist_base[ds] + _bits(s, t.dist_extra[ds])
            if s.err != 0:
                return s.err
            var have = out.readable() - base
            if dist > have + dict_len:
                return INFLATE_MALFORMED  # before the output's start (and the dictionary's)
            if have + len > limit:
                return INFLATE_TOO_LARGE
            out.reserve(len)
            var dst = out.write_ptr()
            var q = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst)
            if dist <= have:
                var src = dst - dist
                if dist >= len:
                    copy_bytes(dst, src, len)  # apart: one copy
                else:
                    # The copy overlaps its source: from `src` on, the bytes
                    # repeat every `dist`. So each run is copied from `src`
                    # as long as all that is there already (a multiple of
                    # `dist`, until the last run): dist, 2 dist, 4 dist...
                    # bytes, nine copies for a 258-byte run of one byte,
                    # where it was a byte at a time.
                    var done = 0
                    while done < len:
                        var n = min(len - done, dst + done - src)
                        copy_bytes(dst + done, src, n)
                        done += n
            else:
                # From the dictionary's end, then on from the output's start.
                var back = dist - have
                var k0 = min(len, back)
                var d = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=dict + dict_len - back)
                for k in range(k0):
                    q[unsafe_offset=k] = d[unsafe_offset=k]
                var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst - have)
                for k in range(k0, len):
                    q[unsafe_offset=k] = p[unsafe_offset=k - k0]
            out.commit(len)


def _dynamic(
    mut s: _In,
    mut out: ByteBuf,
    base: Int,
    limit: Int,
    mut lc: _Huff,
    mut dc: _Huff,
    t: DeflateCodes,
    dict: Int,
    dict_len: Int,
    mut lengths: List[Int],
    mut cl: _Huff,
) -> Int:
    """A dynamic block: its codes (into `lc` and `dc`, read with `cl`; their
    lengths in `lengths`, the decoder's scratch), then its symbols."""
    var nlen = _bits(s, 5) + 257
    var ndist = _bits(s, 5) + 1
    var ncode = _bits(s, 4) + 4
    if s.err != 0:
        return s.err
    if nlen > LITLEN_CODES or ndist > DIST_CODES:
        return INFLATE_MALFORMED
    for k in range(CODELEN_CODES):
        lengths[k] = 0
    for k in range(ncode):
        lengths[t.codelen_order[k]] = _bits(s, 3)
    if s.err != 0:
        return s.err
    if cl.build(lengths, 0, CODELEN_CODES) != 0:
        return INFLATE_MALFORMED  # the code-length code must be complete
    for k in range(CODELEN_CODES):
        lengths[k] = 0
    var index = 0
    while index < nlen + ndist:
        var sym = _decode(s, cl)
        if sym < 0:
            return _fail(s)
        if sym < 16:
            lengths[index] = sym
            index += 1
            continue
        var len = 0
        var rep: Int
        if sym == 16:
            if index == 0:
                return INFLATE_MALFORMED  # nothing to repeat
            len = lengths[index - 1]
            rep = 3 + _bits(s, 2)
        elif sym == 17:
            rep = 3 + _bits(s, 3)
        else:
            rep = 11 + _bits(s, 7)
        if s.err != 0:
            return s.err
        if index + rep > nlen + ndist:
            return INFLATE_MALFORMED
        for _ in range(rep):
            lengths[index] = len
            index += 1
    if lengths[END_BLOCK] == 0:
        return INFLATE_MALFORMED  # no end-of-block code
    var err = lc.build(lengths, 0, nlen)
    if err < 0 or (err > 0 and nlen != lc.count[0] + lc.count[1]):
        return INFLATE_MALFORMED  # incomplete only as a single 1-bit code
    err = dc.build(lengths, nlen, ndist)
    if err < 0 or (err > 0 and ndist != dc.count[0] + dc.count[1]):
        return INFLATE_MALFORMED
    return _codes(s, out, base, limit, lc, dc, t, dict, dict_len)


struct Inflater(Movable):
    """A decoder's tables, kept between streams."""

    var t: DeflateCodes
    var fixed_lit: _Huff
    var fixed_dist: _Huff
    var lit: _Huff
    var dist: _Huff
    var codelen: _Huff
    var lengths: List[Int]
    """A dynamic block's code lengths, as they're read."""

    def __init__(out self):
        self.t = DeflateCodes()
        self.fixed_lit = _Huff(_FIXED_LITLEN)
        self.fixed_dist = _Huff(DIST_CODES)
        self.lit = _Huff(LITLEN_CODES)
        self.dist = _Huff(DIST_CODES)
        self.codelen = _Huff(CODELEN_CODES)
        self.lengths = List[Int](length=LITLEN_CODES + DIST_CODES, fill=0)
        var lengths = List[Int](length=_FIXED_LITLEN, fill=0)
        for k in range(_FIXED_LITLEN):
            lengths[k] = 8 if k < 144 else (9 if k < 256 else (7 if k < 280 else 8))
        _ = self.fixed_lit.build(lengths, 0, _FIXED_LITLEN)
        for k in range(DIST_CODES):
            lengths[k] = 5
        _ = self.fixed_dist.build(lengths, 0, DIST_CODES)

    def inflate(mut self, src: Int, n: Int, mut out: ByteBuf, limit: Int, mut used: Int) -> Int:
        """Decode the deflate stream at `src` (at most `n` bytes), appending
        at most `limit` bytes to `out`; `used` gets the bytes the stream
        took. INFLATE_OK, or an INFLATE_ error."""
        var s = _In(src, n, 0, 0, 0, 0)
        var base = out.readable()
        while True:
            var last = _bits(s, 1)
            var kind = _bits(s, 2)
            if s.err != 0:
                return s.err
            var err: Int
            if kind == 0:
                err = _stored(s, out, base, limit)
            elif kind == 1:
                err = _codes(s, out, base, limit, self.fixed_lit, self.fixed_dist, self.t, 0, 0)
            elif kind == 2:
                err = _dynamic(s, out, base, limit, self.lit, self.dist, self.t, 0, 0, self.lengths, self.codelen)
            else:
                return INFLATE_MALFORMED
            if err != 0:
                return err
            if last != 0:
                break
        used = s.pos
        return INFLATE_OK

    def inflate_message(mut self, src: Int, n: Int, mut out: ByteBuf, limit: Int, dict: Int, dict_len: Int) -> Int:
        """Decode a permessage-deflate payload (RFC 7692, 7.2.2) at `src`,
        the receiver's 00 00 FF FF already appended (`n` bytes in all),
        appending at most `limit` bytes to `out`. Blocks are decoded until
        the input ends at the end of one; a final block (BFINAL, which
        7.2.3.4 allows) ends the message there, as it ends zlib's stream.
        Distances may reach into the `dict_len` bytes at `dict`: the end of
        the earlier messages' output, when the window is kept between
        them (at most 32 KiB matter). INFLATE_OK, or an INFLATE_ error
        (INFLATE_TRUNCATED: the input ended inside a block)."""
        var s = _In(src, n, 0, 0, 0, 0)
        var base = out.readable()
        while True:
            var last = _bits(s, 1)
            var kind = _bits(s, 2)
            if s.err != 0:
                return s.err
            var err: Int
            if kind == 0:
                err = _stored(s, out, base, limit)
            elif kind == 1:
                err = _codes(s, out, base, limit, self.fixed_lit, self.fixed_dist, self.t, dict, dict_len)
            elif kind == 2:
                err = _dynamic(
                    s, out, base, limit, self.lit, self.dist, self.t, dict, dict_len, self.lengths, self.codelen
                )
            else:
                return INFLATE_MALFORMED
            if err != 0:
                return err
            if last != 0 or (s.pos == s.n and s.bitcnt == 0):
                return INFLATE_OK
