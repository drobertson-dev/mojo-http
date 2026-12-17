# Range sets and stream reassembly (`mojo_http/quic/ranges.mojo`).

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.quic.ranges import (
    REASSEMBLY_FINAL_SIZE,
    REASSEMBLY_OK,
    REASSEMBLY_OVER,
    RangeSet,
    Reassembly,
)


def show(r: RangeSet) -> String:
    var s = String()
    for i in range(len(r)):
        if i > 0:
            s += " "
        s += String("[", r.start(i), ",", r.end(i), ")")
    return s^


def test_range_set() raises:
    var r = RangeSet()
    assert_equal(r.highest(), -1)
    r.add(10, 12)
    r.add(0, 3)
    r.add(5, 6)
    assert_equal(show(r), "[0,3) [5,6) [10,12)")
    r.add(3, 5)  # touches both sides: one range
    assert_equal(show(r), "[0,6) [10,12)")
    r.add(8, 11)  # overlaps the last
    assert_equal(show(r), "[0,6) [8,12)")
    r.add(2, 9)  # swallows the gap
    assert_equal(show(r), "[0,12)")
    r.add(20, 21)
    r.add(30, 31)
    assert_true(r.contains(0) and r.contains(11) and r.contains(30))
    assert_false(r.contains(12) or r.contains(19) or r.contains(-1))
    assert_true(r.covers(2, 12) and not r.covers(2, 13))
    assert_equal(r.lowest(), 0)
    assert_equal(r.highest(), 30)
    r.remove(4, 6)
    assert_equal(show(r), "[0,4) [6,12) [20,21) [30,31)")
    r.keep_last(2)
    assert_equal(show(r), "[20,21) [30,31)")
    r.drop_below(30)
    assert_equal(show(r), "[30,31)")
    r.add(29, 29)  # empty: nothing
    assert_equal(len(r), 1)


def test_range_set_against_a_model() raises:
    """Random adds, removes and drops below a value (remove works in
    place: splits, trims at either end, whole ranges dropped, holes between
    ranges) against a bitmap of the same 200 values."""
    var r = RangeSet()
    var model = List[Bool](length=200, fill=False)
    var x: UInt64 = 12345
    for step in range(20000):
        x = x * 6364136223846793005 + 1442695040888963407
        var a = Int((x >> 33) % 200)
        var b = a + Int((x >> 20) % 40)
        if b > 200:
            b = 200
        if (x >> 60) % 3 == 0:
            r.add(a, b)
            for v in range(a, b):
                model[v] = True
        elif (x >> 56) % 8 == 0:
            r.drop_below(a)
            for v in range(a):
                model[v] = False
        else:
            r.remove(a, b)
            for v in range(a, b):
                model[v] = False
        # Same members, and the ranges disjoint, sorted, non-touching.
        for i in range(len(r)):
            assert_true(r.start(i) < r.end(i), show(r))
            if i > 0:
                assert_true(r.end(i - 1) < r.start(i), show(r))
        for v in range(200):
            if r.contains(v) != model[v]:
                assert_true(False, String("step ", step, " value ", v, ": ", show(r)))


def feed(mut s: Reassembly, offset: Int, text: StringSpan, fin: Bool = False, limit: Int = 1000) -> Int:
    return s.insert(offset, Int(text.unsafe_ptr()), text.byte_length(), fin, limit)


def take(mut s: Reassembly) -> String:
    var n = s.readable()
    var out = String()
    for i in range(n):
        out += chr(Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=s.read_ptr() + i)[]))
    s.consume(n)
    return out^


def test_reassembly() raises:
    var s = Reassembly()
    assert_equal(feed(s, 6, "world"), REASSEMBLY_OK)
    assert_equal(s.readable(), 0)  # a gap before it
    assert_equal(feed(s, 0, "hello "), REASSEMBLY_OK)
    assert_equal(take(s), "hello world")
    assert_equal(feed(s, 3, "lo wor"), REASSEMBLY_OK)  # all old: ignored
    assert_equal(s.readable(), 0)
    assert_equal(feed(s, 9, "ld, again", True), REASSEMBLY_OK)  # overlaps what was read
    assert_equal(take(s), ", again")
    assert_true(s.finished())
    assert_equal(feed(s, 18, "x"), REASSEMBLY_FINAL_SIZE)  # past the end
    assert_equal(feed(s, 0, "hello", True), REASSEMBLY_FINAL_SIZE)  # the end moved
    var t = Reassembly()
    assert_equal(feed(t, 0, "abc", limit=2), REASSEMBLY_OVER)
    assert_equal(feed(t, 4, "e", True), REASSEMBLY_OK)
    assert_equal(feed(t, 0, "abcdef"), REASSEMBLY_FINAL_SIZE)  # past the final size
    assert_equal(feed(t, 0, "abcd"), REASSEMBLY_OK)
    assert_equal(take(t), "abcde")
    assert_true(t.finished())
    var u = Reassembly()
    assert_equal(feed(u, 10, "late"), REASSEMBLY_OK)
    assert_equal(feed(u, 0, "x", True), REASSEMBLY_FINAL_SIZE)  # ends before data seen


def test_reassembly_against_the_bytes() raises:
    """Frames of a 300-byte message at random places and lengths, in
    random order, repeated and overlapping, with reads between: what is
    read is the message, in order, each byte once."""
    var x: UInt64 = 777
    for round in range(50):
        var msg = List[UInt8]()
        for i in range(300):
            msg.append(UInt8((i * 7 + round) % 251))
        var p = Int(msg.unsafe_ptr())
        var s = Reassembly()
        var got = List[UInt8]()
        var steps = 0
        while len(got) < 300:
            x = x * 6364136223846793005 + 1442695040888963407
            var a = Int((x >> 33) % 300)
            var n = 1 + Int((x >> 20) % 60)
            if (x >> 58) % 4 == 0:
                a = s.read_offset + s.readable()  # the next in order
            if a + n > 300:
                n = 300 - a
            if n > 0:
                assert_equal(s.insert(a, p + a, n, a + n == 300, 1000), REASSEMBLY_OK)
            if (x >> 50) % 3 == 0:
                var k = s.readable()
                for i in range(k):
                    got.append(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=s.read_ptr() + i)[])
                s.consume(k)
            steps += 1
            if steps > 5000:
                var k = s.readable()
                for i in range(k):
                    got.append(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=s.read_ptr() + i)[])
                s.consume(k)
                break
        assert_equal(len(got), 300, String("round ", round))
        for i in range(300):
            assert_equal(Int(got[i]), Int(msg[i]), String("round ", round, " byte ", i))
        assert_true(s.finished())
        _ = msg^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
