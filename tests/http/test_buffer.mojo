"""`ByteBuf` with no storage, and the pool connections borrow from."""

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.http.buffer import BufPool, ByteBuf, bytes_equal, copy_bytes


def test_no_storage_reads_as_empty() raises:
    var b = ByteBuf(0)
    assert_equal(b.cap, 0)
    assert_equal(b.readable(), 0)
    assert_equal(b.writable(), 0)
    b.clear()
    b.compact()
    b.consume(0)
    assert_equal(b.readable(), 0)


def test_no_storage_grows_when_written() raises:
    var b = ByteBuf(0)
    b.append_str("hello")
    assert_equal(b.to_string(), "hello")
    assert_true(b.cap >= 5)
    var c = ByteBuf(0)
    c.reserve(100000)
    assert_true(c.writable() >= 100000)
    var d = ByteBuf(0)
    d.append_byte(0x41)
    d.append_int(-12)
    assert_equal(d.to_string(), "A-12")


def test_copies_of_every_length_are_exact() raises:
    # Both of `copy_bytes`'s ways, and the lengths either side of where they change:
    # the bytes asked for, and neither neighbour.
    var src = List[UInt8](length=300, fill=UInt8(0))
    for i in range(300):
        src[i] = UInt8((i * 7 + 3) & 0xFF)
    for n in range(0, 200):
        for off in range(0, 3):
            var dst = List[UInt8](length=300, fill=UInt8(0xEE))
            copy_bytes(Int(dst.unsafe_ptr()) + 8, Int(src.unsafe_ptr()) + off, n)
            assert_equal(dst[7], UInt8(0xEE), String("before, n=", n))
            assert_equal(dst[8 + n], UInt8(0xEE), String("after, n=", n))
            for i in range(n):
                assert_equal(dst[8 + i], src[off + i], String("byte ", i, " of ", n))
    _ = src^  # alive until here: the copies were given its address


def test_equality_uses_exactly_the_requested_bytes() raises:
    assert_true(bytes_equal(0, 0, 0))
    for n in range(1, 34):
        var a = List[UInt8](length=n + 1, fill=65)
        var b = List[UInt8](length=n + 2, fill=65)
        var x = Int(a.unsafe_ptr()) + 1
        var y = Int(b.unsafe_ptr()) + 2
        b[1] = 66
        assert_true(bytes_equal(x, y, n))
        for i in range(n):
            b[i + 2] = 97
            assert_equal(bytes_equal(x, y, n), False, String(i, " of ", n))
            b[i + 2] = 65
        _ = a^
        _ = b^


def test_integers_come_out_as_their_digits() raises:
    # Around every change in the number of digits, both of `append_int`'s paths.
    var edges: List[Int] = [0, 1, 9, 10, 11, 99, 100, 101, 109, 110, 999, 1000, 1001, 1099, 9999, 10000, 10001, 65535, 99999, 100000, 4294967296, Int.max]
    var b = ByteBuf(0)
    var want = String()
    for v in edges:
        b.append_int(v)
        b.append_byte(0x20)
        want += String(v, " ")
        b.append_int(-v)
        b.append_byte(0x20)
        want += String(-v, " ")
    b.append_int(Int.min)
    want += String(Int.min)
    assert_equal(b.to_string(), want)
    for v in range(12000):
        var one = ByteBuf(0)
        one.append_int(v)
        assert_equal(one.to_string(), String(v))


def test_small_decimal_with_exact_room() raises:
    # Force a four-byte store to end at the allocation boundary.
    for n in [0, 9, 10, 99, 100, 999, 1000, 1001, 9900, 9999]:
        var b = ByteBuf(5)
        b.append_byte(0x5B)
        b.append_int(n)
        assert_equal(b.cap, 5)
        assert_equal(b.to_string(), String("[", n))
        b.append_byte(0x5D)
        assert_equal(b.to_string(), String("[", n, "]"))
    # Each table entry used as the first part of a five-digit value.
    for hi in range(100, 1000):
        var b = ByteBuf(0)
        for lo in [0, 8, 19, 99]:
            b.append_int(hi * 100 + lo)
        assert_equal(b.to_string(), String(hi, "00", hi, "08", hi, "19", hi, "99"))


