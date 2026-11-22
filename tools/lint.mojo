# Lint for what Mojo 1.2 gets wrong without saying so (docs/ASYNC-ENVELOPE.md).
# Most of the envelope's rules fail a build loudly; these are the ones
# that build and then misbehave, or never finish building.
#
#   mojo run -I . tools/lint.mojo [PATH...]       (pixi run lint)
#   mojo-http-lint [PATH...]                      (the packaged binary)
#   mojo-http-lint --toolchain patched [PATH...]  (what still applies there)
#
# Two toolchains build this code (docs/BUILDING.md), and the rules are not
# the same for both. E1 to E4 and E6 to E10 are faults of the stock
# compiler, which the patched toolchain's compiler has repaired: for code
# that only it builds they say nothing, and `--toolchain patched` leaves
# them out. E5 is the language's own rule and holds on both. The default is
# the toolchain the lint was built for (the stock one for `pixi run lint`
# and the package `mojo-http`; the patched one for `mojo-http-patched-lint`).
# Code meant for both compilers is linted for the stock one.
#
#   E1  `__await` inside a `for` loop body: the loop's state is corrupted
#       after the first resumption (rule 1). Use `while`.
#   E2  `@no_inline` on an `__async def` (rule 3).
#   E3  `__await` of an `__async def` that isn't `@always_inline`: a child
#       coroutine that isn't inlined leaks its frame, crashes the compiler
#       or makes it loop (rule 3). Inline it, or `spawn` it and `join`.
#       (A call through a dot is judged against the methods of that name
#       in the files given, a bare call against the functions: a handler
#       named `get` says nothing about `redis.get`.)
#   E4  Two or more values changed in a `while` loop that awaits and read
#       after it: one of them comes back wrong (rule 7). Leave the loop
#       with `return`, or keep all but one in memory.
#   E5  The address of a local taken where the local is last mentioned,
#       when the address outlives the statement (`var p =
#       Int(x.unsafe_ptr())`, or one given to `spawn`) or is the value's
#       own (`Int(Pointer(to=x))`): Mojo ends `x` there, so it is freed, or
#       the stores that filled it are dropped, before the address is read
#       (rule 8). Keep it alive after (`_ = x^`). On the stock compiler
#       that is not enough for the value's own address given to a
#       function that isn't inlined: the call is marked as one that
#       cannot reach the caller's stack, and reads the value wrongly
#       however long it lives (finding C16, `pixi run tail-scan`). Keep
#       such a value in heap memory there.
#   E6  A `while` whose condition reads a field of a value its body
#       replaces (`while not chunk.done:` ... `chunk = next()`): the value
#       is destroyed twice an iteration (rule 9), and if the replacement
#       comes from an `__await` the compiler never finishes (rule 13).
#       Read the field into a local first.
#   E7  A `while True:` that does something and then leaves by one `break`
#       under a `<` or `>` test of a counter it steps (`send()`, `if tries
#       > 3: break`, `tries += 1`): Mojo 1.2 counts such a loop and tests
#       first, so what comes before the test runs one time fewer (rule
#       14). Test with `>=` or `<=`, or put the test first.
#   E8  An iterator whose `__next__` stops on `==` (`if self.at ==
#       self.end: raise StopIteration()`): Mojo 1.2 takes it for a range
#       and stops its loop as soon as the counter is not below the end,
#       which an end below zero or a step that passes the end makes too
#       early (rule 15). Stop with `>=`.
#   E9  A `for` over a `range(...)` with an `else:` clause (`for i in
#       range(n):` ... `else: log.append(n)`): when Mojo 1.2 counts the
#       loop it drops what the clause does (rule 16). Set a flag where the
#       loop breaks and test it after the loop.
#   E10 An `if` that leaves, standing in an arm of an `if`/`elif` chain,
#       in a `try`, `except`, try-`else` or `finally` block, or in a
#       `comptime if` (straight in it, or in a `with` block in it), where
#       Mojo 1.2's optimizer can tell that it leaves: it then takes what
#       comes after the chain or block for dead, though the arm or block
#       may not run (rule 17). Reported in two shapes. One tests only what
#       the optimizer can know (`if k == 0: break`): locals that start as
#       literals and are given nothing but literals and arithmetic on such
#       locals before the test, constants of the file, and the variable of
#       a `for` over a range of literals; and it ends in `break` or
#       `continue`, or in `return` in an `@always_inline` function. The
#       other is an `if`/`else` that breaks on one side and continues on
#       the other, in a loop the optimizer follows to its end (`for i in
#       range(3):`, or a `while` on such locals). Leave after the chain or
#       block (set a flag in it), or nest plain `if`/`else` in place of
#       `elif`. (A local that a call changes through a `mut` argument
#       still counts as known.)
#
# With no PATH: this repository's source directories if run in it, else the
# current directory. Directories are searched for `.mojo` files (not hidden
# ones, nor `crashers`, `build`).
#
# It reads lines and indentation, not Mojo: it can be fooled by multi-line
# strings and statements, and it doesn't know types, so E3 to E10 are
# judgements by name. A line that is right as it stands is silenced with a
# trailing `# lint: ok`. Both spellings of the keywords are recognised:
# `__async`/`__await` and the bare `async`/`await` that 1.2 still takes.

