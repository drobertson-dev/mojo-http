"""A loop keeps what it runs before its exit test, a nested exit test, and the
values its exit path reads; an iterator that stops on equality is not taken
for a range; a `for` keeps its `else` clause, and an exit path reads the
loop's values, wherever it stands once the loop is a counted one; a counted
loop keeps a `return` that turns out to be taken on its first pass."""
from std.testing import assert_equal


struct UpTo(ImplicitlyCopyable, Iterable, Iterator, TrivialRegisterPassable):
    """Counts up from 0 by `step` until it equals `end`, as the standard
    range does, without its clamp or its step of one."""

    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = Self
    comptime Element = Int
    var curr: Int
    var end: Int
    var step: Int

    @inline(.always)
    def __init__(out self, end: Int, step: Int):
        self.curr = 0
        self.end = end
        self.step = step

    @inline(.always)
    def __iter__(ref self) -> Self.IteratorType[origin_of(self)]:
        return self

    @inline(.always)
    def __next__(mut self) raises StopIteration -> Int:
        var curr = self.curr
        if curr == self.end:
            raise StopIteration()
        self.curr = curr + self.step
        return curr


struct ByTwo(ImplicitlyCopyable, Iterable, Iterator, TrivialRegisterPassable):
    """As `UpTo`, with the step of two written in `__next__`."""

    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = Self
    comptime Element = Int
    var curr: Int
    var end: Int

    @inline(.always)
    def __init__(out self, end: Int):
        self.curr = 0
        self.end = end

    @inline(.always)
    def __iter__(ref self) -> Self.IteratorType[origin_of(self)]:
        return self

    @inline(.always)
    def __next__(mut self) raises StopIteration -> Int:
        var curr = self.curr
        if curr == self.end:
            raise StopIteration()
        self.curr = curr + 2
        return curr


@no_inline
def passes(end: Int, step: Int) -> Int:
    """The passes a loop over `UpTo(end, step)` makes, ten at most."""
    var count = 0
    for _ in UpTo(end, step):
        count += 1
        if count >= 10:
            break
    return count


@no_inline
def passes_by_two(end: Int) -> Int:
    var count = 0
    for _ in ByTwo(end):
        count += 1
        if count >= 10:
            break
    return count


def stands_still() -> Int:
    """A step of zero and a test that fails at once: no pass.

    The count of such a loop's passes was once divided by its step.
    """
    var seen = List[Int]()
    var i = 5
    var step = 0
    while i < 3:
        seen.append(i)
        i += step
    return len(seen)


def against_the_step() -> Int:
    """The test fails at once and the step goes away from the bound: no
    pass."""
    var seen = List[Int]()
    var i = 0
    while i > 1:
        seen.append(i)
        i += 1
    return len(seen)


@no_inline
def range_sum(n: Int) -> Int:
    """The standard range, which clamps its end: no pass for an end below 0."""
    var total = 0
    for i in range(n):
        total += i
    return total


@no_inline
def effect_before_test(n: Int, mut seen: List[Int]):
    """The append runs on every pass, the pass that leaves included."""
    var i = 0
    while True:
        seen.append(i)
        if i < n:
            pass
        else:
            break
        i += 1


@no_inline
def retry(limit: Int, mut sent: List[Int]) -> Int:
    """An effect, then the exit test, then the count: `limit + 2` sends."""
    var attempts = 0
    while True:
        sent.append(attempts)
        if attempts > limit:
            break
        attempts += 1
    return attempts


@no_inline
def nested_test(limit: Int, gate: Int) -> Int:
    """The exit test is reached only once `work` is at `gate`."""
    var i = 0
    var work = 0
    while True:
        if work >= gate:
            if i < limit:
                pass
            else:
                break
        work += 1
        i += 1
    return work


struct Count(Movable):
    """Its destructor reads the loop's counter in a nested branch."""

    var n: Int
    var log: Pointer[List[Int], MutUntrackedOrigin]

    def __init__(out self, n: Int, mut log: List[Int]):
        self.n = n
        self.log = Pointer[List[Int], MutUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=log))
        )

    def __deinit__(deinit self):
        if self.n >= 0:
            self.log[].append(self.n)


@no_inline
def count_down(start: Int, mut log: List[Int]) -> Int:
    var c = Count(start, log)
    var total = 0
    while c.n > 0:
        total += c.n
        c.n -= 1
    return total


