#!/bin/sh
# AddressSanitizer lane: build and run every test with `--sanitize address`.
#
#   pixi run sanitize [FILTER]
#
# The toolchain carries no ASAN runtime of its own: `mojo` (toolchain/bin/mojo)
# links the locked compiler-rt of toolchain/sanitizer.toml, which it installs
# under build/toolchain/sanitizer on first use, and tells the program where
# to find it.
# ASAN replaces TCMalloc for our allocations, so this is a memory-safety check,
# not a memory-growth measurement.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$ROOT/build/asan-tests"
FLAGS="-g1 --sanitize address"
echo "== AddressSanitizer lane"
# Negative control first: an uninstrumented build would "pass" everything.
# The control aborts by design; the subshell keeps the shell's "Aborted"
# notice out of the output.
# shellcheck disable=SC2086
mojo build $FLAGS "$ROOT/scripts/asan_control.mojo" \
    -o "$ROOT/build/asan-tests/asan_control" >"$ROOT/build/asan-tests/asan_control.build.log" 2>&1
(perl -e '$ENV{ASAN_OPTIONS} = "symbolize=0"; alarm 60; exec @ARGV' "$ROOT/build/asan-tests/asan_control" \
    >"$ROOT/build/asan-tests/asan_control.log" 2>&1 || :) 2>/dev/null
if grep -q "ERROR: AddressSanitizer: heap-buffer-overflow" "$ROOT/build/asan-tests/asan_control.log"; then
    echo "negative control: heap-buffer-overflow detected (instrumentation active)"
else
    echo "negative control NOT detected: the ASAN lane is not working"
    exit 1
fi
MOJO_FLAGS="$FLAGS" \
RUN_ENV="ASAN_OPTIONS=detect_leaks=0:abort_on_error=1:detect_stack_use_after_return=1" \
OUT="$ROOT/build/asan-tests" sh "$ROOT/tests/run.sh" "${1:-}"
