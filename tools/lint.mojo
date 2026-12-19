# Lint for what the Mojo compiler accepts and the program then gets wrong.
#
#   mojo run -I . tools/lint.mojo [PATH...]       (pixi run lint)
#   mojo-http-lint [PATH...]                      (the packaged binary)
#
# One rule:
#
#   last-use-address  The address of a local, as an `Int`, taken where the
#       local is last mentioned. An `Int` keeps nothing alive, and Mojo
#       ends a value where it is last mentioned: so the local is freed, or
#       the stores that filled it are dropped, before the address is read.
#       That is so when the address is kept (`var p = Int(x.unsafe_ptr())`)
#       or given to `spawn`, when it is the value's own
#       (`Int(Pointer(to=x))`), and just as much inside one statement
#       (`read(Int(owned.unsafe_ptr()), owned.byte_length())`): the last
#       mention is the evaluation of the arguments, and `owned` is destroyed
#       before `read` is called. Keep the local alive after (`_ = x^`).
#       This is the language's rule, not a fault of a compiler
#       (probes/p31_stack_value_address.mojo shows it).
#
#       Inside a statement the lint reports only a local it can see is an
#       owner, since the address of a view (`req.header(...)`, a `Span`)
#       points at what somebody else keeps. An owner is a local
#         - whose `var` line, or a later plain assignment, builds it
#           (`String(...)`, `List[...](...)`, a list literal, a `.copy()`,
#           any `Type(...)` that is not a view or a pointer), or declares
#           it of such a type (`var x: List[UInt8] = ...`);
#         - that a function or a method returned (`var x = make(n)`,
#           `var x = self.take()`), when every `def` of that name the lint
#           was given (those of the same file first) returns such a type;
#           `.lower()`, `.upper()` and `.replace(...)` are taken for the
#           standard library's where no `def` has the name;
#         - that another owner was moved into (`var x = y^`);
#         - that is a parameter taken `var` or `owned` and of such a type.
#       Reported with it, when nothing that would keep the owner alive is
#       mentioned after:
#         - the address of a member of an owner (`Int(rec.data.unsafe_ptr())`);
#         - of a view of an owner (`var v = Span(x)`, `x.as_bytes()`, a
#           slice `x[a:b]`, `ref r = x[i]`, `ref r = x.member`), and of a
#           typed pointer to one turned into an `Int` (`var p =
#           x.unsafe_ptr()`, then `Int(p)`);
#         - what a function returns that only returns its parameter's
#           address (`def addr(b: List[UInt8]) -> Int: return
#           Int(b.unsafe_ptr())`, then `read(addr(x), n)`);
#         - the address of a temporary owner (`Int(make(n).unsafe_ptr())`),
#           always: nothing can keep it.
#       A local mentioned again in the same statement after the call that
#       took its address has closed (`read(Int(x.unsafe_ptr()), n) +
#       len(x)`) lives through that call and is not reported; nor is one
#       declared before a loop whose address is used inside a statement of
#       the loop, which is kept until the loop is left. A statement is all
#       its lines: a mention on a call's continuation line is not a later
#       one. A later mention is one the function can still reach: not one
#       after a `return` or a `raise`, nor one in another branch of the
#       `if` the statement is in.
#
#       A typed pointer is not reported: `f(x.unsafe_ptr(), n)` and an
#       `external_call` given `x.unsafe_ptr()` keep `x` alive through the
#       call, and so does a typed pointer kept in a name while the name is
#       used. Only the conversion to `Int` loses the owner.
#
#       Known limits. The lint knows a type by its name on a line it was
#       given, so it does not report an owner that came from a function
#       whose `def` it was not given (the library's, when an application
#       is linted alone; the standard library's, but for the three methods
#       above), from a name that one `def` returns as an owner and another
#       as a view, from an operator (`a + b`), from a tuple or from a
#       `for`. It does not follow an address through a function that does
#       more than return it, nor through a method that returns an `Int`
#       address of what its value owns (`buf.ptr()`). It reads `break`
#       and `continue` as going on to the next line.
#
# The lint once had ten rules. The other nine were faults of Modular's
# Mojo 1.2.0 that this project's toolchain repairs in the compiler
# (toolchain/README.md), so code built with it needs no telling; they are in
# this file's history, and their reproductions in probes/.
#
# With no PATH: this repository's source directories if run in it, else the
# current directory. Directories are searched for `.mojo` files (not hidden
# ones, nor `crashers`, `build`).
#
# It reads lines and indentation, not Mojo: it can be fooled by multi-line
# strings, and it doesn't know types, so it judges by name. A statement that
# is right as it stands is silenced with a trailing `# lint: ok`.

