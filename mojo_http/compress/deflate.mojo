"""Deflate (RFC 1951): an encoder for whole bodies.

LZ77 over a 32 KiB window. Each position's next four bytes are hashed;
earlier positions with the same hash are chained, and the longest match
within `max_chain` probes is taken, compared eight bytes at a time.
Levels 4 and up also try the next position before taking a match (lazy
matching), as zlib's do. The tables are kept between bodies: positions
are offset by a base that grows with each one, so entries from earlier
bodies are recognised as stale instead of being cleared.

Each block of up to _BLOCK_SYMBOLS symbols is coded the cheapest of three
ways: stored, with the fixed Huffman code, or with a dynamic code built
from its own frequencies. Code lengths are limited to 15 bits (7 for the
code-length code) by zlib's method: deepen the shallowest leaf for each
pair that overflows, then give the longest codes to the rarest symbols."""

from std.bit import count_trailing_zeros
from std.memory import unsafe_memcpy

from mojo_http.http.buffer import ByteBuf

from .bytes import byte_at, load32, load64, store32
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


@always_inline
def _reverse(code: Int, bits: Int) -> Int:
    var r = 0
    var c = code
    for _ in range(bits):
        r = (r << 1) | (c & 1)
        c >>= 1
    return r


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


def _build_lengths(freq: List[Int], nsym: Int, max_bits: Int, mut lens: List[Int]):
    """Huffman code lengths for `freq[0:nsym]`, none past `max_bits`; at
    least two symbols must have a frequency."""
    for s in range(nsym):
        lens[s] = 0
    var keys = List[Int](capacity=nsym)
    for s in range(nsym):
        if freq[s] > 0:
            keys.append((freq[s] << 9) | s)
    sort(keys)
    var m = len(keys)
    # Two queues: the sorted leaves, then the internal nodes in the order
    # they're made (their weights never decrease).
    var weight = List[Int](length=2 * m, fill=0)
    var parent = List[Int](length=2 * m, fill=0)
    for k in range(m):
        weight[k] = keys[k] >> 9
    var leaf = 0
    var node = m
    var made = m
    for _ in range(m - 1):
        var a: Int
        if leaf < m and (node >= made or weight[leaf] <= weight[node]):
            a = leaf
            leaf += 1
        else:
            a = node
            node += 1
        var b: Int
        if leaf < m and (node >= made or weight[leaf] <= weight[node]):
            b = leaf
            leaf += 1
        else:
            b = node
            node += 1
        weight[made] = weight[a] + weight[b]
        parent[a] = made
        parent[b] = made
        made += 1
    var depth = List[Int](length=2 * m, fill=0)
    var root = made - 1
    var k = root - 1
    while k >= 0:
        depth[k] = depth[parent[k]] + 1
        k -= 1
    var count = List[Int](length=max_bits + 1, fill=0)
    var overflow = 0
    for i in range(m):
        if depth[i] > max_bits:
            overflow += 1
            count[max_bits] += 1
        else:
            count[depth[i]] += 1
    while overflow > 0:
        var bits = max_bits - 1
        while count[bits] == 0:
            bits -= 1
        count[bits] -= 1
        count[bits + 1] += 2
        count[max_bits] -= 1
        overflow -= 2
    # The rarest symbols (first in `keys`) take the longest codes.
    var i = 0
    var bits = max_bits
    while bits >= 1:
        for _ in range(count[bits]):
            lens[keys[i] & 511] = bits
            i += 1
        bits -= 1


def _build_codes(lens: List[Int], nsym: Int, max_bits: Int, mut codes: List[Int]):
    """Canonical codes for `lens`, bit-reversed for LSB-first output."""
    var count = List[Int](length=max_bits + 2, fill=0)
    for s in range(nsym):
        count[lens[s]] += 1
    count[0] = 0
    var next = List[Int](length=max_bits + 2, fill=0)
    var code = 0
    for bits in range(1, max_bits + 1):
        code = (code + count[bits - 1]) << 1
        next[bits] = code
    for s in range(nsym):
        var l = lens[s]
        if l != 0:
            codes[s] = _reverse(next[l], l)
            next[l] += 1