from std.os.path import isdir
from std.sys import argv, exit

from mojo_http.platform.fs import list_dir
from mojo_http_toolchain import TOOLCHAIN

comptime RETIRED_BY_PATCHED = (
    (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4) | (1 << 6) | (1 << 7) | (1 << 8) | (1 << 9) | (1 << 10)
)
"""The rules (bit n: E<n>) whose fault the patched toolchain's compiler has
repaired. Each has probes that give the wrong answer, or don't build, on
the stock release and are right on the patched toolchain, where
`pixi run test-candidate` runs them: E1 p03; E2 and E3 p04, p08, c01,
c02, c04, c10; E4 p14; E6 p17, c14; E7 p23, p24; E8 p25; E9 p26; E10 p27.
E5 is not among them: a value ends where it is last mentioned on every
compiler (p31)."""


def is_ident(b: UInt8) -> Bool:
    return (b >= 97 and b <= 122) or (b >= 65 and b <= 90) or (b >= 48 and b <= 57) or b == 95


def indent_of(line: StringSpan) -> Int:
    var n = 0
    for b in line.as_bytes():
        if b == UInt8(ord(" ")):
            n += 1
        elif b == UInt8(ord("\t")):
            n += 4
        else:
            break
    return n


def strip_comment(line: String) -> String:
    var hash = line.find("#")
    if hash == -1:
        return line
    return String(line[byte=0:hash])


def find_word(s: String, word: StringSpan, start: Int = 0) -> Int:
    """Where `word` stands as a whole name in `s`, at or after `start`
    (-1 if nowhere)."""
    var b = s.as_bytes()
    var n = word.byte_length()
    var i = s.find(word, start)
    while i != -1:
        var before_ok = i == 0 or not is_ident(b[i - 1])
        var after_ok = i + n >= len(b) or not is_ident(b[i + n])
        if before_ok and after_ok:
            return i
        i = s.find(word, i + 1)
    return -1


def ident_ending_at(s: String, end: Int) -> String:
    """The name whose last byte is just before `end` ("" if none)."""
    var b = s.as_bytes()
    var i = end
    while i > 0 and is_ident(b[i - 1]):
        i -= 1
    return String(s[byte=i:end])


def ident_starting_at(s: String, start: Int) -> String:
    var b = s.as_bytes()
    var i = start
    while i < len(b) and is_ident(b[i]):
        i += 1
    return String(s[byte=start:i])


def await_at(s: String, start: Int) -> Int:
    """Where the next `__await ` or `await ` keyword is (-1 if none)."""
    var b = s.as_bytes()
    var i = s.find("await ", start)
    while i != -1:
        var at = i
        if i >= 2 and b[i - 1] == 95 and b[i - 2] == 95:
            at = i - 2
        if at == 0 or not is_ident(b[at - 1]):
            return i
        i = s.find("await ", i + 1)
    return -1


def has_await(code: String) -> Bool:
    return await_at(code, 0) != -1


def assigned_name(stripped: String) -> String:
    """The name a statement assigns (`name = ...`, `name += ...`), or ""."""
    var name = ident_starting_at(stripped, 0)
    var n = name.byte_length()
    if n == 0 or name == "var" or name == "ref" or name == "return" or name == "if" or name == "while":
        return String()
    var b = stripped.as_bytes()
    var i = n
    while i < len(b) and b[i] == 32:
        i += 1
    if i >= len(b):
        return String()
    if b[i] == 61:  # =
        if i + 1 < len(b) and b[i + 1] == 61:
            return String()
        return name
    # An operator and `=`: += -= *= /= //= %= |= &= ^= <<= >>=
    var j = i
    while j < len(b) and j < i + 3 and (b[j] == 43 or b[j] == 45 or b[j] == 42 or b[j] == 47 or b[j] == 37 or b[j] == 124 or b[j] == 38 or b[j] == 94 or b[j] == 60 or b[j] == 62):
        j += 1
    if j > i and j < len(b) and b[j] == 61 and not (j + 1 < len(b) and b[j + 1] == 61):
        # (`a <= b` and `a >= b` are comparisons, not assignments.)
        if j == i + 1 and (b[i] == 60 or b[i] == 62):
            return String()
        return name
    return String()


def declared_name(stripped: String) -> String:
    """The name a `var` statement declares, or ""."""
    if not stripped.startswith("var "):
        return String()
    return ident_starting_at(stripped, 4)


def def_name(stripped: String) -> String:
    """The function a `def` line defines, or ""."""
    var at = -1
    if stripped.startswith("def "):
        at = 4
    elif stripped.startswith("__async def "):
        at = 12
    elif stripped.startswith("async def "):
        at = 10
    if at < 0:
        return String()
    return ident_starting_at(stripped, at)


def is_async_def(stripped: String) -> Bool:
    return stripped.startswith("__async def ") or stripped.startswith("async def ")


