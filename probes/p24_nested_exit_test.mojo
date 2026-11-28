# Probe 24: a loop whose one exit test sits inside another branch.
# STOCK: no build
#
# Synchronous code. `while True:` with a counter stepped by one, and its only
# `break` under a `<` test of that counter which is itself under another
# `if`. Mojo 1.2.0 takes the inner test for the loop's bound and leaves an
# `if` with an empty branch behind: the build fails with "'sccp' can only be
# run on operations with all single block regions" (upstream report 11, the
# same pass as probe 23). The toolchain's patch 0035 fixes it.


@no_inline
def run(limit: Int, gate: Int) -> Int:
    var i = 0
    var work = 0
    while True:
        if work >= gate:
            if i < limit:
                pass
            else:
                break
        work += 1
        i += 1
    return work


def main():
    var a = run(3, 10)
    print("gate above the limit:", a, "expect 10 ->", "OK" if a == 10 else "BROKEN")
    var b = run(10, 3)
    print("limit above the gate:", b, "expect 10 ->", "OK" if b == 10 else "BROKEN")