from std.collections import Dict
from std.os import listdir
from std.os.path import isdir
from std.sys import argv, exit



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
    """The line without its comment (a `#` inside quotes is not one)."""
    var b = line.as_bytes()
    var quote = UInt8(0)
    var i = 0
    while i < len(b):
        var c = b[i]
        if quote != 0:
            if c == 92:  # a backslash: the next byte is the string's
                i += 1
            elif c == quote:
                quote = 0
        elif c == 34 or c == 39:
            quote = c
        elif c == 35:
            return String(line[byte=0:i])
        i += 1
    return line


def has_at(s: String, i: Int, word: StringSpan) -> Bool:
    """Whether `word` stands at byte `i` of `s` (which need not be where a
    character begins)."""
    var b = s.as_bytes()
    var w = word.as_bytes()
    if i < 0 or i + len(w) > len(b):
        return False
    for k in range(len(w)):
        if b[i + k] != w[k]:
            return False
    return True


def leaves(stmt: String) -> Bool:
    """Whether a statement leaves the function."""
    return stmt == "return" or stmt.startswith("return ") or stmt == "raise" or stmt.startswith("raise ")


def matching_close(s: String, open: Int) -> Int:
    """Where the bracket opened at `open` closes (-1 if it does not)."""
    var b = s.as_bytes()
    var depth = 0
    var quote = UInt8(0)
    var i = open
    while i < len(b):
        var c = b[i]
        if quote != 0:
            if c == 92:
                i += 1
            elif c == quote:
                quote = 0
        elif c == 34 or c == 39:
            quote = c
        elif c == 40 or c == 91 or c == 123:
            depth += 1
        elif c == 41 or c == 93 or c == 125:
            depth -= 1
            if depth <= 0:
                return i
        i += 1
    return -1


def matching_open(s: String, close: Int) -> Int:
    """Where the bracket closed at `close` opened (-1 if nowhere)."""
    var b = s.as_bytes()
    var opens = List[Int]()
    var quote = UInt8(0)
    var i = 0
    while i < len(b) and i <= close:
        var c = b[i]
        if quote != 0:
            if c == 92:
                i += 1
            elif c == quote:
                quote = 0
        elif c == 34 or c == 39:
            quote = c
        elif c == 40 or c == 91 or c == 123:
            opens.append(i)
        elif c == 41 or c == 93 or c == 125:
            if len(opens) == 0:
                return -1
            var open = opens.pop()
            if i == close:
                return open
        i += 1
    return -1


def depth_change(s: String) -> Int:
    """Brackets a line opens, less those it closes."""
    var b = s.as_bytes()
    var depth = 0
    var quote = UInt8(0)
    var i = 0
    while i < len(b):
        var c = b[i]
        if quote != 0:
            if c == 92:
                i += 1
            elif c == quote:
                quote = 0
        elif c == 34 or c == 39:
            quote = c
        elif c == 40 or c == 91 or c == 123:
            depth += 1
        elif c == 41 or c == 93 or c == 125:
            depth -= 1
        i += 1
    return depth


def split_top(s: String, at: StringSpan) -> List[String]:
    """`s` cut at each `at` that stands outside brackets and quotes, each
    piece stripped."""
    var out = List[String]()
    var b = s.as_bytes()
    var n = at.byte_length()
    var depth = 0
    var quote = UInt8(0)
    var start = 0
    var i = 0
    while i < len(b):
        var c = b[i]
        if quote != 0:
            if c == 92:
                i += 1
            elif c == quote:
                quote = 0
        elif c == 34 or c == 39:
            quote = c
        elif c == 40 or c == 91 or c == 123:
            depth += 1
        elif c == 41 or c == 93 or c == 125:
            depth -= 1
        elif depth == 0 and has_at(s, i, at):
            out.append(String(s[byte=start:i].strip()))
            start = i + n
            i += n
            continue
        i += 1
    out.append(String(s[byte=start:].strip()))
    return out^