struct Source(Movable):
    """A file's lines: what each says without its comment, its indentation,
    and whether it is blank or silenced."""

    var path: String
    var code: List[String]
    var text: List[String]
    """`code`, stripped of the space around it."""
    var ind: List[Int]
    var blank: List[Bool]
    var quiet: List[Bool]
    var retired: Int
    """The rules not to report (bit n: E<n>), for the toolchain linted for."""

    def __init__(out self, path: String, retired: Int = 0) raises:
        self.path = path.copy()
        self.retired = retired
        self.code = List[String]()
        self.text = List[String]()
        self.ind = List[Int]()
        self.blank = List[Bool]()
        self.quiet = List[Bool]()
        var whole: String
        with open(path, "r") as f:
            whole = f.read()
        # Text between triple quotes is a docstring, or another language
        # kept in a string: not code. A line that opens or closes one is
        # left out too.
        var in_text = False
        for raw in whole.split("\n"):
            var line = String(raw)
            # (A triple quote inside single quotes is a character, not a mark.)
            var marks = line.count(_TRIPLE) - line.count(_QUOTED_TRIPLE)
            var texty = in_text or marks > 0
            if marks % 2 == 1:
                in_text = not in_text
            var code = strip_comment(line)
            var stripped = String(code.strip())
            self.ind.append(indent_of(line))
            self.blank.append(texty or stripped.byte_length() == 0)
            self.quiet.append(line.find("# lint: ok") != -1)
            self.code.append(code^)
            self.text.append(stripped^)

    def block_end(self, i: Int) -> Int:
        """The first line after the block that line `i` opens."""
        var j = i + 1
        while j < len(self.code) and (self.blank[j] or self.ind[j] > self.ind[i]):
            j += 1
        return j

    def parent(self, i: Int) -> Int:
        """The line that opens the block line `i` stands in (-1 if none)."""
        var p = i - 1
        while p >= 0 and (self.blank[p] or self.ind[p] >= self.ind[i]):
            p -= 1
        return p

    def before(self, i: Int) -> Int:
        """The line before line `i` in its block, at its indentation (-1 if
        line `i` is the block's first)."""
        var p = i - 1
        while p >= 0 and (self.blank[p] or self.ind[p] > self.ind[i]):
            p -= 1
        if p >= 0 and self.ind[p] == self.ind[i]:
            return p
        return -1


comptime _TRIPLE = "\"\"\""
comptime _QUOTED_TRIPLE = "'\"\"\"'"

comptime _PLAIN = 2
"""A name has a definition that may be awaited: a plain `def` (it returns
an awaitable), or an inlined `__async def`."""
comptime _LOOSE = 1
"""A name has an `__async def` that isn't `@always_inline`."""


def collect_defs(src: Source, mut defs: Dict[String, Int]) raises:
    """What each name defines: functions under their name, methods (a
    `def` inside something) under `.name`."""
    var inlined = False
    for i in range(len(src.code)):
        if src.blank[i]:
            continue
        ref t = src.text[i]
        if t.startswith("@"):
            if t.startswith("@always_inline"):
                inlined = True
            continue
        var name = def_name(t)
        if name.byte_length() > 0:
            var bit = _LOOSE if is_async_def(t) and not inlined else _PLAIN
            var key = name.copy() if src.ind[i] == 0 else String(".", name)
            defs[key] = defs.get(key, 0) | bit
        inlined = False


def rule_number(what: StringSpan) -> Int:
    """The n of a message that starts `E<n> `."""
    var bytes = what.as_bytes()
    var n = 0
    var k = 1
    while k < len(bytes) and bytes[k] >= 48 and bytes[k] <= 57:
        n = n * 10 + Int(bytes[k]) - 48
        k += 1
    return n


def report(src: Source, i: Int, what: StringSpan, mut problems: Int):
    if (src.retired >> rule_number(what)) & 1 != 0:
        return  # repaired in the compiler linted for
    print(src.path, ":", i + 1, ": ", what, sep="")
    problems += 1


def lint_for_and_no_inline(src: Source, mut problems: Int):
    """E1 and E2."""
    var for_stack = List[Int]()
    var prev_no_inline = False
    for i in range(len(src.code)):
        if src.blank[i]:
            continue
        ref t = src.text[i]
        while len(for_stack) > 0 and src.ind[i] <= for_stack[len(for_stack) - 1]:
            _ = for_stack.pop()
        if len(for_stack) > 0 and has_await(src.code[i]) and not src.quiet[i]:
            report(src, i, "E1 `__await` inside a `for` loop (use `while`)", problems)
        if prev_no_inline and is_async_def(t) and not src.quiet[i]:
            report(src, i, "E2 `@no_inline` on an `__async def`", problems)
        prev_no_inline = t.startswith("@no_inline")
        if t.startswith("for ") and t.endswith(":"):
            for_stack.append(src.ind[i])


def lint_awaited(src: Source, defs: Dict[String, Int], mut problems: Int) raises:
    """E3: what each `__await` calls."""
    for i in range(len(src.code)):
        if src.blank[i] or src.quiet[i]:
            continue
        ref code = src.code[i]
        var at = await_at(code, 0)
        while at != -1:
            var paren = code.find("(", at)
            if paren != -1:
                var name = ident_ending_at(code, paren)
                var before = paren - name.byte_length()
                var dotted = before > 0 and code.as_bytes()[before - 1] == 46
                var key = String(".", name) if dotted else name.copy()
                if name.byte_length() > 0 and defs.get(key, 0) == _LOOSE:
                    report(
                        src,
                        i,
                        String("E3 `__await` of `", name, "`, an `__async def` that isn't `@always_inline`"),
                        problems,
                    )
            at = await_at(code, at + 6)


