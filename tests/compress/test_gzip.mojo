# Deflate, inflate, gzip and CRC-32 (mojo_http/compress). Inflate against
# streams from Python's zlib (stored, fixed and dynamic blocks, an
# overlapping copy); deflate round-tripped at several levels over inputs
# that exercise each block kind, with one encoder reused across bodies;
# gzip's framing, and the refusals (a bad CRC, truncation, trailing
# bytes, the output limit), from `Gzip` and from the decoder alone
# (`Gunzip`).

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.compress import (
    INFLATE_MALFORMED,
    INFLATE_OK,
    INFLATE_TOO_LARGE,
    INFLATE_TRUNCATED,
    Crc32,
    Deflater,
    Gunzip,
    Gzip,
    Inflater,
)
from mojo_http.compress.deflate import _build_lengths, _Scratch
from mojo_http.http.buffer import ByteBuf


def bytes_of(text: StringSpan) -> List[UInt8]:
    var out = List[UInt8](capacity=text.byte_length())
    for b in text.as_bytes():
        out.append(b)
    return out^


def hex_bytes(hex: StringSpan) -> List[UInt8]:
    var out = List[UInt8]()
    var digits = hex.as_bytes()
    for i in range(0, len(digits), 2):
        var hi = Int(digits[i])
        var lo = Int(digits[i + 1])
        hi = hi - 48 if hi <= 57 else hi - 87
        lo = lo - 48 if lo <= 57 else lo - 87
        out.append(UInt8(hi * 16 + lo))
    return out^


def contents(b: ByteBuf) -> List[UInt8]:
    var out = List[UInt8](capacity=b.readable())
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b.read_ptr())
    for i in range(b.readable()):
        out.append(p[unsafe_offset=i])
    return out^


def same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


# Lists go to the coders through these, by reference, so that each list
# lives until the call returns: an address taken in the call itself isn't
# a use of it (runtime finding R3).


def crc_of(c: Crc32, data: List[UInt8], start: UInt32 = 0, skip: Int = 0, count: Int = -1) -> UInt32:
    var n = len(data) - skip if count < 0 else count
    return c.update(start, Int(data.unsafe_ptr()) + skip, n)


def crc_buf(c: Crc32, b: ByteBuf) -> UInt32:
    return c.update(0, b.read_ptr(), b.readable())


def gunzip(mut g: Gzip, data: List[UInt8], mut out: ByteBuf, limit: Int, cut: Int = 0) -> Int:
    return g.decompress(Int(data.unsafe_ptr()), len(data) - cut, out, limit)


def inflate_all(mut inf: Inflater, data: List[UInt8], limit: Int, mut out: ByteBuf) -> Int:
    var used = 0
    return inf.inflate(Int(data.unsafe_ptr()), len(data), out, limit, used)


def lcg_bytes(n: Int, seed: Int) -> List[UInt8]:
    var out = List[UInt8](capacity=n)
    var x = seed
    for _ in range(n):
        x = (x * 1103515245 + 12345) & 0x7FFFFFFF
        out.append(UInt8((x >> 16) & 0xFF))
    return out^


def words(n: Int, seed: Int) -> List[UInt8]:
    """About `n` bytes of space-separated words: text-like, compressible."""
    var vocab = [
        "alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta", "iota",
        "kappa", "lambda", "mu", "nu", "xi", "omicron", "pi", "rho", "sigma", "tau",
    ]
    var out = List[UInt8](capacity=n + 16)
    var x = seed
    while len(out) < n:
        x = (x * 1103515245 + 12345) & 0x7FFFFFFF
        for b in vocab[x % len(vocab)].as_bytes():
            out.append(b)
        out.append(32)
    return out^


