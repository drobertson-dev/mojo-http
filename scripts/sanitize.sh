#!/bin/sh
# AddressSanitizer lane: build and run every test with `--sanitize address`
# on the pinned release compiler. On Linux the toolchain's own ASAN runtime is
# used and nothing else is needed; the macOS notes below don't apply there.
#
#   pixi run sanitize [FILTER]
#
# Mojo links the ASAN runtime by name, and Apple's own libclang_rt.asan has a
# different ABI marker, so we link an upstream compiler-rt build explicitly
# and select it with a scoped DYLD_LIBRARY_PATH (approach from
# the lab's sanitize script). ASAN_RT points at the dylib; by default the
# locked compiler-rt 23.1.2 of toolchain/sanitizer.toml is used, which
# `bash toolchain/checks/sanitizer-runtime.sh` installs under build/toolchain
# (or, if that isn't there, the one in a sibling lab checkout: COMPILER_LAB,
# ../http-mojo). Any upstream (non-Apple) libclang_rt.asan_osx_dynamic.dylib
# of that version works, e.g. conda-forge's compiler-rt 23.1.2 in a separate
# environment.
# ASAN replaces TCMalloc for our allocations, so this is a memory-safety check,
# not a memory-growth measurement.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$ROOT/build/asan-tests"
if [ "$(uname -s)" = "Linux" ]; then
    FLAGS="-g1 --sanitize address"
    ENV_RT=""
    echo "== AddressSanitizer lane (Linux, toolchain runtime)"
else
    DEFAULT=$ROOT/build/toolchain/sanitizer/.pixi/envs/default/lib/libclang_rt.asan_osx_dynamic.dylib
    if [ ! -f "$DEFAULT" ]; then
        LAB=${COMPILER_LAB:-$(cd "$ROOT/.." && pwd)/http-mojo}
        DEFAULT=$LAB/build/compiler-lab/sanitizer/.pixi/envs/default/lib/libclang_rt.asan_osx_dynamic.dylib
    fi
    RT=${ASAN_RT:-$DEFAULT}
    if [ ! -f "$RT" ]; then
        echo "ASAN runtime not found ($RT)."
        echo "Install conda-forge compiler-rt==23.1.2 in a separate environment and set"
        echo "ASAN_RT to its lib/libclang_rt.asan_osx_dynamic.dylib."
        exit 1
    fi
    FLAGS="-g1 --sanitize address -Xlinker $RT"
    ENV_RT="DYLD_LIBRARY_PATH=$(dirname "$RT")"
    echo "== AddressSanitizer lane (runtime: $RT)"
fi
# Negative control first: an uninstrumented build would "pass" everything.
# The environment is applied inside perl: SIP strips DYLD_* variables when
# launching /usr/bin/perl itself on macOS. The control aborts by design; the
# subshell keeps the shell's "Abort trap" notice out of the output.
mojo build $FLAGS "$ROOT/scripts/asan_control.mojo" \
    -o "$ROOT/build/asan-tests/asan_control" >"$ROOT/build/asan-tests/asan_control.build.log" 2>&1
(perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } alarm 60; exec @ARGV' \
    "$ENV_RT ASAN_OPTIONS=symbolize=0" "$ROOT/build/asan-tests/asan_control" \
    >"$ROOT/build/asan-tests/asan_control.log" 2>&1 || :) 2>/dev/null
if grep -q "ERROR: AddressSanitizer: heap-buffer-overflow" "$ROOT/build/asan-tests/asan_control.log"; then
    echo "negative control: heap-buffer-overflow detected (instrumentation active)"
else
    echo "negative control NOT detected: the ASAN lane is not working"
    exit 1
fi
MOJO_FLAGS="$FLAGS" \
RUN_ENV="$ENV_RT ASAN_OPTIONS=detect_leaks=0:abort_on_error=1:detect_stack_use_after_return=1" \
OUT="$ROOT/build/asan-tests" sh "$ROOT/tests/run.sh" "${1:-}"
