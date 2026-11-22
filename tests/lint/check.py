"""tools/lint.mojo against tests/lint/cases.mojo.txt: every line marked
`want: E<n>` is reported with that code, and no other line is.

    python3 tests/lint/check.py LINT_BINARY [CASES] [--toolchain patched]

With `--toolchain patched` the lint is run for the patched toolchain, and
what is wanted is only the rules that hold there (`KEPT_ON_PATCHED`,
stated here on its own account: the lint's table is what is under test).
"""
import re
import subprocess
import sys

KEPT_ON_PATCHED = {"E5"}

arguments = sys.argv[1:]
patched = False
if "--toolchain" in arguments:
    at = arguments.index("--toolchain")
    patched = arguments[at + 1] == "patched"
    del arguments[at:at + 2]
sys.argv[1:] = arguments
lint = sys.argv[1]
cases = sys.argv[2] if len(sys.argv) > 2 else "tests/lint/cases.mojo.txt"
want = set()
with open(cases) as f:
    for number, line in enumerate(f, 1):
        m = re.search(r"#.*want: (E\d+)", line)
        if m and (not patched or m.group(1) in KEPT_ON_PATCHED):
            want.add((number, m.group(1)))
command = [lint, "--toolchain", "patched" if patched else "stock", cases]
out = subprocess.run(command, capture_output=True, text=True).stdout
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
print("ok   lint cases%s: %d reported as wanted, nothing else (%s)" % (
    " for the patched toolchain" if patched else "", len(want),
    ", ".join(sorted({c for _, c in want}, key=lambda c: int(c[1:])))))