def json_like(items: Int) -> List[UInt8]:
    var s = String("{\"items\":[")
    for i in range(items):
        if i > 0:
            s += ","
        s += String(
            "{\"id\":", i + 1, ",\"name\":\"Item ", i, "\",\"category\":\"electronics\",\"price\":", 100 + 7 * i,
            ",\"quantity\":", 3 + i % 11, ",\"active\":true,\"tags\":[\"fast\",\"new\"],\"rating\":{\"score\":",
            40 + i % 9, ",\"count\":", 100 + i, "}}",
        )
    s += "],\"count\":" + String(items) + "}"
    return bytes_of(s)


# ------------------------------------------------------------------ tests


def test_crc32() raises:
    var c = Crc32()
    assert_equal(crc_of(c, List[UInt8]()), 0)
    assert_equal(crc_of(c, bytes_of("123456789")), UInt32(0xCBF43926))
    var fox = bytes_of("The quick brown fox jumps over the lazy dog")
    assert_equal(crc_of(c, fox), UInt32(0x414FA339))
    # In pieces, the same as at once.
    var part = crc_of(c, fox, count=10)
    assert_equal(crc_of(c, fox, start=part, skip=10), UInt32(0x414FA339))


def _crc_by_the_bit(state: UInt32, data: Int, n: Int) -> UInt32:
    """The definition, a bit at a time: nothing shared with `Crc32`'s paths."""
    var c = ~state
    for i in range(n):
        c ^= UInt32(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=data + i)[])
        for _ in range(8):
            c = (c >> 1) ^ (UInt32(0xEDB88320) if (c & 1) != 0 else UInt32(0))
    return ~c


def test_crc32_at_every_length_and_alignment() raises:
    """Lengths around where each path takes over (the instructions fold 64 bytes at
    a time, then 16, then finish by the byte), from every offset in 16."""
    var data = lcg_bytes(4096, 21)
    var c = Crc32()
    var p = Int(data.unsafe_ptr())
    var lengths = List[Int]()
    for n in range(0, 300):
        lengths.append(n)
    for n in [511, 512, 513, 1023, 1024, 1025, 2047, 2048, 4000]:
        lengths.append(n)
    for k in range(len(lengths)):
        var n = lengths[k]
        for off in range(16):
            if off + n <= len(data):
                assert_equal(c.update(0, p + off, n), _crc_by_the_bit(0, p + off, n), String("length ", n, " offset ", off))
        # Carried on from another CRC.
        if n <= 2048:
            var head = c.update(0, p, 37)
            assert_equal(c.update(head, p + 37, n), _crc_by_the_bit(head, p + 37, n), String("carried, length ", n))
    _ = data^


def test_inflate_zlib_streams() raises:
    """Streams Python's zlib wrote (raw deflate, wbits -15)."""
    var inf = Inflater()
    var cases = [
        ("011800e7ff73746f7265642062797465732c206c6576656c207a65726f", "stored bytes, level zero"),
        ("cb48cdc9c957c8402701", "hello hello hello hello"),
        ("4b4c4aa42a4c0600", "ababababababababababababababababababababababababababababababababababababababababc"),
    ]
    for c in cases:
        var out = ByteBuf(64)
        var err = inflate_all(inf, hex_bytes(c[0]), 1 << 20, out)
        assert_equal(err, INFLATE_OK)
        assert_true(same(contents(out), bytes_of(c[1])), c[1])