struct Deflater(Movable):
    """A deflate encoder whose tables are reused from one body to the next
    (one per worker)."""

    var max_chain: Int
    var nice: Int
    var lazy: Bool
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
    var fixed_lit_len: List[Int]
    var fixed_lit_code: List[Int]
    var fixed_dist_code: List[Int]

    def __init__(out self, level: Int = 6):
        var l = max(1, min(level, 9))
        # (probes, good enough length, lazy) per level.
        var chains = [4, 8, 16, 16, 32, 64, 128, 512, 2048]
        var nices = [16, 32, 32, 64, 128, 128, 258, 258, 258]
        self.max_chain = chains[l - 1]
        self.nice = nices[l - 1]
        self.lazy = l >= 4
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
        _build_codes(self.fixed_lit_len, 288, _MAX_BITS, self.fixed_lit_code)
        var five = List[Int](length=DIST_CODES, fill=5)
        self.fixed_dist_code = List[Int](length=DIST_CODES, fill=0)
        _build_codes(five, DIST_CODES, _MAX_BITS, self.fixed_dist_code)

    @always_inline
    def _dist_code(self, dist: Int) -> Int:
        return self.dist_small[dist - 1] if dist <= 256 else self.dist_large[(dist - 1) >> 7]

    @always_inline
    def _literal(mut self, b: Int):
        self.syms[self.nsyms] = UInt32(b)
        self.nsyms += 1
        self.lit_freq[b] += 1

    @always_inline
    def _match(mut self, len: Int, dist: Int):
        self.syms[self.nsyms] = UInt32((dist << 16) | len)
        self.nsyms += 1
        self.lit_freq[257 + self.len_code[len]] += 1
        self.dist_freq[self._dist_code(dist)] += 1

    @always_inline
    def _insert(mut self, src: Int, g0: Int, pos: Int) -> Int:
        """Put position `pos` at the head of its hash chain: the previous
        head, as a global position (below `g0` if none)."""
        var h = _hash(src + pos)
        var cand = Int(self.head[h]) - 1
        var g = g0 + pos
        self.head[h] = Int32(g + 1)
        self.prev[g & _WMASK] = Int32(cand + 1)
        return cand

    @always_inline
    def _longest(self, src: Int, g0: Int, pos: Int, n: Int, first: Int, mut dist: Int) -> Int:
        """The longest match for `pos` along its chain from `first`, up to
        `max_chain` probes; `dist` gets its distance."""
        var g = g0 + pos
        var limit = min(_MAX_MATCH, n - pos)
        var best = 0
        var cand = first
        var chain = self.max_chain
        while cand >= g0 and g - cand < WINDOW and chain > 0:
            var cp = src + (cand - g0)
            if byte_at(cp + best) == byte_at(src + pos + best):
                var l = _match_len(cp, src + pos, limit)
                if l > best:
                    best = l
                    dist = g - cand
                    if l >= self.nice or l >= limit:
                        break
            cand = Int(self.prev[cand & _WMASK]) - 1
            chain -= 1
        return best

    def compress(mut self, src: Int, n: Int, mut out: ByteBuf):
        """Append the raw deflate stream of the `n` bytes at `src` to `out`.
        A body of _MAX_BASE / 2 bytes or more goes out in stored blocks
        (positions are Int32)."""
        if n >= _MAX_BASE // 2:
            self._stored_only(src, n, out)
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
        out.reserve(n + 6 * (n // (_BLOCK_SYMBOLS - 2) + n // _STORED_MAX + 2) + 1024)
        var w = _Bits(out.write_ptr())
        var start = out.write_ptr()
        self._start_block()
        var block_start = 0
        var pos = 0
        while pos < n:
            if n - pos < _MIN_MATCH:
                self._literal(byte_at(src + pos))
                pos += 1
            else:
                var first = self._insert(src, g0, pos)
                var dist = 0
                var len = self._longest(src, g0, pos, n, first, dist)
                if len >= _MIN_MATCH and self.lazy and len < self.nice and pos + 1 + _MIN_MATCH <= n:
                    # Lazy: a longer match one byte on wins over this one.
                    var first2 = self._insert(src, g0, pos + 1)
                    var dist2 = 0
                    var len2 = self._longest(src, g0, pos + 1, n, first2, dist2)
                    # The positions a match covers after its first are chained;
                    # pos + 1 already is.
                    if len2 > len:
                        self._literal(byte_at(src + pos))
                        pos += 1
                        self._match(len2, dist2)
                        for k in range(1, len2):
                            if pos + k + _MIN_MATCH <= n:
                                _ = self._insert(src, g0, pos + k)
                        pos += len2
                    else:
                        self._match(len, dist)
                        for k in range(2, len):
                            if pos + k + _MIN_MATCH <= n:
                                _ = self._insert(src, g0, pos + k)
                        pos += len
                elif len >= _MIN_MATCH:
                    self._match(len, dist)
                    for k in range(1, len):
                        if pos + k + _MIN_MATCH <= n:
                            _ = self._insert(src, g0, pos + k)
                    pos += len
                else:
                    self._literal(byte_at(src + pos))
                    pos += 1
            if self.nsyms >= _BLOCK_SYMBOLS - 2:
                self._flush(w, src + block_start, pos - block_start, False)
                block_start = pos
                self._start_block()
        self._flush(w, src + block_start, pos - block_start, True)
        w.flush()
        out.commit(w.dst - start)

    def _stored_only(mut self, src: Int, n: Int, mut out: ByteBuf):
        out.reserve(n + 6 * (n // _STORED_MAX + 1))
        var w = _Bits(out.write_ptr())
        var start = out.write_ptr()
        var at = 0
        while True:
            var k = min(n - at, _STORED_MAX)
            w.put(1 if at + k == n else 0, 1)
            w.put(0, 2)
            w.flush()
            w.put(k | ((~k & 0xFFFF) << 16), 32)
            w.flush()
            unsafe_memcpy(
                dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=w.dst),
                src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=src + at),
                count=k,
            )
            w.dst += k
            at += k
            if at == n:
                break
        out.commit(w.dst - start)

    def _start_block(mut self):
        self.nsyms = 0
        for k in range(LITLEN_CODES):
            self.lit_freq[k] = 0
        for k in range(DIST_CODES):
            self.dist_freq[k] = 0

    def _flush(mut self, mut w: _Bits, raw: Int, raw_len: Int, final: Bool):
        """Code the block's symbols (`raw_len` bytes from `raw`) the
        cheapest way."""
        self.lit_freq[END_BLOCK] += 1
        # Two codes at least in each tree, as decoders expect.
        var used = 0
        for s in range(LITLEN_CODES):
            if self.lit_freq[s] > 0:
                used += 1
        if used < 2:
            self.lit_freq[0 if self.lit_freq[0] == 0 else 1] += 1
        used = 0
        for s in range(DIST_CODES):
            if self.dist_freq[s] > 0:
                used += 1
        if used < 2:
            self.dist_freq[0] += 1 if self.dist_freq[0] == 0 else 0
            if used == 0 or self.dist_freq[1] == 0:
                self.dist_freq[1] += 1
        _build_lengths(self.lit_freq, LITLEN_CODES, _MAX_BITS, self.lit_len)
        _build_lengths(self.dist_freq, DIST_CODES, _MAX_BITS, self.dist_len)
        # The extra bits are the same for the fixed and dynamic codes.
        var extra = 0
        for c in range(LENGTH_CODES):
            extra += self.lit_freq[257 + c] * self.t.len_extra[c]
        for c in range(DIST_CODES):
            extra += self.dist_freq[c] * self.t.dist_extra[c]
        var dyn_bits = 3 + extra
        var fixed_bits = 3 + extra
        for s in range(LITLEN_CODES):
            dyn_bits += self.lit_freq[s] * self.lit_len[s]
            fixed_bits += self.lit_freq[s] * self.fixed_lit_len[s]
        for c in range(DIST_CODES):
            dyn_bits += self.dist_freq[c] * self.dist_len[c]
            fixed_bits += self.dist_freq[c] * 5
        # The dynamic header: the code lengths, run-length coded.
        var nlit = LITLEN_CODES
        while nlit > 257 and self.lit_len[nlit - 1] == 0:
            nlit -= 1
        var ndist = DIST_CODES
        while ndist > 1 and self.dist_len[ndist - 1] == 0:
            ndist -= 1
        var all = List[Int](capacity=nlit + ndist)
        for s in range(nlit):
            all.append(self.lit_len[s])
        for s in range(ndist):
            all.append(self.dist_len[s])
        var runs = List[Int](capacity=nlit + ndist)  # each sym | (extra << 5)
        _run_lengths(all, runs)
        var cl_freq = List[Int](length=CODELEN_CODES, fill=0)
        for r in runs:
            cl_freq[r & 31] += 1
        var cl_used = 0
        for s in range(CODELEN_CODES):
            if cl_freq[s] > 0:
                cl_used += 1
        var cl_len = List[Int](length=CODELEN_CODES, fill=0)
        if cl_used >= 2:
            _build_lengths(cl_freq, CODELEN_CODES, _CL_MAX_BITS, cl_len)
        else:
            for s in range(CODELEN_CODES):
                if cl_freq[s] > 0:
                    cl_len[s] = 1
            cl_len[0 if cl_len[0] == 0 else 1] = 1
        var ncl = CODELEN_CODES
        while ncl > 4 and cl_len[self.t.codelen_order[ncl - 1]] == 0:
            ncl -= 1
        dyn_bits += 14 + 3 * ncl
        for s in range(CODELEN_CODES):
            dyn_bits += cl_freq[s] * cl_len[s]
        dyn_bits += cl_freq[16] * 2 + cl_freq[17] * 3 + cl_freq[18] * 7
        # Stored: a block per 65535 bytes, each from a byte boundary.
        var chunks = max(1, (raw_len + _STORED_MAX - 1) // _STORED_MAX)
        var stored_bits = chunks * (3 + 7 + 32) + 8 * raw_len
        var last = 1 if final else 0
        if stored_bits <= dyn_bits and stored_bits <= fixed_bits:
            var left = raw_len
            var at = raw
            for c in range(chunks):
                var k = min(left, _STORED_MAX)
                w.put(last if c == chunks - 1 else 0, 1)
                w.put(0, 2)
                w.flush()
                w.put(k | ((~k & 0xFFFF) << 16), 32)
                w.flush()
                unsafe_memcpy(
                    dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=w.dst),
                    src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=at),
                    count=k,
                )
                w.dst += k
                at += k
                left -= k
            return
        if fixed_bits <= dyn_bits:
            w.put(last, 1)
            w.put(1, 2)
            self._symbols(w, self.fixed_lit_code, self.fixed_lit_len, self.fixed_dist_code, True)
            return
        _build_codes(self.lit_len, LITLEN_CODES, _MAX_BITS, self.lit_code)
        _build_codes(self.dist_len, DIST_CODES, _MAX_BITS, self.dist_code_)
        var cl_code = List[Int](length=CODELEN_CODES, fill=0)
        _build_codes(cl_len, CODELEN_CODES, _CL_MAX_BITS, cl_code)
        w.put(last, 1)
        w.put(2, 2)
        w.put(nlit - 257, 5)
        w.put(ndist - 1, 5)
        w.put(ncl - 4, 4)
        for k in range(ncl):
            w.put(cl_len[self.t.codelen_order[k]], 3)
        for r in runs:
            var s = r & 31
            w.put(cl_code[s], cl_len[s])
            if s == 16:
                w.put(r >> 5, 2)
            elif s == 17:
                w.put(r >> 5, 3)
            elif s == 18:
                w.put(r >> 5, 7)
        self._symbols(w, self.lit_code, self.lit_len, self.dist_code_, False)

    def _symbols(self, mut w: _Bits, lit_code: List[Int], lit_len: List[Int], dist_code: List[Int], fixed: Bool):
        for i in range(self.nsyms):
            var s = Int(self.syms[i])
            var dist = s >> 16
            if dist == 0:
                w.put(lit_code[s], lit_len[s])
            else:
                var len = s & 0xFFFF
                var c = self.len_code[len]
                w.put(lit_code[257 + c], lit_len[257 + c])
                if self.t.len_extra[c] > 0:
                    w.put(len - self.t.len_base[c], self.t.len_extra[c])
                var dc = self._dist_code(dist)
                w.put(dist_code[dc], 5 if fixed else self.dist_len[dc])
                if self.t.dist_extra[dc] > 0:
                    w.put(dist - self.t.dist_base[dc], self.t.dist_extra[dc])
        w.put(lit_code[END_BLOCK], lit_len[END_BLOCK])


def _run_lengths(lens: List[Int], mut runs: List[Int]):
    """RFC 1951's code-length symbols for `lens`: 16 repeats the previous
    length 3-6 times, 17 and 18 give 3-10 and 11-138 zeros."""
    var i = 0
    var n = len(lens)
    while i < n:
        var l = lens[i]
        var run = 1
        while i + run < n and lens[i + run] == l:
            run += 1
        if l == 0:
            var left = run
            while left >= 11:
                var r = min(left, 138)
                runs.append(18 | ((r - 11) << 5))
                left -= r
            if left >= 3:
                runs.append(17 | ((left - 3) << 5))
                left = 0
            for _ in range(left):
                runs.append(0)
        else:
            runs.append(l)
            var left = run - 1
            while left >= 3:
                var r = min(left, 6)
                runs.append(16 | ((r - 3) << 5))
                left -= r
            for _ in range(left):
                runs.append(l)
        i += run
