#!/usr/bin/env python3
"""What a Mojo program in this repository is built from, as one key.

    python3 tests/buildkey.py keys OUT FILE...   OUT/NAME.key.want for each
    python3 tests/buildkey.py why FILE           the sources FILE is built from
    python3 tests/buildkey.py reached [PATH...]  the test programs built from these
                                                 files (none given: what git says
                                                 has changed)
    python3 tests/buildkey.py prove [FILTER]     check the rule against the compiler

`tests/run.sh` builds a test program only when its key has changed since
the build it still has. The key covers everything the binary is made of:

- the sources: the program and every Mojo file it imports, directly or
  through another, by content (`sources`);
- the compiler: where it is, and each file of its tree by size and time,
  so a toolchain rebuilt in place, or one on trial (MOJO_HTTP_TOOLCHAIN),
  is another compiler;
- the flags, the checkout's place, and the locks of what is linked
  (pixi.lock: libcrypto; toolchain/sanitizer.lock: the sanitizer's
  runtime);
- this file.

The sources are found by reading import statements, which is not the
compiler's own answer, so two things hold it to the compiler's.

The rule errs on the side of more wherever it can: every import statement
of a module counts, inside a function or a docstring's example too; a
name imported from a package brings the module of that name if there is
one, and everything the package's `__init__.mojo` imports; `import a.b`
brings what every package on the way imports; and an import that can't
be placed makes the program depend on every Mojo file in the repository.
One thing it takes from the compiler as it is: a package that is only on
the way to a module (`from a.b.c import x` passes `a` and `a.b`) has its
`__init__.mojo` read, and that file is a source, but what that file
imports is not loaded for it (Mojo 1.2 looks a package's names up when
one is asked for). Without that, a test of the head parser would count
the HTTP/2 server among its sources because the two share a package.

`prove` checks all of it against the compiler: it builds each test
program from a copy of the tree in which every Mojo file outside the
program's sources has been made unreadable as Mojo, so a build that
succeeds read none of them; and first it withholds one source of one
program, which must fail. A proof is good for the compiler and the tool
it was made with: it leaves a stamp (build/buildkey.proved), and `keys`
writes nothing without the stamp of the compiler and tool at hand. So a
new compiler, or a change here, builds everything until it is proved.

No key is written when anything here fails, and then everything is built.
"""

import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FROM = re.compile(r"^\s*from\s+(\.*)([\w.]*)\s+import\s+(.*)$")
IMPORT = re.compile(r"^\s*import\s+([\w.]+(?:\s+as\s+\w+)?(?:\s*,\s*[\w.]+(?:\s+as\s+\w+)?)*)\s*$")
NOT_MOJO = "this file is outside the build key of the program being built\n"


class Unplaced(Exception):
    """An import of something in the repository that no file answers to."""


def statements(path):
    """The import statements of a file: (dots, module, names) for `from`,
    (0, module, None) for `import`. Comments are dropped; a parenthesized
    list is read to its end."""
    with open(path, encoding="utf-8", errors="replace") as f:
        text = f.read().replace("\\\n", " ")  # a statement carried over a line's end
    lines = [part for line in text.split("\n") for part in line.split("#", 1)[0].split(";")]
    out = []
    i = 0
    while i < len(lines):
        line = lines[i]
        i += 1
        m = FROM.match(line)
        if m:
            rest = m.group(3)
            if "(" in rest and ")" not in rest:
                while i < len(lines) and ")" not in lines[i]:
                    rest += " " + lines[i]
                    i += 1
                if i < len(lines):
                    rest += " " + lines[i]
                    i += 1
            names = [n.split(" as ")[0].strip() for n in rest.replace("(", " ").replace(")", " ").split(",")]
            out.append((len(m.group(1)), m.group(2), [n for n in names if n]))
            continue
        m = IMPORT.match(line)
        if m:
            for one in m.group(1).split(","):
                out.append((0, one.split(" as ")[0].strip(), None))
    return out


def walk(base, parts, read, followed, all_followed=False):
    """Follow `parts` down from the directory `base`: each package's
    `__init__.mojo` on the way goes to `read` (to `followed` with
    `all_followed`), the module at the end to `followed`. The directory the
    walk ended in if it ended on a package, None if on a module file, and
    False if a part isn't there."""
    for k, part in enumerate(parts):
        package = os.path.join(base, part)
        if os.path.isfile(os.path.join(package, "__init__.mojo")):
            (followed if all_followed else read).add(os.path.join(package, "__init__.mojo"))
            base = package
        elif os.path.isfile(package + ".mojo") and k == len(parts) - 1:
            followed.add(package + ".mojo")
            return None
        else:
            return False
    return base


