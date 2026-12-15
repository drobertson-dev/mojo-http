#!/bin/sh
# Build and run every tests/**/test_*.mojo (optionally filtered by substring;
# `--reached`: only those a change in the working tree can reach, as
# tests/buildkey.py reads the imports; with REACHED_SINCE=REF, the commits
# since REF too).
# Each test file is a plain program using std.testing.TestSuite.
# A program is built again only when what it is built from has changed
# since the build it still has in OUT (its sources, the compiler, the flags:
# tests/buildkey.py, which says how that is known and proved); every test is
# run every time. TEST_CACHE=0 builds them all.
# MOJO selects the compiler (default: `mojo` on PATH, which in the pixi
# environment is this checkout's pinned toolchain: toolchain/bin/mojo). All
# paths are absolute so launcher scripts that change directory work too.
# MOJO_FLAGS adds build flags and RUN_ENV (VAR=value ...) sets the test
# processes' environment; scripts/sanitize.sh uses both for its
# AddressSanitizer lane.
# Every test links AWS-LC's libcrypto from the pixi environment (for the TLS
# code; see mojo_http/tls/crypto.mojo).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MOJO=${MOJO:-mojo}
MOJO_FLAGS=${MOJO_FLAGS:-}
GIVEN_FLAGS=$MOJO_FLAGS  # for the builds below, which add the rest themselves
if [ -n "${CONDA_PREFIX:-}" ]; then
    MOJO_FLAGS="$MOJO_FLAGS -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
fi
RUN_ENV=${RUN_ENV:-}
OUT=${OUT:-${TMPDIR:-/tmp}/mojo-http-tests}
mkdir -p "$OUT"
cd "$ROOT" || exit 1
# `run.sh --build-one FILE`: build one test (the parallel builds below).
if [ "${1:-}" = --build-one ]; then
    name=$(echo "$2" | tr '/' '_' | sed 's/\.mojo$//')
    want=$(cat "$OUT/$name.key.want" 2>/dev/null)
    if [ "${TEST_CACHE:-1}" != 0 ] && [ -n "$want" ] && [ -f "$OUT/$name.built" ] && [ -x "$OUT/$name" ] \
        && [ "$(cat "$OUT/$name.key" 2>/dev/null)" = "$want" ]; then
        touch "$OUT/$name.reused"  # built from just this already
        exit 0
    fi
    rm -f "$OUT/$name.built" "$OUT/$name.key" "$OUT/$name.reused"
    # shellcheck disable=SC2086
    "$MOJO" build $MOJO_FLAGS -I "$ROOT" "$ROOT/$2" -o "$OUT/$name" >"$OUT/$name.build.log" 2>&1 \
        && touch "$OUT/$name.built" && [ -n "$want" ] && echo "$want" >"$OUT/$name.key"
    exit 0
fi
FILTER=${1:-}
if ! "$MOJO" --version >"$OUT/compiler.txt" 2>&1; then
    cat "$OUT/compiler.txt"
    echo "== no compiler: nothing was built or run"
    exit 1
fi
echo "== compiler: $(tail -1 "$OUT/compiler.txt") ($(command -v "$MOJO" || echo "$MOJO"))"
# Builds run in parallel (TEST_JOBS at a time, half the CPUs by default):
# they're independent and take most of the time. The tests then run one at
# a time, in order, since some are timing-sensitive.
CPUS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)
JOBS=${TEST_JOBS:-$((CPUS / 2))}
[ "$JOBS" -ge 1 ] || JOBS=1
if [ "$FILTER" = --reached ]; then
    # REACHED_SINCE=REF: the commits since REF as well as the working tree.
    CHANGED=
    if [ -n "${REACHED_SINCE:-}" ]; then
        CHANGED=$( (git -C "$ROOT" diff --name-only "$REACHED_SINCE...HEAD" &&
            git -C "$ROOT" status --porcelain --untracked-files=all | cut -c4- | sed 's/.* -> //') | sort -u) || exit 1
        [ -n "$CHANGED" ] || CHANGED=README.md  # nothing changed: reach nothing
    fi
    # shellcheck disable=SC2086
    FILES=$(python3 "$ROOT/tests/buildkey.py" reached $CHANGED) || exit 1
    echo "== reached by what has changed: $(printf '%s\n' $FILES | grep -c .) test program(s)"