def test_wide_integers_and_zero_padded_groups() raises:
    var b = ByteBuf(0)
    var power = 1
    for _ in range(18):
        power *= 10
        for delta in [-1, 0, 1]:
            var x = power + delta
            b.clear()
            b.append_int(x)
            b.append_byte(0x20)
            b.append_int(-x)
            assert_equal(b.to_string(), String(x, " ", -x))
    var seed = UInt64(123)
    for _ in range(2048):
        seed = seed * UInt64(6364136223846793005) + 1
        b.clear()
        b.append_int(Int(seed))
        assert_equal(b.to_string(), String(Int(seed)))


def test_appends_its_own_bytes_when_they_move_to_the_front() raises:
    # No room at the end but room at the front: making room moves the unread
    # bytes there, and a source among them with them.
    var b = ByteBuf(64)
    b.append_str("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKL")
    b.consume(16)
    assert_equal(b.writable(), 16)
    b.append(b.read_ptr() + 4, 24)
    assert_equal(b.cap, 64)
    assert_equal(b.to_string(), "ghijklmnopqrstuvwxyzABCDEFGHIJKLklmnopqrstuvwxyzABCDEFGH")


def test_appends_its_own_bytes_when_it_grows() raises:
    # No room anywhere: new storage, and the old is freed. (A copy from the
    # old storage is a report under AddressSanitizer; without it, usually the
    # right bytes all the same, which is why the case above exists.)
    var b = ByteBuf(64)
    b.append_str("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKL")
    b.append(b.ptr() + 10, 26)
    assert_true(b.cap > 64)
    assert_equal(b.to_string(), "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLabcdefghijklmnopqrstuvwxyz")
    # Doubling itself, through every growth from two bytes to 8 KiB.
    var c = ByteBuf(0)
    c.append_str("ab")
    for _ in range(12):
        c.append(c.read_ptr(), c.readable())
    assert_equal(c.readable(), 8192)
    var all = c.to_string()
    var bytes = all.as_bytes()
    for i in range(8192):
        assert_equal(bytes[i], UInt8(97 + (i & 1)), String("byte ", i))
    # After some was read, too: the unread bytes move to the front of the new storage.
    var d = ByteBuf(64)
    d.append_str("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ!?")
    d.consume(10)
    d.append(d.read_ptr() + 26, 28)
    assert_equal(d.to_string(), "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ!?ABCDEFGHIJKLMNOPQRSTUVWXYZ!?")


def test_a_field_made_of_its_own_bytes() raises:
    var b = ByteBuf(64)
    b.append_str("x-name" + "the value of it, which is this long" + "-fifteen-bytes!")
    assert_equal(b.readable(), 56)
    var before = b.to_string()
    b.append_field(b.ptr(), 6, b.ptr() + 6, 35)
    assert_equal(b.to_string(), before + "x-name: the value of it, which is this long\r\n")
    # And with room: the same line.
    var c = ByteBuf(256)
    c.append_str("x-name" + "the value of it, which is this long")
    c.append_field(c.ptr(), 6, c.ptr() + 6, 35)
    assert_equal(c.to_string(), "x-namethe value of it, which is this longx-name: the value of it, which is this long\r\n")
    # Moved to the front, not to new storage.
    var d = ByteBuf(128)
    d.append_str("................................................x-name" + "the value of it, which is this long")
    d.consume(48)
    assert_true(d.writable() < 45)
    d.append_field(d.read_ptr(), 6, d.read_ptr() + 6, 35)
    assert_equal(d.cap, 128)
    assert_equal(d.to_string(), "x-namethe value of it, which is this longx-name: the value of it, which is this long\r\n")


def test_pool_grows_into_a_returned_buffer() raises:
    var pool = BufPool()
    var large = ByteBuf(2048)
    var target = large.ptr()
    large.append_str("old contents")
    pool.give(large)
    var b = ByteBuf(0)
    pool.reserve(b, 350)
    var first = b.ptr()
    assert_equal(b.cap, 512)
    b.append_str("abcde")
    b.consume(2)
    pool.reserve(b, 1400)
    assert_equal(b.ptr(), target)
    assert_equal(b.to_string(), "cde")
    assert_true(b.writable() >= 1400)
    var again = ByteBuf(0)
    pool.take(again, 512)
    assert_equal(again.ptr(), first)
    assert_equal(again.readable(), 0)


