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
    var walked = 0
    var tries = 0
    var found = rx._dfa(cps, held, built, walked, tries)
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
    assert_false(small._dfa(_codepoints("a" * 5000), held, built, walked, tries))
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
    var walked = 0
    var tries = 0
    assert_false(rx._dfa(cps, held, built, walked, tries))
    assert_true(2 * held > _DFA_HELD, String("the state is over half the budget: ", held))
    assert_true(held <= _DFA_HELD, String("NFA states in the DFA's cache at once: ", held))
    # One transition to the state, one from it to itself, and the end's.
    assert_true(built <= 4, String("DFA transitions computed over 200 characters: ", built))
    assert_true(rx.search_with("x" * 200 + "y", True))
    assert_true(rx.search_with("x" * 200 + "y", False))


def test_a_search_goes_back_to_the_dfa_when_its_states_settle() raises:
    """`x{1,2000}y` looked for anywhere in 40,000 `x`s. An unanchored search
    has one more copy of `x` alive at each character for 2000 characters,
    which fills the DFA's cache many times over, and from then on the same
    2000 at every character, which is one DFA state. The NFA does the
    stretches between the tries at the DFA, and the DFA the rest: under two
    million threads' steps, where finishing the text on the NFA once the
    cache had filled was 76 million."""
    var rx = compile_regex("x{1,2000}y")
    assert_true(rx.ok)
    var cps = _codepoints("x" * 40000)
    var held = 0
    var built = 0
    var walked = 0
    var tries = 0
    assert_false(rx._dfa(cps, held, built, walked, tries))
    assert_true(walked > 0, "the cache filled, and the NFA took over for a while")
    assert_true(walked < 4_000_000, String("NFA threads' steps over 40,000 characters: ", walked))
    assert_true(held <= _DFA_HELD, String("NFA states in the DFA's cache at once: ", held))
    # Most of the text went by on transitions already made.
    assert_true(built < 4000, String("DFA transitions computed over 40,000 characters: ", built))
    # Both engines' answers, where the match is, and where there is none
    # only for want of one character.
    assert_true(rx.search_with("x" * 40000 + "y", True))
    assert_true(rx.search_with("x" * 6000 + "y", False))
    assert_true(rx.search_with("x" * 6000 + "y", True))
    assert_false(rx.search_with("y" + "x" * 6000, True))
    assert_false(rx.search_with("y" + "x" * 6000, False))
    var at_end = compile_regex("x{1,2000}$")
    assert_true(at_end.search_with("x" * 40000, True))
    assert_false(at_end.search_with("x" * 40000 + "y", True))
    assert_true(at_end.search_with("y" * 3000 + "x", True))


def test_both_engines_agree_where_the_dfa_is_left_and_taken_up_again() raises:
    """Patterns whose DFA states outgrow the cache for a while, over texts
    long enough for the search to leave the DFA and come back to it, more
    than once: the answer is the NFA's, match or none, wherever the search
    was when it changed over."""
    var patterns: List[String] = [
        "[ab]{1,1500}y",
        "[ab]{1,1300}c",
        "a.{1400}b",
        "(?:ab|a){1,1200}$",
        "[a-c]{2,1600}d[a-c]{0,3}$",
        "b[ab]{1200,1800}c",
    ]
    var x = UInt64(0x2545F4914F6CDD1D)
    var left_the_dfa = 0
    for p in range(len(patterns)):
        var rx = compile_regex(patterns[p])
        assert_true(rx.ok, patterns[p])
        for round in range(4):
            # Long runs of the repeated characters (which is what makes the
            # states grow), with one character between them that ends a
            # match or breaks the run.
            var text = String()
            var length = 5000 + 1500 * round
            var run = 0
            while text.byte_length() < length:
                x ^= x << 13
                x ^= x >> 7
                x ^= x << 17
                if run == 0:
                    run = 1000 + Int((x >> 20) % 2500)
                    var r = Int((x >> 40) % 4)
                    text += "x" if r == 0 else ("c" if r == 1 else ("d" if r == 2 else "y"))
                else:
                    text += "a" if (x >> 24) & 3 != 0 else "b"
                    run -= 1
            var held = 0
            var built = 0
            var walked = 0
            var tries = 0
            var by_dfa = rx._dfa(_codepoints(text), held, built, walked, tries)
            assert_equal(by_dfa, rx.search_with(text, False), String(patterns[p], ", round ", round))
            assert_true(held <= _DFA_HELD, String(patterns[p], ": ", held))
            if walked > 0:
                left_the_dfa += 1
    assert_true(left_the_dfa >= 6, String("searches that left the DFA for a while: ", left_the_dfa, " of 24"))