else
    FILES=$(find tests -name 'test_*.mojo' | sort | grep -F -- "$FILTER")
fi
if [ -n "$FILES" ]; then
    # What each program is built from, as a key (tests/buildkey.py): a build
    # whose key is unchanged is kept. No key, no keeping.
    # (With TEST_CACHE=0 every build is made, and still noted with its key.)
    rm -f "$OUT"/*.key.want "$OUT"/*.reused
    # shellcheck disable=SC2086
    MOJO="$MOJO" MOJO_FLAGS="$MOJO_FLAGS" python3 "$ROOT/tests/buildkey.py" keys "$OUT" $FILES || rm -f "$OUT"/*.key.want
    printf '%s\n' $FILES | MOJO="$MOJO" MOJO_FLAGS="$GIVEN_FLAGS" OUT="$OUT" xargs -P "$JOBS" -I{} sh "$0" --build-one {}
    kept=$(find "$OUT" -maxdepth 1 -name '*.reused' | grep -c .)
    echo "== builds: $kept kept, $(($(printf '%s\n' $FILES | grep -c .) - kept)) made"
fi
failed=0
total=0
skipped=0
for f in $FILES; do
    total=$((total + 1))
    name=$(echo "$f" | tr '/' '_' | sed 's/\.mojo$//')
    if [ ! -f "$OUT/$name.built" ]; then
        echo "BUILD FAILED: $f"
        grep -E "error" "$OUT/$name.build.log" | head -5
        failed=$((failed + 1))
        continue
    fi
    # RUN_ENV is applied inside perl: SIP strips DYLD_* variables when
    # launching /usr/bin/perl itself.
    if perl -e 'alarm shift; for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' 300 "$RUN_ENV" "$OUT/$name" >"$OUT/$name.log" 2>&1; then
        grep -h "Summary" "$OUT/$name.log" | sed "s|^|$f: |"
        skipped=$((skipped + $(sed -n 's/.*Summary.* \([0-9][0-9]*\) skipped.*/\1/p' "$OUT/$name.log" | tail -1 | grep . || echo 0)))
    else
        echo "FAILED: $f"
        grep -E "FAIL|Error|error|Assertion" "$OUT/$name.log" | head -10
        tail -3 "$OUT/$name.log"
        failed=$((failed + 1))
    fi
done
# The library builds without a warning. One of its own in a test's build
# (made now or kept) fails the run; a test file's own warnings do not.
warned=
for f in $FILES; do
    name=$(echo "$f" | tr '/' '_' | sed 's/\.mojo$//')
    [ -f "$OUT/$name.build.log" ] || continue
    warned="$warned$(grep -E '(^|/)(mojo_http|http_app|http_client)/[^ :]*:[0-9]+:[0-9]+: warning:' "$OUT/$name.build.log" | sed -E 's#^.*/((mojo_http|http_app|http_client)/)#\1#')
"
done
warned=$(printf '%s' "$warned" | grep . | sort -u)
if [ -n "$warned" ]; then
    echo "LIBRARY WARNINGS:"
    printf '%s\n' "$warned" | sed 's/^/  /'
fi
# A skipped test did not run here (no io_uring buffer ring on this kernel,
# say): it is counted where it is seen, not among the passes.
echo "== $((total - failed))/$total test files passed$([ $skipped -gt 0 ] && echo ", $skipped test(s) skipped")$([ -n "$warned" ] && echo "; the library has warnings (above)")"
[ $failed -eq 0 ] && [ -z "$warned" ]
