"""Repository hygiene for tracked files (`pixi run check-repo`, and CI).

- no build outputs, environments or OS litter are tracked;
- no tracked text names a local home directory;
- local Markdown links and their #anchors resolve;
- every `pixi run TASK` in the documentation names a task in pixi.toml;
- no tracked file is unreasonably large.

Standard library only. Exits 1 and lists every problem found.
"""

import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
MAX_BYTES = 512 * 1024
# Recorded answers shared with mojo-native-http, kept whole.
LARGE_FIXTURES = {"tests/regex/corpus.jsonl"}
FORBIDDEN_PARTS = {".pixi", "build", "__pycache__", ".claude"}
FORBIDDEN_NAMES = {".DS_Store"}
HOME_PATH = re.compile(r"/(?:Users|home)/[A-Za-z0-9._-]+/")
LINK = re.compile(r"\[[^\]]*\]\(([^)\s]+)\)")
TASK_USE = re.compile(r"pixi run ([a-z0-9][a-z0-9-]*)")
COMMANDS = {"mojo", "mojo-patched", "sh", "bash", "env", "python", "python3", "go"}
"""Executables `pixi run` may name instead of a task."""
TEXT_SUFFIXES = {".md", ".mojo", ".py", ".sh", ".toml", ".txt", ".go", ".c", ".yml", ".yaml", ".json", ".html", ".css", ".log"}
INLINE_CODE = re.compile(r"`[^`]*`")


def prose(text):
    """Markdown lines outside fenced code (also inside quotes), with inline
    code removed (a span may wrap onto the next line)."""
    kept, in_code = [], False
    for line in text.splitlines():
        if line.lstrip("> \t").startswith("```"):
            in_code = not in_code
            kept.append("")
        else:
            kept.append("" if in_code else line)
    flat = INLINE_CODE.sub(lambda m: "\n" * m.group().count("\n"), "\n".join(kept))
    for n, line in enumerate(flat.split("\n"), 1):
        yield n, line


def tracked():
    out = subprocess.run(["git", "ls-files", "-z"], cwd=ROOT, capture_output=True, check=True).stdout
    return [pathlib.Path(p) for p in out.decode().split("\0") if p]


def slug(heading):
    """GitHub's anchor for a Markdown heading."""
    s = heading.strip().lower()
    s = re.sub(r"[^\w\- ]", "", s)
    return s.replace(" ", "-")


def anchors(path):
    found, seen = set(), {}
    in_code = False
    for line in path.read_text(encoding="utf-8").splitlines():
        if line.startswith("```"):
            in_code = not in_code
        if in_code:
            continue
        m = re.match(r"#{1,6}\s+(.*)", line)
        if m:
            base = slug(m.group(1))
            n = seen.get(base, 0)
            seen[base] = n + 1
            found.add(base if n == 0 else "%s-%d" % (base, n))
    return found


def tasks():
    names, in_tasks = set(), False
    for line in (ROOT / "pixi.toml").read_text().splitlines():
        if line.startswith("["):
            in_tasks = re.fullmatch(r"\[(feature\.[a-z0-9-]+\.)?tasks\]", line.strip()) is not None
            continue
        m = re.match(r"([a-z0-9][a-z0-9-]*)\s*=", line)
        if in_tasks and m:
            names.add(m.group(1))
    return names


def main():
    problems = []
    files = tracked()
    known = set(tasks())
    for rel in files:
        path = ROOT / rel
        if set(rel.parts) & FORBIDDEN_PARTS or rel.name in FORBIDDEN_NAMES:
            problems.append("%s: generated or local file is tracked" % rel)
            continue
        if not path.is_file():
            continue
        if path.stat().st_size > MAX_BYTES and rel.as_posix() not in LARGE_FIXTURES:
            problems.append("%s: %d bytes (limit %d)" % (rel, path.stat().st_size, MAX_BYTES))
        if path.suffix not in TEXT_SUFFIXES:
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        for n, line in enumerate(text.splitlines(), 1):
            if HOME_PATH.search(line):
                problems.append("%s:%d: names a local home directory" % (rel, n))
        if path.suffix != ".md":
            continue
        for n, line in enumerate(text.splitlines(), 1):
            for task in TASK_USE.findall(line):
                if task not in known and task not in COMMANDS:
                    problems.append("%s:%d: `pixi run %s` is not a task in pixi.toml" % (rel, n, task))
        for n, line in prose(text):
            for target in LINK.findall(line):
                if re.match(r"[a-z]+:", target) or target.startswith("<"):
                    continue  # a URL, mailto:, ...
                ref, _, anchor = target.partition("#")
                dest = path if not ref else (path.parent / ref).resolve()
                if not dest.exists():
                    problems.append("%s:%d: broken link %s" % (rel, n, target))
                elif anchor and dest.suffix == ".md" and anchor not in anchors(dest):
                    problems.append("%s:%d: no heading for #%s in %s" % (rel, n, anchor, dest.relative_to(ROOT)))
    for p in problems:
        print(p)
    print("check-repo: %s (%d tracked files)" % ("ok" if not problems else "%d problem(s)" % len(problems), len(files)))
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
