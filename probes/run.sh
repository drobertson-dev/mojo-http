#!/bin/sh
# Rebuild and run every probe; re-run after any toolchain bump. Crashers are
# expected NOT to build on the pinned release; a crasher that starts building
# is good news (check its output: it should also run correctly) and means the
# envelope in docs/ASYNC-ENVELOPE.md can widen. A crasher that builds is run,
# and where its file says what a fixed compiler's program prints
# (`# FIXED: text`), anything else is WRONG and fails this script: a build
# that succeeds with the wrong answer is worse than one that fails. A
# crasher's build is stopped after CRASHER_BUILD_S seconds (300): some of
# them never finish.
#
# This script fails (exit 1) on what it didn't expect. PROBES_LANE says what
# to expect of the `p*` probes:
#   stock (the default): each builds and exits 0, except where its file says
#     what the pinned release does instead (`# STOCK: no build`, `# STOCK: no
#     finish`). Their wrong answers (`BROKEN` lines) are the release's known
#     ones and aren't counted.
#   candidate (`scripts/candidate.sh`): each builds, exits 0 and prints no
#     `BROKEN` line. No exceptions.
# MOJO selects the compiler (default: `mojo` on PATH). Paths are absolute so
# directory-changing launcher scripts work.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MOJO=${MOJO:-mojo}
OUT=${OUT:-${TMPDIR:-/tmp}/mojo-http-probes}
mkdir -p "$OUT"
cd "$ROOT/probes" || exit 1

run_with_timeout() {
    perl -e 'alarm shift; exec @ARGV' "$@"
}

LANE=${PROBES_LANE:-stock}
bad=0
echo "== probes (expected to build and run; lane: $LANE)"
for f in p*.mojo; do
    name=${f%.mojo}
    known=""
    [ "$LANE" = stock ] && known=$(sed -n 's/^# STOCK: //p' "$f" | head -1)
    rm -f "$OUT/$name"
    if run_with_timeout 300 "$MOJO" build "$ROOT/probes/$f" -o "$OUT/$name" >"$OUT/$name.log" 2>&1 && [ -x "$OUT/$name" ]; then
        printf '%-28s ' "$name"
        run_with_timeout 60 "$OUT/$name" >"$OUT/$name.out" 2>&1
        rc=$?
        if [ $rc -eq 0 ]; then
            if [ "$LANE" = candidate ] && grep -q "BROKEN" "$OUT/$name.out"; then
                echo "ran, with a WRONG answer"
                bad=$((bad + 1))
            else
                echo "ran ok"
            fi
        elif [ "$known" = "no finish" ] && { [ $rc -eq 142 ] || [ $rc -eq 14 ]; }; then
            echo "EXIT $rc (doesn't finish, as known on the pinned release)"
        else
            echo "EXIT $rc"
            bad=$((bad + 1))
        fi
        sed 's/^/    /' "$OUT/$name.out" | tail -8
    elif [ "$known" = "no build" ]; then
        printf '%-28s BUILD FAILED, as known on the pinned release (see %s)\n' "$name" "$OUT/$name.log"
    else
        printf '%-28s BUILD FAILED (see %s)\n' "$name" "$OUT/$name.log"
        bad=$((bad + 1))
    fi
done

echo "== crashers (expected to FAIL to build on the pinned release)"
cd "$ROOT/probes/crashers" || exit 1
wrong=0
for f in c*.mojo; do
    name=${f%.mojo}
    expect=$(sed -n 's/^# EXPECT: //p' "$f" | head -1)
    fixed=$(sed -n 's/^# FIXED: //p' "$f" | head -1)
    rm -f "$OUT/$name"
    run_with_timeout "${CRASHER_BUILD_S:-300}" "$MOJO" build -I "$ROOT/probes/crashers" -I "$ROOT" "$ROOT/probes/crashers/$f" -o "$OUT/$name" >"$OUT/$name.log" 2>&1
    rc=$?
    if [ $rc -eq 0 ] && [ -x "$OUT/$name" ]; then
        run_with_timeout 60 "$OUT/$name" >"$OUT/$name.out" 2>&1
        ran=$?
        got=$(tail -1 "$OUT/$name.out")
        if [ $ran -ne 0 ]; then
            # Built, and the program then failed: not fixed, whatever it printed first.
            printf '%-40s BUILT but WRONG: exited %s (printed "%s")\n' "$name" "$ran" "$got"
            wrong=$((wrong + 1))
        elif [ -z "$fixed" ]; then
            printf '%-40s BUILT (compiler may be fixed!)  printed: %s  expected to fail: %s\n' "$name" "$got" "$expect"
        elif [ "$got" = "$fixed" ]; then
            printf '%-40s BUILT and printed %s -> OK (fixed)\n' "$name" "$got"
        else
            printf '%-40s BUILT but WRONG: printed "%s", a fixed compiler prints "%s"\n' "$name" "$got" "$fixed"
            wrong=$((wrong + 1))
        fi
    elif [ $rc -eq 142 ] || [ $rc -eq 14 ]; then
        printf '%-40s failed as expected (still building after %s s): %s\n' "$name" "${CRASHER_BUILD_S:-300}" "$expect"
    else
        printf '%-40s failed as expected: %s\n' "$name" "$expect"
    fi
done
if [ $bad -ne 0 ] || [ $wrong -ne 0 ]; then
    echo "== unexpected: $bad probe(s), $wrong crasher(s) that built and were wrong"
    exit 1
fi