def test_inflate_dynamic_block() raises:
    """A dynamic-Huffman block from zlib (level 9): 2,093 bytes of words."""
    var stream = hex_bytes(
        "8d556dae83300cbb4aaed66d08aa47473540423bfd6b09341f4dabfd65c6b16387c5d5c31286d1c110573f2f6ff80e9b83d185e020ecf"
        "09916f87331ba84f2cf4ffa1dd1ef1d0e0fb30b8f9783fd7ad5cd7172b0fa3118f093f77a211123f6911fc64ac373aab8fdb275e145b1"
        "25227a880943b89b35db436866ad60854eae609bb20eb1b0cded06a99aff03525267251c4f4b90f84c7e78999a1583904c599cb48847"
        "6e8e3d50828cec3452469b327bbea83a727a1d2d4da7269aa8665da454e23b1156b5d5689e15c26947aad6ed587f97db2fc26b98d3d3"
        "ccafbcb5a91bf7605541be426671c46d56b4c14a99570205ab88f939d4f7682cb9d5827a4948c7a6964f8671b4a66d9142e763a78e86"
        "ac335b465cc62136822db3ef5d5ef655f217a0937aaf25f210684f6c2c4923d09520f168106b1aef4def6bde39265dc5b26631bdd332"
        "e983d6c20ee1e8ff37a04683506f1a1db3483a2b569f187e7784d366eb0fb65ab236dac842fdb9350f9dc4ff03"
    )
    var inf = Inflater()
    var out = ByteBuf(64)
    assert_equal(inflate_all(inf, stream, 1 << 20, out), INFLATE_OK)
    assert_equal(out.readable(), 2093)
    # The CRC-32 Python's zlib gives the text.
    assert_equal(crc_buf(Crc32(), out), UInt32(0xC3C7F973))


def test_deflate_round_trips() raises:
    var inputs = List[List[UInt8]]()
    inputs.append(List[UInt8]())
    inputs.append(bytes_of("x"))
    inputs.append(bytes_of("abc"))
    var run = List[UInt8](length=100_000, fill=97)
    inputs.append(run^)
    var all = List[UInt8](capacity=256 * 40)
    for _ in range(40):
        for b in range(256):
            all.append(UInt8(b))
    inputs.append(all^)
    inputs.append(lcg_bytes(70_000, 7))  # incompressible: stored
    inputs.append(words(300_000, 3))  # several blocks
    inputs.append(json_like(50))
    var mixed = words(20_000, 9)
    mixed.extend(lcg_bytes(20_000, 11))
    mixed.extend(words(20_000, 9))  # a match far back
    inputs.append(mixed^)
    # End a literal run around the block boundary, then repeat a long
    # prefix from almost a full window back in the next block.
    for n in [16380, 16381, 16382, 16383, 16384]:
        inputs.append(lcg_bytes(n, 23))
    var far = lcg_bytes(32767, 37)
    far.extend(lcg_bytes(257, 37))
    inputs.append(far^)
    var inf = Inflater()
    for level in [1, 2, 4, 6, 9]:
        var d = Deflater(level)  # one encoder for every input: its tables are reused
        for k in range(len(inputs)):
            ref data = inputs[k]
            var packed = ByteBuf(64)
            d.compress(Int(data.unsafe_ptr()), len(data), packed)
            var out = ByteBuf(64)
            var used = 0
            var err = inf.inflate(packed.read_ptr(), packed.readable(), out, 1 << 30, used)
            assert_equal(err, INFLATE_OK, String("level ", level, " input ", k))
            assert_equal(used, packed.readable(), String("level ", level, " input ", k))
            assert_true(same(contents(out), data), String("level ", level, " input ", k))
            if k == 3:
                assert_true(packed.readable() < 1000, String("a run: ", packed.readable(), " bytes"))
            if k == 5:
                assert_true(packed.readable() <= len(data) + 32, "incompressible: stored")


