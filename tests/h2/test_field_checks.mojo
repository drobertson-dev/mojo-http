"""The request field checks HTTP/2 and HTTP/3 share (`_valid_field`, `_eq`)
against the plain byte-by-byte rules they stand for, over random fields:
every length around a word, every byte that matters at every place."""
from std.testing import assert_equal, TestSuite

from mojo_http.h2.server import _connection_specific, _eq, _valid_field


struct Rng:
    var s: UInt64

    def __init__(out self, seed: UInt64):
        self.s = seed

    def next(mut self) -> Int:
        self.s ^= self.s << 13
        self.s ^= self.s >> 7
        self.s ^= self.s << 17
        return Int(self.s & 0x7FFFFFFF)


def _bad_name_byte(c: Int) -> Bool:
    return c <= 0x20 or (c >= 0x41 and c <= 0x5A) or c >= 0x7F or c == 0x3A


def reference_valid(name: List[UInt8], value: List[UInt8]) -> Bool:
    """RFC 9113 8.2.1, one byte at a time."""
    if len(name) == 0:
        return False
    for c in name:
        if _bad_name_byte(Int(c)):
            return False
    for c in value:
        var b = Int(c)
        if (b < 32 and b != 9) or b == 127:
            return False
    if len(value) > 0:
        var first = Int(value[0])
        var last = Int(value[len(value) - 1])
        if first == 32 or first == 9 or last == 32 or last == 9:
            return False
    return True


def pick(mut rng: Rng) -> UInt8:
    """Mostly ordinary value bytes, now and then one that matters."""
    var r = rng.next() % 40
    if r == 0:
        return 9  # tab
    if r == 1:
        return 127
    if r == 2:
        return UInt8(rng.next() % 32)  # a control byte (CR, LF, NUL among them)
    if r == 3:
        return UInt8(128 + rng.next() % 128)  # obs-text
    if r == 4:
        return 32
    return UInt8(33 + rng.next() % 94)


def test_values_agree_with_the_byte_rule() raises:
    var rng = Rng(0x9E3779B97F4A7C15)
    var name = List[UInt8]()
    for c in "user-agent".as_bytes():
        name.append(c)
    for _ in range(200000):
        var n = rng.next() % 41
        var value = List[UInt8]()
        for _ in range(n):
            value.append(pick(rng))
        # The name first, then the value, in one buffer, as in an input buffer.
        var buf = List[UInt8]()
        for c in name:
            buf.append(c)
        for c in value:
            buf.append(c)
        var base = Int(buf.unsafe_ptr())
        var got = _valid_field(base, 0, len(name), len(name), len(value))
        assert_equal(got, reference_valid(name, value), String("value of ", n, " bytes"))
        _ = buf^


def test_each_name_byte_at_each_position() raises:
    for n in range(1, 42):
        var data = List[UInt8](length=n + 1, fill=97)
        var base = Int(data.unsafe_ptr())
        for i in range(n):
            for c in range(256):
                data[1 + i] = UInt8(c)
                assert_equal(_valid_field(base, 1, n, 1 + n, 0), not _bad_name_byte(c))
            data[1 + i] = 97
        _ = data^


def test_connection_fields_on_input_and_output() raises:
    var names: List[String] = ["connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade", "te", "upgrades"]
    for i in range(len(names)):
        var data = List[UInt8]()
        for c in names[i].as_bytes():
            data.append(c)
        var p = Int(data.unsafe_ptr())
        assert_equal(_connection_specific[_eq](p, len(data)), i < 5)
        assert_equal(_connection_specific(p, len(data)), i < 5)
        data[0] -= 32
        assert_equal(_valid_field(p, 0, len(data), len(data), 0), False)
        assert_equal(_connection_specific(p, len(data)), i < 5)
        _ = data^


def test_names_compare_as_bytes_do() raises:
    var rng = Rng(12345)
    var literals = List[String]()
    for lit in [":method", ":path", ":scheme", ":authority", ":protocol", "te", "content-length", "host", "cookie", "a", "abcdefgh", "abcdefghi"]:
        literals.append(lit)
    for lit in literals:
        var bytes = lit.as_bytes()
        var n = len(bytes)
        for trial in range(2000):
            # The literal, or it with one byte changed somewhere, or another length.
            var buf = List[UInt8]()
            for c in bytes:
                buf.append(c)
            var same = True
            var kind = trial % 3
            if kind == 1 and n > 0:
                var at = rng.next() % n
                var was = buf[at]
                buf[at] = UInt8((Int(was) + 1 + rng.next() % 255) & 255)
                same = False
            elif kind == 2:
                buf.append(UInt8(97 + rng.next() % 26))
                same = False
            var got = _eq(Int(buf.unsafe_ptr()), len(buf), lit)
            assert_equal(got, same, String(lit, " trial ", trial))
            _ = buf^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
