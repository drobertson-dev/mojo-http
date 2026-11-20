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

echo "== probes (expected to build and run)"
for f in p*.mojo; do
    name=${f%.mojo}
    if "$MOJO" build "$ROOT/probes/$f" -o "$OUT/$name" >"$OUT/$name.log" 2>&1; then
        printf '%-28s ' "$name"
        run_with_timeout 60 "$OUT/$name" >"$OUT/$name.out" 2>&1
        rc=$?
        if [ $rc -eq 0 ]; then echo "ran ok"; else echo "EXIT $rc"; fi
        sed 's/^/    /' "$OUT/$name.out" | tail -8
    else
        printf '%-28s BUILD FAILED (see %s)\n' "$name" "$OUT/$name.log"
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
        got=$(tail -1 "$OUT/$name.out")
        if [ -z "$fixed" ]; then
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
if [ $wrong -ne 0 ]; then
    echo "== $wrong crasher(s) built and printed the wrong thing"
    exit 1
fi