def leaves(t: String) -> Bool:
    """A statement after which the next line isn't reached."""
    return t.startswith("return") or t.startswith("raise ") or t == "break" or t == "continue"


def read_later(src: Source, name: String, loop: Int, start: Int, stop: Int) -> Bool:
    """Whether `name` is read after the loop at line `loop`, in lines
    [start, stop), before it is given a new value: following only what
    falling out of the loop reaches (not past a `return` at its level, nor
    into the `else` of a block it is in)."""
    var level = src.ind[loop]
    var j = start
    while j < stop:
        if src.blank[j]:
            j += 1
            continue
        ref t = src.text[j]
        if src.ind[j] < level:
            level = src.ind[j]
            if t.startswith("else") or t.startswith("elif ") or t.startswith("except"):
                j = src.block_end(j)  # the other branch: not where this one goes
                continue
        if find_word(src.code[j], name) != -1:
            if assigned_name(t) == name or declared_name(t) == name:
                # Given a new value: a read only if the new value uses the old.
                return find_word(t, name, t.find("=") + 1) != -1
            return True
        if src.ind[j] == level and leaves(t):
            return False
        j += 1
    return False


def path_starting_at(s: String, start: Int) -> String:
    """The name at `start` with the fields after it (`box.left`)."""
    var b = s.as_bytes()
    var i = start
    while i < len(b) and (is_ident(b[i]) or (b[i] == 46 and i + 1 < len(b) and is_ident(b[i + 1]))):
        i += 1
    return String(s[byte=start:i])


def strict_test(t: String, mut left: String, mut right: String) -> Bool:
    """Whether `t` is `if A < B:` or `if A > B:` and nothing more; the names
    (with their fields) that A and B start with."""
    if not (t.startswith("if ") and t.endswith(":")):
        return False
    var cond = String(t[byte = 3 : t.byte_length() - 1])
    if cond.find(" and ") != -1 or cond.find(" or ") != -1 or cond.find("not ") != -1:
        return False
    var b = cond.as_bytes()
    var at = -1
    for k in range(len(b)):
        if b[k] != 60 and b[k] != 62 and b[k] != 61 and b[k] != 33:
            continue
        # One `<` or `>` standing alone: `<=`, `>=`, `==`, `!=`, `<<`, `>>`
        # and `->` are something else.
        if at != -1 or b[k] == 61 or b[k] == 33:
            return False
        if k + 1 < len(b) and (b[k + 1] == 61 or b[k + 1] == 60 or b[k + 1] == 62):
            return False
        if k > 0 and b[k - 1] == 45:
            return False
        at = k
    if at == -1:
        return False
    left = path_starting_at(String(cond[byte=0:at].strip()), 0)
    right = path_starting_at(String(cond[byte = at + 1 :].strip()), 0)
    return True


def steps_itself(src: Source, name: String, a: Int, b: Int) -> Bool:
    """Whether lines [a, b) step `name` (a variable, or a field of one) from
    its own value (`name += 1`, `name = name - 1`) and none of them declares
    the variable."""
    var n = name.byte_length()
    if n == 0:
        return False
    var owner = ident_starting_at(name, 0)
    var stepped = False
    for j in range(a, b):
        if src.blank[j]:
            continue
        ref t = src.text[j]
        if declared_name(t) == owner:
            return False
        if not t.startswith(name):
            continue
        var rest = String(t[byte=n:].strip())
        if rest.startswith("+=") or rest.startswith("-="):
            stepped = True
        elif rest.startswith("=") and not rest.startswith("==") and t.find(name, n) != -1:
            stepped = True
    return stepped


def lint_exit_test(src: Source, i: Int, end: Int, mut problems: Int):
    """E7, over the `while True:` on line `i`, whose block is lines
    (i, end)."""
    var level = -1
    var at_break = -1
    var j = i + 1
    while j < end:
        if src.blank[j]:
            j += 1
            continue
        if level < 0:
            level = src.ind[j]
        ref t = src.text[j]
        if (t.startswith("while ") or t.startswith("for ")) and t.endswith(":"):
            # An inner loop's `break` and `continue` are its own.
            j = min(src.block_end(j), end)
            continue
        if t == "continue" or (t == "break" and at_break != -1):
            return
        if t == "break":
            at_break = j
        j += 1
    if at_break == -1:
        return
    # The line the break is under: an `if` of the loop's body, or its `else`.
    var p = at_break - 1
    while p > i and (src.blank[p] or src.ind[p] >= src.ind[at_break]):
        p -= 1
    if p <= i or src.ind[p] != level:
        return
    var test = p
    if src.text[p] == "else:":
        test = p - 1
        while test > i and (src.blank[test] or src.ind[test] > level):
            test -= 1
    var left = String()
    var right = String()
    if test <= i or src.quiet[test] or not strict_test(src.text[test], left, right):
        return
    # Something of the body comes before the test.
    var first = i + 1
    while first < test and src.blank[first]:
        first += 1
    if first == test:
        return
    var counter: String
    if steps_itself(src, left, i + 1, end):
        counter = left.copy()
    elif steps_itself(src, right, i + 1, end):
        counter = right.copy()
    else:
        return
    ref line = src.text[test]
    report(
        src,
        test,
        String(
            "E7 what this loop runs before `",
            line[byte = 0 : line.byte_length() - 1],
            "` runs one time fewer on Mojo 1.2, which counts the loop by `",
            counter,
            "` and tests first: test with `>=` or `<=`, or put the test first",
        ),
        problems,
    )