def imported(path, main_dir):
    """The files `path`'s imports name: those whose own imports count too
    (`followed`), and the `__init__.mojo` of packages that are only on the
    way to a module, which are read and no more (module docs)."""
    read = set()
    followed = set()
    here = os.path.dirname(path)
    for dots, module, names in statements(path):
        parts = [p for p in module.split(".") if p]
        ends = []
        if dots:
            base = here
            for _ in range(dots - 1):
                base = os.path.dirname(base)
            if os.path.isfile(os.path.join(base, "__init__.mojo")):
                read.add(os.path.join(base, "__init__.mojo"))
            ended = walk(base, parts, read, followed)
            if ended is False:
                raise Unplaced(f"{os.path.relpath(path, ROOT)}: from {'.' * dots}{module}")
            ends.append(ended)
        else:
            # The search path: the repository (`-I`), the program's own
            # directory, and the importing file's. Every place that has it
            # counts: which one the compiler takes is not decided here.
            for base in dict.fromkeys((ROOT, main_dir, here)):
                first = os.path.join(base, parts[0])
                if os.path.isfile(first + ".mojo") or os.path.isfile(os.path.join(first, "__init__.mojo")):
                    ended = walk(base, parts, read, followed, all_followed=names is None)
                    if ended is False:
                        raise Unplaced(f"{os.path.relpath(path, ROOT)}: {module}")
                    ends.append(ended)
            # In none of them: the compiler's own (std), or prose.
        for ended in ends:
            if ended and names is not None:
                # Names imported from a package: whatever its `__init__.mojo`
                # imports may be what they are, and a name may be a module.
                if os.path.isfile(os.path.join(ended, "__init__.mojo")):
                    followed.add(os.path.join(ended, "__init__.mojo"))
                for name in names:
                    walk(ended, [name], read, followed)
    return read - followed, followed


def every_source():
    """Every Mojo file of the repository (not what is built or installed
    into it)."""
    out = set()
    for d, dirs, files in os.walk(ROOT):
        dirs[:] = [x for x in dirs if not x.startswith(".") and not (d == ROOT and x == "build")]
        out.update(os.path.join(d, f) for f in files if f.endswith(".mojo"))
    return out


_direct = {}


def sources(program):
    """The Mojo files `program` is built from, itself included; and why
    not, if an import couldn't be placed (then: every Mojo file)."""
    program = os.path.abspath(program)
    main_dir = os.path.dirname(program)
    seen = {program}
    only_read = set()
    todo = [program]
    try:
        while todo:
            path = todo.pop()
            if (path, main_dir) not in _direct:
                _direct[(path, main_dir)] = imported(path, main_dir)
            read, followed = _direct[(path, main_dir)]
            only_read |= read
            for dep in followed:
                if dep not in seen:
                    seen.add(dep)
                    todo.append(dep)
    except Unplaced as e:
        return every_source() | {program}, str(e)
    return seen | only_read, ""