def test_pool_reserve_compacts_before_growing() raises:
    var pool = BufPool()
    var b = ByteBuf(512)
    var start = b.ptr()
    b.append_str("abcdefghij")
    b.consume(8)
    pool.reserve(b, 510)
    assert_equal(b.to_string(), "ij")
    assert_equal(b.ptr(), start)
    assert_equal(b.writable(), 510)
    pool.reserve(b, 510)
    assert_equal(b.to_string(), "ij")
    b.consume(2)
    pool.reserve(b, 1024)
    assert_equal(b.readable(), 0)
    assert_true(b.writable() >= 1024)
    b.append_str("above the pool limit")
    pool.reserve(b, 512 * 1024)
    assert_equal(b.to_string(), "above the pool limit")
    assert_true(b.writable() >= 512 * 1024)


def test_take_gives_storage_only_if_none() raises:
    var pool = BufPool()
    var b = ByteBuf(0)
    pool.take(b, 4096)
    assert_equal(b.cap, 4096)
    b.append_str("kept")
    pool.take(b, 8192)  # has storage: left alone
    assert_equal(b.to_string(), "kept")


def test_take_rounds_up_to_a_size() raises:
    var pool = BufPool()
    for pair in [(1, 256), (256, 256), (257, 512), (4096, 4096), (4097, 8192), (16393, 32768), (256 * 1024, 256 * 1024)]:
        var b = ByteBuf(0)
        pool.take(b, pair[0])
        assert_equal(b.cap, pair[1])


def test_take_past_the_largest_size_is_exact() raises:
    var pool = BufPool()
    var b = ByteBuf(0)
    pool.take(b, 1024 * 1024)
    assert_equal(b.cap, 1024 * 1024)
    pool.give(b)  # and it isn't kept
    assert_equal(b.cap, 0)
    var c = ByteBuf(0)
    pool.take(c, 1024 * 1024)
    assert_equal(c.cap, 1024 * 1024)


def test_give_then_take_reuses_the_last_given_empty() raises:
    var pool = BufPool()
    var a = ByteBuf(4096)
    a.append_str("a's bytes")
    var first = a.ptr()
    pool.give(a)
    assert_equal(a.cap, 0)
    var b = ByteBuf(4096)
    var second = b.ptr()
    pool.give(b)
    var c = ByteBuf(0)
    pool.take(c, 4096)
    assert_equal(c.ptr(), second)  # last in, first out
    var d = ByteBuf(0)
    pool.take(d, 4096)
    assert_equal(d.ptr(), first)
    assert_equal(d.readable(), 0)  # a's bytes were dropped


def test_give_without_storage_keeps_nothing() raises:
    var pool = BufPool()
    var b = ByteBuf(0)
    pool.give(b)
    for k in range(len(pool.free)):
        assert_equal(len(pool.free[k]), 0)


def test_sizes_stay_apart() raises:
    var pool = BufPool()
    var big = ByteBuf(64 * 1024)
    pool.give(big)
    var a = ByteBuf(0)
    pool.take(a, 4096)
    assert_equal(a.cap, 4096)  # more than three sizes up: not that one
    var b = ByteBuf(0)
    pool.take(b, 16393)
    assert_equal(b.cap, 64 * 1024)  # one size up from what it asks for


def test_exact_size_comes_first() raises:
    var pool = BufPool()
    var big = ByteBuf(8192)
    var exact = ByteBuf(4096)
    pool.give(big)
    pool.give(exact)
    var a = ByteBuf(0)
    pool.take(a, 4096)
    assert_equal(a.cap, 4096)


def test_a_small_need_reuses_one_that_grew() raises:
    """A response larger than its buffer doesn't make every later request
    allocate and grow again."""
    var pool = BufPool()
    var at = 0
    for round in range(3):
        var b = ByteBuf(0)
        pool.take(b, 4096)
        if round > 0:
            assert_equal(b.ptr(), at)  # the same storage every time
        b.reserve(20000)
        at = b.ptr()
        pool.give(b)


