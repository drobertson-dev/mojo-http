#!/bin/sh
# WebSockets through the reverse proxy, checked from outside: the Autobahn
# testsuite's fuzzing client (Docker) against tests/ws/ws_proxy.mojo, which
# forwards to tests/ws/ws_server.mojo's echo. The proxy speaks WebSocket to
# the testsuite with the server's implementation and to the upstream with
# the client's (mojo_http/client/websocket.mojo), so every message a case
# sends is taken apart and made again twice on its way there and back.
#
#   pixi run ws-proxy-check                 # sections 1 to 7 and 10
#   pixi run ws-proxy-check '9.*'           # the patterns given
#   ASAN=1 pixi run ws-proxy-check          # both servers built with AddressSanitizer
#
# Then one WebSocket over HTTP/2 (RFC 8441) through the same proxy, with
# hyper-h2 (tests/ws/ws_h2_check.py's echo check; needs uv).
#
# Needs Docker, the container on the host's network (Linux). WS_PORT and
# WS_BACK_PORT pick the ports (18597, 18598); AUTOBAHN_OUT the directory
# for the build, logs and reports (build/autobahn-proxy).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
OUT=${AUTOBAHN_OUT:-$ROOT/build/autobahn-proxy}
PORT=${WS_PORT:-18597}
BACK=${WS_BACK_PORT:-18598}
IMAGE=${AUTOBAHN_IMAGE:-crossbario/autobahn-testsuite}
LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
FLAGS=""
if [ "${ASAN:-0}" = 1 ]; then
    FLAGS="-g1 --sanitize address"
    export ASAN_OPTIONS=detect_leaks=0:abort_on_error=1
    echo "== servers built with AddressSanitizer"
fi
mkdir -p "$OUT/config" "$OUT/reports"
for prog in ws_server ws_proxy; do
    # shellcheck disable=SC2086
    mojo build -I . $FLAGS $LINK tests/ws/$prog.mojo -o "$OUT/$prog" >"$OUT/$prog.build.log" 2>&1 || {
        echo "build failed (see $OUT/$prog.build.log)"
        exit 1
    }
done
[ $# -gt 0 ] || set -- '1.*' '2.*' '3.*' '4.*' '5.*' '6.*' '7.*' '10.*'
cases=""
for c in "$@"; do
    cases="$cases${cases:+, }\"$c\""
done
cat >"$OUT/config/fuzzingclient.json" <<JSON
{
  "outdir": "/reports",
  "servers": [{"agent": "mojo-http-proxy", "url": "ws://127.0.0.1:$PORT/echo"}],
  "cases": [$cases],
  "exclude-cases": [],
  "exclude-agent-cases": {}
}
JSON
rm -f "$OUT"/reports/*.json "$OUT"/reports/*.html
"$OUT/ws_server" --max-message 67108864 "$BACK" - >"$OUT/server.log" 2>&1 &
SERVER=$!
"$OUT/ws_proxy" "$PORT" "http://127.0.0.1:$BACK" >"$OUT/proxy.log" 2>&1 &
PROXY=$!
trap 'kill $SERVER $PROXY 2>/dev/null' EXIT
sleep 1
echo "== Autobahn fuzzingclient through the proxy, cases: $*"
docker run --rm --network host -v "$OUT/config:/config" -v "$OUT/reports:/reports" "$IMAGE" \
    wstest -m fuzzingclient -s /config/fuzzingclient.json >"$OUT/wstest.log" 2>&1
status=$?
if [ $status -ne 0 ] || [ ! -f "$OUT/reports/index.json" ]; then
    echo "wstest failed (see $OUT/wstest.log)"
    exit 1
fi
bad=0
python3 -I tests/ws/autobahn_summary.py "$OUT/reports/index.json" || bad=1
if command -v uv >/dev/null 2>&1; then
    if uv run --no-project --with h2==4.3.0 python -I tests/ws/ws_h2_check.py "$PORT" echo_text_and_binary >"$OUT/h2.log" 2>&1; then
        echo "ok   over HTTP/2 (RFC 8441), through the proxy: $(grep -c '^ok' "$OUT/h2.log") check"
    else
        echo "FAIL over HTTP/2 through the proxy (see $OUT/h2.log)"
        bad=1
    fi
fi
if grep -q "AddressSanitizer\|Assertion\|ABORT" "$OUT/server.log" "$OUT/proxy.log"; then
    echo "FAIL a server's log:"
    grep -m 5 "ERROR\|SUMMARY\|Assertion\|ABORT" "$OUT/server.log" "$OUT/proxy.log" | sed 's/^/       /'
    bad=1
fi
exit $bad