def test_a_kept_tree_is_only_used_when_it_fits() raises:
    """One compressor, bodies of different kinds in turn, some long enough for several
    blocks: at the levels that keep a dynamic tree from block to block, some blocks
    reuse it, some have symbols it has no code for, and some go stored or fixed in
    between. Each body must decode to itself."""
    var bodies = List[List[UInt8]]()
    bodies.append(json_like(50))
    bodies.append(json_like(25))  # most of the last one's tree: reused
    bodies.append(json_like(40))
    bodies.append(words(4000, 3))  # another alphabet
    bodies.append(json_like(25))  # symbols the words' tree has no code for
    bodies.append(lcg_bytes(3000, 9))  # random: stored
    bodies.append(json_like(50))
    bodies.append(bytes_of("a"))  # short: fixed
    bodies.append(json_like(10))
    bodies.append(lcg_bytes(40000, 11))  # more than one block
    bodies.append(words(90000, 5))
    bodies.append(json_like(50))
    for level in [2, 3]:
        var d = Deflater(level)
        var inf = Inflater()
        for _ in range(3):
            for b in range(len(bodies)):
                var out = ByteBuf(1024)
                d.compress(Int(bodies[b].unsafe_ptr()), len(bodies[b]), out)
                var back = ByteBuf(1024)
                var coded = contents(out)
                assert_equal(inflate_all(inf, coded, 1 << 24, back), INFLATE_OK, String("level ", level, " body ", b))
                assert_true(same(contents(back), bodies[b]), String("level ", level, " body ", b))


def test_a_body_owes_nothing_to_the_ones_before() raises:
    """A body comes out the same whatever the worker's compressor coded before it. The
    tree in a block's header is made from that body's bytes alone, so it can't show
    one response's reader what another held: here, a private note's letters, which
    a tree kept from the first body used to code in the second's header."""
    var plain = json_like(40)
    var noted = json_like(40)
    for b in bytes_of("QXJ8vK2pZWmY").copy():
        noted.append(b)
    for level in range(1, 10):
        var alone = Deflater(level)
        var o1 = ByteBuf(1024)
        alone.compress(Int(plain.unsafe_ptr()), len(plain), o1)
        var after = Deflater(level)
        var o0 = ByteBuf(1024)
        after.compress(Int(noted.unsafe_ptr()), len(noted), o0)
        var o2 = ByteBuf(1024)
        after.compress(Int(plain.unsafe_ptr()), len(plain), o2)
        assert_true(same(contents(o1), contents(o2)), String("level ", level))
    _ = plain^
    _ = noted^


def test_a_kept_tree_costs_little_within_a_body() raises:
    """A body of several blocks of one kind comes out about as small with a tree kept
    from block to block as with a tree for each."""
    var body = List[UInt8]()
    for _ in range(6):
        for b in json_like(200):
            body.append(b)
    var fresh = Deflater(4)  # builds one for every block
    var kept = Deflater(2)
    # Level 4 matches harder, so compare the same matching: level 2's parameters.
    fresh.max_chain = kept.max_chain
    fresh.nice = kept.nice
    fresh.good = kept.good
    fresh.max_insert = kept.max_insert
    var o1 = ByteBuf(1024)
    fresh.compress(Int(body.unsafe_ptr()), len(body), o1)
    var o2 = ByteBuf(1024)
    kept.compress(Int(body.unsafe_ptr()), len(body), o2)
    assert_true(o2.readable() * 100 <= o1.readable() * 103, String(o2.readable(), " against ", o1.readable()))
    _ = body^


def test_huffman_counts_with_ties_and_reused_scratch() raises:
    var sc = _Scratch()
    var lengths = List[Int](length=8, fill=0)
    # A leaf and a node with the same weight compete for a place.
    # Choosing leaves first makes every code here two bits long.
    var freq: List[Int] = [1, 0, 1, 2, 0, 2, 0, 0]
    _build_lengths(freq, 8, 7, lengths, sc)
    for i in range(8):
        assert_equal(lengths[i], 2 if freq[i] > 0 else 0)
    assert_equal(sc.count[2], 4)

    # Every available code at the limit is needed, even though the
    # unconstrained tree would put several nodes below that depth.
    var skewed: List[Int] = [1, 1, 2, 3, 5, 8, 13, 21]
    _build_lengths(skewed, 8, 3, lengths, sc)
    assert_equal(sc.count[3], 8)
    for i in range(8):
        assert_equal(lengths[i], 3)

    # The root alone has no internal children. No previous count,
    # length or parent link may affect these two leaves.
    var pair: List[Int] = [0, 0, 1, 0, 0, 0, 0, 42]
    _build_lengths(pair, 8, 7, lengths, sc)
    for i in range(8):
        assert_equal(lengths[i], 1 if pair[i] > 0 else 0)
    assert_equal(sc.count[1], 2)
    for i in range(2, 8):
        assert_equal(sc.count[i], 0)