def test_a_buffer_that_grew_goes_to_its_new_size() raises:
    var pool = BufPool()
    var a = ByteBuf(0)
    pool.take(a, 256)
    a.reserve(1000)
    assert_equal(a.cap, 1024)
    var at = a.ptr()
    pool.give(a)
    var b = ByteBuf(0)
    pool.take(b, 1024)
    assert_equal(b.ptr(), at)


def test_a_buffer_between_sizes_serves_the_one_below() raises:
    var pool = BufPool()
    var a = ByteBuf(5000)
    var at = a.ptr()
    pool.give(a)
    var b = ByteBuf(0)
    pool.take(b, 4096)
    assert_equal(b.ptr(), at)
    assert_true(b.cap >= 4096)


def test_a_set_comes_back_whole_and_empty() raises:
    var pool = BufPool()
    var a = ByteBuf(256)
    var b = ByteBuf(512)
    var c = ByteBuf(4096)
    var pa = a.ptr()
    var pc = c.ptr()
    a.append_str("fields")
    c.append_str("output")
    assert_true(pool.give_set(a, b, c))
    assert_equal(a.cap + b.cap + c.cap, 0)  # they hold nothing now
    var x = ByteBuf(0)
    var y = ByteBuf(0)
    var z = ByteBuf(0)
    assert_true(pool.take_set(x, y, z))
    assert_equal(x.ptr(), pa)  # the same storage, each in its place
    assert_equal(z.ptr(), pc)
    assert_equal(x.cap, 256)
    assert_equal(y.cap, 512)
    assert_equal(z.cap, 4096)
    assert_equal(x.readable() + y.readable() + z.readable(), 0)  # and what was in them is gone
    assert_true(not pool.take_set(a, b, c))  # there was the one


def test_sets_are_last_in_first_out_and_bounded() raises:
    var pool = BufPool()
    var first = ByteBuf(256)
    var p1 = first.ptr()
    var e1 = ByteBuf(256)
    var e2 = ByteBuf(256)
    assert_true(pool.give_set(first, e1, e2))
    var second = ByteBuf(256)
    var p2 = second.ptr()
    var e3 = ByteBuf(256)
    var e4 = ByteBuf(256)
    assert_true(pool.give_set(second, e3, e4))
    var x = ByteBuf(0)
    var y = ByteBuf(0)
    var z = ByteBuf(0)
    assert_true(pool.take_set(x, y, z))
    assert_equal(x.ptr(), p2)  # the last one given: the one still warm
    var u = ByteBuf(0)
    var v = ByteBuf(0)
    var w = ByteBuf(0)
    assert_true(pool.take_set(u, v, w))
    assert_equal(u.ptr(), p1)
    # Buffers too large between them aren't taken as a set, and keep their storage.
    var big = ByteBuf(32 * 1024)
    var s1 = ByteBuf(256)
    var s2 = ByteBuf(256)
    assert_true(not pool.give_set(big, s1, s2))
    assert_equal(big.cap, 32 * 1024)
    # Nor past the number a worker keeps.
    var given = 0
    for _ in range(100):
        var a = ByteBuf(256)
        var b = ByteBuf(256)
        var c = ByteBuf(256)
        if pool.give_set(a, b, c):
            given += 1
    assert_equal(given, 64)


def test_pool_is_bounded() raises:
    var pool = BufPool()
    for _ in range(5000):
        var b = ByteBuf(256)
        pool.give(b)
    assert_equal(len(pool.free[0]), 4096)  # by count
    var more = BufPool()
    for _ in range(5000):
        var b = ByteBuf(4096)
        more.give(b)
    assert_equal(len(more.free[4]), 2048)  # by capacity: 8 MiB
    var mixed = BufPool()
    for _ in range(1000):
        var b = ByteBuf(32768)
        mixed.give(b)
    assert_equal(len(mixed.free[7]), 256)  # the same budget, across sizes
    var c = ByteBuf(16384)
    mixed.give(c)
    assert_equal(len(mixed.free[6]), 0)
    # The larger sizes have a budget of their own.
    for _ in range(100):
        var b = ByteBuf(256 * 1024)
        mixed.give(b)
    assert_equal(len(mixed.free[10]), 32)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
