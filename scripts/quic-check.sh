#!/bin/sh
# QUIC and HTTP/3 against an independent implementation: aioquic
# (BSD-3-Clause, at a pinned version in a virtualenv under
# build/conformance) drives tests/quic/quic_echo_server.mojo through
# tests/quic/quic_check.py (the handshake, small and large streams, many at
# once), then tests/h3/h3_server.mojo through tests/h3/h3_check.py (HTTP/3
# requests to synchronous and async handlers and Static), then
# tests/quic/interop_server.mojo through tests/quic/interop_check.py (what
# the QUIC Interop Runner's image serves: tests/quic/interop), and through
# tests/quic/path_check.py (a client whose address changes, with one worker and
# with four, Version Negotiation, connection IDs, stateless reset and ECN).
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

# The servers update their 1-RTT keys every 200 packets (not 4M), so that
# every check below runs across key updates of theirs as well as aioquic's.
KU="-D QUIC_KEY_UPDATE_PACKETS=200"
LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
RUN_ENV=""
FLAGS=""
if [ "${ASAN:-0}" = 1 ]; then
    FLAGS="-g1 --sanitize address"
    RUN_ENV="$RUN_ENV ASAN_OPTIONS=detect_leaks=0:abort_on_error=1:detect_stack_use_after_return=1"
    echo "== server built with AddressSanitizer"
fi
# shellcheck disable=SC2086
mojo build -I . $FLAGS $KU $LINK tests/quic/quic_echo_server.mojo -o "$CONF/quic_echo" >"$LOGS/quic-build.log" 2>&1 || {
    echo "build failed (see $LOGS/quic-build.log)"
    exit 1
}
run_check() { # program, check script, server args...
    prog=$1
    check=$2
    shift 2
    # Clear the previous server's ready line in the parent. The poll can
    # run before the background shell redirects its output.
    : >"$LOGS/$prog.log" || return 1
    perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
        "$RUN_ENV" "$CONF/$prog" "$@" >"$LOGS/$prog.log" 2>&1 &
    SERVER=$!
    PORT=""
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        PORT=$(awk '/^ready/ {print $2}' "$LOGS/$prog.log")
        [ -n "$PORT" ] && break
        sleep 0.25
    done
    if [ -z "$PORT" ]; then
        kill "$SERVER" 2>/dev/null
        echo "$prog didn't start (see $LOGS/$prog.log)"
        return 1
    fi
    # shellcheck disable=SC2086
    "$PY" -I "$check" "$PORT" $MODE
    status=$?
    kill "$SERVER" 2>/dev/null
    wait "$SERVER" 2>/dev/null
    if grep -q "ERROR: AddressSanitizer" "$LOGS/$prog.log"; then
        echo "AddressSanitizer reported an error (see $LOGS/$prog.log)"
        status=1
    fi
    return $status
}
# shellcheck disable=SC2086
mojo build -I . $FLAGS $KU $LINK tests/h3/h3_server.mojo -o "$CONF/h3_server" >"$LOGS/h3-build.log" 2>&1 || {
    echo "build failed (see $LOGS/h3-build.log)"
    exit 1
}
# shellcheck disable=SC2086
mojo build -I . $FLAGS $KU $LINK tests/quic/interop_server.mojo -o "$CONF/interop_server" >"$LOGS/interop-build.log" 2>&1 || {
    echo "build failed (see $LOGS/interop-build.log)"
    exit 1
}
WWW=$CONF/interop-www
rm -rf "$WWW"
mkdir -p "$WWW"
CERT=tests/tls/data/test_ecdsa_cert.pem
PRIV=tests/tls/data/test_ecdsa_key.pem
STATUS=0
echo "== QUIC"
MODE="" run_check quic_echo tests/quic/quic_check.py 0 || STATUS=1
echo "== HTTP/3"
MODE="" run_check h3_server tests/h3/h3_check.py || STATUS=1
if [ "$(uname -s)" = Linux ]; then
    echo "== HTTP/3 uploads during multi-worker shutdown"
    MODE=workers run_check h3_server tests/h3/h3_check.py tests/tls/data/test_ecdsa_cert.pem tests/tls/data/test_ecdsa_key.pem 16 ||
        STATUS=1
fi
echo "== HTTP/3 with Retry (h3_retry)"
MODE=retry run_check h3_server tests/h3/h3_check.py tests/tls/data/test_ecdsa_cert.pem tests/tls/data/test_ecdsa_key.pem 1 retry ||
    STATUS=1
echo "== HTTP/3 shared file responses"
MODE=static run_check h3_server tests/h3/h3_check.py tests/tls/data/test_ecdsa_cert.pem tests/tls/data/test_ecdsa_key.pem 1 static ||
    STATUS=1
echo "== HTTP/3 without the Date header (date_header)"
MODE=nodate run_check h3_server tests/h3/h3_check.py tests/tls/data/test_ecdsa_cert.pem tests/tls/data/test_ecdsa_key.pem 1 nodate ||
    STATUS=1
echo "== HTTP/3 within a memory budget (memory_budget)"
MODE=budget run_check h3_server tests/h3/h3_check.py tests/tls/data/test_ecdsa_cert.pem tests/tls/data/test_ecdsa_key.pem 1 budget ||
    STATUS=1
echo "== The Interop Runner's server, HTTP/0.9"
MODE="$WWW" run_check interop_server tests/quic/interop_check.py hq 0 "$WWW" $CERT $PRIV || STATUS=1
echo "== The same, with Retry"
MODE="$WWW retry" run_check interop_server tests/quic/interop_check.py retry 0 "$WWW" $CERT $PRIV || STATUS=1
echo "== Around a connection: one worker"
MODE="$WWW" run_check interop_server tests/quic/path_check.py hq 0 "$WWW" $CERT $PRIV || STATUS=1
echo "== Around a connection: four workers on one port"
if [ "$(uname -s)" = Linux ]; then
    MODE="$WWW h3" run_check interop_server tests/quic/path_check.py h3 0 "$WWW" $CERT $PRIV 4 || STATUS=1
else
    echo "skipped: the kernel routes by connection ID only on Linux"
fi
exit $STATUS