def test_length_limits_keep_codes_complete() raises:
    # Fibonacci frequencies make the deepest Huffman trees. Held to max_bits,
    # the code must still be complete (its Kraft sum exactly 1): counting
    # only the leaves pushed past the limit left it over-subscribed, a
    # stream zlib refuses ("invalid code lengths set"; found by
    # tests/fuzz/proto.mojo's deflate-roundtrip).
    var sc = _Scratch()
    for shape in [(19, 7), (30, 15), (286, 15)]:
        var nsym = shape[0]
        var max_bits = shape[1]
        var freq = List[Int](length=nsym, fill=0)
        var a = 1
        var b = 1
        for s in range(min(nsym, 40)):
            freq[s] = a
            var c = a + b
            a = b
            b = c
        var lens = List[Int](length=nsym, fill=0)
        _build_lengths(freq, nsym, max_bits, lens, sc)
        var kraft = 0
        for s in range(nsym):
            if freq[s] > 0:
                assert_true(lens[s] >= 1 and lens[s] <= max_bits, String(nsym, " symbols: length ", lens[s]))
                kraft += 1 << (max_bits - lens[s])
            else:
                assert_equal(lens[s], 0)
        assert_equal(kraft, 1 << max_bits, String(nsym, " symbols, ", max_bits, " bits"))


def _lengths_by_the_tree(freq: List[Int], nsym: Int, max_bits: Int) -> List[Int]:
    """Code lengths by the plain method: the tree made node by node, every node's depth
    read off it, and the ones past `max_bits` brought back as zlib's gen_bitlen does."""
    var keys = List[Int]()
    for s in range(nsym):
        if freq[s] > 0:
            keys.append((freq[s] << 9) | s)
    sort(keys)
    var m = len(keys)
    var weight = List[Int]()
    for k in keys:
        weight.append(k >> 9)
    var parent = List[Int](length=2 * m, fill=0)
    var leaf = 0
    var node = m
    for _ in range(m - 1):
        var made = len(weight)
        var sum = 0
        for _ in range(2):
            var take_leaf = leaf < m and (node >= made or weight[leaf] <= weight[node])
            var k = leaf if take_leaf else node
            if take_leaf:
                leaf += 1
            else:
                node += 1
            sum += weight[k]
            parent[k] = made
        weight.append(sum)
    var root = 2 * m - 2
    var depth = List[Int](length=2 * m, fill=0)
    var overflow = 0
    for k in range(root - 1, -1, -1):
        depth[k] = depth[parent[k]] + 1
        overflow += Int(depth[k] > max_bits)
    var count = List[Int](length=max_bits + 1, fill=0)
    for k in range(m):
        count[min(depth[k], max_bits)] += 1
    while overflow > 0:
        var bits = max_bits - 1
        while count[bits] == 0:
            bits -= 1
        count[bits] -= 1
        count[bits + 1] += 2
        count[max_bits] -= 1
        overflow -= 2
    var lens = List[Int](length=nsym, fill=0)
    var i = 0
    for bits in range(max_bits, 0, -1):
        for _ in range(count[bits]):
            lens[keys[i] & 511] = bits
            i += 1
    return lens^


