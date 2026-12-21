"""Deflate (RFC 1951): an encoder for whole bodies.

LZ77 over a 32 KiB window. Each position's next four bytes are hashed;
earlier positions with the same hash are chained, and the longest match
within `max_chain` probes is taken, compared eight bytes at a time.
Levels 2 and up also try the next position before taking a match (lazy
matching). Levels 2 and 3 keep that cheap, with few probes, a shorter search after
a good match, and few positions entered from inside a match: swept against
HttpArena's JSON bodies, level 2 is as fast as a greedy search for 5% fewer bytes.
The tables are kept between bodies: positions
are offset by a base that grows with each one, so entries from earlier
bodies are recognised as stale instead of being cleared.

Each block of up to _BLOCK_SYMBOLS symbols is coded the cheapest of three
ways: stored, with the fixed Huffman code, or with a dynamic code built
from its own frequencies. Levels up to 3 keep that dynamic code for the body's
next block when it still fits. Never for another body's: the code goes out in the
block header, so a code made from one response's bytes would show the next
response's reader which bytes that one held (it once did, for +9 to +13% on
json-comp). Building a code is instead kept cheap: about 1.8 us on a JSON body of a
few KB, a fifth of its time on an M1. Code lengths are limited to 15 bits (7 for the
code-length code) by zlib's method: deepen the shallowest leaf for each
pair that overflows, then give the longest codes to the rarest symbols."""

from std.atomic import Atomic
from std.bit import bit_reverse, bit_width, count_trailing_zeros
from std.ffi import _Global
from std.math import log2
from std.memory import unsafe_memcpy, unsafe_memset

from mojo_http.http.buffer import ByteBuf, copy_bytes

from .bytes import byte_at, load32, load64, store32, store64
from .codes import CODELEN_CODES, DIST_CODES, END_BLOCK, LENGTH_CODES, LITLEN_CODES, DeflateCodes

comptime WINDOW = 32768
comptime _WMASK = WINDOW - 1
comptime _HASH_BITS = 15
comptime _HASH_SIZE = 1 << _HASH_BITS
comptime _MIN_MATCH = 4
"""The hash covers four bytes (RFC 1951 allows three)."""
comptime _MAX_MATCH = 258
comptime _BLOCK_SYMBOLS = 16384
comptime _MAX_BASE = 1 << 30
"""Positions are kept as Int32: the tables restart before the base passes
this."""
comptime _REUSE_MAX_LEVEL = 3
"""Levels up to this keep a dynamic tree from block to block of a body when it still fits.
Higher levels ask for the smallest output, and build one for each."""
comptime _TREE_SLACK = 4
"""How far above the symbols' entropy a kept tree may go, in percent. A tree made for
them usually lands 1 or 2 above it."""
comptime _MAX_BITS = 15
comptime _CL_MAX_BITS = 7
comptime _STORED_MAX = 65535


@always_inline
def _match_len(a: Int, b: Int, limit: Int) -> Int:
    """How many bytes at `a` and `b` agree, up to `limit`."""
    var l = 0
    while l + 8 <= limit:
        var x = load64(a + l) ^ load64(b + l)
        if x != 0:
            return l + (Int(count_trailing_zeros(x)) >> 3)
        l += 8
    while l < limit and byte_at(a + l) == byte_at(b + l):
        l += 1
    return l


@always_inline
def _hash(addr: Int) -> Int:
    return Int((load32(addr) * UInt32(0x9E3779B1)) >> UInt32(32 - _HASH_BITS))


def _log2_table() -> List[UInt16]:
    """log2(m / 128) in 1/256ths, for m from 128 to 255."""
    var t = List[UInt16](length=128, fill=0)
    for k in range(128):
        t[k] = UInt16(Int(log2(Float64(128 + k) / 128.0) * 256.0 + 0.5))
    return t^


@always_inline
def _log2_q8(x: Int, table: Int) -> Int:
    """log2(x), for x of at least 1, in 1/256ths, from its top eight bits (`table`
    is `_log2_table`'s, by address)."""
    var w = bit_width(x)
    var m = (x << (8 - w)) if w <= 8 else (x >> (w - 8))
    return ((w - 1) << 8) + Int(Pointer[UInt16, ImmUntrackedOrigin](unsafe_from_address=table)[unsafe_offset=m - 128])


@always_inline
def _reverse(code: Int, bits: Int) -> Int:
    return Int(bit_reverse(UInt16(code)) >> UInt16(16 - bits))


struct _Bits:
    """LSB-first bits into memory reserved beforehand."""

    var dst: Int
    var acc: UInt64
    var n: Int

    def __init__(out self, dst: Int):
        self.dst = dst
        self.acc = 0
        self.n = 0

    @always_inline
    def put(mut self, v: Int, bits: Int):
        self.acc |= UInt64(v) << UInt64(self.n)
        self.n += bits
        if self.n >= 32:
            store32(self.dst, UInt32(self.acc & 0xFFFFFFFF))
            self.dst += 4
            self.acc >>= 32
            self.n -= 32

    def flush(mut self):
        """Write out every bit held, padding the last byte with zeros."""
        while self.n > 0:
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=self.dst)[] = UInt8(self.acc & 0xFF)
            self.dst += 1
            self.acc >>= 8
            self.n = self.n - 8 if self.n > 8 else 0


@always_inline
def _put_wide(mut acc: UInt64, mut held: Int, mut dst: Int, v: Int, bits: Int):
    """`_Bits.put` for a loop that keeps the writer's state in locals: `bits`
    (48 at most) of `v` after the `held` (under 8) in `acc`. Eight bytes are
    stored every time and `dst` moves past the whole ones, so there's no
    branch on when to write; the bytes past them are written over by the next
    put, and the room `compress` reserves has slack for the last."""
    acc |= UInt64(v) << UInt64(held)
    held += bits
    store64(dst, acc)
    var whole = held >> 3
    dst += whole
    acc >>= UInt64(whole << 3)
    held &= 7


