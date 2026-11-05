#!/bin/sh
# Protocol fuzzing (tests/fuzz/proto.mojo): mutated and generated inputs
# through the parsers that read network bytes, under AddressSanitizer, each
# parser's guarantees checked on every input (tests/fuzz/README.md).
#
#   pixi run proto-fuzz                        # every target, 100000 inputs, seed 1
#   pixi run proto-fuzz 1000000 7 hpack qpack  # ITERATIONS SEED [TARGET...]
#   ASAN=0 pixi run proto-fuzz                 # without the sanitizer (faster)
#
# ASAN's runtime is found as scripts/sanitize.sh finds it: the toolchain's on
# Linux; on macOS an upstream compiler-rt build (ASAN_RT, by default the
# lab's in a sibling ../http-mojo checkout).
set -u
: "${CONDA_PREFIX:?run through pixi}"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
ITERATIONS=${1:-100000}
SEED=${2:-1}
[ $# -gt 2 ] && shift 2 || set --
TARGETS=${*:-h1 chunked hpack hpack-roundtrip qpack quic-frames quic-header quic-params h3-settings hello inflate deflate-roundtrip inflate-message message-roundtrip proto resp tls-record tls-session client-response quic-conn}
OUT=$ROOT/build/fuzz
mkdir -p "$OUT"
FLAGS="-I $ROOT -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
ENV_RT=""
BIN=$OUT/proto
if [ "${ASAN:-1}" = 1 ]; then
    BIN=$OUT/proto-asan
    if [ "$(uname -s)" = "Linux" ]; then
        FLAGS="$FLAGS -g1 --sanitize address"
    else
        LAB=${COMPILER_LAB:-$(cd "$ROOT/.." && pwd)/http-mojo}
        RT=${ASAN_RT:-$LAB/build/compiler-lab/sanitizer/.pixi/envs/default/lib/libclang_rt.asan_osx_dynamic.dylib}
        if [ ! -f "$RT" ]; then
            echo "ASAN runtime not found ($RT); set ASAN_RT, or ASAN=0 to fuzz without it."
            exit 1
        fi
        FLAGS="$FLAGS -g1 --sanitize address -Xlinker $RT"
        ENV_RT="DYLD_LIBRARY_PATH=$(dirname "$RT")"
    fi
fi
# shellcheck disable=SC2086
if ! mojo build $FLAGS "$ROOT/tests/fuzz/proto.mojo" -o "$BIN" >"$OUT/proto.build.log" 2>&1; then
    echo "build failed:"
    grep -E "error" -A3 "$OUT/proto.build.log" | head -20
    exit 1
fi
echo "== protocol fuzzing: $ITERATIONS inputs per target, seed $SEED$([ "${ASAN:-1}" = 1 ] && echo ', AddressSanitizer')"
failed=0
cd "$ROOT" || exit 1
if [ "${ASAN:-1}" = 1 ]; then
    # Negative control: an uninstrumented build would pass everything.
    (perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
        "$ENV_RT ASAN_OPTIONS=symbolize=0" "$BIN" asan-control 0 0 >"$OUT/proto-asan-control.log" 2>&1 || :) 2>/dev/null
    if grep -q "ERROR: AddressSanitizer: heap-buffer-overflow" "$OUT/proto-asan-control.log"; then
        echo "negative control: heap-buffer-overflow detected (instrumentation active)"
    else
        echo "negative control NOT detected: the build is not instrumented"
        exit 1
    fi
fi
for t in $TARGETS; do
    log=$OUT/proto-$t.log
    # The environment is applied inside perl: SIP strips DYLD_* variables when
    # launching /usr/bin/perl itself on macOS.
    if perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
        "$ENV_RT ASAN_OPTIONS=detect_leaks=0:abort_on_error=1" "$BIN" "$t" "$ITERATIONS" "$SEED" >"$log" 2>&1; then
        tail -1 "$log"
    else
        failed=$((failed + 1))
        echo "FAIL $t (log: $log):"
        grep -E "^FAIL|^input|ERROR: AddressSanitizer|SUMMARY|Assert" "$log" | head -6 | cut -c1-600
    fi
done
[ "$failed" = 0 ] || { echo "$failed target(s) failed"; exit 1; }