def file_hash(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def compiler():
    """The compiler `tests/run.sh` will run, as text that changes when it
    does: its tree, file by file."""
    exe = shutil.which(os.environ.get("MOJO") or "mojo")
    if not exe:
        raise RuntimeError("no compiler on PATH")
    exe = os.path.realpath(exe)
    text = ["exe " + exe]
    trees = []
    # toolchain/bin/mojo runs the toolchain this names, when it is set.
    on_trial = os.environ.get("MOJO_HTTP_TOOLCHAIN")
    if on_trial:
        trees.append(on_trial)
    wrapper = os.path.join(ROOT, "toolchain", "bin", "mojo")
    if os.path.exists(wrapper) and os.path.samefile(exe, wrapper):
        text.append("wrapper " + file_hash(wrapper))
        if not on_trial:
            system = {
                ("Linux", "x86_64"): "linux-64",
                ("Linux", "aarch64"): "linux-aarch64",
                ("Darwin", "arm64"): "osx-arm64",
            }.get((platform.system(), platform.machine()))
            with open(os.path.join(ROOT, "toolchain", "dist.lock.json")) as f:
                archive = json.load(f)["archives"][system]["archive"]
            trees.append(os.path.join(ROOT, "build", "toolchain", "installed", archive[: -len(".tar.xz")]))
    else:
        trees.append(os.path.dirname(os.path.dirname(exe)))
    for tree in trees:
        if not os.path.isfile(os.path.join(tree, "bin", "mojo")):
            raise RuntimeError(f"no compiler at {tree}")
        text.append("tree " + os.path.realpath(tree))
        for d, dirs, files in os.walk(tree):
            dirs.sort()
            for name in sorted(files):
                path = os.path.join(d, name)
                s = os.lstat(path)
                text.append(f"{os.path.relpath(path, tree)} {s.st_size} {s.st_mtime_ns}")
    return "\n".join(text)


def common():
    """What every program's key has in it."""
    parts = [
        "format 1",
        "tool " + file_hash(os.path.abspath(__file__)),
        "root " + ROOT,
        "flags " + os.environ.get("MOJO_FLAGS", ""),
        compiler(),
    ]
    for lock in ("pixi.lock", os.path.join("toolchain", "sanitizer.lock")):
        path = os.path.join(ROOT, lock)
        parts.append(f"{lock} {file_hash(path) if os.path.isfile(path) else 'none'}")
    return "\n".join(parts)


_hashes = {}


def key(program, shared):
    files, _ = sources(program)
    h = hashlib.sha256(shared.encode())
    for path in sorted(files):
        if path not in _hashes:
            _hashes[path] = file_hash(path)
        h.update(f"\n{os.path.relpath(path, ROOT)} {_hashes[path]}".encode())
    return h.hexdigest()


def name_of(program):
    """`tests/run.sh`'s name for a program's files."""
    return re.sub(r"\.mojo$", "", os.path.relpath(os.path.abspath(program), ROOT).replace(os.sep, "_"))


PROVED = os.path.join(ROOT, "build", "buildkey.proved")


def stamp():
    """What a proof is good for: this file and the compiler."""
    return hashlib.sha256(f"{file_hash(os.path.abspath(__file__))}\n{compiler()}".encode()).hexdigest()


def proved():
    try:
        with open(PROVED) as f:
            return stamp() in f.read().split()
    except OSError:
        return False


def write_keys(out, programs):
    """A key for each program, if the rule has been proved for this
    compiler; else nothing, and `tests/run.sh` builds them all."""
    if not proved():
        print("buildkey: not proved for this compiler and tool (python3 tests/buildkey.py prove): every build is made")
        return False
    shared = common()
    for program in programs:
        want = os.path.join(out, name_of(program) + ".key.want")
        with open(want + ".tmp", "w") as f:
            f.write(key(program, shared) + "\n")
        os.replace(want + ".tmp", want)
    return True


def test_programs(pattern=""):
    return sorted(
        os.path.join(d, f)
        for d, _, files in os.walk(os.path.join(ROOT, "tests"))
        for f in files
        if f.startswith("test_") and f.endswith(".mojo") and pattern in os.path.join(d, f)
    )


def reached(paths):
    """The test programs a change to `paths` can reach: those built from
    one of them, and those beside a changed file that isn't Mojo (a
    fixture is read when its test runs). What can't be judged this way (a
    script, a lock) is named on stderr: it may reach everything."""
    if not paths:
        listed = subprocess.run(
            ["git", "-C", ROOT, "status", "--porcelain", "--untracked-files=all"], stdout=subprocess.PIPE, text=True, check=True
        ).stdout.splitlines()
        paths = [line[3:].split(" -> ")[-1].strip('"') for line in listed]
    changed = {os.path.abspath(os.path.join(ROOT, p)) for p in paths}
    mojo = {p for p in changed if p.endswith(".mojo")}
    beside = {os.path.dirname(p) for p in changed - mojo if os.path.relpath(p, ROOT).startswith("tests" + os.sep)}
    unjudged = sorted(
        os.path.relpath(p, ROOT)
        for p in changed - mojo
        if not os.path.relpath(p, ROOT).startswith("tests" + os.sep) and not p.endswith(".md")
    )
    out = []
    for program in test_programs():
        files, _ = sources(program)
        if files & mojo or any((os.path.dirname(program) + os.sep).startswith(d + os.sep) for d in beside):
            out.append(os.path.relpath(program, ROOT))
    if unjudged:
        print("buildkey: not judged, may reach every test: " + " ".join(unjudged), file=sys.stderr)
    return out


def why(program):
    files, unplaced = sources(program)
    if unplaced:
        print(f"an import that couldn't be placed ({unplaced}): every Mojo file counts")
    for path in sorted(files):
        print(os.path.relpath(path, ROOT))
    print(f"{len(files)} files")


def prove_one(program, scratch, withheld=None):
    """Build `program` from a tree in which only its sources are Mojo
    (and `withheld`, one of them, is not)."""
    files, unplaced = sources(program)
    files = files - {withheld}
    tree = tempfile.mkdtemp(prefix="tree-", dir=scratch)
    for path in every_source() | files:
        to = os.path.join(tree, os.path.relpath(path, ROOT))
        os.makedirs(os.path.dirname(to), exist_ok=True)
        if path in files:
            shutil.copyfile(path, to)
        else:
            with open(to, "w") as f:
                f.write(NOT_MOJO)
    flags = os.environ.get("MOJO_FLAGS", "").split()
    prefix = os.environ.get("CONDA_PREFIX")
    if prefix:
        flags += ["-Xlinker", f"-L{prefix}/lib", "-Xlinker", "-lcrypto-awslc"]
    target = os.path.join(tree, os.path.relpath(os.path.abspath(program), ROOT))
    done = subprocess.run(
        [os.environ.get("MOJO") or "mojo", "build", *flags, "-I", tree, target, "-o", os.path.join(tree, "program")],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    shutil.rmtree(tree, ignore_errors=True)
    return done.returncode == 0, len(files), unplaced, done.stdout


def prove(pattern):
    """Module docs. With no pattern, and every program built, the stamp."""
    from concurrent.futures import ThreadPoolExecutor

    programs = test_programs(pattern)
    scratch = tempfile.mkdtemp(prefix="buildkey-prove-")
    jobs = int(os.environ.get("TEST_JOBS") or max(1, (os.cpu_count() or 2) // 2))
    # The control: a source withheld must be missed, or a build that
    # succeeds below shows nothing. The sources are more than the compiler
    # reads (it loads a module when a name of it is used), so the one
    # withheld is a module the program itself imports from, and the first
    # of those that is missed will do.
    missed = None
    control = None
    for control in programs:
        main = os.path.abspath(control)
        for withheld in sorted(imported(main, os.path.dirname(main))[1]):
            if not prove_one(control, scratch, withheld)[0]:
                missed = withheld
                break
        break
    if missed is None:
        print("control FAILED: " + (f"{os.path.relpath(control, ROOT)} was built without each module it imports from" if control else "no test program"))
        return False
    print(f"control: without {os.path.relpath(missed, ROOT)}, {os.path.relpath(control, ROOT)} is not built")
    failed = 0
    with ThreadPoolExecutor(jobs) as pool:
        for program, (ok, count, unplaced, output) in zip(programs, pool.map(lambda p: prove_one(p, scratch), programs)):
            rel = os.path.relpath(program, ROOT)
            if ok:
                print(f"ok   {rel}: built from its {count} sources alone" + (" (every file: " + unplaced + ")" if unplaced else ""))
            else:
                failed += 1
                print(f"FAIL {rel}: not built from its {count} sources alone")
                print("\n".join("     " + line for line in output.splitlines()[:8]))
    shutil.rmtree(scratch, ignore_errors=True)
    print(f"== {len(programs) - failed}/{len(programs)} programs are built from the sources their key covers")
    if failed == 0 and not pattern:
        os.makedirs(os.path.dirname(PROVED), exist_ok=True)
        with open(PROVED, "a") as f:
            f.write(stamp() + "\n")
        print(f"== proved for this compiler and tool ({os.path.relpath(PROVED, ROOT)})")
    return failed == 0


def main(argv):
    if len(argv) >= 3 and argv[1] == "keys":
        return 0 if write_keys(argv[2], argv[3:]) else 1
    elif len(argv) == 3 and argv[1] == "why":
        why(argv[2])
    elif len(argv) >= 2 and argv[1] == "reached":
        print("\n".join(reached(argv[2:])))
    elif len(argv) in (2, 3) and argv[1] == "prove":
        return 0 if prove(argv[2] if len(argv) == 3 else "") else 1
    else:
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
