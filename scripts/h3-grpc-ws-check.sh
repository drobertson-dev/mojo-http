#!/bin/sh
# Over HTTP/3, what the other lanes check over HTTP/2: gRPC calls and
# their deadlines (tests/h2/h2_server.mojo started with `h3`); the same
# calls through the reverse proxy (tests/grpc/proxy/gateway.mojo over TLS
# and HTTP/3, its upstream that server over HTTP/2 and TLS); and
# WebSockets through the reverse proxy (tests/ws/ws_proxy.mojo with
# `--h3`, in front of tests/ws/ws_server.mojo). aioquic is the client:
# tests/h3/h3_grpc_ws_check.py.
#
#   pixi run h3-grpc-ws-check
#   ASAN=1 pixi run h3-grpc-ws-check     # the servers built with AddressSanitizer
#
# Uses the virtualenv scripts/quic-check.sh makes (aioquic, pinned).
# H3_EXTRA_PORT picks the first of four ports (18611). Logs:
# build/h3-grpc-ws.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
OUT=$ROOT/build/h3-grpc-ws
CONF=$ROOT/build/conformance
AIOQUIC=1.7.2
BASE=${H3_EXTRA_PORT:-18611}
GRPC_PORT=$BASE
WS_PORT=$((BASE + 1))
PROXY_PORT=$((BASE + 2))
GATEWAY_PORT=$((BASE + 3))
CERT=tests/tls/data/test_ecdsa_cert.pem
PRIV=tests/tls/data/test_ecdsa_key.pem
LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
FLAGS=""
if [ "${ASAN:-0}" = 1 ]; then
    FLAGS="-g1 --sanitize address"
    export ASAN_OPTIONS=detect_leaks=0:abort_on_error=1:detect_stack_use_after_return=1
    echo "== servers built with AddressSanitizer"
fi
mkdir -p "$OUT"
PY=$CONF/quicvenv/bin/python3
if [ ! -x "$PY" ]; then
    mkdir -p "$CONF"
    python3 -m venv "$CONF/quicvenv" && "$CONF/quicvenv/bin/pip" install -q "aioquic==$AIOQUIC" ||
        { echo "virtualenv setup failed"; exit 1; }
fi
for prog in tests/h2/h2_server tests/ws/ws_server tests/ws/ws_proxy tests/grpc/proxy/gateway; do
    name=$(basename $prog)
    # shellcheck disable=SC2086
    mojo build -I . $FLAGS $LINK $prog.mojo -o "$OUT/$name" >"$OUT/$name.build.log" 2>&1 || {
        echo "build failed (see $OUT/$name.build.log)"
        exit 1
    }
done
PIDS=""
trap 'kill $PIDS 2>/dev/null' EXIT
start() { # start NAME WORD COMMAND...: in the background, until its log has WORD
    name=$1
    word=$2
    shift 2
    "$@" >"$OUT/$name.log" 2>&1 &
    PIDS="$PIDS $!"
    i=0
    until grep -q "$word" "$OUT/$name.log" 2>/dev/null; do
        i=$((i + 1))
        [ $i -lt 100 ] || { echo "$name didn't start (see $OUT/$name.log)"; exit 1; }
        sleep 0.1
    done
}
start grpc_server "listening" "$OUT/h2_server" "$GRPC_PORT" $CERT $PRIV h3
start ws_server "READY" "$OUT/ws_server" --max-message 67108864 "$WS_PORT" -
start ws_proxy "READY" "$OUT/ws_proxy" --h3 "$PROXY_PORT" "http://127.0.0.1:$WS_PORT" $CERT $PRIV
start gateway "listening" "$OUT/gateway" "$GATEWAY_PORT" "https://127.0.0.1:$GRPC_PORT" $CERT $PRIV
bad=0
run() { # run NAME LANE PORT
    if perl -e 'alarm 150; exec @ARGV' "$PY" -I tests/h3/h3_grpc_ws_check.py "$2" "$3" >"$OUT/$2.log" 2>&1; then
        printf 'ok   %-46s %s checks\n' "$1" "$(grep -c '^ok' "$OUT/$2.log")"
    else
        echo "FAIL $1:"
        grep -v '^ok' "$OUT/$2.log" | head -12 | cut -c1-600 | sed 's/^/       /'
        bad=1
    fi
}
run "gRPC over HTTP/3, and its deadlines" grpc "$GRPC_PORT"
run "the same through the gateway (HTTP/2 upstream)" proxy "$GATEWAY_PORT"
run "WebSockets through the proxy, over HTTP/3" ws "$PROXY_PORT"
# shellcheck disable=SC2086
kill $PIDS 2>/dev/null
wait 2>/dev/null
for log in grpc_server ws_server ws_proxy gateway; do
    if grep -q "AddressSanitizer\|ABORT" "$OUT/$log.log"; then
        echo "FAIL $log's log:"
        grep -m 5 "ERROR\|SUMMARY\|ABORT" "$OUT/$log.log" | sed 's/^/       /'
        bad=1
    fi
done
[ $bad -eq 0 ] && echo "== all passed"
exit $bad