def _changed_over(pattern: String, text: String, expected: Bool, least: Int, mut matched_after: Int) raises:
    """One search that leaves the DFA for the NFA, and is tried on the DFA
    `least` times at least: the answer is `expected`, from the NFA alone,
    from the DFA with its stretches on the NFA, and from `search`."""
    var rx = compile_regex(pattern)
    var what = String(pattern, " over ", text.byte_length(), " bytes")
    assert_true(rx.ok, what)
    var held = 0
    var built = 0
    var walked = 0
    var tries = 0
    var by_dfa = rx._dfa(_codepoints(text), held, built, walked, tries)
    assert_equal(rx.search_with(text, False), expected, String("the NFA alone: ", what))
    assert_true(walked > 0, String("the search left the DFA: ", what))
    assert_true(tries >= least, String("tries at the DFA: ", tries, " of ", least, ", ", what))
    assert_equal(by_dfa, expected, String("the DFA with its stretches on the NFA: ", what))
    assert_equal(rx.search(text), expected, String("search: ", what))
    if by_dfa:
        matched_after += 1


def test_what_a_search_carries_when_it_changes_engine() raises:
    """A search that changes engine goes on from the same place in the
    same state: the position, the threads alive there, and what the looks
    need to know of the character before. Each of these answers depends on
    one of the three, at a change in one direction or the other; none is
    decided before the first change, and where there is a match it is made
    by threads that were alive across it. The texts are the shortest that
    make a search change over with the cache the engine has: a repetition
    of over a thousand copies, each alive at once."""
    var after = 0
    # The character before. 3000 `x` and a `d`: no word boundary follows
    # 1200 of them, where a search that took up the DFA as if at the
    # text's start would see one.
    _changed_over("x{1200,}\\b", "x" * 3000 + "d", False, 2, after)
    _changed_over("x{1200,}\\b", "x" * 3000 + " d", True, 2, after)
    _changed_over("x{1200,}\\b", "x" * 3000, True, 2, after)
    # A line's start is after a newline and nowhere else: not where
    # either engine takes over. The second alternative is what fills the
    # cache.
    _changed_over("(?m)^a{1,3000}$|a{1,1500}c", "b" + "a" * 3000, False, 2, after)
    _changed_over("(?m)^a{1,3000}$|a{1,1500}c", "b\n" + "a" * 3000, True, 2, after)
    _changed_over("(?m)^a{1,3000}$|a{1,1500}c", "b\n" + "a" * 3001, False, 2, after)
    # The position. A count that is exact: the one thread that can match
    # began at the text's start, and a character taken twice, or not at
    # all, at a change puts it one copy out.
    _changed_over("a{1500}c", "a" * 1500 + "c", True, 1, after)
    _changed_over("^a{1499}c|a{1500}c", "a" * 1499 + "c", True, 1, after)
    _changed_over("a{1500}c", "a" * 1499 + "c", False, 1, after)
    _changed_over("^a{1501}c|a{1500}c", "a" * 1500 + "bc", False, 1, after)
    # The threads, and the position again, over a change each way and
    # back: 2100 copies are still growing when the DFA is taken up again.
    _changed_over("a{2100}c", "a" * 2100 + "c", True, 2, after)
    _changed_over("a{2100}c", "b" + "a" * 2100 + "c", True, 2, after)
    _changed_over("a{2100}c", "a" * 2099 + "c", False, 2, after)
    _changed_over("^a{2101}c|a{2100}c", "a" * 2100 + "bc", False, 2, after)
    _changed_over("^a{2099}c|a{2100}c", "a" * 2099 + "c", True, 2, after)
    # Runs that each fill the cache a little, until the search changes
    # over in the middle of one: a boundary is asked for at every
    # character from the 555th of a run on.
    var runs: List[Int] = [8586, 1597, 3813, 4648, 5, 9694, 186]
    var text = String()
    for i in range(len(runs)):
        if i > 0:
            text += "d"
        text += "x" * runs[i]
    _changed_over("x{555,}\\b", text, False, 2, after)
    _changed_over("x{555,}\\b", text + "x" * 369, True, 2, after)
    assert_equal(after, 9, "searches that matched after they had left the DFA")


def _never_settles(length: Int) -> Int:
    """The tries at the DFA of `a.{2000}c` over `length` characters that
    make each position a new state of a thousand NFA states or so."""
    var rx = compile_regex("a.{2000}c")
    var text = String()
    var x = UInt64(0x9E3779B97F4A7C15)
    for _ in range(length):
        x ^= x << 13
        x ^= x >> 7
        x ^= x << 17
        text += "a" if (x >> 20) & 1 == 0 else "b"
    var held = 0
    var built = 0
    var walked = 0
    var tries = 0
    _ = rx._dfa(_codepoints(text), held, built, walked, tries)
    return tries


def test_the_stretch_on_the_nfa_doubles() raises:
    """A search that never settles is tried on the DFA again after
    stretches that double: the tries go with the logarithm of the text,
    not with the text. Four times the text is two more tries (5 and 7
    here); stretches of one length would make it four times as many (12
    and 51)."""
    var short = _never_settles(15000)
    var long = _never_settles(60000)
    assert_true(short >= 3, String("tries over 15,000 characters: ", short))
    assert_true(long <= 10, String("tries over 60,000 characters: ", long))
    assert_true(long - short <= 3, String("tries over 15,000 and 60,000 characters: ", short, " and ", long))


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