@no_inline
def drain(count: Int) -> Int:
    """With the address sanitizer on, the list's destructor reads the length
    the loop counts down, in a nested branch of the loop's exit path."""
    var items = List[Int]()
    for i in range(count):
        items.append(i)
    var total = 0
    while len(items) > 0:
        total += items.pop(0)
    return total


@no_inline
def else_clause(n: Int, mut log: List[Int]) -> Int:
    """The `else` clause of a `for` over a range runs once, when the range
    ends, and reads what the loop left."""
    var total = 0
    for i in range(n):
        total += i
    else:
        log.append(total)
    return total


@no_inline
def search(xs: List[Int], target: Int, mut log: List[Int]) -> Int:
    """The search loop: the `else` clause runs only when nothing was found."""
    var at = -1
    for i in range(len(xs)):
        if xs[i] == target:
            at = i
            break
    else:
        log.append(target)
    return at


@no_inline
def else_returns(n: Int) -> Int:
    """An `else` clause that leaves the function: the loop has no way out but
    its `break`."""
    for i in range(n):
        if i == 7:
            break
    else:
        return -1
    return 1


@no_inline
def odd_raises(x: Int) raises -> Int:
    if x % 2 == 1:
        raise Error("odd")
    return x


@no_inline
def else_with_try(n: Int, mut log: List[Int]) -> Int:
    """A `try` in the `else` clause, reading the loop's total."""
    var total = 0
    for i in range(n):
        total += i
    else:
        try:
            log.append(odd_raises(total))
        except:
            log.append(-total)
    return total


@no_inline
def leaves_with(n: Int, mut log: List[Int]) -> Int:
    """The break branch reads the counter, a value computed before the exit
    test and a value the loop carries."""
    var i = 0
    var acc = 1
    while True:
        var doubled = i + i
        if i < n:
            pass
        else:
            log.append(doubled + acc)
            log.append(i)
            break
        acc += doubled
        i += 1
    return acc


@no_inline
def work_where_it_goes_on(n: Int, mut log: List[Int]) -> Int:
    """The branch of the exit test that goes on does the loop's work."""
    var i = 0
    while True:
        if i < n:
            log.append(i)
        else:
            break
        i += 1
    return i


@no_inline
def leaves_through_try(n: Int, mut log: List[Int]) -> Int:
    """A `try` in the break branch, reading the counter."""
    var i = 0
    while True:
        if i < n:
            pass
        else:
            try:
                log.append(odd_raises(i))
            except:
                log.append(-i)
            break
        i += 1
    return i


@no_inline
def else_inside_try(n: Int, mut log: List[Int]) -> Int:
    """A `for` with an `else` clause inside a `try`; the clause can raise."""
    var total = 0
    try:
        for i in range(n):
            total += i
        else:
            log.append(odd_raises(total))
            log.append(total)
    except:
        log.append(-1)
    return total


@no_inline
def counts_down_and_leaves(n: Int, mut log: List[Int]) -> Int:
    """Counting down: the work is in the branch that goes on, and the break
    branch reads the counter, a value computed before the test and the sum."""
    var left = n
    var acc = 0
    while True:
        var square = left * left
        if left > 0:
            acc += square
        else:
            log.append(square - left)
            log.append(acc)
            break
        left -= 1
    return acc


@no_inline
def returns_under_a_flag(n: Int, m: Int, mut log: List[Int]) -> Int:
    """A loop's `else` clause sets a flag, and a later loop returns at once
    under it. Once the first loop is a counted one the flag is a known value,
    and the second loop's body ends with the `return`."""
    var done = False
    log.append(1 if done else 0)
    var i = 0
    while i < n:
        i += 1
    else:
        done = True
    var j = 0
    while j < m:
        if done:
            return 5
        j += 1
    return -1


@no_inline
def returns_under_a_flag_inclusive(n: Int, m: Int, mut log: List[Int]) -> Int:
    """The same with `<=` tests."""
    var done = False
    log.append(1 if done else 0)
    var i = 0
    while i <= n:
        i += 1
    else:
        done = True
    var j = 1
    while j <= m:
        if done:
            return 5
        j += 1
    return -1


@no_inline
def returns_after_work(n: Int, m: Int, mut log: List[Int]) -> Int:
    """The same after a `for` with an `else` clause, and with work in the
    second loop before its `return`."""
    var done = False
    log.append(1 if done else 0)
    var total = 0
    for i in range(n):
        total += i
    else:
        done = True
    var j = 0
    while j < m:
        log.append(j + total)
        if done:
            return 5
        j += 1
    return -1


