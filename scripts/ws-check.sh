#!/bin/sh
# WebSocket conformance and behaviour (RFC 6455, and RFC 7692's
# permessage-deflate): tests/ws/ws_check.py against tests/ws/ws_server.mojo
# (with ws_deflate), in cleartext and over TLS, each with a second server
# in the default configuration for the drain check.
#
#   pixi run ws-check            # everything
#   pixi run ws-check close      # only checks containing "close"
#   ASAN=1 pixi run ws-check     # servers built with AddressSanitizer
#   WS_INTEROP_PYTHON=build/venv/bin/python pixi run ws-check
#                                # and tests/ws/ws_interop.py (cleartext)
#
# The checker uses the Python standard library only. ws_interop.py needs
# the `websockets` library, which isn't one of the project's dependencies:
# WS_INTEROP_PYTHON names a Python that has it (its header says how to make
# one). Logs: build/conformance/logs.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
CONF=$ROOT/build/conformance
LOGS=$CONF/logs
FILTER=${1:-}
PORT=${WS_PORT:-18570}
D=tests/tls/data

LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
RUN_ENV=""
FLAGS=""
if [ "${ASAN:-0}" = 1 ]; then
    if [ "$(uname -s)" = Linux ]; then
        FLAGS="-g1 --sanitize address"
    else
        RT=${ASAN_RT:-${COMPILER_LAB:-$ROOT/../http-mojo}/build/compiler-lab/sanitizer/.pixi/envs/default/lib/libclang_rt.asan_osx_dynamic.dylib}
        FLAGS="-g1 --sanitize address -Xlinker $RT"
        RUN_ENV="DYLD_LIBRARY_PATH=$(dirname "$RT")"
    fi
    RUN_ENV="$RUN_ENV ASAN_OPTIONS=detect_leaks=0:abort_on_error=1:detect_stack_use_after_return=1"
    echo "== servers built with AddressSanitizer"
fi
mkdir -p "$LOGS"
# shellcheck disable=SC2086
mojo build -I . $FLAGS $LINK tests/ws/ws_server.mojo -o "$CONF/ws_server" >"$LOGS/ws-build.log" 2>&1 || {
    echo "build failed (see $LOGS/ws-build.log)"
    exit 1
}

start() { # log args...
    log=$1
    shift
    perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
        "$RUN_ENV" "$CONF/ws_server" "$@" >"$log" 2>&1 &
    echo $!
}
failed=0
for lane in plain tls; do
    if [ $lane = tls ]; then
        p=$((PORT + 2))
        tls_args="$D/test_ecdsa_cert.pem $D/test_ecdsa_key.pem"
        flag=--tls
    else
        p=$PORT
        tls_args=""
        flag=""
    fi
    drain=$CONF/ws-drain-$lane
    rm -f "$drain"
    # shellcheck disable=SC2086
    MAIN=$(start "$LOGS/ws-server-$lane.log" --deflate $p - $tls_args)
    # shellcheck disable=SC2086
    DRAIN=$(start "$LOGS/ws-drain-$lane.log" $((p + 1)) "$drain" $tls_args)
    sleep 1
    log=$LOGS/ws-check-$lane.log
    # shellcheck disable=SC2086
    if perl -e 'alarm 300; exec @ARGV' python3 -I tests/ws/ws_check.py $p $flag --drain $((p + 1)) "$drain" $FILTER >"$log" 2>&1; then
        printf 'ok   %-40s %s checks\n' "ws_check.py ($lane)" "$(grep -c '^ok' "$log")"
    else
        echo "FAIL ws_check.py ($lane):"
        grep '^FAIL' "$log" | sed 's/^/       /'
        failed=$((failed + 1))
    fi
    if [ $lane = plain ] && [ -n "${WS_INTEROP_PYTHON:-}" ] && [ -z "$FILTER" ]; then
        log=$LOGS/ws-interop.log
        if perl -e 'alarm 300; exec @ARGV' "$WS_INTEROP_PYTHON" -I tests/ws/ws_interop.py $p >"$log" 2>&1; then
            printf 'ok   %-40s %s settings\n' "ws_interop.py (websockets)" "$(grep -c '^ok' "$log")"
        else
            echo "FAIL ws_interop.py:"
            grep '^FAIL\|Error' "$log" | head -5 | sed 's/^/       /'
            failed=$((failed + 1))
        fi
    fi
    touch "$drain"
    kill "$MAIN" 2>/dev/null
    # The drain server must have exited by itself, cleanly.
    sleep 1
    if kill -0 "$DRAIN" 2>/dev/null; then
        kill "$DRAIN" 2>/dev/null
        echo "FAIL drain server ($lane) still running"
        failed=$((failed + 1))
    elif ! grep -q '^STOPPED connections=0' "$LOGS/ws-drain-$lane.log"; then
        echo "FAIL drain server ($lane): $(tail -3 "$LOGS/ws-drain-$lane.log")"
        failed=$((failed + 1))
    fi
    for f in "$LOGS/ws-server-$lane.log" "$LOGS/ws-drain-$lane.log"; do
        if grep -q "AddressSanitizer\|Assertion\|ABORT" "$f"; then
            echo "FAIL $(basename "$f"):"
            grep -m 5 "ERROR\|SUMMARY\|Assertion" "$f" | sed 's/^/       /'
            failed=$((failed + 1))
        fi
    done
    rm -f "$drain"
done
if [ $failed -eq 0 ]; then
    echo "== all passed"
    exit 0
fi
echo "== $failed failed"
exit 1