struct _Scratch(Movable):
    """Room for building a Huffman code, reused for every block. After
    `_build_lengths` or `_count_lengths`, `count` holds how many symbols have each
    length, which `_build_codes` takes."""

    var keys: List[Int]
    var leaf_weight: List[Int]
    var node_weight: List[Int]
    var parent: List[Int]
    var count: List[Int]
    var next: List[Int]

    def __init__(out self):
        self.keys = List[Int](length=LITLEN_CODES, fill=0)
        self.leaf_weight = List[Int](length=LITLEN_CODES + 2, fill=0)
        self.node_weight = List[Int](length=LITLEN_CODES, fill=0)
        self.parent = List[Int](length=LITLEN_CODES, fill=0)
        self.count = List[Int](length=_MAX_BITS + 2, fill=0)
        self.next = List[Int](length=_MAX_BITS + 2, fill=0)


comptime _NO_NODE = Int.max // 4
"""Heavier than any tree: what an empty queue offers."""


def _build_lengths(freq: List[Int], nsym: Int, max_bits: Int, mut lens: List[Int], mut sc: _Scratch):
    """Huffman code lengths for `freq[0:nsym]`, none past `max_bits`; at
    least two symbols must have a frequency."""
    var f = freq.unsafe_ptr()
    var l = lens.unsafe_ptr()
    var keys = sc.keys.unsafe_ptr()
    var m = 0
    for s in range(nsym):
        # Written for every symbol, kept for those used: no branch to mispredict.
        keys[unsafe_offset=m] = (f[unsafe_offset=s] << 9) | s
        m += Int(f[unsafe_offset=s] > 0)
        l[unsafe_offset=s] = 0
    sort(Span(sc.keys)[0:m])
    var leaf_weight = sc.leaf_weight.unsafe_ptr()
    var node_weight = sc.node_weight.unsafe_ptr()
    var parent = sc.parent.unsafe_ptr()
    var count = sc.count.unsafe_ptr()
    # Merge sorted leaves and nodes in order of weight, taking leaves
    # on ties. Only internal nodes need parent links. Their weights
    # never decrease, so their parent indices never decrease either.
    for k in range(m):
        leaf_weight[unsafe_offset=k] = keys[unsafe_offset=k] >> 9
    leaf_weight[unsafe_offset=m] = _NO_NODE
    leaf_weight[unsafe_offset=m + 1] = _NO_NODE
    var leaf = 0
    var node = 0
    for j in range(m - 1):
        node_weight[unsafe_offset=j] = _NO_NODE  # not made yet, so never chosen
        node_weight[unsafe_offset=j + 1] = _NO_NODE
        var l0 = leaf_weight[unsafe_offset=leaf]
        var l1 = leaf_weight[unsafe_offset=leaf + 1]
        var n0 = node_weight[unsafe_offset=node]
        var n1 = node_weight[unsafe_offset=node + 1]
        # Take two leaves if l1 <= n0, no leaves if n1 < l0, else one.
        # The lighter of l0 and n1 and the lighter of l1 and n0
        # are the two selected weights, in either order.
        var leaves = 1 + Int(l1 <= n0) - Int(n1 < l0)
        node_weight[unsafe_offset=j] = min(l0, n1) + min(l1, n0)
        # Links for nodes left on the queue are overwritten next time.
        parent[unsafe_offset=node] = j
        parent[unsafe_offset=node + 1] = j
        leaf += leaves
        node += 2 - leaves

    for b in range(max_bits + 2):
        count[unsafe_offset=b] = 0
    # Walk from the root back through the internal nodes, one depth
    # at a time. Each child that isn't an internal node is a leaf.
    var first = m - 2
    var slots = 2
    var depth = 1
    while first > 0 and depth < max_bits:
        var start = first
        while first > 0 and parent[unsafe_offset=first - 1] >= start:
            first -= 1
        var internal = start - first
        count[unsafe_offset=depth] = slots - internal
        slots = 2 * internal
        depth += 1
    # Each internal node left at or below the limit adds one leaf
    # and two children beyond the limit. One redistribution per such
    # node accounts for all the overflow, including internal children.
    count[unsafe_offset=depth] = slots + first
    while first > 0:
        var bits = max_bits - 1
        while count[unsafe_offset=bits] == 0:
            bits -= 1
        count[unsafe_offset=bits] -= 1
        count[unsafe_offset=bits + 1] += 2
        count[unsafe_offset=max_bits] -= 1
        first -= 1
    # The rarest symbols (first in `keys`) take the longest codes.
    var i = 0
    var bits = max_bits
    while bits >= 1:
        for _ in range(count[unsafe_offset=bits]):
            l[unsafe_offset=keys[unsafe_offset=i] & 511] = bits
            i += 1
        bits -= 1


def _count_lengths(lens: List[Int], nsym: Int, max_bits: Int, mut sc: _Scratch):
    """`sc.count` for lengths made some other way than `_build_lengths`."""
    var count = sc.count.unsafe_ptr()
    for b in range(max_bits + 2):
        count[unsafe_offset=b] = 0
    for s in range(nsym):
        count[unsafe_offset=lens[s]] += 1
    count[unsafe_offset=0] = 0