def main() raises:
    var seen = List[Int]()
    effect_before_test(3, seen)
    assert_equal(len(seen), 4)
    assert_equal(seen[3], 3)

    var sent = List[Int]()
    assert_equal(retry(3, sent), 4)
    assert_equal(len(sent), 5)
    assert_equal(sent[4], 4)

    assert_equal(nested_test(3, 10), 10)
    assert_equal(nested_test(10, 3), 10)

    var log = List[Int]()
    assert_equal(count_down(3, log), 6)
    assert_equal(len(log), 1)
    assert_equal(log[0], 0)

    assert_equal(drain(100), 4950)

    # A counter going up from 0 never equals an end below it, nor an odd end
    # by twos: those loops go on until their own break.
    assert_equal(passes(-3, 1), 10)
    assert_equal(passes(5, 1), 5)
    assert_equal(passes(5, 2), 10)
    assert_equal(passes(6, 2), 3)
    assert_equal(passes_by_two(5), 10)
    assert_equal(passes_by_two(6), 3)
    assert_equal(range_sum(5), 10)
    assert_equal(range_sum(-5), 0)

    assert_equal(stands_still(), 0)
    assert_equal(against_the_step(), 0)

    # The `else` clause of a `for`: once when the range ends, never after a
    # `break`.
    var ended = List[Int]()
    assert_equal(else_clause(4, ended), 6)
    assert_equal(else_clause(0, ended), 0)
    assert_equal(else_clause(-2, ended), 0)
    assert_equal(len(ended), 3)
    assert_equal(ended[0], 6)
    assert_equal(ended[1], 0)
    var xs: List[Int] = [3, 1, 4]
    var missed = List[Int]()
    assert_equal(search(xs, 9, missed), -1)
    assert_equal(search(xs, 1, missed), 1)
    assert_equal(len(missed), 1)
    assert_equal(missed[0], 9)
    assert_equal(else_returns(3), -1)
    assert_equal(else_returns(20), 1)
    var tried = List[Int]()
    assert_equal(else_with_try(4, tried), 6)
    assert_equal(else_with_try(3, tried), 3)
    assert_equal(len(tried), 2)
    assert_equal(tried[0], 6)
    assert_equal(tried[1], -3)

    # An exit path that reads the loop's values, and work in the branch that
    # goes on.
    var left = List[Int]()
    assert_equal(leaves_with(3, left), 7)
    assert_equal(len(left), 2)
    assert_equal(left[0], 13)
    assert_equal(left[1], 3)
    var work = List[Int]()
    assert_equal(work_where_it_goes_on(4, work), 4)
    assert_equal(len(work), 4)
    assert_equal(work[3], 3)
    var through = List[Int]()
    assert_equal(leaves_through_try(4, through), 4)
    assert_equal(leaves_through_try(3, through), 3)
    assert_equal(len(through), 2)
    assert_equal(through[0], 4)
    assert_equal(through[1], -3)
    var caught = List[Int]()
    assert_equal(else_inside_try(4, caught), 6)
    assert_equal(else_inside_try(3, caught), 3)
    assert_equal(len(caught), 3)
    assert_equal(caught[1], 6)
    assert_equal(caught[2], -1)
    var down = List[Int]()
    assert_equal(counts_down_and_leaves(3, down), 14)
    assert_equal(counts_down_and_leaves(-2, down), 0)
    assert_equal(len(down), 4)
    assert_equal(down[0], 0)
    assert_equal(down[1], 14)
    assert_equal(down[2], 6)
    assert_equal(down[3], 0)

    # A `return` on a counted loop's first pass.
    var flags = List[Int]()
    assert_equal(returns_under_a_flag(0, 0, flags), -1)
    assert_equal(returns_under_a_flag(0, 2, flags), 5)
    assert_equal(returns_under_a_flag(3, 1, flags), 5)
    assert_equal(returns_under_a_flag_inclusive(2, 0, flags), -1)
    assert_equal(returns_under_a_flag_inclusive(2, 3, flags), 5)
    assert_equal(returns_under_a_flag_inclusive(-1, 1, flags), 5)
    var worked = List[Int]()
    assert_equal(returns_after_work(4, 0, worked), -1)
    assert_equal(returns_after_work(4, 3, worked), 5)
    assert_equal(returns_after_work(0, 1, worked), 5)
    assert_equal(len(worked), 5)
    assert_equal(worked[2], 6)
    assert_equal(worked[4], 0)
    print("PASS loop exits: effects, nested tests, exit-path values, iterators, else clauses, early returns")
