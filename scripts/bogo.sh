#!/bin/sh
# TLS 1.3 conformance: BoringSSL's test runner ("BoGo", ssl/test/runner)
# against mojo_http's TLS server through tests/tls/bogo/shim.mojo.
#
#   pixi run bogo                    # every test
#   pixi run bogo 'TLS13-*;Resume-*' # runner patterns (-test)
#   ASAN=1 pixi run bogo             # shim built with AddressSanitizer
#   scripts/bogo-linux.sh            # from macOS: the same in the Linux VM
#
# The runner (Go) is fetched at a pinned BoringSSL commit into
# build/conformance/boringssl, ssl/test and util only; `go test` fetches its
# Go modules. Tests the shim can't run (client mode, DTLS, QUIC, and
# features it lacks) exit 89 and count as skipped (-allow-unimplemented).
# tests/tls/bogo/config.json disables, each with its reason, the tests of
# features left out on purpose (TLS 1.0-1.2 above all) and the few where
# this server deliberately answers differently. Any other failure fails the
# run. Logs: build/conformance/bogo.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
CONF=$ROOT/build/conformance
SRC=$CONF/boringssl
LOGS=$CONF/bogo
BORINGSSL_REV=8f77af2e983b73df4f018e2a141450d005f5587b
mkdir -p "$LOGS"

# BOGO_RUNNER: a prebuilt runner test binary (`go test -c`), for machines
# without Go 1.27 (scripts/bogo-linux.sh cross-builds one).
if [ -n "${BOGO_RUNNER:-}" ]; then
    :
elif [ ! -d "$SRC/.git" ]; then
    git clone -q --depth 1 --filter=blob:none --sparse https://boringssl.googlesource.com/boringssl "$SRC" &&
        git -C "$SRC" sparse-checkout set --no-cone ssl/test util /go.mod /go.sum || {
        echo "fetching BoringSSL failed"
        exit 1
    }
fi
if [ -z "${BOGO_RUNNER:-}" ] && [ "$(git -C "$SRC" rev-parse HEAD)" != $BORINGSSL_REV ]; then
    git -C "$SRC" fetch -q --depth 1 --filter=blob:none origin $BORINGSSL_REV &&
        git -C "$SRC" checkout -q $BORINGSSL_REV || {
        echo "BoringSSL checkout of $BORINGSSL_REV failed"
        exit 1
    }
fi

[ "${BOGO_FETCH_ONLY:-0}" = 1 ] && exit 0
LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
FLAGS=""
if [ "${ASAN:-0}" = 1 ]; then
    if [ "$(uname -s)" = Linux ]; then
        FLAGS="-g1 --sanitize address"
    else
        RT=${ASAN_RT:-${COMPILER_LAB:-$ROOT/../http-mojo}/build/compiler-lab/sanitizer/.pixi/envs/default/lib/libclang_rt.asan_osx_dynamic.dylib}
        FLAGS="-g1 --sanitize address -Xlinker $RT"
        export DYLD_LIBRARY_PATH
        DYLD_LIBRARY_PATH=$(dirname "$RT")
    fi
    # Exit code 90 makes the runner fail the test whatever it expected, so
    # a memory error can't pass as one of the failures a test asks for.
    export ASAN_OPTIONS=detect_leaks=0:abort_on_error=0:exitcode=90:detect_stack_use_after_return=1
    echo "== shim built with AddressSanitizer"
fi
# shellcheck disable=SC2086
mojo build -I . $FLAGS $LINK tests/tls/bogo/shim.mojo -o "$CONF/bogo_shim" >"$LOGS/build.log" 2>&1 || {
    echo "shim build failed (see $LOGS/build.log)"
    exit 1
}

set -- -shim-path "$CONF/bogo_shim" -shim-config "$ROOT/tests/tls/bogo/config.json" \
    -allow-unimplemented -loose-errors -pipe -json-output "$LOGS/results.json" ${1:+-test "$1"}
if [ -n "${BOGO_RUNNER:-}" ]; then
    "$BOGO_RUNNER" -test.timeout 60m "$@" >"$LOGS/runner.log" 2>&1
    status=$?
else
    (cd "$SRC/ssl/test/runner" && go test -timeout 60m . "$@") >"$LOGS/runner.log" 2>&1
    status=$?
fi
python3 - "$LOGS/results.json" <<'EOF'
import collections, json, sys
tests = json.load(open(sys.argv[1]))["tests"]
count = collections.Counter(t["actual"] for t in tests.values())
print("== %d passed, %d failed, %d skipped (unimplemented or disabled)"
      % (count["PASS"], count["FAIL"], count["SKIP"]))
for name, t in sorted(tests.items()):
    if t["actual"] == "FAIL":
        print("FAIL", name)
EOF
if grep -q "AddressSanitizer" "$LOGS/runner.log"; then
    echo "FAIL: AddressSanitizer report in $LOGS/runner.log"
    status=1
fi
[ $status -eq 0 ] || echo "(details in $LOGS/runner.log)"
exit $status
