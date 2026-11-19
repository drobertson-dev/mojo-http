#!/bin/sh
# gRPC through the reverse proxy: grpcio's client asks a gateway
# (tests/grpc/proxy/gateway.mojo, whose upstream speaks HTTP/2), which
# passes each call on to
#   1. this project's gRPC server (tests/grpc/codegen/kitchen_server.mojo),
#      with every check scripts/grpc-codegen-check.sh makes of it directly;
#   2. grpcio's own server (tests/grpc/proxy/py_kitchen_server.py), with
#      tests/grpc/proxy/proxy_check.py: metadata, streams as they come,
#      deadlines and cancellations reaching the upstream.
#
#   pixi run grpc-proxy-check
#   ASAN=1 pixi run grpc-proxy-check     # the gateway and the Mojo server built with AddressSanitizer
#
# Uses the virtualenv scripts/grpc-codegen-check.sh makes (grpcio and
# grpcio-tools, pinned). GRPC_PROXY_PORT picks the first of five ports
# (18581).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
OUT=$ROOT/build/grpc-proxy
VENV=$ROOT/build/grpc-codegen/venv
BASE=${GRPC_PROXY_PORT:-18581}
MOJO_PORT=$BASE
GATE_MOJO=$((BASE + 1))
PY_PORT=$((BASE + 2))
GATE_PY=$((BASE + 3))
GATE_DEAD=$((BASE + 4))
LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
FLAGS=""
if [ "${ASAN:-0}" = 1 ]; then
    FLAGS="-g1 --sanitize address"
    export ASAN_OPTIONS=detect_leaks=0:abort_on_error=1
    echo "== the gateway and the Mojo server built with AddressSanitizer"
fi
mkdir -p "$OUT/py"
PY=$VENV/bin/python3
if [ ! -x "$PY" ] || ! "$PY" -c "import grpc_tools" 2>/dev/null; then
    mkdir -p "$ROOT/build/grpc-codegen"
    python3 -m venv "$VENV" && "$VENV/bin/pip" install -q grpcio==1.76.0 grpcio-tools==1.76.0 ||
        { echo "grpcio virtualenv setup failed"; exit 1; }
fi
python3 -I tools/proto_to_mojo.py tests/grpc/codegen/kitchen.proto -o "$OUT/kitchen_pb.mojo" || { echo "FAIL generating the Mojo bindings"; exit 1; }
"$PY" -m grpc_tools.protoc -I tests/grpc/codegen --python_out="$OUT/py" --grpc_python_out="$OUT/py" tests/grpc/codegen/kitchen.proto ||
    { echo "FAIL generating the Python bindings"; exit 1; }
# shellcheck disable=SC2086
mojo build -I . -I "$OUT" $FLAGS $LINK tests/grpc/codegen/kitchen_server.mojo -o "$OUT/kitchen_server" >"$OUT/build.log" 2>&1 &&
    mojo build -I . $FLAGS $LINK tests/grpc/proxy/gateway.mojo -o "$OUT/gateway" >>"$OUT/build.log" 2>&1 || {
    echo "build failed (see $OUT/build.log)"
    exit 1
}
PIDS=""
trap 'kill $PIDS 2>/dev/null' EXIT
start() { # start NAME COMMAND...: in the background, until it says it listens
    name=$1
    shift
    "$@" >"$OUT/$name.log" 2>&1 &
    PIDS="$PIDS $!"
    i=0
    until grep -q "listening" "$OUT/$name.log" 2>/dev/null; do
        i=$((i + 1))
        [ $i -lt 100 ] || { echo "$name didn't start (see $OUT/$name.log)"; exit 1; }
        sleep 0.1
    done
}
start mojo_server "$OUT/kitchen_server" "$MOJO_PORT"
start gateway_mojo "$OUT/gateway" "$GATE_MOJO" "http://127.0.0.1:$MOJO_PORT"
start py_server "$PY" -I tests/grpc/proxy/py_kitchen_server.py "$PY_PORT" "$OUT/py"
start gateway_py "$OUT/gateway" "$GATE_PY" "http://127.0.0.1:$PY_PORT"
start gateway_dead "$OUT/gateway" "$GATE_DEAD" "http://127.0.0.1:1"
bad=0
run() { # run NAME SCRIPT ARGS...
    name=$1
    shift
    if perl -e 'alarm 240; exec @ARGV' "$PY" -I "$@" >"$OUT/$name.log" 2>&1; then
        printf 'ok   %-52s %s checks\n' "$name" "$(grep -c '^ok' "$OUT/$name.log")"
    else
        echo "FAIL $name:"
        grep -v '^ok' "$OUT/$name.log" | head -20 | cut -c1-600 | sed 's/^/       /'
        bad=1
    fi
}
run "to this project's server (kitchen_check.py)" tests/grpc/codegen/kitchen_check.py "$GATE_MOJO" "$OUT/py"
run "to grpcio's server (proxy_check.py)" tests/grpc/proxy/proxy_check.py "$GATE_PY" "$OUT/py" "$GATE_DEAD"
# shellcheck disable=SC2086
kill $PIDS 2>/dev/null
wait 2>/dev/null
for log in mojo_server gateway_mojo gateway_py gateway_dead; do
    if grep -q "AddressSanitizer\|ABORT" "$OUT/$log.log"; then
        echo "FAIL $log's log:"
        grep -m 5 "ERROR\|SUMMARY\|ABORT" "$OUT/$log.log" | sed 's/^/       /'
        bad=1
    fi
done
[ $bad -eq 0 ] && echo "== all passed"
exit $bad
