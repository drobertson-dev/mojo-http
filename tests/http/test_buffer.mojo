"""`ByteBuf` with no storage, and the pool connections borrow from."""

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.http.buffer import BufPool, ByteBuf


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
    var big = ByteBuf(32768)
    pool.give(big)
    var a = ByteBuf(0)
    pool.take(a, 4096)
    assert_equal(a.cap, 4096)  # not the large one, though it's the only one kept
    var b = ByteBuf(0)
    pool.take(b, 16393)
    assert_equal(b.cap, 32768)  # that one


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


def test_pool_is_bounded() raises:
    var pool = BufPool()
    for _ in range(5000):
        var b = ByteBuf(256)
        pool.give(b)
    assert_equal(len(pool.free[0]), 4096)  # by count
    for _ in range(5000):
        var b = ByteBuf(4096)
        pool.give(b)
    assert_equal(len(pool.free[4]), 2048)  # by capacity: 8 MiB
    for _ in range(100):
        var b = ByteBuf(256 * 1024)
        pool.give(b)
    assert_equal(len(pool.free[10]), 32)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