def lint_next(src: Source, a: Int, b: Int, mut problems: Int):
    """E8, over the `__next__` whose body is lines [a, b)."""
    for i in range(a, b):
        ref t = src.text[i]
        if src.blank[i] or src.quiet[i] or not (t.startswith("if ") and t.endswith(":")):
            continue
        if t.find(" == ") == -1 or t.find(" and ") != -1 or t.find(" or ") != -1:
            continue
        var j = i + 1
        while j < b and src.blank[j]:
            j += 1
        if j < b and src.ind[j] > src.ind[i] and src.text[j].startswith("raise StopIteration"):
            report(
                src,
                i,
                "E8 an iterator that stops on `==` is taken for a range on Mojo 1.2, which stops its loop as soon as the counter is not below the end: stop with `>=`",
                problems,
            )


def lint_for_else(src: Source, a: Int, b: Int, mut problems: Int):
    """E9, over the function whose body is lines [a, b)."""
    for i in range(a, b):
        ref t = src.text[i]
        if src.blank[i] or src.quiet[i] or not (t.startswith("for ") and t.endswith(":")):
            continue
        if t.find(" in range(") == -1:
            continue
        var end = src.block_end(i)
        if end < b and src.ind[end] == src.ind[i] and src.text[end] == "else:" and not src.quiet[end]:
            report(
                src,
                end,
                "E9 the `else:` of a `for` over a range is dropped on Mojo 1.2 when it counts the loop: set a flag where the loop breaks and test it after the loop",
                problems,
            )


comptime _CHAIN = 1
comptime _TRY = 2
comptime _COMPTIME = 3

comptime _BREAK = 1
comptime _CONTINUE = 2
comptime _RETURN = 3


def is_loop(t: String) -> Bool:
    return (t.startswith("while ") or t.startswith("for ")) and t.endswith(":")


def chain_start(src: Source, i: Int) -> Int:
    """The line that opens the statement an `elif`, `else`, `except` or
    `finally` on line `i` belongs to (-1 if none)."""
    var j = i
    while j >= 0:
        ref t = src.text[j]
        if not (t.startswith("elif ") or t == "else:" or t.startswith("except") or t == "finally:"):
            return j
        j = src.before(j)
    return -1


def has_elif(src: Source, head: Int) -> Bool:
    """Whether the `if` on line `head` is followed by an `elif`."""
    var k = src.block_end(head)
    return k < len(src.code) and src.ind[k] == src.ind[head] and src.text[k].startswith("elif ")


def unmodelled_place(src: Source, p: Int) -> Int:
    """Which kind of place the block that line `p` opens is, among those
    that may not run and that Mojo 1.2's optimizer walks through without
    modelling: `_CHAIN` (an arm of an `if` chain that has an `elif`),
    `_TRY` (a `try`, `except`, try-`else` or `finally` block), `_COMPTIME`
    (an arm of a `comptime if`); 0 if it is none of them."""
    ref t = src.text[p]
    if t == "try:" or t == "finally:" or (t.startswith("except") and t.endswith(":")):
        return _TRY
    if t.startswith("comptime if "):
        return _COMPTIME
    var later_arm = t.startswith("elif ") or t == "else:"
    var head = chain_start(src, p) if later_arm else p
    if head < 0:
        return 0
    ref h = src.text[head]
    if h == "try:":
        return _TRY
    if h.startswith("comptime if "):
        return _COMPTIME
    if h.startswith("if ") and h.endswith(":") and (t.startswith("elif ") or has_elif(src, head)):
        return _CHAIN
    return 0


def arm_end(src: Source, head: Int) -> Int:
    """How the block that line `head` opens ends: `_BREAK`, `_CONTINUE`,
    `_RETURN`, or 0 if it can run off its end."""
    var end = src.block_end(head)
    var first = head + 1
    while first < end and src.blank[first]:
        first += 1
    if first >= end:
        return 0
    var j = end - 1
    while src.blank[j] or src.ind[j] > src.ind[first]:
        j -= 1
    ref t = src.text[j]
    if t == "break":
        return _BREAK
    if t == "continue":
        return _CONTINUE
    if t == "return" or t.startswith("return "):
        return _RETURN
    return 0


