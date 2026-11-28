# EXPECT: compiler crash (no message of its own)
# FIXED: c16 0
# (Mojo 1.2.0, found 2026-11-21.) A counting `while` whose step is a
# constant zero: `while i < 3: ...; i += step` with `step = 0`. The loop is
# turned into a counted loop, and the count of its passes is the distance to
# the bound divided by the step. Synchronous code, nothing else needed. The
# same pass as probes p23 to p25 (upstream report 11); the toolchain's
# patch 0035 fixes it. If this builds, expect "c16 0": the test fails at
# once, so the loop makes no pass.
def passes() -> Int:
    var seen = List[Int]()
    var i = 5
    var step = 0
    while i < 3:
        seen.append(i)
        i += step
    return len(seen)


def main():
    print("c16", passes())
