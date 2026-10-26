#!/bin/sh
# Build and run every tests/**/test_*.mojo (optionally filtered by substring).
# Each test file is a plain program using std.testing.TestSuite.
# MOJO selects the compiler (default: `mojo` on PATH, i.e. the pinned pixi
# toolchain). All paths are absolute so launcher scripts that change directory
# (e.g. a source-built candidate compiler) work too. MOJO_FLAGS adds build
# flags and RUN_ENV (VAR=value ...) sets the test processes' environment;
# scripts/sanitize.sh uses both for its AddressSanitizer lane.
# Every test links AWS-LC's libcrypto from the pixi environment (for the TLS
# code; see mojo_http/tls/crypto.mojo).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MOJO=${MOJO:-mojo}
MOJO_FLAGS=${MOJO_FLAGS:-}
if [ -n "${CONDA_PREFIX:-}" ]; then
    MOJO_FLAGS="$MOJO_FLAGS -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
fi
RUN_ENV=${RUN_ENV:-}
OUT=${OUT:-${TMPDIR:-/tmp}/mojo-http-tests}
mkdir -p "$OUT"
cd "$ROOT" || exit 1
FILTER=${1:-}
failed=0
total=0
for f in $(find tests -name 'test_*.mojo' | sort); do
    case "$f" in *"$FILTER"*) ;; *) continue ;; esac
    total=$((total + 1))
    name=$(echo "$f" | tr '/' '_' | sed 's/\.mojo$//')
    if ! "$MOJO" build $MOJO_FLAGS -I "$ROOT" "$ROOT/$f" -o "$OUT/$name" >"$OUT/$name.build.log" 2>&1; then
        echo "BUILD FAILED: $f"
        grep -E "error" "$OUT/$name.build.log" | head -5
        failed=$((failed + 1))
        continue
    fi
    # RUN_ENV is applied inside perl: SIP strips DYLD_* variables when
    # launching /usr/bin/perl itself.
    if perl -e 'alarm shift; for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' 300 "$RUN_ENV" "$OUT/$name" >"$OUT/$name.log" 2>&1; then
        grep -h "Summary" "$OUT/$name.log" | sed "s|^|$f: |"
    else
        echo "FAILED: $f"
        grep -E "FAIL|Error|error|Assertion" "$OUT/$name.log" | head -10
        tail -3 "$OUT/$name.log"
        failed=$((failed + 1))
    fi
done
echo "== $((total - failed))/$total test files passed"
[ $failed -eq 0 ]