def plain(expr: String, known: Dict[String, Bool], mut names: Int) -> Bool:
    """Whether `expr` is made of literals and of the names `known` holds as
    true, and nothing else: no call, field, subscript or string. `names`
    becomes how many names it reads."""
    names = 0
    var b = expr.as_bytes()
    var i = 0
    while i < len(b):
        var c = b[i]
        if c == 40 or c == 91 or c == 46 or c == 34 or c == 39:  # ( [ . " '
            return False
        if not is_ident(c):
            i += 1
            continue
        var word = ident_starting_at(expr, i)
        i += word.byte_length()
        if c >= 48 and c <= 57:
            continue  # a number
        if word == "not" or word == "and" or word == "or" or word == "True" or word == "False":
            continue
        if not known.get(word, False):
            return False
        names += 1
    return True


def over_literals(t: String, consts: Dict[String, Bool]) -> Bool:
    """Whether `t` is a `for NAME in range(...):` over literals."""
    var name = ident_starting_at(t, 4)
    var over = String(t[byte = 4 + name.byte_length() : t.byte_length() - 1])
    if not (over.startswith(" in range(") and over.endswith(")")):
        return False
    var names = 0
    return plain(String(over[byte = 10 : over.byte_length() - 1]), consts, names)


def known_at(src: Source, a: Int, i: Int, cond: String, consts: Dict[String, Bool]) -> Bool:
    """Whether `cond`, at line `i` of the function whose body starts at
    line `a`, reads only what the optimizer can know there: locals that
    started as literals and have been given nothing but literals and
    arithmetic on such locals since (in the order of the lines), the
    file's constants, and the variable of a `for` over a range of literals
    that line `i` is in."""
    var known = consts.copy()
    var names = 0
    for j in range(a, i):
        if src.blank[j]:
            continue
        ref t = src.text[j]
        if t.startswith("for ") and t.endswith(":"):
            var name = ident_starting_at(t, 4)
            known[name] = src.block_end(j) > i and over_literals(t, consts)
            continue
        var declared = declared_name(t)
        if declared.byte_length() > 0:
            var eq = t.find("=")
            known[declared] = eq != -1 and plain(String(t[byte = eq + 1 :]), known, names)
            continue
        var assigned = assigned_name(t)
        if assigned.byte_length() > 0 and known.get(assigned, False):
            known[assigned] = plain(String(t[byte = t.find("=") + 1 :]), known, names)
    return plain(cond, known, names) and names > 0


def followed_to_end(src: Source, a: Int, loop: Int, consts: Dict[String, Bool]) -> Bool:
    """Whether the loop on line `loop` is one the optimizer can follow to
    its end: a `for` over a range of literals, or a `while` on what it
    knows."""
    ref t = src.text[loop]
    if t.startswith("while "):
        return known_at(src, a, loop, String(t[byte = 6 : t.byte_length() - 1]), consts)
    return over_literals(t, consts)


def lint_known_exits(src: Source, a: Int, b: Int, inlined: Bool, consts: Dict[String, Bool], mut problems: Int):
    """E10, over the function whose body is lines [a, b); `inlined` if it
    is `@always_inline`."""
    for i in range(a, b):
        ref t = src.text[i]
        if src.blank[i] or src.quiet[i] or not (t.startswith("if ") and t.endswith(":")):
            continue
        var end = src.block_end(i)
        var more = end < b and src.ind[end] == src.ind[i]
        if more and src.text[end].startswith("elif "):
            continue  # a chain of its own: the optimizer doesn't judge its exits
        # (A `with` block is no place of its own: what stands in it stands
        # in what the `with` stands in.)
        var p = src.parent(i)
        while p >= a and src.text[p].startswith("with "):
            p = src.parent(p)
        if p < a:
            continue
        var kind = unmodelled_place(src, p)
        if kind == 0:
            continue
        var loop = src.parent(p)
        while loop >= a and not is_loop(src.text[loop]):
            loop = src.parent(loop)
        var first = arm_end(src, i)
        var second = arm_end(src, end) if more and src.text[end] == "else:" else 0
        # The exit that counts: a `break` or `continue` (they are in a
        # loop), or a `return` where the function is inlined, which makes it
        # a `break` out of the caller's code.
        var how = 0
        if first == _BREAK or first == _CONTINUE or (first == _RETURN and inlined):
            how = first
        elif second == _BREAK or second == _CONTINUE or (second == _RETURN and inlined):
            how = second
        var after = String("the chain")
        var place = String("an arm of an `if`/`elif` chain")
        var advice = String(" (set a flag here), or nest plain `if`/`else` in place of `elif`")
        if kind == _TRY:
            after = String("the `try` statement")
            place = String("a block of a `try` statement")
            advice = String(" (set a flag here)")
        elif kind == _COMPTIME:
            after = String("the `comptime if`")
            place = String("an arm of a `comptime if`")
            advice = String(" (set a flag here)")
        if how != 0 and known_at(src, a, i, String(t[byte = 3 : t.byte_length() - 1]), consts):
            var word = String("break")
            if how == _CONTINUE:
                word = String("continue")
            elif how == _RETURN:
                word = String("return")
            report(
                src,
                i,
                String(
                    "E10 `",
                    t[byte = 0 : t.byte_length() - 1],
                    "` leaves by `",
                    word,
                    "` on a condition Mojo 1.2 can know, in ",
                    place,
                    ": it then drops what comes after ",
                    after,
                    " as dead: leave after ",
                    after,
                    advice,
                ),
                problems,
            )
        elif loop >= a and first != 0 and second != 0 and first + second == _BREAK + _CONTINUE and followed_to_end(src, a, loop, consts):
            report(
                src,
                i,
                String(
                    "E10 this `if`/`else` leaves by `break` on one side and `continue` on the other, in ",
                    place,
                    ", in a loop Mojo 1.2 follows to its end: it then drops what comes after ",
                    after,
                    " as dead: leave after ",
                    after,
                    advice,
                ),
                problems,
            )