def test_code_lengths_are_the_plain_methods() raises:
    # Random counts of every shape: few symbols and all of them, even and steep enough
    # to run far past both limits (15 bits, and 7 for the code of the lengths).
    var sc = _Scratch()
    var x: UInt64 = 1951
    var limited = 0
    for round in range(6000):
        x = x * 6364136223846793005 + 1442695040888963407
        var nsym = [286, 30, 19][round % 3]
        var max_bits = [15, 15, 7][round % 3]
        var used = 2 + Int((x >> 33) % UInt64(nsym - 1))
        var steep = Int((x >> 20) % 21)
        var freq = List[Int](length=nsym, fill=0)
        for k in range(used):
            x = x * 6364136223846793005 + 1442695040888963407
            # (Weights stay under the 2^30 symbols a block could ever have.)
            freq[(k * 7 + round) % nsym] = 1 + (Int((x >> 33) % 1000) << (k % (steep + 1))) // (1 + Int((x >> 50) % 900))
        var some = 0
        for f in freq:
            some += Int(f > 0)
        if some < 2:
            continue
        var got = List[Int](length=nsym, fill=0)
        _build_lengths(freq, nsym, max_bits, got, sc)
        var want = _lengths_by_the_tree(freq, nsym, max_bits)
        var room = 0
        for s in range(nsym):
            assert_equal(got[s], want[s], String("round ", round, ", symbol ", s))
            if got[s] > 0:
                room += 1 << (max_bits - got[s])
                limited += Int(got[s] == max_bits)
        assert_equal(room, 1 << max_bits, "not a complete code")
    assert_true(limited > 1000, "the limits were hardly reached")


def test_runs_round_trip_at_every_level() raises:
    # Long runs of single bytes, whose code-length frequencies are skewed,
    # through every level.
    var data = List[UInt8]()
    var x = 12345
    while len(data) < 40_000:
        x = (x * 1103515245 + 12345) & 0x7FFFFFFF
        var b = UInt8((x >> 8) & 0xFF)
        for _ in range(1 + (x >> 16) % 300):
            data.append(b)
    var inf = Inflater()
    for level in range(10):
        var d = Deflater(level)
        var packed = ByteBuf(64)
        d.compress(Int(data.unsafe_ptr()), len(data), packed)
        var out = ByteBuf(64)
        var used = 0
        assert_equal(inf.inflate(packed.read_ptr(), packed.readable(), out, 1 << 30, used), INFLATE_OK, String("level ", level))
        assert_equal(used, packed.readable(), String("level ", level))  # and keeps `packed` alive through inflate
        assert_true(same(contents(out), data), String("level ", level))


def test_repeats_at_every_distance_round_trip() raises:
    # A pattern of every period from 1 to 300 bytes, repeated for longer
    # than a match: matches whose source overlaps what they write, at every
    # distance, copied in runs that double; and a limit that stops one in
    # its middle.
    var data = List[UInt8]()
    var x = 777
    for period in range(1, 301):
        var start = len(data)
        for _ in range(period):
            x = (x * 1103515245 + 12345) & 0x7FFFFFFF
            data.append(UInt8((x >> 8) & 0xFF))
        for k in range(period * 2 + 600):
            data.append(data[start + k % period])
    var inf = Inflater()
    for level in [1, 6, 9]:
        var d = Deflater(level)
        var packed = ByteBuf(64)
        d.compress(Int(data.unsafe_ptr()), len(data), packed)
        var out = ByteBuf(64)
        var used = 0
        assert_equal(inf.inflate(packed.read_ptr(), packed.readable(), out, 1 << 30, used), INFLATE_OK, String("level ", level))
        assert_true(same(contents(out), data), String("level ", level))
        var cut = ByteBuf(64)
        assert_equal(inf.inflate(packed.read_ptr(), packed.readable(), cut, 1000, used), INFLATE_TOO_LARGE, String("level ", level))
        assert_true(cut.readable() <= 1000)
        assert_true(packed.readable() > 0)  # (and keeps `packed` alive through the inflate above)


