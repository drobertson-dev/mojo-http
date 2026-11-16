# The ready queue: first in, first out, and a look at the ones behind the front.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.runtime.queue import IntRing


def test_first_in_first_out_as_it_grows() raises:
    var q = IntRing(8)
    for round in range(5):
        for v in range(1, 40):
            q.push(100 * round + v)
        for v in range(1, 40):
            assert_equal(q.pop(), 100 * round + v)
    assert_true(q.is_empty())


def test_a_look_behind_the_front() raises:
    # `peek_at(k)` is the element `k` places behind the oldest, wherever the ring's
    # start has got to, and 0 past the last: the executor reads it as "no task there".
    var q = IntRing(8)
    assert_equal(q.peek_at(0), 0)
    for turn in range(30):
        # Three in, one out: the start moves round the ring and the ring grows.
        for k in range(3):
            q.push(1000 + 3 * turn + k)
        var front = q.peek()
        for k in range(len(q)):
            assert_equal(q.peek_at(k), front + k, String("turn ", turn, " place ", k))
        assert_equal(q.peek_at(len(q)), 0)
        assert_equal(q.peek_at(len(q) + 5), 0)
        assert_equal(q.pop(), front)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
