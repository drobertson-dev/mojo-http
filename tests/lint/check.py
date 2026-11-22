"""tools/lint.mojo against tests/lint/cases.mojo.txt: every line marked
`want: E<n>` is reported with that code, and no other line is.

    python3 tests/lint/check.py LINT_BINARY [CASES]
"""
import re
import subprocess
import sys

lint = sys.argv[1]
cases = sys.argv[2] if len(sys.argv) > 2 else "tests/lint/cases.mojo.txt"
want = set()
with open(cases) as f:
    for number, line in enumerate(f, 1):
        m = re.search(r"#.*want: (E\d+)", line)
        if m:
            want.add((number, m.group(1)))
out = subprocess.run([lint, cases], capture_output=True, text=True).stdout
got = set()
for line in out.splitlines():
    m = re.match(r".*:(\d+): (E\d+) ", line)
    if m:
        got.add((int(m.group(1)), m.group(2)))
missed = sorted(want - got)
extra = sorted(got - want)
for number, code in missed:
    print("FAIL line %d: %s wanted, not reported" % (number, code))
for number, code in extra:
    print("FAIL line %d: %s reported, not wanted" % (number, code))
if missed or extra:
    sys.exit(1)
print("ok   lint cases: %d reported as wanted, nothing else (%s)" % (len(want), ", ".join(sorted({c for _, c in want}, key=lambda c: int(c[1:])))))
