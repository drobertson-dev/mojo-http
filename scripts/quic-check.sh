#!/bin/sh
# QUIC against an independent implementation: aioquic (BSD-3-Clause, at a
# pinned version in a virtualenv under build/conformance) drives
# tests/quic/quic_echo_server.mojo through tests/quic/quic_check.py: the
# handshake, small and large streams, many at once.
#
#   pixi run quic-check
#   ASAN=1 pixi run quic-check     # server built with AddressSanitizer
#
# Logs: build/conformance/logs.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
CONF=$ROOT/build/conformance
LOGS=$CONF/logs
AIOQUIC=1.7.2
mkdir -p "$LOGS"
PY=$CONF/quicvenv/bin/python3
if [ ! -x "$PY" ]; then
    python3 -m venv "$CONF/quicvenv" && "$CONF/quicvenv/bin/pip" install -q "aioquic==$AIOQUIC" ||
        { echo "virtualenv setup failed"; exit 1; }
fi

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
    echo "== server built with AddressSanitizer"
fi
# shellcheck disable=SC2086
mojo build -I . $FLAGS $LINK tests/quic/quic_echo_server.mojo -o "$CONF/quic_echo" >"$LOGS/quic-build.log" 2>&1 || {
    echo "build failed (see $LOGS/quic-build.log)"
    exit 1
}
perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
    "$RUN_ENV" "$CONF/quic_echo" 0 >"$LOGS/quic-server.log" 2>&1 &
SERVER=$!
PORT=""
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    PORT=$(awk '/^ready/ {print $2}' "$LOGS/quic-server.log")
    [ -n "$PORT" ] && break
    sleep 0.25
done
if [ -z "$PORT" ]; then
    kill "$SERVER" 2>/dev/null
    echo "the server didn't start (see $LOGS/quic-server.log)"
    exit 1
fi
"$PY" -I tests/quic/quic_check.py "$PORT"
STATUS=$?
kill "$SERVER" 2>/dev/null
wait "$SERVER" 2>/dev/null
if grep -q "ERROR: AddressSanitizer" "$LOGS/quic-server.log"; then
    echo "AddressSanitizer reported an error (see $LOGS/quic-server.log)"
    STATUS=1
fi
exit $STATUS
