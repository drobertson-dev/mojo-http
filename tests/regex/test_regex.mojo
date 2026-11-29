# What the regex engine (mojo_http/regex/engine.mojo) spends on a pattern
# and a text: counts of its own work, not time. Its answers are checked
# against Pydantic's by the corpus beside this file (check.py).

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.regex import Regex, compile_regex
from mojo_http.regex.engine import _B_EDGE, _codepoints, _compile, _contains, _DFA_HELD


def _threads(rx: Regex, text: String) -> Int:
    """The NFA states live over a search of `text`, summed over its
    positions: what the simulation tests, and what the DFA's states hold."""
    var cps = _codepoints(text)
    var n = len(cps)
    var seen = List[Int](length=len(rx.kind), fill=-1)
    var cur = List[Int]()
    var stack = List[Int]()
    var seeds = List[Int]()
    var prev = _B_EDGE
    var total = 0
    for pos in range(n):
        var next = rx._bits(cps[pos])
        cur.clear()
        for s in seeds:
            _ = rx._close(s, pos + 1, seen, cur, stack, prev, next)
        _ = rx._close(rx.start, pos + 1, seen, cur, stack, prev, next)
        total += len(cur)
        seeds.clear()
        for s in cur:
            if _contains(rx.sets[rx.x[s]], cps[pos]):
                seeds.append(rx.y[s])
        prev = next
    return total


def test_bounded_repetition_is_one_thread_a_character() raises:
    """`^x{1,N}$` over N characters: a thread or two per position, not
    every copy that remains (N squared over the text)."""
    var rx = compile_regex("^[a-zA-Z0-9 ]{1,500}$")
    assert_true(rx.ok)
    var text = "a" * 500
    var live = _threads(rx, text)
    assert_true(live <= 4 * 500, String("NFA states live over 500 characters: ", live))
    for dfa in [False, True]:
        assert_true(rx.search_with(text, dfa))
        assert_true(rx.search_with("a", dfa))
        assert_false(rx.search_with("", dfa))
        assert_false(rx.search_with(text + "a", dfa))
        assert_false(rx.search_with("a" * 499 + "!", dfa))
    # The copies still count: between the bounds and nowhere else.
    var few = compile_regex("^(?:ab|c){2,5}$")
    for dfa in [False, True]:
        assert_false(few.search_with("ab", dfa))
        assert_true(few.search_with("abc", dfa))
        assert_true(few.search_with("cabcabc", dfa))
        assert_false(few.search_with("cccccc", dfa))
        assert_false(few.search_with("abca", dfa))
    var none = compile_regex("^a{0,3}b$")
    for dfa in [False, True]:
        assert_true(none.search_with("b", dfa))
        assert_true(none.search_with("aaab", dfa))
        assert_false(none.search_with("aaaab", dfa))


def test_dfa_cache_is_bounded_by_what_it_holds() raises:
    """`a.{2000}b` over a text that makes each position a new DFA state of
    a thousand NFA states or so: the cache holds its budget of them, not
    4096 states of that size, and the answer is the NFA's."""
    var rx = compile_regex("a.{2000}b")
    assert_true(rx.ok)
    var text = String()
    var x = UInt64(0x9E3779B97F4A7C15)
    for _ in range(6000):
        x ^= x << 13
        x ^= x >> 7
        x ^= x << 17
        text += "a" if (x >> 20) & 1 == 0 else "c"
    var cps = _codepoints(text)
    var held = 0
    var built = 0
    var found = rx._dfa(cps, held, built)
    assert_true(held > 0)
    assert_true(held <= _DFA_HELD, String("NFA states in the DFA's cache at once: ", held))
    assert_equal(found, rx.search_with(text, False))
    assert_false(found)
    var ends = text + "a" + "c" * 2000 + "b"
    assert_true(rx.search_with(ends, True))
    assert_true(rx.search_with(ends, False))
    # A small pattern's whole DFA is far inside the budget, and kept.
    var small = compile_regex("^[a-z0-9_-]{3,16}$")
    held = 0
    assert_false(small._dfa(_codepoints("a" * 5000), held, built))
    assert_true(held < 200, String("held for a small pattern: ", held))


def test_dfa_state_already_cached_is_not_charged_again() raises:
    """`(?:x?){40000}y` over `x`s: every position after the first is the
    same DFA state, of more NFA states than half the budget. It is built
    once and found from then on: finding it is not a reason to clear the
    cache (which left every position to be computed again, and then to
    the NFA at 40,000 states a character)."""
    var rx = compile_regex("(?:x?){40000}y")
    assert_true(rx.ok)
    var cps = _codepoints("x" * 200)
    var held = 0
    var built = 0
    assert_false(rx._dfa(cps, held, built))
    assert_true(2 * held > _DFA_HELD, String("the state is over half the budget: ", held))
    assert_true(held <= _DFA_HELD, String("NFA states in the DFA's cache at once: ", held))
    # One transition to the state, one from it to itself, and the end's.
    assert_true(built <= 4, String("DFA transitions computed over 200 characters: ", built))
    assert_true(rx.search_with("x" * 200 + "y", True))
    assert_true(rx.search_with("x" * 200 + "y", False))


def test_compile_work_follows_the_states() raises:
    """A repeated operand that is nothing is compiled once, whatever its
    count, and a class's edges are listed once, however many states use
    it."""
    var work = 0
    var rx = _compile("^(?:){1000000}b$", work)
    assert_true(rx.ok)
    assert_true(work < 100, String("compiling an empty operand a million times: ", work))
    assert_equal(len(rx.kind), 4)
    rx = _compile("^(?:){0,1000000}b$", work)
    assert_true(rx.ok)
    assert_true(work < 100, String("compiling an empty operand up to a million times: ", work))
    # These ran for a minute and for 2^32 minutes.
    rx = _compile("^(?:){4294967295}b$", work)
    assert_true(rx.ok and work < 100)
    rx = _compile("^(?:(?:){4294967295}){4294967295}b$", work)
    assert_true(rx.ok and work < 100)
    for dfa in [False, True]:
        assert_true(rx.search_with("b", dfa))
        assert_false(rx.search_with("ab", dfa))
        assert_false(rx.search_with("", dfa))
    var some = compile_regex("^(?:a|){0,3}b$")
    for dfa in [False, True]:
        assert_true(some.search_with("b", dfa))
        assert_true(some.search_with("aaab", dfa))
        assert_false(some.search_with("aaaab", dfa))
    # `\\w` is some 1500 edges: 300 states share them.
    var one = 0
    _ = _compile("^\\w$", one)
    rx = _compile("^\\w{300}$", work)
    assert_true(rx.ok)
    assert_true(work < one + 1000, String("compiling \\w{300}: ", work, ", \\w alone: ", one))
    for dfa in [False, True]:
        assert_true(rx.search_with("é" * 300, dfa))
        assert_false(rx.search_with("é" * 299, dfa))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
