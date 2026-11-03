# Project lint for Mojo async hazards (see docs/ASYNC-ENVELOPE.md).
# Usage: mojo run -I . tools/lint.mojo [paths...]
#
#   E1  `__await` inside a `for` loop body (silently miscompiled; use `while`)
#   E2  `@no_inline` on an `__async def` (non-inlined awaited children are broken)
#
# Both spellings are recognised: `__async`/`__await` (Mojo 1.2+) and the bare
# `async`/`await` that 1.2 still accepts with a warning.
#
# Line-based and indentation-driven: it does not parse Mojo, so it can be
# fooled by multi-line strings, but it has no false negatives on normal code.
# Silence a line with a trailing `# lint: ok`. Run from the repository root
# with `-I .` (pixi run lint), for mojo_http.platform.fs.

from std.os.path import isdir
from std.sys import argv, exit

from mojo_http.platform.fs import list_dir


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


def is_blank_or_comment(stripped: StringSpan) -> Bool:
    return stripped.byte_length() == 0 or stripped.startswith("#")


def _keyword_at(s: String, word: StringSpan) -> Bool:
    """`word` followed by a space, starting the line or after space/(/=."""
    var i = s.find(word)
    while i != -1:
        if i == 0:
            return True
        var prev = s.as_bytes()[i - 1]
        if prev == UInt8(ord(" ")) or prev == UInt8(ord("(")) or prev == UInt8(ord("=")):
            return True
        i = s.find(word, i + 1)
    return False


def has_await(code: StringSpan) -> Bool:
    # Cheap tokenisation, both spellings of the keyword.
    var s = String(code)
    return _keyword_at(s, "__await ") or _keyword_at(s, "await ")


def strip_comment(line: String) -> String:
    var hash = line.find("#")
    if hash == -1:
        return line
    return String(line[byte=0:hash])


def lint_file(path: String, mut problems: Int) raises:
    var text: String
    with open(path, "r") as f:
        text = f.read()
    var lines = text.split("\n")
    var for_stack = List[Int]()  # indentation of enclosing runtime `for`s
    var prev_no_inline = False
    var lineno = 0
    for raw in lines:
        lineno += 1
        var line = String(raw)
        var stripped = String(line.strip())
        if is_blank_or_comment(stripped):
            continue
        var ind = indent_of(line)
        while len(for_stack) > 0 and ind <= for_stack[len(for_stack) - 1]:
            _ = for_stack.pop()
        var code = strip_comment(line)
        var suppressed = line.find("# lint: ok") != -1
        if len(for_stack) > 0 and has_await(code) and not suppressed:
            print(path, ":", lineno, ": E1 `__await` inside a `for` loop (use `while`)", sep="")
            problems += 1
        var is_async = stripped.startswith("__async def") or stripped.startswith("async def")
        if prev_no_inline and is_async and not suppressed:
            print(path, ":", lineno, ": E2 `@no_inline` on an `__async def`", sep="")
            problems += 1
        prev_no_inline = stripped.startswith("@no_inline")
        if stripped.startswith("for ") and stripped.endswith(":"):
            for_stack.append(ind)


def walk(path: String, mut files: List[String]) raises:
    if isdir(path):
        for name in list_dir(path):  # not std.os.listdir (finding R15)
            if name.startswith(".") or name == "crashers":
                continue
            walk(path + "/" + name, files)
    elif path.endswith(".mojo"):
        files.append(path)


def main() raises:
    var args = argv()
    var roots = List[String]()
    var i = 1
    while i < len(args):
        roots.append(String(args[i]))
        i += 1
    if len(roots) == 0:
        roots = ["mojo_http", "tests", "bench", "examples"]
    var files = List[String]()
    for r in roots:
        if isdir(r) or r.endswith(".mojo"):
            walk(r, files)
    var problems = 0
    for f in files:
        lint_file(f, problems)
    if problems > 0:
        print(problems, "problem(s) in", len(files), "file(s)")
        exit(1)
    print("lint: ok (", len(files), " files)", sep="")