def file_constants(src: Source) -> Dict[String, Bool]:
    """The file's own constants (`comptime NAME = ...` at its top level),
    each with whether it is a literal or made of earlier ones that are."""
    var consts = Dict[String, Bool]()
    var names = 0
    for i in range(len(src.code)):
        ref t = src.text[i]
        if src.blank[i] or src.ind[i] != 0 or not t.startswith("comptime ") or t.startswith("comptime if "):
            continue
        var name = ident_starting_at(t, 9)
        var eq = t.find("=")
        if name.byte_length() > 0 and eq != -1:
            consts[name] = plain(String(t[byte = eq + 1 :]), consts, names)
    return consts^


def lint_loops(src: Source, a: Int, b: Int, is_async: Bool, mut problems: Int):
    """E4, E6 and E7, over the function whose body is lines [a, b)."""
    for i in range(a, b):
        ref t = src.text[i]
        if src.blank[i] or not (t.startswith("while ") and t.endswith(":")):
            continue
        var end = min(src.block_end(i), b)
        if t == "while True:" or t == "while 1:":
            lint_exit_test(src, i, end, problems)
        # E6: a field of NAME in the condition, NAME replaced in the body.
        if not src.quiet[i]:
            var cb = t.as_bytes()
            var k = 6
            while k < len(cb):
                if cb[k] == 46 and k > 0 and is_ident(cb[k - 1]) and k + 1 < len(cb) and is_ident(cb[k + 1]):
                    var owner = ident_ending_at(t, k)
                    var field = ident_starting_at(t, k + 1)
                    var before = k - owner.byte_length()
                    var after = k + 1 + field.byte_length()
                    var whole_name = before == 0 or (cb[before - 1] != 46 and cb[before - 1] != 93 and cb[before - 1] != 41)
                    var is_call = after < len(cb) and cb[after] == 40
                    if whole_name and not is_call and owner != "self" and owner.byte_length() > 0:
                        var replaced = False
                        var from_await = False
                        for j in range(i + 1, end):
                            if src.blank[j]:
                                continue
                            if assigned_name(src.text[j]) == owner:
                                replaced = True
                                from_await = from_await or has_await(src.code[j])
                        if replaced:
                            var why = String(
                                "E6 the loop's condition reads `", owner, ".", field, "` and its body replaces `", owner, "`: "
                            )
                            if from_await:
                                why += "from an `__await`, which Mojo 1.2 never finishes compiling"
                            else:
                                why += "destroyed twice an iteration on Mojo 1.2"
                            report(src, i, why, problems)
                            break
                    k = after
                else:
                    k += 1
        # E4: values changed in a loop that awaits and read after it.
        if not is_async or src.quiet[i]:
            continue
        var awaits = False
        var declared = List[String]()
        var changed = List[String]()
        for j in range(i + 1, end):
            if src.blank[j]:
                continue
            awaits = awaits or has_await(src.code[j])
            var d = declared_name(src.text[j])
            if d.byte_length() > 0 and d not in declared:
                declared.append(d^)
            var c = assigned_name(src.text[j])
            if c.byte_length() > 0 and c not in changed:
                changed.append(c^)
        if not awaits:
            continue
        var live = String()
        var count = 0
        for name in changed:
            if name in declared:
                continue
            if read_later(src, name, i, end, b):
                if count > 0:
                    live += ", "
                live += String("`", name, "`")
                count += 1
        if count >= 2:
            report(
                src,
                i,
                String("E4 ", live, " are changed in a loop that awaits and read after it: one comes back wrong"),
                problems,
            )


def address_of_local(code: String, mut after: Int) -> String:
    """The local whose address a line takes (`Int(x.unsafe_ptr())`,
    `Int(Pointer(to=x))`), looking from `after`; "" if none. `after`
    becomes where the match ends."""
    var at = code.find(".unsafe_ptr())", after)
    var to = code.find("Int(Pointer(to=", after)
    if at != -1 and (to == -1 or at < to):
        var name = ident_ending_at(code, at)
        var start = at - name.byte_length()
        after = at + 14
        if name.byte_length() > 0 and start >= 4 and code[byte=start - 4:start] == "Int(":
            return name
        return String()
    if to != -1:
        var name = ident_starting_at(code, to + 15)
        var end = to + 15 + name.byte_length()
        after = end
        if name.byte_length() > 0 and code[byte=end:end + 2] == "))":
            return name
        return String()
    after = -1
    return String()