def find_word(s: String, word: StringSpan, start: Int = 0) -> Int:
    """Where `word` stands as a whole name in `s`, at or after `start`
    (-1 if nowhere)."""
    var b = s.as_bytes()
    var n = word.byte_length()
    var i = s.find(word, start).or_else(-1)
    while i != -1:
        var before_ok = i == 0 or not is_ident(b[i - 1])
        var after_ok = i + n >= len(b) or not is_ident(b[i + n])
        if before_ok and after_ok:
            return i
        i = s.find(word, i + 1).or_else(-1)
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


def names_an_owner(type: String) -> Bool:
    """Whether a type, by its name, owns what its address points at: any
    named type that is not a view, a pointer or a number."""
    var name = ident_starting_at(type, 0)
    if name.byte_length() == 0:
        return False
    var first = name.as_bytes()[0]
    if first < 65 or first > 90:
        return False
    if name == "Span" or name == "StringSpan" or name == "StringSpan" or name == "StaticString" or name == "StringLiteral":
        return False
    if name == "Int" or name == "Bool" or name == "Self" or name == "None" or name == "NoneType" or name.startswith("UInt") or name.startswith("Int") or name.startswith("Float"):
        return False
    if name.endswith("Pointer") or name.endswith("Ptr"):
        return False
    return True


def last_callee(value: String) -> String:
    """What a value calls last, if it is one name or literal followed by
    members, subscripts and calls, and ends in a call (`make(n)`,
    `self.pool.take(1)`, `List[UInt8](n)`, `String(x).lower()`); "" if it
    is anything else (`a + f(x)`, `not f(x)`, `x.count`)."""
    var b = value.as_bytes()
    var n = len(b)
    if n == 0:
        return String()
    var i: Int
    var name = String()
    var callee = String()
    var called = False
    if is_ident(b[0]):
        name = ident_starting_at(value, 0)
        i = name.byte_length()
    elif b[0] == 40:
        i = matching_close(value, 0) + 1
        if i <= 0:
            return String()
    elif b[0] == 34 or b[0] == 39:
        # A literal: to the quote that closes it.
        i = 1
        while i < n and b[i] != b[0]:
            if b[i] == 92:
                i += 1
            i += 1
        i += 1
    else:
        return String()
    while i < n:
        if b[i] == 46:  # .member
            name = ident_starting_at(value, i + 1)
            if name.byte_length() == 0:
                return String()
            i += 1 + name.byte_length()
            called = False
        elif b[i] == 40 or b[i] == 91:
            var close = matching_close(value, i)
            if close == -1:
                return String()
            called = b[i] == 40
            if called:
                callee = name.copy()
                name = String()
            i = close + 1
        else:
            return String()
    if called:
        return callee^
    return String()


def owner_built(rhs: String) -> Bool:
    """Whether a value owns memory, as far as its own text says: a
    constructor call of a type that is not a view or a pointer
    (`String(...)`, `List[UInt8](...)`, `ByteBuf()`), a list literal, or a
    `.copy()`."""
    if ".copy()" in rhs or rhs.startswith("["):
        return True
    var name = ident_starting_at(rhs, 0)
    var n = name.byte_length()
    if n == 0 or n >= rhs.byte_length():
        return False
    var first = rhs.as_bytes()[0]
    var next = rhs.as_bytes()[n]
    if first < 65 or first > 90 or (next != 40 and next != 91):  # Type( or Type[
        return False
    if not names_an_owner(name):
        return False
    # `Type(...).method()` gives the name what the method returns, which
    # this cannot know: only the constructor's own value counts.
    var b = rhs.as_bytes()
    var depth = 0
    var i = n
    while i < len(b):
        if b[i] == 40 or b[i] == 91:
            depth += 1
        elif b[i] == 41 or b[i] == 93:
            depth -= 1
            if depth == 0 and b[i] == 41:
                break
        i += 1
    return i + 1 >= len(b) or b[i + 1] != 46