def test_compression_ratio() raises:
    """Text compresses well at every level, and better with more effort."""
    var data = words(200_000, 5)
    var sizes = List[Int]()
    for level in [1, 6, 9]:
        var d = Deflater(level)
        var packed = ByteBuf(64)
        d.compress(Int(data.unsafe_ptr()), len(data), packed)
        sizes.append(packed.readable())
    assert_true(sizes[0] < len(data) // 2, String(sizes[0]))
    assert_true(sizes[1] <= sizes[0], String(sizes[1], " > ", sizes[0]))
    assert_true(sizes[2] <= sizes[1], String(sizes[2], " > ", sizes[1]))


def test_gzip_round_trip_and_refusals() raises:
    var g = Gzip(6)
    var data = json_like(25)
    var packed = ByteBuf(64)
    g.compress(Int(data.unsafe_ptr()), len(data), packed)
    var raw = contents(packed)
    assert_equal(Int(raw[0]), 0x1F)
    assert_equal(Int(raw[1]), 0x8B)
    assert_equal(Int(raw[2]), 8)
    var out = ByteBuf(64)
    assert_equal(gunzip(g, raw, out, 1 << 20), INFLATE_OK)
    assert_true(same(contents(out), data))
    # A flipped CRC byte.
    var bad = raw.copy()
    bad[len(bad) - 6] ^= 1
    var out2 = ByteBuf(64)
    assert_equal(gunzip(g, bad, out2, 1 << 20), INFLATE_MALFORMED)
    # Cut short, and with a byte after the member.
    var out3 = ByteBuf(64)
    assert_equal(gunzip(g, raw, out3, 1 << 20, cut=3), INFLATE_TRUNCATED)
    var longer = raw.copy()
    longer.append(0)
    var out4 = ByteBuf(64)
    assert_equal(gunzip(g, longer, out4, 1 << 20), INFLATE_MALFORMED)
    # The output limit.
    var out5 = ByteBuf(64)
    assert_equal(gunzip(g, raw, out5, 100), INFLATE_TOO_LARGE)


def gzip_piece(mut g: Gzip, data: List[UInt8], crc: UInt32, mut out: ByteBuf) -> UInt32:
    return g.piece(Int(data.unsafe_ptr()), len(data), crc, out)


def test_gzip_stream_of_pieces() raises:
    """A stream coded a piece at a time (each flushed, none matching into
    another), then ended: one member that decodes to them all."""
    var g = Gzip(1)
    var pieces = List[List[UInt8]]()
    pieces.append(json_like(10))
    pieces.append(bytes_of("x"))
    pieces.append(words(70_000, 4))  # several blocks in one piece
    pieces.append(lcg_bytes(3000, 2))  # stored
    pieces.append(json_like(3))
    var out = ByteBuf(64)
    Gzip.start_stream(out)
    var crc = UInt32(0)
    var whole = List[UInt8]()
    for k in range(len(pieces)):
        crc = gzip_piece(g, pieces[k], crc, out)
        whole.extend(pieces[k].copy())
        # Each piece ends with a sync flush: 00 00 FF FF.
        var tail = contents(out)
        var t = len(tail)
        assert_true(tail[t - 4] == 0 and tail[t - 3] == 0 and tail[t - 2] == 0xFF and tail[t - 1] == 0xFF, String(k))
    Gzip.end_stream(crc, len(whole), out)
    var raw = contents(out)
    var back = ByteBuf(64)
    assert_equal(gunzip(g, raw, back, 1 << 24), INFLATE_OK)
    assert_true(same(contents(back), whole))


def gunzip_alone(mut g: Gunzip, data: List[UInt8], mut out: ByteBuf, limit: Int, cut: Int = 0) -> Int:
    return g.decompress(Int(data.unsafe_ptr()), len(data) - cut, out, limit)


def test_the_decoder_alone_decodes_and_refuses_as_gzip_does() raises:
    """`Gunzip` (no encoder) over what `Gzip` coded: one decoder for several
    members, a member with a name and a comment, and each refusal."""
    var g = Gzip(6)
    var d = Gunzip()
    var inputs = List[List[UInt8]]()
    inputs.append(json_like(25))
    inputs.append(bytes_of(""))
    inputs.append(words(70_000, 4))  # several blocks
    inputs.append(lcg_bytes(3000, 2))  # stored
    inputs.append(bytes_of("x"))
    var raw = List[UInt8]()
    for k in range(len(inputs)):
        var packed = ByteBuf(64)
        g.compress(Int(inputs[k].unsafe_ptr()), len(inputs[k]), packed)
        raw = contents(packed)
        var out = ByteBuf(64)
        assert_equal(gunzip_alone(d, raw, out, 1 << 20), INFLATE_OK, String(k))
        assert_true(same(contents(out), inputs[k]), String(k))
        var by_gzip = ByteBuf(64)
        assert_equal(gunzip(g, raw, by_gzip, 1 << 20), INFLATE_OK, String(k))
        assert_true(same(contents(by_gzip), inputs[k]), String(k))
    # "hello\n" as zlib codes it, in a member with a name ("a") and a
    # comment ("b"): FNAME and FCOMMENT.
    var named = hex_bytes("1f8b081800000000000361006200cb48cdc9c9e7020020303a3606000000")
    var out0 = ByteBuf(64)
    assert_equal(gunzip_alone(d, named, out0, 1 << 20), INFLATE_OK)
    assert_true(same(contents(out0), bytes_of("hello\n")))
    # `raw` is "x". A flipped CRC byte.
    var bad = raw.copy()
    bad[len(bad) - 6] ^= 1
    var out2 = ByteBuf(64)
    assert_equal(gunzip_alone(d, bad, out2, 1 << 20), INFLATE_MALFORMED)
    # Cut short, and with a byte after the member.
    var out3 = ByteBuf(64)
    assert_equal(gunzip_alone(d, raw, out3, 1 << 20, cut=3), INFLATE_TRUNCATED)
    var longer = raw.copy()
    longer.append(0)
    var out4 = ByteBuf(64)
    assert_equal(gunzip_alone(d, longer, out4, 1 << 20), INFLATE_MALFORMED)
    # Not gzip; and the output limit.
    var other = raw.copy()
    other[1] = 0x8C
    var out5 = ByteBuf(64)
    assert_equal(gunzip_alone(d, other, out5, 1 << 20), INFLATE_MALFORMED)
    var packed = ByteBuf(64)
    g.compress(Int(inputs[0].unsafe_ptr()), len(inputs[0]), packed)
    var out6 = ByteBuf(64)
    assert_equal(gunzip_alone(d, contents(packed), out6, 100), INFLATE_TOO_LARGE)
    # And it decodes the next one all the same.
    var out7 = ByteBuf(64)
    assert_equal(gunzip_alone(d, contents(packed), out7, 1 << 20), INFLATE_OK)
    assert_true(same(contents(out7), inputs[0]))


def test_inflate_refuses_malformed() raises:
    var inf = Inflater()
    # Block type 3.
    var out = ByteBuf(16)
    assert_equal(inflate_all(inf, hex_bytes("07"), 1 << 20, out), INFLATE_MALFORMED)
    # A stored block whose NLEN isn't LEN's complement.
    var out2 = ByteBuf(16)
    assert_equal(inflate_all(inf, hex_bytes("0105000500"), 1 << 20, out2), INFLATE_MALFORMED)
    # A distance before the start: a fixed block whose first symbol is a
    # match (zlib: "invalid distance too far back").
    var out3 = ByteBuf(16)
    assert_equal(inflate_all(inf, hex_bytes("030200"), 1 << 20, out3), INFLATE_MALFORMED)
    # An empty fixed block is fine.
    var out5 = ByteBuf(16)
    assert_equal(inflate_all(inf, hex_bytes("0300"), 1 << 20, out5), INFLATE_OK)
    assert_equal(out5.readable(), 0)
    # Truncated.
    var out4 = ByteBuf(16)
    assert_equal(inflate_all(inf, hex_bytes("cb48cdc9"), 1 << 20, out4), INFLATE_TRUNCATED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
