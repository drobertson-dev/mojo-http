#!/bin/sh
# AddressSanitizer lane: build and run every test with `--sanitize address`
# on the pinned release compiler.
#
#   pixi run sanitize [FILTER]
#
# Mojo links the ASAN runtime by name, and Apple's own libclang_rt.asan has a
# different ABI marker, so we link an upstream compiler-rt build explicitly
# and select it with a scoped DYLD_LIBRARY_PATH (approach from
# ../http-mojo/compiler-lab/scripts/sanitize.sh). ASAN_RT points at the dylib;
# by default the lab's locked compiler-rt 23.1.2 install is used from a sibling
# ../http-mojo checkout (COMPILER_LAB overrides the location). Any upstream
# (non-Apple) libclang_rt.asan_osx_dynamic.dylib of that version works, e.g.
# conda-forge's compiler-rt 23.1.2 in a separate environment.
# ASAN replaces TCMalloc for our allocations, so this is a memory-safety check,
# not a memory-growth measurement.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
LAB=${COMPILER_LAB:-$(cd "$ROOT/.." && pwd)/http-mojo}
DEFAULT=$LAB/build/compiler-lab/sanitizer/.pixi/envs/default/lib/libclang_rt.asan_osx_dynamic.dylib
RT=${ASAN_RT:-$DEFAULT}
if [ ! -f "$RT" ]; then
    echo "ASAN runtime not found ($RT)."
    echo "Install conda-forge compiler-rt==23.1.2 in a separate environment and set"
    echo "ASAN_RT to its lib/libclang_rt.asan_osx_dynamic.dylib."
    exit 1
fi
echo "== AddressSanitizer lane (runtime: $RT)"
# Negative control first: an uninstrumented build would "pass" everything.
mkdir -p "$ROOT/build/asan-tests"
mojo build -g1 --sanitize address -Xlinker "$RT" "$ROOT/scripts/asan_control.mojo" \
    -o "$ROOT/build/asan-tests/asan_control" >"$ROOT/build/asan-tests/asan_control.build.log" 2>&1
perl -e '$ENV{DYLD_LIBRARY_PATH} = shift; $ENV{ASAN_OPTIONS} = "symbolize=0"; alarm 60; exec @ARGV' \
    "$(dirname "$RT")" "$ROOT/build/asan-tests/asan_control" >"$ROOT/build/asan-tests/asan_control.log" 2>&1
if grep -q "ERROR: AddressSanitizer: heap-buffer-overflow" "$ROOT/build/asan-tests/asan_control.log"; then
    echo "negative control: heap-buffer-overflow detected (instrumentation active)"
else
    echo "negative control NOT detected: the ASAN lane is not working"
    exit 1
fi
MOJO_FLAGS="-g1 --sanitize address -Xlinker $RT" \
RUN_ENV="DYLD_LIBRARY_PATH=$(dirname "$RT") ASAN_OPTIONS=detect_leaks=0:abort_on_error=1" \
OUT="$ROOT/build/asan-tests" sh "$ROOT/tests/run.sh" "${1:-}"
