#!/bin/sh
# Rebuild and run every probe; re-run after any toolchain bump. Crashers are
# expected NOT to build on the pinned release; a crasher that starts building
# is good news (check its output: it should also run correctly) and means the
# envelope in docs/ASYNC-ENVELOPE.md can widen.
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
for f in c*.mojo; do
    name=${f%.mojo}
    expect=$(sed -n 's/^# EXPECT: //p' "$f" | head -1)
    if "$MOJO" build -I "$ROOT/probes/crashers" -I "$ROOT" "$ROOT/probes/crashers/$f" -o "$OUT/$name" >"$OUT/$name.log" 2>&1; then
        printf '%-40s BUILT (compiler may be fixed!)  expected: %s\n' "$name" "$expect"
    else
        printf '%-40s failed as expected: %s\n' "$name" "$expect"
    fi
done