def _build_codes(lens: List[Int], nsym: Int, max_bits: Int, mut codes: List[Int], mut sc: _Scratch):
    """Canonical codes for `lens`, bit-reversed for LSB-first output; `sc.count`
    holds the lengths' counts."""
    var l = lens.unsafe_ptr()
    var c = codes.unsafe_ptr()
    var count = sc.count.unsafe_ptr()
    var next = sc.next.unsafe_ptr()
    var code = 0
    for bits in range(1, max_bits + 1):
        code = (code + (count[unsafe_offset=bits - 1] if bits > 1 else 0)) << 1
        next[unsafe_offset=bits] = code
    for s in range(nsym):
        var n = l[unsafe_offset=s]
        if n != 0:
            c[unsafe_offset=s] = _reverse(next[unsafe_offset=n], n)
            next[unsafe_offset=n] += 1


def _none_made() -> Int64:
    return 0


@no_inline
def deflaters_made(more: Int = 0) -> Int:
    """How many `Deflater`s this process has made, after `more` more (for
    the tests: an encoder is 400 KiB of tables to make, and code that only
    decodes should make none)."""
    try:
        var made = _Global["mojo_http.deflaters_made", _none_made].get_or_create_ptr()
        return Int(Atomic[Int64].fetch_add(made, Int64(more))) + more
    except:
        return 0


comptime _Ints = Pointer[Int, MutUntrackedOrigin]


@always_inline
def _dist_code(small: Pointer[Int, _], large: Pointer[Int, _], dist: Int) -> Int:
    if dist <= 256:
        return small[unsafe_offset=dist - 1]
    return large[unsafe_offset=(dist - 1) >> 7]


struct _Finder:
    """What `Deflater.compress` keeps at hand while it goes through a body: where the
    deflater's tables are, how hard to look, and how many symbols the block has so far.
    A local copy, because the symbols and the chains are written through pointers: the
    compiler cannot know such a write leaves the deflater's own fields alone, and read
    them all again after each one."""

    var src: Int
    var n: Int
    var g0: Int
    """The body's first byte as a global position (`Deflater.base`)."""
    var reach: Int
    var nice: Int
    var max_insert: Int
    var nsyms: Int
    var head: Pointer[Int32, MutUntrackedOrigin]
    var prev: Pointer[Int32, MutUntrackedOrigin]
    var syms: Pointer[UInt32, MutUntrackedOrigin]
    var lit_freq: _Ints
    var dist_freq: _Ints
    var len_code: _Ints
    var dist_small: _Ints
    var dist_large: _Ints

    def __init__(out self, mut d: Deflater, src: Int, n: Int, g0: Int):
        self.src = src
        self.n = n
        self.g0 = g0
        self.reach = d.reach
        self.nice = d.nice
        self.max_insert = d.max_insert
        self.nsyms = 0
        self.head = d.head.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        self.prev = d.prev.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        self.syms = d.syms.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        self.lit_freq = d.lit_freq.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        self.dist_freq = d.dist_freq.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        self.len_code = d.len_code.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        self.dist_small = d.dist_small.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        self.dist_large = d.dist_large.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()

    @always_inline
    def _literal(mut self, b: Int):
        self.syms[unsafe_offset=self.nsyms] = UInt32(b)
        self.nsyms += 1
        self.lit_freq[unsafe_offset=b] += 1

    @always_inline
    def _match(mut self, len: Int, dist: Int):
        self.syms[unsafe_offset=self.nsyms] = UInt32((dist << 16) | len)
        self.nsyms += 1
        self.lit_freq[unsafe_offset=257 + self.len_code[unsafe_offset=len]] += 1
        self.dist_freq[unsafe_offset=_dist_code(self.dist_small, self.dist_large, dist)] += 1

    @always_inline
    def _insert(mut self, pos: Int) -> Int:
        """Put position `pos` at the head of its hash chain: the previous
        head, as a global position (below `g0` if none)."""
        var h = _hash(self.src + pos)
        var cand = Int(self.head[unsafe_offset=h]) - 1
        var g = self.g0 + pos
        self.head[unsafe_offset=h] = Int32(g + 1)
        self.prev[unsafe_offset=g & _WMASK] = Int32(cand + 1)
        return cand

    @always_inline
    def _take_match(mut self, pos: Int, len: Int, dist: Int, chained: Int):
        """A match of `len` at `pos`, the positions inside it (from `chained`
        on) entered in the chains if it's short enough to be worth it."""
        self._match(len, dist)
        if len <= self.max_insert:
            for k in range(chained, len):
                if pos + k + _MIN_MATCH <= self.n:
                    _ = self._insert(pos + k)

    @always_inline
    def _longest(self, pos: Int, first: Int, mut dist: Int, max_chain: Int, floor: Int = 0) -> Int:
        """The longest match for `pos` along its chain from `first`, up to
        `max_chain` probes; `dist` gets its distance. Only one longer than
        `floor` counts (else `floor` comes back): a candidate that differs
        `floor` bytes in is passed over on that byte alone."""
        var g = self.g0 + pos
        var limit = min(_MAX_MATCH, self.n - pos)
        if floor >= limit:
            return floor
        var best = floor
        var cand = first
        var chain = max_chain
        if floor == 0:
            # The first candidate needs a common prefix, with no previous
            # match length to beat. Compare the word directly.
            if cand < self.g0 or g - cand >= self.reach:
                return 0
            best = _match_len(self.src + (cand - self.g0), self.src + pos, limit)
            dist = g - cand
            if best >= self.nice or best == limit:
                return best
            cand = Int(self.prev[unsafe_offset=cand & _WMASK]) - 1
            chain -= 1
        while cand >= self.g0 and g - cand < self.reach and chain > 0:
            var cp = self.src + (cand - self.g0)
            if byte_at(cp + best) == byte_at(self.src + pos + best):
                var l = _match_len(cp, self.src + pos, limit)
                if l > best:
                    best = l
                    dist = g - cand
                    if l >= self.nice or l >= limit:
                        break
            cand = Int(self.prev[unsafe_offset=cand & _WMASK]) - 1
            chain -= 1
        return best


