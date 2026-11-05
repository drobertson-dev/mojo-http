# The codec pieces of WebSocket compression (permessage-deflate, RFC 7692):
# `Inflater.inflate_message` on the RFC's own examples (7.2.3) and on
# streams from Python's zlib that reach into a dictionary (the window
# kept between messages); its refusals and its output limit (a small
# payload that decodes to a megabyte); and `Deflater.compress` as the
# server uses it: a sync flush to strip, matches held to a smaller window.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.compress import INFLATE_MALFORMED, INFLATE_OK, INFLATE_TOO_LARGE, INFLATE_TRUNCATED, Deflater, Inflater
from mojo_http.http.buffer import ByteBuf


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


def bytes_of(text: StringSpan) -> List[UInt8]:
    var out = List[UInt8](capacity=text.byte_length())
    for b in text.as_bytes():
        out.append(b)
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


def text_of(b: ByteBuf) -> String:
    return String(unsafe_from_utf8=Span(contents(b)))


# Lists reach the coders through these, by reference, so each lives until
# the call returns (runtime finding R3).


def decode(mut inf: Inflater, payload: List[UInt8], mut out: ByteBuf, limit: Int = 1 << 20) -> Int:
    """A payload as a receiver decodes it: 00 00 FF FF appended."""
    var p = payload.copy()
    for b in [0x00, 0x00, 0xFF, 0xFF]:
        p.append(UInt8(b))
    var r = inf.inflate_message(Int(p.unsafe_ptr()), len(p), out, limit, 0, 0)
    _ = p^  # read through its address: kept to here (R3)
    return r


def decode_with(mut inf: Inflater, payload: List[UInt8], dict: List[UInt8], mut out: ByteBuf) -> Int:
    var p = payload.copy()
    for b in [0x00, 0x00, 0xFF, 0xFF]:
        p.append(UInt8(b))
    var r = inf.inflate_message(Int(p.unsafe_ptr()), len(p), out, 1 << 20, Int(dict.unsafe_ptr()), len(dict))
    _ = p^
    return r


def payload_of(mut d: Deflater, data: List[UInt8], window_bits: Int = 15) raises -> List[UInt8]:
    """`data` coded as the server codes a message: a sync flush, whose
    00 00 FF FF is checked and dropped."""
    var out = ByteBuf(64)
    d.compress(Int(data.unsafe_ptr()), len(data), out, final=False, window_bits=window_bits)
    var raw = contents(out)
    var n = len(raw)
    assert_true(n >= 4 and raw[n - 4] == 0 and raw[n - 3] == 0 and raw[n - 2] == 0xFF and raw[n - 1] == 0xFF)
    _ = raw.pop()
    _ = raw.pop()
    _ = raw.pop()
    _ = raw.pop()
    return raw^


def lcg_bytes(n: Int, seed: Int) -> List[UInt8]:
    var out = List[UInt8](capacity=n)
    var x = seed
    for _ in range(n):
        x = (x * 1103515245 + 12345) & 0x7FFFFFFF
        out.append(UInt8((x >> 16) & 0xFF))
    return out^


# ------------------------------------------------------------------ tests


def test_rfc7692_examples() raises:
    """7.2.3's payloads, each "Hello"."""
    var inf = Inflater()
    var cases = [
        ("f248cdc9c90700", "7.2.3.1: one compressed block"),
        ("000500faff48656c6c6f00", "7.2.3.3: a stored block"),
        ("f348cdc9c9070000", "7.2.3.4: BFINAL set, then an empty block's header"),
        ("f348cdc9c90700", "BFINAL set, nothing after: the stream ends there, as zlib's does"),
        ("f24805000000ffffcac9c90700", "7.2.3.5: two blocks, a sync flush between"),
    ]
    for c in cases:
        var out = ByteBuf(16)
        assert_equal(decode(inf, hex_bytes(c[0]), out), INFLATE_OK, c[1])
        assert_equal(text_of(out), "Hello", c[1])
    # 7.2.3.6: an empty block, an empty message.
    var empty = ByteBuf(16)
    assert_equal(decode(inf, hex_bytes("00"), empty), INFLATE_OK)
    assert_equal(empty.readable(), 0)