def mentioned_after_its_call(code: String, at: Int, name: StringSpan) -> Bool:
    """Whether `name` is mentioned again in the statement after the
    outermost call that holds position `at` has closed: it then lives
    through every call the address taken at `at` can have gone to. False
    where `at` is in no call, or the call does not close. A bracket that
    only groups, `(a + b)`, is not a call."""
    var b = code.as_bytes()
    var calls = List[Bool]()
    var depth = 0
    var quote = UInt8(0)
    var i = 0
    while i < len(b):
        var c = b[i]
        if quote != 0:
            if c == 92:  # a backslash: the next byte is the string's
                i += 1
            elif c == quote:
                quote = 0
        elif c == 34 or c == 39:
            quote = c
        elif c == 40 or c == 91 or c == 123:
            var call = c != 40 or (i > 0 and (is_ident(b[i - 1]) or b[i - 1] == 93 or b[i - 1] == 41))
            calls.append(call)
            if call:
                depth += 1
        elif c == 41 or c == 93 or c == 125:
            if len(calls) > 0 and calls.pop():
                depth -= 1
                if i >= at and depth <= 0:
                    return find_word(code, name, i + 1) != -1
        if i + 1 == at and depth <= 0:
            return False
        i += 1
    return False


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
    var last: List[Int]
    """For a line that begins a statement, the statement's last line (a
    call's arguments may run over several); -1 for a line that continues
    one."""
    var stmt: List[String]
    """For a line that begins a statement, the whole of it: its lines'
    `text`, a space between."""

    def __init__(out self, path: String) raises:
        self.path = path.copy()
        self.code = List[String]()
        self.text = List[String]()
        self.ind = List[Int]()
        self.blank = List[Bool]()
        self.quiet = List[Bool]()
        self.last = List[Int]()
        self.stmt = List[String]()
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
            self.quiet.append("# lint: ok" in line)
            self.code.append(code^)
            self.text.append(stripped^)
        # Statements: a line that leaves a bracket open is continued by the
        # lines after it, until the bracket closes. (A line back at the
        # first one's indentation that does not begin with a closing
        # bracket ends it whatever the count says: the count was wrong.)
        var n = len(self.code)
        for _ in range(n):
            self.last.append(-1)
            self.stmt.append(String())
        var i = 0
        while i < n:
            if self.blank[i]:
                self.last[i] = i
                i += 1
                continue
            var joined = self.text[i].copy()
            var depth = depth_change(self.text[i])
            var j = i
            while depth > 0:
                var k = j + 1
                while k < n and self.blank[k]:
                    k += 1
                if k >= n:
                    break
                var first = self.text[k].as_bytes()[0]
                if self.ind[k] <= self.ind[i] and first != 41 and first != 93 and first != 125:
                    break
                joined += " "
                joined += self.text[k]
                depth += depth_change(self.text[k])
                j = k
            self.last[i] = j
            self.stmt[i] = joined^
            i = j + 1

    def line_of(self, i: Int, at: Int) -> Int:
        """The line that holds position `at` of the statement that begins
        on line `i`."""
        var end = 0
        for k in range(i, self.last[i] + 1):
            if self.blank[k]:
                continue
            end += self.text[k].byte_length() + 1
            if at < end:
                return k
        return i

    def mentions(self, a: Int, b: Int, name: StringSpan) -> Bool:
        """Whether a line of [a, b) names `name`."""
        for k in range(a, b):
            if not self.blank[k] and find_word(self.code[k], name) != -1:
                return True
        return False

    def mentioned_later(self, j: Int, a: Int, name: StringSpan, loops: Bool) -> Bool:
        """Whether `name` is mentioned where the function, whose body
        begins on line `a`, may still go once the statement that begins on
        line `j` is done: on a later line, but not after a `return` or a
        `raise` (the statement itself, or one that ends a block it is in),
        nor in another branch of an `if` it is in. With `loops`, a
        statement in a loop that `name` was declared before counts as
        followed by itself: the loop may come round, so the value is kept
        until the loop is left."""
        if leaves(self.stmt[j]):
            return False
        var at = j
        var k = self.last[j] + 1
        while True:
            # The rest of the block `at` stands in, and what is inside it.
            while k < len(self.code) and (self.blank[k] or self.ind[k] >= self.ind[at]):
                if not self.blank[k]:
                    if find_word(self.code[k], name) != -1:
                        return True
                    if self.ind[k] == self.ind[at] and self.last[k] != -1 and leaves(self.stmt[k]):
                        return self.mentions(k, self.last[k] + 1, name)
                k += 1
            # Then what follows the statement that opened the block: for an
            # `if`, after its other branches.
            at = self.parent(at)
            if at < a:
                return False
            if loops and (self.text[at].startswith("for ") or self.text[at].startswith("while ")):
                var declared = False
                for d in range(at + 1, j):
                    if not self.blank[d] and declared_name(self.stmt[d]) == name:
                        declared = True
                if not declared:
                    return True
            while k < len(self.code) and (
                self.blank[k]
                or (self.ind[k] == self.ind[at] and (self.text[k].startswith("elif ") or self.text[k].startswith("else")))
            ):
                k = k + 1 if self.blank[k] else self.block_end(k)

    def signature(self, i: Int) -> String:
        """The whole signature of the `def` that line `i` opens."""
        var out = String()
        var j = i
        while j < len(self.code):
            if not self.blank[j]:
                out += self.text[j]
                if self.text[j].endswith(":"):
                    break
                out += " "
            j += 1
        return out^

    def block_end(self, i: Int) -> Int:
        """The first line after the block that line `i` opens."""
        var j = i + 1
        while j < len(self.code) and (self.blank[j] or self.ind[j] > self.ind[i]):
            j += 1
        return j

    def body_start(self, i: Int) -> Int:
        """The first line of the body of the `def` that line `i` opens: the
        line after the one that ends its signature (a signature may run over
        several lines, the last of them back at the `def`'s indentation)."""
        var j = i
        while j < len(self.code) and not self.text[j].endswith(":"):
            j += 1
            while j < len(self.code) and self.blank[j]:
                j += 1
        return j + 1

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