struct Deflater(Movable):
    """A deflate encoder whose tables are reused from one body to the next
    (one per worker)."""

    var level: Int
    var max_chain: Int
    var nice: Int
    var lazy: Bool
    var good: Int
    """A match this long has the lazy step search a quarter as deep."""
    var max_insert: Int
    """The positions inside a match are chained only when it is at most this
    long (zlib's max_insert_length)."""
    var reach: Int
    """Matches are closer than this: the window `compress` was given."""
    var sc: _Scratch
    var all_lens: List[Int]
    """The literal/length code lengths, then the distance ones: the header codes them
    as one sequence."""
    var runs: List[Int]
    """That sequence run-length coded, its first `nruns`: each sym | (extra << 5)."""
    var nruns: Int
    var cl_freq: List[Int]
    var cl_tally: List[Int]
    """Four sets of `cl_freq`, each run counted in one in turn, so that an add doesn't
    wait on the one before (most runs are the same few symbols)."""
    var cl_len: List[Int]
    var cl_code: List[Int]
    var head: List[Int32]
    var prev: List[Int32]
    var base: Int
    var syms: List[UInt32]
    """Literal bytes, or (distance << 16) | length for a match."""
    var nsyms: Int
    var lit_freq: List[Int]
    var dist_freq: List[Int]
    var t: DeflateCodes
    var len_code: List[Int]
    """Length (3-258) to its length code (0-28)."""
    var dist_small: List[Int]
    """Distance - 1 (below 256) to its distance code."""
    var dist_large: List[Int]
    """(Distance - 1) >> 7 to its distance code, from 256 on."""
    var lit_len: List[Int]
    var lit_code: List[Int]
    var dist_len: List[Int]
    var dist_code_: List[Int]
    var tree_ready: Bool
    """The lengths and codes above, and the header's fields below, make a dynamic tree
    that a later block of the same body may use (`_tree_still_fits`). Never one of
    another body: the tree goes out in the header, and would tell this body's reader
    about that one."""
    var nlit: Int
    var ndist: Int
    var ncl: Int
    var header_bits: Int
    var log2_q8: List[UInt16]
    """For `_log2_q8`."""
    var fixed_lit_len: List[Int]
    var fixed_lit_code: List[Int]
    var fixed_dist_code: List[Int]

    def __init__(out self, level: Int = 6):
        _ = deflaters_made(1)
        self.level = 0
        self.max_chain = 0
        self.nice = 0
        self.lazy = False
        self.good = _MAX_MATCH
        self.tree_ready = False
        self.nlit = 0
        self.ndist = 0
        self.ncl = 0
        self.header_bits = 0
        self.log2_q8 = _log2_table()
        self.max_insert = 0
        self.reach = WINDOW
        self.sc = _Scratch()
        self.all_lens = List[Int](length=LITLEN_CODES + DIST_CODES, fill=0)
        self.runs = List[Int](length=LITLEN_CODES + DIST_CODES, fill=0)
        self.nruns = 0
        self.cl_freq = List[Int](length=CODELEN_CODES, fill=0)
        self.cl_tally = List[Int](length=4 * CODELEN_CODES, fill=0)
        self.cl_len = List[Int](length=CODELEN_CODES, fill=0)
        self.cl_code = List[Int](length=CODELEN_CODES, fill=0)
        self.head = List[Int32](length=_HASH_SIZE, fill=0)
        self.prev = List[Int32](length=WINDOW, fill=0)
        self.base = 0
        self.syms = List[UInt32](length=_BLOCK_SYMBOLS, fill=0)
        self.nsyms = 0
        self.lit_freq = List[Int](length=LITLEN_CODES, fill=0)
        self.dist_freq = List[Int](length=DIST_CODES, fill=0)
        self.t = DeflateCodes()
        self.len_code = List[Int](length=_MAX_MATCH + 1, fill=0)
        for c in range(LENGTH_CODES - 1):
            for k in range(1 << self.t.len_extra[c]):
                var len = self.t.len_base[c] + k
                if len < _MAX_MATCH:
                    self.len_code[len] = c
        self.len_code[_MAX_MATCH] = LENGTH_CODES - 1
        self.dist_small = List[Int](length=256, fill=0)
        self.dist_large = List[Int](length=256, fill=0)
        for c in range(DIST_CODES):
            for k in range(1 << self.t.dist_extra[c]):
                var d = self.t.dist_base[c] + k
                if d <= 256:
                    self.dist_small[d - 1] = c
                else:
                    self.dist_large[(d - 1) >> 7] = c
        self.lit_len = List[Int](length=LITLEN_CODES, fill=0)
        self.lit_code = List[Int](length=LITLEN_CODES, fill=0)
        self.dist_len = List[Int](length=DIST_CODES, fill=0)
        self.dist_code_ = List[Int](length=DIST_CODES, fill=0)
        self.fixed_lit_len = List[Int](length=288, fill=0)
        for k in range(288):
            self.fixed_lit_len[k] = 8 if k < 144 else (9 if k < 256 else (7 if k < 280 else 8))
        self.fixed_lit_code = List[Int](length=288, fill=0)
        _count_lengths(self.fixed_lit_len, 288, _MAX_BITS, self.sc)
        _build_codes(self.fixed_lit_len, 288, _MAX_BITS, self.fixed_lit_code, self.sc)
        var five = List[Int](length=DIST_CODES, fill=5)
        self.fixed_dist_code = List[Int](length=DIST_CODES, fill=0)
        _count_lengths(five, DIST_CODES, _MAX_BITS, self.sc)
        _build_codes(five, DIST_CODES, _MAX_BITS, self.fixed_dist_code, self.sc)
        self.set_level(level)

    def set_level(mut self, level: Int):
        """1 (fastest) to 9 (smallest), as zlib's: the probes per position,
        the length that's good enough, and whether matching is lazy."""
        var l = max(1, min(level, 9))
        if l == self.level:
            return
        self.level = l
        var chains = [4, 4, 8, 16, 32, 64, 128, 512, 2048]
        var nices = [16, 16, 32, 64, 128, 128, 258, 258, 258]
        self.max_chain = chains[l - 1]
        self.nice = nices[l - 1]
        self.lazy = l >= 2
        self.good = 8 if l <= 3 else _MAX_MATCH
        self.max_insert = [4, 6, 8][l - 1] if l <= 3 else _MAX_MATCH

    def compress(mut self, src: Int, n: Int, mut out: ByteBuf, final: Bool = True, window_bits: Int = 15):
        """Append the raw deflate stream of the `n` bytes at `src` to `out`.
        A body of _MAX_BASE / 2 bytes or more goes out in stored blocks
        (positions are Int32).

        Not `final`: a piece of a longer stream, its blocks not the last,
        then a sync flush (an empty stored block, 00 00 FF FF), so that what
        came so far decodes whole on arrival. Each piece is coded on its own,
        with no matches into earlier ones; `finish_stream` ends the stream.

        `window_bits` (8 to 15) keeps every match closer than 2^window_bits
        bytes, for a decoder with that window (permessage-deflate's
        server_max_window_bits)."""
        self.reach = 1 << max(8, min(window_bits, 15))
        # A tree is made from its body's bytes, and goes out in the block header, so a
        # tree kept from another body would tell this one's reader about that body.
        self.tree_ready = False
        if n >= _MAX_BASE // 2:
            self._stored_only(src, n, out, final)
            return
        if self.level == 1:
            self._quick(src, n, out, final)
            return
        if self.base + n + WINDOW > _MAX_BASE:
            for k in range(_HASH_SIZE):
                self.head[k] = 0
            for k in range(WINDOW):
                self.prev[k] = 0
            self.base = 0
        var g0 = self.base + WINDOW  # nothing from an earlier body is in reach
        self.base = g0 + n
        # Never more than stored blocks would take: each block has at least
        # _BLOCK_SYMBOLS - 2 symbols, and a stored block's header, length
        # and padding are 6 bytes at most per 65535.
        out.reserve(n + 6 * (n // (_BLOCK_SYMBOLS - 2) + n // _STORED_MAX + 2) + 1032)
        var w = _Bits(out.write_ptr())
        var start = out.write_ptr()
        self._start_block()
        var f = _Finder(self, src, n, g0)
        var block_start = 0
        var pos = 0
        while pos < n:
            if n - pos < _MIN_MATCH:
                f._literal(byte_at(src + pos))
                pos += 1
            else:
                var first = f._insert(pos)
                # Stay on the literal path while each chain is empty.
                while first < g0 and pos + _MIN_MATCH < n and f.nsyms < _BLOCK_SYMBOLS - 4:
                    f._literal(byte_at(src + pos))
                    pos += 1
                    first = f._insert(pos)
                var dist = 0
                var len = f._longest(pos, first, dist, self.max_chain)
                if len >= _MIN_MATCH and self.lazy and len < self.nice and pos + 1 + _MIN_MATCH <= n:
                    # Lazy: a longer match one byte on wins over this one.
                    # Past `good`, one is less likely: a shorter search.
                    var first2 = f._insert(pos + 1)
                    var dist2 = 0
                    var chain = self.max_chain if len < self.good else max(self.max_chain >> 2, 1)
                    var len2 = f._longest(pos + 1, first2, dist2, chain, len)
                    if len2 > len:
                        f._literal(byte_at(src + pos))
                        pos += 1
                        f._take_match(pos, len2, dist2, 1)
                        pos += len2
                    else:
                        f._take_match(pos, len, dist, 2)  # pos + 1 is chained
                        pos += len
                elif len >= _MIN_MATCH:
                    f._take_match(pos, len, dist, 1)
                    pos += len
                else:
                    f._literal(byte_at(src + pos))
                    pos += 1
            if f.nsyms >= _BLOCK_SYMBOLS - 2:
                self.nsyms = f.nsyms
                self._flush(w, src + block_start, pos - block_start, False)
                block_start = pos
                self._start_block()
                f.nsyms = 0
        self.nsyms = f.nsyms
        self._flush(w, src + block_start, pos - block_start, final)
        if not final:
            _sync_flush(w)
        w.flush()
        out.commit(w.dst - start)

    def _quick(mut self, src: Int, n: Int, mut out: ByteBuf, final: Bool):
        """Level 1, as zlib-ng's deflate_quick: one hash probe a position,
        no chains, positions inside a match not hashed, and the fixed code
        written as it goes: no symbols kept, no frequencies, no trees to
        build, so a small body costs little more than its bytes. The output
        is somewhat larger than level 2's; one larger than stored blocks
        would be is sent stored."""
        if self.base + n + WINDOW > _MAX_BASE:
            for k in range(_HASH_SIZE):
                self.head[k] = 0
            self.base = 0
        var g0 = self.base + WINDOW  # nothing from an earlier body is in reach
        self.base = g0 + n
        var stored = n + 6 * (n // _STORED_MAX + 1) + 8
        out.reserve(max(n + (n >> 3) + 64, stored))
        var start = out.write_ptr()
        var w = _Bits(start)
        w.put(1 if final else 0, 1)
        w.put(1, 2)  # the fixed code
        var head = self.head.unsafe_ptr()
        var lc = self.fixed_lit_code.unsafe_ptr()
        var ll = self.fixed_lit_len.unsafe_ptr()
        var dc = self.fixed_dist_code.unsafe_ptr()
        var len_code = self.len_code.unsafe_ptr()
        var len_base = self.t.len_base.unsafe_ptr()
        var len_extra = self.t.len_extra.unsafe_ptr()
        var dist_base = self.t.dist_base.unsafe_ptr()
        var dist_extra = self.t.dist_extra.unsafe_ptr()
        var reach = self.reach
        var pos = 0
        while pos + _MIN_MATCH <= n:
            var at = src + pos
            var h = _hash(at)
            var cand = Int(head[unsafe_offset=h]) - 1
            var g = g0 + pos
            head[unsafe_offset=h] = Int32(g + 1)
            if cand >= g0 and g - cand < reach and load32(src + (cand - g0)) == load32(at):
                var limit = min(_MAX_MATCH, n - pos)
                var l = _MIN_MATCH + _match_len(src + (cand - g0) + _MIN_MATCH, at + _MIN_MATCH, limit - _MIN_MATCH)
                var dist = g - cand
                # A code and its extra bits in one put (13 bits at most for a
                # length, 18 for a distance).
                var c = len_code[unsafe_offset=l]
                var cl = ll[unsafe_offset=257 + c]
                w.put(lc[unsafe_offset=257 + c] | ((l - len_base[unsafe_offset=c]) << cl), cl + len_extra[unsafe_offset=c])
                var d = _dist_code(self.dist_small.unsafe_ptr(), self.dist_large.unsafe_ptr(), dist)
                w.put(dc[unsafe_offset=d] | ((dist - dist_base[unsafe_offset=d]) << 5), 5 + dist_extra[unsafe_offset=d])
                pos += l
            else:
                var b = byte_at(at)
                w.put(lc[unsafe_offset=b], ll[unsafe_offset=b])
                pos += 1
        while pos < n:
            var b = byte_at(src + pos)
            w.put(lc[unsafe_offset=b], ll[unsafe_offset=b])
            pos += 1
        w.put(lc[unsafe_offset=END_BLOCK], ll[unsafe_offset=END_BLOCK])
        if not final:
            _sync_flush(w)
        w.flush()
        var size = w.dst - start
        if size > stored:
            # Didn't compress: stored blocks instead (written over it).
            self._stored_only(src, n, out, final)
            return
        out.commit(size)

    @staticmethod
    def finish_stream(mut out: ByteBuf):
        """End a stream of pieces: a final, empty block with the fixed code
        (its header and end-of-block code, 03 00)."""
        out.append_byte(3)
        out.append_byte(0)

    def _stored_only(mut self, src: Int, n: Int, mut out: ByteBuf, final: Bool = True):
        out.reserve(n + 6 * (n // _STORED_MAX + 1) + 8)
        var w = _Bits(out.write_ptr())
        var start = out.write_ptr()
        var at = 0
        while True:
            var k = min(n - at, _STORED_MAX)
            w.put(1 if final and at + k == n else 0, 1)
            w.put(0, 2)
            w.flush()
            w.put(k | ((~k & 0xFFFF) << 16), 32)
            w.flush()
            copy_bytes(w.dst, src + at, k)
            w.dst += k
            at += k
            if at == n:
                break
        if not final:
            _sync_flush(w)
        out.commit(w.dst - start)

    def _start_block(mut self):
        self.nsyms = 0
        unsafe_memset(self.lit_freq.unsafe_ptr(), 0, LITLEN_CODES)
        unsafe_memset(self.dist_freq.unsafe_ptr(), 0, DIST_CODES)

    def _two_codes_each(mut self):
        """At least two codes in each tree, as decoders expect."""
        var lf = self.lit_freq.unsafe_ptr()
        var used = 0
        var s = 0
        while s < LITLEN_CODES and used < 2:  # two are soon found
            used += Int(lf[unsafe_offset=s] > 0)
            s += 1
        if used < 2:
            self.lit_freq[0 if self.lit_freq[0] == 0 else 1] += 1
        var df = self.dist_freq.unsafe_ptr()
        used = 0
        s = 0
        while s < DIST_CODES and used < 2:
            used += Int(df[unsafe_offset=s] > 0)
            s += 1
        if used < 2:
            self.dist_freq[0] += 1 if self.dist_freq[0] == 0 else 0
            if used == 0 or self.dist_freq[1] == 0:
                self.dist_freq[1] += 1

    def _tree_still_fits(self) -> Bool:
        """Whether the block's symbols can go in the last dynamic tree at little
        cost: it has a code for each of them, and takes at most _TREE_SLACK percent
        more bits than their entropy, which no tree can beat."""
        if not self.tree_ready or self.level > _REUSE_MAX_LEVEL:
            return False
        var lf = self.lit_freq.unsafe_ptr()
        var ll = self.lit_len.unsafe_ptr()
        var df = self.dist_freq.unsafe_ptr()
        var dl = self.dist_len.unsafe_ptr()
        var lg = Int(self.log2_q8.unsafe_ptr())
        var bits = 0
        var entropy = 0  # in 1/256 bits
        var total = 0
        for s in range(LITLEN_CODES):
            total += lf[unsafe_offset=s]
        var log_total = _log2_q8(total, lg)
        for s in range(LITLEN_CODES):
            var f = lf[unsafe_offset=s]
            if f > 0:
                if ll[unsafe_offset=s] == 0:
                    return False
                bits += f * ll[unsafe_offset=s]
                entropy += f * (log_total - _log2_q8(f, lg))
        total = 0
        for s in range(DIST_CODES):
            total += df[unsafe_offset=s]
        log_total = _log2_q8(total, lg)
        for s in range(DIST_CODES):
            var f = df[unsafe_offset=s]
            if f > 0:
                if dl[unsafe_offset=s] == 0:
                    return False
                bits += f * dl[unsafe_offset=s]
                entropy += f * (log_total - _log2_q8(f, lg))
        return bits * 256 * 100 <= entropy * (100 + _TREE_SLACK)

    def _build_tree(mut self):
        """The dynamic tree for the block's symbols, and its header: the code
        lengths, run-length coded."""
        _build_lengths(self.lit_freq, LITLEN_CODES, _MAX_BITS, self.lit_len, self.sc)
        _build_codes(self.lit_len, LITLEN_CODES, _MAX_BITS, self.lit_code, self.sc)
        _build_lengths(self.dist_freq, DIST_CODES, _MAX_BITS, self.dist_len, self.sc)
        _build_codes(self.dist_len, DIST_CODES, _MAX_BITS, self.dist_code_, self.sc)
        self.nlit = LITLEN_CODES
        while self.nlit > 257 and self.lit_len[self.nlit - 1] == 0:
            self.nlit -= 1
        self.ndist = DIST_CODES
        while self.ndist > 1 and self.dist_len[self.ndist - 1] == 0:
            self.ndist -= 1
        var all = self.all_lens.unsafe_ptr()
        unsafe_memcpy(dest=all, src=self.lit_len.unsafe_ptr(), count=self.nlit)
        unsafe_memcpy(dest=all.unsafe_offset(self.nlit), src=self.dist_len.unsafe_ptr(), count=self.ndist)
        self.nruns = _run_lengths(self.all_lens, self.nlit + self.ndist, self.runs)
        var tally = self.cl_tally.unsafe_ptr()
        for k in range(4 * CODELEN_CODES):
            tally[unsafe_offset=k] = 0
        var runs = self.runs.unsafe_ptr()
        for i in range(self.nruns):
            tally[unsafe_offset=(i & 3) * CODELEN_CODES + (runs[unsafe_offset=i] & 31)] += 1
        for s in range(CODELEN_CODES):
            self.cl_freq[s] = (
                tally[unsafe_offset=s]
                + tally[unsafe_offset=CODELEN_CODES + s]
                + tally[unsafe_offset=2 * CODELEN_CODES + s]
                + tally[unsafe_offset=3 * CODELEN_CODES + s]
            )
            self.cl_len[s] = 0
        var cl_used = 0
        for s in range(CODELEN_CODES):
            if self.cl_freq[s] > 0:
                cl_used += 1
        if cl_used >= 2:
            _build_lengths(self.cl_freq, CODELEN_CODES, _CL_MAX_BITS, self.cl_len, self.sc)
        else:
            for s in range(CODELEN_CODES):
                if self.cl_freq[s] > 0:
                    self.cl_len[s] = 1
            self.cl_len[0 if self.cl_len[0] == 0 else 1] = 1
            _count_lengths(self.cl_len, CODELEN_CODES, _CL_MAX_BITS, self.sc)
        _build_codes(self.cl_len, CODELEN_CODES, _CL_MAX_BITS, self.cl_code, self.sc)
        self.ncl = CODELEN_CODES
        while self.ncl > 4 and self.cl_len[self.t.codelen_order[self.ncl - 1]] == 0:
            self.ncl -= 1
        self.header_bits = 14 + 3 * self.ncl
        for s in range(CODELEN_CODES):
            self.header_bits += self.cl_freq[s] * self.cl_len[s]
        self.header_bits += self.cl_freq[16] * 2 + self.cl_freq[17] * 3 + self.cl_freq[18] * 7
        self.tree_ready = True

    def _write_tree_header(mut self, mut w: _Bits):
        w.put(self.nlit - 257, 5)
        w.put(self.ndist - 1, 5)
        w.put(self.ncl - 4, 4)
        for k in range(self.ncl):
            w.put(self.cl_len[self.t.codelen_order[k]], 3)
        for i in range(self.nruns):
            var r = self.runs[i]
            var s = r & 31
            w.put(self.cl_code[s], self.cl_len[s])
            if s == 16:
                w.put(r >> 5, 2)
            elif s == 17:
                w.put(r >> 5, 3)
            elif s == 18:
                w.put(r >> 5, 7)

    def _write_stored(mut self, mut w: _Bits, raw: Int, raw_len: Int, chunks: Int, last: Int):
        var left = raw_len
        var at = raw
        for c in range(chunks):
            var k = min(left, _STORED_MAX)
            w.put(last if c == chunks - 1 else 0, 1)
            w.put(0, 2)
            w.flush()
            w.put(k | ((~k & 0xFFFF) << 16), 32)
            w.flush()
            copy_bytes(w.dst, at, k)
            w.dst += k
            at += k
            left -= k

    def _flush(mut self, mut w: _Bits, raw: Int, raw_len: Int, final: Bool):
        """Code the block's symbols (`raw_len` bytes from `raw`) the
        cheapest way."""
        self.lit_freq[END_BLOCK] += 1
        self._two_codes_each()
        if not self._tree_still_fits():
            self._build_tree()
        # The extra bits are the same for the fixed and dynamic codes.
        var lf = self.lit_freq.unsafe_ptr()
        var df = self.dist_freq.unsafe_ptr()
        var ll = self.lit_len.unsafe_ptr()
        var dl = self.dist_len.unsafe_ptr()
        var fl = self.fixed_lit_len.unsafe_ptr()
        var le = self.t.len_extra.unsafe_ptr()
        var de = self.t.dist_extra.unsafe_ptr()
        var extra = 0
        for c in range(LENGTH_CODES):
            extra += lf[unsafe_offset=257 + c] * le[unsafe_offset=c]
        var dyn_bits = 3
        var fixed_bits = 3
        for c in range(DIST_CODES):
            var f = df[unsafe_offset=c]
            extra += f * de[unsafe_offset=c]
            dyn_bits += f * dl[unsafe_offset=c]
            fixed_bits += f * 5
        dyn_bits += extra
        fixed_bits += extra
        for s in range(LITLEN_CODES):
            var f = lf[unsafe_offset=s]
            dyn_bits += f * ll[unsafe_offset=s]
            fixed_bits += f * fl[unsafe_offset=s]
        dyn_bits += self.header_bits
        # Stored: a block per 65535 bytes, each from a byte boundary.
        var chunks = max(1, (raw_len + _STORED_MAX - 1) // _STORED_MAX)
        var stored_bits = chunks * (3 + 7 + 32) + 8 * raw_len
        var last = 1 if final else 0
        if stored_bits <= dyn_bits and stored_bits <= fixed_bits:
            self._write_stored(w, raw, raw_len, chunks, last)
            return
        if fixed_bits <= dyn_bits:
            w.put(last, 1)
            w.put(1, 2)
            self._symbols(w, self.fixed_lit_code, self.fixed_lit_len, self.fixed_dist_code, True)
            return
        w.put(last, 1)
        w.put(2, 2)
        self._write_tree_header(w)
        self._symbols(w, self.lit_code, self.lit_len, self.dist_code_, False)

    def _symbols(self, mut w: _Bits, lit_code: List[Int], lit_len: List[Int], dist_code: List[Int], fixed: Bool):
        var syms = self.syms.unsafe_ptr()
        var lc = lit_code.unsafe_ptr()
        var ll = lit_len.unsafe_ptr()
        var dc_ = dist_code.unsafe_ptr()
        var dl = self.dist_len.unsafe_ptr()
        var len_code = self.len_code.unsafe_ptr()
        var len_base = self.t.len_base.unsafe_ptr()
        var len_extra = self.t.len_extra.unsafe_ptr()
        var dist_base = self.t.dist_base.unsafe_ptr()
        var dist_extra = self.t.dist_extra.unsafe_ptr()
        # The writer's state in locals, and written without `put`'s branch.
        var acc = w.acc
        var held = w.n
        var dst = w.dst
        _put_wide(acc, held, dst, 0, 0)  # down to under a byte held
        for i in range(self.nsyms):
            var s = Int(syms[unsafe_offset=i])
            var dist = s >> 16
            if dist == 0:
                _put_wide(acc, held, dst, lc[unsafe_offset=s], ll[unsafe_offset=s])
            else:
                # Under eight bits are pending. The length (up to 20 bits)
                # and distance (up to 28) fit together in one store.
                var len = s & 0xFFFF
                var c = len_code[unsafe_offset=len]
                var cl = ll[unsafe_offset=257 + c]
                var length = lc[unsafe_offset=257 + c] | ((len - len_base[unsafe_offset=c]) << cl)
                var n = cl + len_extra[unsafe_offset=c]
                var d = _dist_code(self.dist_small.unsafe_ptr(), self.dist_large.unsafe_ptr(), dist)
                var dn = 5 if fixed else dl[unsafe_offset=d]
                var delta = dc_[unsafe_offset=d] | ((dist - dist_base[unsafe_offset=d]) << dn)
                _put_wide(acc, held, dst, length | (delta << n), n + dn + dist_extra[unsafe_offset=d])
        _put_wide(acc, held, dst, lc[unsafe_offset=END_BLOCK], ll[unsafe_offset=END_BLOCK])
        w.acc = acc
        w.n = held
        w.dst = dst


def _sync_flush(mut w: _Bits):
    """An empty stored block that isn't the last: everything before it
    decodes whole (zlib's Z_SYNC_FLUSH)."""
    w.put(0, 1)
    w.put(0, 2)
    w.flush()
    w.put(0xFFFF0000, 32)
    w.flush()


def _run_lengths(lens: List[Int], n: Int, mut runs: List[Int]) -> Int:
    """RFC 1951's code-length symbols for `lens[0:n]`, into `runs` (room for
    `n`, which is the most it takes), and how many: 16 repeats the previous length
    3-6 times, 17 and 18 give 3-10 and 11-138 zeros."""
    var l = lens.unsafe_ptr()
    var out = runs.unsafe_ptr()
    var k = 0
    var i = 0
    while i < n:
        var v = l[unsafe_offset=i]
        var run = 1
        while i + run < n and l[unsafe_offset=i + run] == v:
            run += 1
        var left = run
        if v == 0:
            while left >= 11:
                var r = min(left, 138)
                out[unsafe_offset=k] = 18 | ((r - 11) << 5)
                k += 1
                left -= r
            if left >= 3:
                out[unsafe_offset=k] = 17 | ((left - 3) << 5)
                k += 1
                left = 0
        else:
            out[unsafe_offset=k] = v
            k += 1
            left -= 1
            while left >= 3:
                var r = min(left, 6)
                out[unsafe_offset=k] = 16 | ((r - 3) << 5)
                k += 1
                left -= r
        for _ in range(left):
            out[unsafe_offset=k] = v
            k += 1
        i += run
    return k