def lint_addresses(src: Source, a: Int, b: Int, mut problems: Int):
    """E5, over the function whose body is lines [a, b): an address that
    outlives the statement that takes it (kept in a name, or handed to a
    task that runs later), or the address of the value itself
    (`Pointer(to=x)`: with no later use the stores that filled `x` may be
    dropped), where `x` is last mentioned."""
    var locals = List[String]()
    for j in range(a, b):
        if src.blank[j]:
            continue
        var d = declared_name(src.text[j])
        if d.byte_length() > 0 and d not in locals:
            locals.append(d^)
    for j in range(a, b):
        if src.blank[j] or src.quiet[j]:
            continue
        ref code = src.code[j]
        ref t = src.text[j]
        # What the statement gives a name to, if it is one that does.
        var value = String()
        if assigned_name(t).byte_length() > 0 or declared_name(t).byte_length() > 0:
            value = String(t[byte=t.find("=") + 1:].strip())
        var spawned = code.find("spawn(") != -1
        var after = 0
        while after != -1:
            var from_here = after
            var name = address_of_local(code, after)
            if name.byte_length() == 0 or name not in locals:
                continue
            var of_value = code.find(String("Pointer(to=", name, ")"), from_here) != -1
            # Kept: the address itself is what gets the name (`var p =
            # Int(x.unsafe_ptr())`), not something a call made from it.
            var kept = value.startswith(String("Int(", name, ".unsafe_ptr())")) or value.startswith(String("Int(Pointer(to=", name, "))"))
            if not (kept or spawned or of_value):
                continue
            var later = False
            for k in range(j + 1, b):
                if not src.blank[k] and find_word(src.code[k], name) != -1:
                    later = True
                    break
            if not later:
                var what = String("E5 the address of `", name, "` is taken where it is last mentioned: keep it alive after (`_ = ", name, "^`)")
                if of_value and src.retired == 0:
                    what += "; on the stock compiler, if a function that isn't inlined reads it there, keep it in heap memory (finding C16)"
                report(src, j, what, problems)
                break


def lint_file(path: String, defs: Dict[String, Int], retired: Int, mut problems: Int) raises:
    var src = Source(path, retired)
    lint_for_and_no_inline(src, problems)
    lint_awaited(src, defs, problems)
    var consts = file_constants(src)
    var inlined = False
    for i in range(len(src.code)):
        if src.blank[i]:
            continue
        ref t = src.text[i]
        if t.startswith("@"):
            inlined = inlined or t.startswith("@always_inline")
            continue
        if def_name(t).byte_length() == 0:
            inlined = False
            continue
        var end = src.block_end(i)
        lint_loops(src, i + 1, end, is_async_def(t), problems)
        if def_name(t) == "__next__":
            lint_next(src, i + 1, end, problems)
        lint_for_else(src, i + 1, end, problems)
        lint_addresses(src, i + 1, end, problems)
        lint_known_exits(src, i + 1, end, inlined, consts, problems)
        inlined = False


def walk(path: String, mut files: List[String]) raises:
    if isdir(path):
        for name in list_dir(path):  # not std.os.listdir (finding R15)
            if name.startswith(".") or name == "crashers" or name == "build":
                continue
            walk(path + "/" + name, files)
    elif path.endswith(".mojo"):
        files.append(path)


def main() raises:
    var args = argv()
    var roots = List[String]()
    var toolchain = String(TOOLCHAIN)
    var i = 1
    while i < len(args):
        var arg = String(args[i])
        if arg == "-h" or arg == "--help":
            print(
                "usage: lint [--toolchain stock|patched] [PATH...]   (E1-E10: see docs/ASYNC-ENVELOPE.md;"
                " `# lint: ok` silences a line; the default toolchain here: ",
                TOOLCHAIN,
                ")",
                sep="",
            )
            return
        if arg == "--toolchain" and i + 1 < len(args):
            toolchain = String(args[i + 1])
            i += 2
        elif arg.startswith("--toolchain="):
            toolchain = String(arg[byte=12:])
            i += 1
        else:
            roots.append(arg^)
            i += 1
    if toolchain != "stock" and toolchain != "patched":
        print("lint: --toolchain is `stock` or `patched`, not `", toolchain, "`", sep="")
        exit(2)
    var retired = RETIRED_BY_PATCHED if toolchain == "patched" else 0
    if len(roots) == 0:
        if isdir("mojo_http") and isdir("tests"):
            roots = ["mojo_http", "http_app", "http_client", "tests", "bench", "examples", "tools"]
        else:
            roots = ["."]
    var files = List[String]()
    for r in roots:
        if isdir(r):
            walk(r, files)
        else:
            files.append(r.copy())  # a file named outright, whatever it is called
    # What each name defines, over everything given: E3 judges by it.
    var defs = Dict[String, Int]()
    for f in files:
        collect_defs(Source(f), defs)
    var problems = 0
    for f in files:
        lint_file(f, defs, retired, problems)
    if problems > 0:
        print(problems, "problem(s) in", len(files), "file(s)")
        exit(1)
    if toolchain == "patched":
        print("lint: ok (", len(files), " files; for the patched toolchain: E5, the one rule its compiler does not retire)", sep="")
    else:
        print("lint: ok (", len(files), " files)", sep="")