def is_name(s: String) -> Bool:
    """Whether `s` is one name and nothing else."""
    var n = s.byte_length()
    if n == 0 or (s.as_bytes()[0] >= 48 and s.as_bytes()[0] <= 57):
        return False
    return ident_starting_at(s, 0).byte_length() == n


def parameters(sig: String) -> List[String]:
    """The parameters of a signature, each as it is written."""
    var open = sig.find("(").or_else(-1)
    if open == -1:
        return List[String]()
    var close = matching_close(sig, open)
    if close == -1:
        return List[String]()
    return split_top(String(sig[byte=open + 1:close]), ",")


def parameter_name(param: String, mut taken: Bool) -> String:
    """The name of a parameter; `taken` says whether the function has the
    value to itself (`var x: T`, `owned x: T`) and so ends it."""
    taken = False
    for word in ["var ", "owned ", "mut ", "ref ", "out ", "read ", "deinit "]:
        if param.startswith(word):
            taken = word == "var " or word == "owned "
            return ident_starting_at(String(param[byte=word.byte_length():].strip()), 0)
    return ident_starting_at(param, 0)


struct Known(Movable):
    """What the `def`s of the files given say."""

    var returns: Dict[String, Int]
    """A name to 1 if every `def` of it returns an owner, 2 if none does, 3
    if they differ."""
    var helpers: Dict[String, Int]
    """A function that only returns the address of a parameter
    (`return Int(p.unsafe_ptr())`), to that parameter's place among the
    arguments (-1 if the `def`s of the name differ)."""

    def __init__(out self):
        self.returns = Dict[String, Int]()
        self.helpers = Dict[String, Int]()

    def learn(mut self, src: Source):
        for i in range(len(src.code)):
            if src.blank[i]:
                continue
            var name = def_name(src.text[i])
            if name.byte_length() == 0:
                continue
            var sig = src.signature(i)
            var type = String()
            var arrow = sig.rfind("->").or_else(-1)
            if arrow != -1:
                type = String(sig[byte=arrow + 2:].strip())
            var kind = 1 if names_an_owner(type) else 2
            self.returns[name.copy()] = self.returns.get(name, 0) | kind
            if ident_starting_at(type, 0) != "Int":
                continue
            var first = src.body_start(i)
            while first < len(src.code) and src.blank[first]:
                first += 1
            if first >= len(src.code) or not src.stmt[first].startswith("return Int("):
                continue
            var of = ident_starting_at(src.stmt[first], 11)
            if of.byte_length() == 0 or not src.stmt[first][byte=11 + of.byte_length():].startswith(".unsafe_ptr())"):
                continue
            var place = -1
            var at = 0
            for p in parameters(sig):
                var taken = False
                var pname = parameter_name(p, taken)
                if pname == "self":
                    continue
                if pname == of:
                    place = at
                at += 1
            if place == -1:
                continue
            var had = self.helpers.get(name, place)
            self.helpers[name.copy()] = place if had == place else -1

    def returns_owner(self, callee: String, all: Known) -> Bool:
        """Whether what `callee(...)` gives owns memory: a type that does,
        or a function every `def` of which returns one (this file's `def`s
        if it has any of the name, else all those given)."""
        if callee.byte_length() == 0:
            return False
        var first = callee.as_bytes()[0]
        if first >= 65 and first <= 90:
            return names_an_owner(callee)
        var kind = self.returns.get(callee, 0)
        if kind == 0:
            kind = all.returns.get(callee, 0)
        if kind == 0:
            return callee == "lower" or callee == "upper" or callee == "replace"
        return kind == 1

    def helper_place(self, callee: String, all: Known) -> Int:
        """Which argument `callee(...)` returns the address of (negative
        if it is not such a function), by this file's `def`s if it has
        any of the name."""
        if self.returns.get(callee, 0) != 0:
            return self.helpers.get(callee, -2)
        return all.helpers.get(callee, -2)


