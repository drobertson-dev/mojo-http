"""List `tail call`s that receive an address of the caller's stack (probes/p31).

LLVM's `tail` marker promises the callee doesn't access the caller's
allocas; Mojo 1.2 sets it on calls that do get such addresses (directly,
through GEPs, or cast to integers), and the optimizer then drops stores
into those allocas or forwards stale values. Reads unoptimized IR from
`mojo build --emit llvm` and prints each such call site by function.

    python3 tools/tail_alloca_scan.py build/x.ll [function-name-substring]
"""
import re
import sys


def scan(text, only=""):
    found = {}
    for fn in re.finditer(r"^define [^\n]*@\"?([^\"(]+)[^\n]*\{\n(.*?)\n\}", text, re.S | re.M):
        name, body = fn.group(1), fn.group(2)
        if only and only not in name:
            continue
        derived = set(re.findall(r"(%\d+) = alloca", body))
        if not derived:
            continue
        # Values derived from allocas: GEPs, casts, ptrtoint, adds on those.
        changed = True
        lines = body.split("\n")
        while changed:
            changed = False
            for line in lines:
                m = re.match(r"\s*(%\d+) = (getelementptr|ptrtoint|bitcast|add|or|inttoptr)\b(.*)", line)
                if m and m.group(1) not in derived:
                    if any(v in derived for v in re.findall(r"(%\d+)", m.group(3))):
                        derived.add(m.group(1))
                        changed = True
        for line in lines:
            if "tail call" not in line or "@llvm." in line:
                continue
            args = line[line.index("(", line.index("@")) :] if "@" in line else line
            if any(v in derived for v in re.findall(r"(%\d+)", args)):
                callee = re.search(r"@\"?([^\"(]+)", line)
                found.setdefault(name, []).append(callee.group(1) if callee else "?")
    return found


def main():
    text = open(sys.argv[1]).read()
    only = sys.argv[2] if len(sys.argv) > 2 else ""
    found = scan(text, only)
    total = 0
    for name in sorted(found):
        calls = found[name]
        total += len(calls)
        print(f"{len(calls):3d}  {name}")
        for c in sorted(set(calls)):
            print(f"       -> {c}")
    print(f"== {total} tail call(s) passing caller stack addresses, in {len(found)} function(s)")


if __name__ == "__main__":
    main()
