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
#       points at what somebody else keeps: one whose `var` line, or a
#       later plain assignment, builds it (`String(...)`,
#       `List[...](...)`, a list literal, a `.copy()`, any `Type(...)`
#       that is not a view or a pointer). A local mentioned again in the
#       same statement after the call that took its address has closed
#       (`read(Int(x.unsafe_ptr()), n) + len(x)`) lives through that call
#       and is not reported.
#
#       Known limits, all of them inside a statement: an owner that the
#       line does not show to be one is not reported (a function's or a
#       method's result, `var x = make(n)`, `String(...).lower()`; a
#       parameter taken `owned` or `var`); and a statement is one line to
#       the lint, so a mention on a call's continuation line counts as a
#       later one.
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
# strings and statements, and it doesn't know types, so it judges by name. A
# line that is right as it stands is silenced with a trailing `# lint: ok`.

from std.os.path import isdir
from std.sys import argv, exit

from mojo_http.platform.fs import list_dir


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


def builds_an_owner(stripped: String) -> Bool:
    """Whether a `var` line gives its name a value that owns memory, as far
    as the line says: a constructor call of a type that is not a view or a
    pointer (`String(...)`, `List[UInt8](...)`, `ByteBuf()`), a list
    literal, or a `.copy()`."""
    var eq = stripped.find("=")
    if eq == -1:
        return False
    var rhs = String(stripped[byte=eq + 1:].strip())
    if rhs.find(".copy()") != -1 or rhs.startswith("["):
        return True
    var name = ident_starting_at(rhs, 0)
    var n = name.byte_length()
    if n == 0 or n >= rhs.byte_length():
        return False
    var first = rhs.as_bytes()[0]
    var next = rhs.as_bytes()[n]
    if first < 65 or first > 90 or (next != 40 and next != 91):  # Type( or Type[
        return False
    if name == "Span" or name == "StringSpan" or name == "StringSlice" or name == "StaticString" or name == "Int":
        return False
    if name.endswith("Pointer") or name.endswith("Ptr"):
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


def assigns_an_owner(stripped: String) -> Bool:
    """Whether a statement is a plain assignment (`name = ...`, not
    `name += ...`) of a value that owns memory (`builds_an_owner`)."""
    var name = assigned_name(stripped)
    if name.byte_length() == 0:
        return False
    if not String(stripped[byte=name.byte_length():].strip()).startswith("="):
        return False
    return builds_an_owner(stripped)


def mentioned_after_its_call(code: String, at: Int, name: StringSpan) -> Bool:
    """Whether `name` is mentioned again on the line after the outermost
    call that holds position `at` has closed: it then lives through every
    call the address taken at `at` can have gone to. False where `at` is in
    no call, or the call does not close on this line."""
    var b = code.as_bytes()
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
            depth += 1
        elif c == 41 or c == 93 or c == 125:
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

    def __init__(out self, path: String) raises:
        self.path = path.copy()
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
    """`last-use-address`, over the function whose body is lines [a, b):
    the address of a local taken where the local is last mentioned. One
    that outlives its statement (kept in a name, or handed to a task that
    runs later) or is the value's own (`Pointer(to=x)`: with no later use
    the stores that filled `x` may be dropped) is reported whatever the
    local is; one used inside its statement, when the local is seen to be
    an owner and is not mentioned again once the call has closed."""
    var locals = List[String]()
    var owners = List[String]()
    for j in range(a, b):
        if src.blank[j]:
            continue
        var d = declared_name(src.text[j])
        if d.byte_length() > 0:
            if builds_an_owner(src.text[j]) and d not in owners:
                owners.append(d.copy())
            if d not in locals:
                locals.append(d^)
            continue
        # Declared on one line and given its value on another.
        var given = assigned_name(src.text[j])
        if given in locals and given not in owners and assigns_an_owner(src.text[j]):
            owners.append(given.copy())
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
            # An owner's address is dead inside the statement too: the
            # owner is destroyed before the call that receives it runs,
            # unless the statement mentions it again after that call.
            if not (kept or spawned or of_value):
                if name not in owners or mentioned_after_its_call(code, after, name):
                    continue
            var later = False
            for k in range(j + 1, b):
                if not src.blank[k] and find_word(src.code[k], name) != -1:
                    later = True
                    break
            if not later:
                print(
                    src.path, ":", j + 1, ": last-use-address: the address of `", name,
                    "` is taken where it is last mentioned: keep it alive after (`_ = ", name, "^`)",
                    sep="",
                )
                problems += 1
                break


def lint_file(path: String, mut problems: Int) raises:
    var src = Source(path)
    for i in range(len(src.code)):
        if src.blank[i] or def_name(src.text[i]).byte_length() == 0:
            continue
        var first = src.body_start(i)
        lint_addresses(src, first, src.block_end(first - 1) if first - 1 < len(src.code) else first, problems)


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
    var problems = 0
    for f in files:
        lint_file(f, problems)
    if problems > 0:
        print(problems, "problem(s) in", len(files), "file(s)")
        exit(1)
    print("lint: ok (", len(files), " files)", sep="")