def owner_value(value: String, owners: List[String], here: Known, all: Known) -> Bool:
    """Whether a value owns memory, as far as its text and the `def`s
    known say."""
    var whole = String(value.strip())
    var skip = 0
    if whole.startswith("__await "):
        skip = 8
    elif whole.startswith("await "):
        skip = 6
    var v = String(whole[byte=skip:].strip())
    # `a if c else b`: either.
    var parts = split_top(v, " if ")
    if len(parts) == 2:
        var rest = split_top(parts[1], " else ")
        if len(rest) == 2:
            return owner_value(parts[0], owners, here, all) or owner_value(rest[1], owners, here, all)
    if v.endswith("^"):
        return String(v[byte=0:v.byte_length() - 1]) in owners
    if owner_built(v):
        return True
    return here.returns_owner(last_callee(v), all)


def root_of(name: String, views: Dict[String, String], owners: List[String]) -> String:
    """The owner that a view, or a view of a view, was made of ("" if it is
    not one the function owns)."""
    var at = name.copy()
    for _ in range(4):
        at = views.get(at, String())
        if at.byte_length() == 0 or at in owners:
            return at^
    return String()


struct Taken(Copyable, Movable):
    """An address a statement takes."""

    var name: String
    """The local it is the address of (for `_TEMPORARY`, what was called)."""
    var form: Int
    var at: Int
    """Where in the statement the taking begins, and where it ends."""
    var end: Int

    def __init__(out self, name: String, form: Int, at: Int, end: Int):
        self.name = name.copy()
        self.form = form
        self.at = at
        self.end = end


comptime _DIRECT = 0  # Int(x.unsafe_ptr())
comptime _MEMBER = 1  # Int(x.field.unsafe_ptr())
comptime _TEMPORARY = 2  # Int(make(n).unsafe_ptr())
comptime _OWN = 3  # Int(Pointer(to=x))
comptime _POINTER = 4  # Int(p), where var p = x.unsafe_ptr()
comptime _HELPER = 5  # addr(x), where addr returns Int(b.unsafe_ptr())


def addresses_taken(code: String, pointers: List[String], here: Known, all: Known) -> List[Taken]:
    """Every address a statement takes as an `Int`."""
    var out = List[Taken]()
    var b = code.as_bytes()
    var at = code.find(".unsafe_ptr())").or_else(-1)
    while at != -1:
        var open = matching_open(code, at + 13)
        if has_at(code, open - 3, "Int") and (open == 3 or not is_ident(b[open - 4])):
            var of = String(code[byte=open + 1:at])
            if is_name(of):
                out.append(Taken(of, _DIRECT, open - 3, at + 13))
            elif of.endswith(")"):
                var callee = last_callee(of)
                if callee.byte_length() > 0:
                    out.append(Taken(callee, _TEMPORARY, open - 3, at + 13))
            else:
                var members = True
                for c in of.as_bytes():
                    if not is_ident(c) and c != 46:
                        members = False
                var root = ident_starting_at(of, 0)
                if members and is_name(root):
                    out.append(Taken(root, _MEMBER, open - 3, at + 13))
        at = code.find(".unsafe_ptr())", at + 14).or_else(-1)
    var to = code.find("Int(Pointer(to=").or_else(-1)
    while to != -1:
        var name = ident_starting_at(code, to + 15)
        var end = to + 15 + name.byte_length()
        if name.byte_length() > 0 and has_at(code, end, "))"):
            out.append(Taken(name, _OWN, to, end + 1))
        to = code.find("Int(Pointer(to=", to + 15).or_else(-1)
    for p in pointers:
        var i = find_word(code, p)
        while i != -1:
            if has_at(code, i - 4, "Int(") and (i == 4 or not is_ident(b[i - 5])):
                var close = matching_close(code, i - 1)
                if close != -1:
                    out.append(Taken(p, _POINTER, i - 4, close))
            i = find_word(code, p, i + 1)
    var paren = code.find("(").or_else(-1)
    while paren != -1:
        var callee = ident_ending_at(code, paren)
        var place = here.helper_place(callee, all) if callee.byte_length() > 0 else -2
        if place >= 0:
            var close = matching_close(code, paren)
            if close != -1:
                var args = split_top(String(code[byte=paren + 1:close]), ",")
                if place < len(args) and is_name(args[place]):
                    out.append(Taken(args[place], _HELPER, paren - callee.byte_length(), close))
        paren = code.find("(", paren + 1).or_else(-1)
    return out^