def test_window_kept_between_messages() raises:
    """7.2.3.2: the second "Hello", coded against the first, needs it as the
    dictionary; and streams from zlib's compressobj with a zdict."""
    var inf = Inflater()
    var second = hex_bytes("f200110000")
    var out = ByteBuf(16)
    assert_equal(decode_with(inf, second, bytes_of("Hello"), out), INFLATE_OK)
    assert_equal(text_of(out), "Hello")
    # It is "H", then 4 bytes from 5 back: without the dictionary, or with
    # one byte too few of it, the match reaches before the start (zlib
    # agrees: "invalid distance too far back").
    var none = ByteBuf(16)
    assert_equal(decode(inf, second, none), INFLATE_MALFORMED)
    var enough = ByteBuf(16)
    assert_equal(decode_with(inf, second, bytes_of("ello"), enough), INFLATE_OK)
    assert_equal(text_of(enough), "Hello")
    var short = ByteBuf(16)
    assert_equal(decode_with(inf, second, bytes_of("llo"), short), INFLATE_MALFORMED)
    # Only the dictionary's end is in reach: what's before it doesn't matter.
    var longer = ByteBuf(16)
    assert_equal(decode_with(inf, second, bytes_of("xxxxxxxxHello"), longer), INFLATE_OK)
    assert_equal(text_of(longer), "Hello")
    # A copy that starts in the dictionary and runs on into the message
    # (distance 2, length 8 after the literal "ab": zdict b"ab").
    var run = ByteBuf(16)
    assert_equal(decode_with(inf, hex_bytes("4a84430000"), bytes_of("ab"), run), INFLATE_OK)
    assert_equal(text_of(run), "ababababab")
    # "HelloHello" against "Hello world": a match into the dictionary, then
    # one inside the message.
    var two = ByteBuf(16)
    assert_equal(decode_with(inf, hex_bytes("f20031c10400"), bytes_of("Hello world"), two), INFLATE_OK)
    assert_equal(text_of(two), "HelloHello")


def test_refusals() raises:
    var inf = Inflater()
    # Block type 3.
    var a = ByteBuf(16)
    assert_equal(decode(inf, hex_bytes("07"), a), INFLATE_MALFORMED)
    # Cut inside a block: what's left after the tail is appended doesn't end
    # at a block's end.
    var b = ByteBuf(16)
    assert_equal(decode(inf, hex_bytes("f248cdc9"), b), INFLATE_TRUNCATED)
    # A stored block longer than what's there.
    var c = ByteBuf(16)
    assert_equal(decode(inf, hex_bytes("000a00f5ff4865"), c), INFLATE_TRUNCATED)


def test_output_limit_stops_a_bomb() raises:
    """A megabyte of zeros codes to about a kilobyte; decoding it with a
    64 KiB limit stops there, having written no more than the limit."""
    var zeros = List[UInt8](length=1 << 20, fill=0)
    var d = Deflater(6)
    var bomb = payload_of(d, zeros)
    assert_true(len(bomb) < 4096, String(len(bomb)))
    var inf = Inflater()
    var out = ByteBuf(64)
    assert_equal(decode(inf, bomb, out, limit=64 * 1024), INFLATE_TOO_LARGE)
    assert_true(out.readable() <= 64 * 1024, String(out.readable()))
    # With room for it, the whole megabyte.
    var all = ByteBuf(64)
    assert_equal(decode(inf, bomb, all, limit=1 << 20), INFLATE_OK)
    assert_equal(all.readable(), 1 << 20)


def test_server_payloads_round_trip() raises:
    """What the server sends, as a client decodes it, at each level and
    window: text, a run, incompressible bytes, the empty message."""
    var inputs = List[List[UInt8]]()
    inputs.append(List[UInt8]())
    inputs.append(bytes_of("Hello"))
    var text = String()
    for i in range(400):
        text += String("{\"id\":", i, ",\"name\":\"item ", i % 17, "\",\"ok\":true},")
    inputs.append(bytes_of(text))
    inputs.append(List[UInt8](length=70_000, fill=97))
    inputs.append(lcg_bytes(5000, 3))
    var inf = Inflater()
    for level in [1, 6, 9]:
        var d = Deflater(level)
        for bits in [8, 9, 12, 15]:
            for k in range(len(inputs)):
                var p = payload_of(d, inputs[k], bits)
                var out = ByteBuf(64)
                assert_equal(decode(inf, p, out), INFLATE_OK, String("level ", level, " bits ", bits, " input ", k))
                assert_true(same(contents(out), inputs[k]), String("level ", level, " bits ", bits, " input ", k))


def test_window_bits_limit_matches() raises:
    """2 KiB of noise, twice: within a 32 KiB window the repeat is a few
    matches, so it codes to about half; with server_max_window_bits=8 (a
    256-byte window) it can't be reached, and nothing is saved."""
    var noise = lcg_bytes(2048, 5)
    var twice = noise.copy()
    twice.extend(noise.copy())
    var d = Deflater(6)
    var wide = payload_of(d, twice, 15)
    var narrow = payload_of(d, twice, 8)
    assert_true(len(wide) < 2300, String(len(wide)))
    assert_true(len(narrow) > 4000, String(len(narrow)))
    # A window of 2^12 reaches back 2048 bytes; one of 2^11 doesn't quite
    # (matches stay closer than the window's size).
    assert_true(len(payload_of(d, twice, 12)) < 2300)
    assert_true(len(payload_of(d, twice, 11)) > 4000)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