def lint_addresses(src: Source, sig: String, a: Int, b: Int, here: Known, all: Known, mut problems: Int):
    """`last-use-address`, over the function whose signature is `sig` and
    whose body is lines [a, b): the address of a local taken where the
    local is last mentioned. One that outlives its statement (kept in a
    name, or handed to a task that runs later) or is the value's own
    (`Pointer(to=x)`: with no later use the stores that filled `x` may be
    dropped) is reported whatever the local is; one used inside its
    statement, when the local is seen to be an owner, or a view of one,
    and nothing that keeps the owner is mentioned again once the call has
    closed."""
    var locals = List[String]()
    var owners = List[String]()
    var not_owners = List[String]()
    var views = Dict[String, String]()
    var pointers = List[String]()
    for p in parameters(sig):
        var taken = False
        var name = parameter_name(p, taken)
        var colon = p.find(":").or_else(-1)
        if taken and name != "self" and colon != -1 and names_an_owner(String(p[byte=colon + 1:].strip())):
            locals.append(name.copy())
            owners.append(name^)
    for j in range(a, b):
        if src.blank[j] or src.last[j] == -1:
            continue
        ref t = src.stmt[j]
        var eq = t.find("=").or_else(-1)
        var value = String(t[byte=eq + 1:].strip()) if eq != -1 else String()
        if t.startswith("ref "):
            # A reference into a local is a view of it.
            var r = ident_starting_at(t, 4)
            var root = ident_starting_at(value, 0)
            if r.byte_length() > 0 and is_name(root) and root.byte_length() < value.byte_length():
                var next = value.as_bytes()[root.byte_length()]
                if next == 46 or next == 91:
                    views[r^] = root^
            continue
        var d = declared_name(t)
        if d.byte_length() > 0:
            if d not in locals:
                locals.append(d.copy())
            var head = String(t[byte=4 + d.byte_length():eq]) if eq != -1 else String(t[byte=4 + d.byte_length():])
            var colon = head.find(":").or_else(-1)
            if colon != -1:
                # A declared type says it.
                if names_an_owner(String(head[byte=colon + 1:].strip())):
                    if d not in owners:
                        owners.append(d.copy())
                elif d not in not_owners:
                    not_owners.append(d.copy())
            elif eq != -1 and d not in owners and owner_value(value, owners, here, all):
                owners.append(d.copy())
            if eq == -1:
                continue
            # A view of another local, or a typed pointer to it.
            var root = ident_starting_at(value, 0)
            var rest = String(value[byte=root.byte_length():])
            if is_name(root) and root.byte_length() > 0:
                if rest == ".as_bytes()":
                    views[d^] = root^
                elif rest.startswith(".unsafe_ptr()"):
                    pointers.append(d.copy())
                    views[d^] = root^
                elif rest.startswith("[") and matching_close(rest, 0) == rest.byte_length() - 1 and ":" in rest:
                    views[d^] = root^
                elif (root == "Span" or root == "StringSpan" or root == "StringSpan") and rest.endswith(")"):
                    # `Span(x)`, `Span[UInt8, _](x)`
                    var open = matching_close(rest, 0) + 1 if rest.startswith("[") else 0
                    if has_at(rest, open, "("):
                        var inner = String(rest[byte=open + 1:rest.byte_length() - 1])
                        if is_name(inner):
                            views[d^] = inner^
            continue
        # Declared on one line and given its value on another.
        var given = assigned_name(t)
        if given in locals and given not in owners and given not in not_owners:
            if String(t[byte=given.byte_length():].strip()).startswith("=") and owner_value(value, owners, here, all):
                owners.append(given.copy())
    for j in range(a, b):
        if src.blank[j] or src.last[j] == -1:
            continue
        var end = src.last[j]
        var quiet = False
        for k in range(j, end + 1):
            if src.quiet[k]:
                quiet = True
        if quiet:
            continue
        ref code = src.stmt[j]
        # What the statement gives a name to, if it is one that does.
        var value = String()
        if assigned_name(code).byte_length() > 0 or declared_name(code).byte_length() > 0:
            value = String(code[byte=code.find("=").or_else(-1) + 1:].strip())
        var spawned = "spawn(" in code
        for taken in addresses_taken(code, pointers, here, all):
            ref name = taken.name
            if taken.form == _TEMPORARY:
                if here.returns_owner(name, all):
                    print(
                        src.path, ":", src.line_of(j, taken.at) + 1, ": last-use-address: the address of what `", name,
                        "(...)` returned is taken, and nothing keeps that: give it a name, and keep it alive after (`_ = name^`)",
                        sep="",
                    )
                    problems += 1
                    break
                continue
            var root = root_of(name, views, owners)
            # An address that outlives its statement (kept in a name, or
            # given to a task) is reported whatever local it is the address
            # of, and so is a value's own; else an owner's, or that of a
            # view of an owner.
            var kept = value.startswith(String("Int(", name, ".unsafe_ptr())")) or value.startswith(
                String("Int(Pointer(to=", name, "))")
            )
            var outlives = (spawned or kept) and (taken.form == _DIRECT or taken.form == _OWN)
            if not ((outlives or taken.form == _OWN) and name in locals) and name not in owners and root.byte_length() == 0:
                continue
            # What keeps the memory: the local, and what it is a view of,
            # mentioned on a later line or (unless the address outlives the
            # statement) after the call the address went to has closed.
            var lives = src.mentioned_later(j, a, name, not outlives) or (
                root.byte_length() > 0 and src.mentioned_later(j, a, root, not outlives)
            )
            if not lives and not outlives:
                lives = mentioned_after_its_call(code, taken.end + 1, name) or (
                    root.byte_length() > 0 and mentioned_after_its_call(code, taken.end + 1, root)
                )
            if lives:
                continue
            if root.byte_length() > 0:
                print(
                    src.path, ":", src.line_of(j, taken.at) + 1, ": last-use-address: the address of `", name,
                    "`, which points into `", root, "`, is taken where both are last mentioned: keep `", root,
                    "` alive after (`_ = ", root, "^`)",
                    sep="",
                )
            else:
                print(
                    src.path, ":", src.line_of(j, taken.at) + 1, ": last-use-address: the address of `", name,
                    "` is taken where it is last mentioned: keep it alive after (`_ = ", name, "^`)",
                    sep="",
                )
            problems += 1
            break


def lint_file(src: Source, all: Known, mut problems: Int):
    var here = Known()
    here.learn(src)
    for i in range(len(src.code)):
        if src.blank[i] or def_name(src.text[i]).byte_length() == 0:
            continue
        var first = src.body_start(i)
        lint_addresses(
            src, src.signature(i), first, src.block_end(first - 1) if first - 1 < len(src.code) else first, here, all,
            problems,
        )


def walk(path: String, mut files: List[String]) raises:
    if isdir(path):
        for name in listdir(path):
            if name.startswith(".") or name == "crashers" or name == "build":
                continue
            walk(path + "/" + name, files)
    elif path.endswith(".mojo"):
        files.append(path)


def main() raises:
    var args = argv()
    var roots = List[String]()
    for i in range(1, len(args)):
        var arg = String(args[i])
        if arg == "-h" or arg == "--help":
            print("usage: lint [PATH...]   (last-use-address: see tools/lint.mojo; `# lint: ok` silences a line)")
            return
        if arg.startswith("-"):
            print("lint: no such option: ", arg, sep="")
            exit(2)
        roots.append(arg^)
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
    # Every file is read before any is judged: what a function returns is
    # known from its `def`, which may be in another file.
    var sources = List[Source]()
    var known = Known()
    for f in files:
        sources.append(Source(f))
        known.learn(sources[len(sources) - 1])
    var problems = 0
    for i in range(len(sources)):
        lint_file(sources[i], known, problems)
    if problems > 0:
        print(problems, "problem(s) in", len(files), "file(s)")
        exit(1)
    print("lint: ok (", len(files), " files)", sep="")
