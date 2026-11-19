#!/bin/sh
# The Autobahn testsuite's fuzzing server (crossbario/autobahn-testsuite,
# in Docker) against the WebSocket client (mojo_http/client/websocket.mojo)
# through tests/ws/ws_client.mojo: sections 1 to 10 (RFC 6455; the client
# offers no permessage-deflate, so 12 and 13 are left out), or the
# patterns given. tests/ws/autobahn_summary.py then counts the results.
#
#   pixi run ws-client-autobahn             # every case of 1-10
#   pixi run ws-client-autobahn '6.*' '7.*' # some
#   ASAN=1 pixi run ws-client-autobahn      # the client built with AddressSanitizer
#
# Needs Docker, the container on the host's network (Linux). WS_PORT picks
# the fuzzing server's port (19001), AUTOBAHN_OUT the directory for the
# build, logs and reports (build/autobahn-client).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
OUT=${AUTOBAHN_OUT:-$ROOT/build/autobahn-client}
PORT=${WS_PORT:-19001}
IMAGE=${AUTOBAHN_IMAGE:-crossbario/autobahn-testsuite}
LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
FLAGS=""
if [ "${ASAN:-0}" = 1 ]; then
    FLAGS="-g1 --sanitize address"
    export ASAN_OPTIONS=detect_leaks=0:abort_on_error=1
    echo "== client built with AddressSanitizer"
fi
mkdir -p "$OUT/config" "$OUT/reports"
# shellcheck disable=SC2086
mojo build -I . $FLAGS $LINK tests/ws/ws_client.mojo -o "$OUT/ws_client" >"$OUT/build.log" 2>&1 || {
    echo "build failed (see $OUT/build.log)"
    exit 1
}
[ $# -gt 0 ] || set -- '1.*' '2.*' '3.*' '4.*' '5.*' '6.*' '7.*' '9.*' '10.*'
cases=""
for c in "$@"; do
    cases="$cases${cases:+, }\"$c\""
done
cat >"$OUT/config/fuzzingserver.json" <<JSON
{
  "url": "ws://127.0.0.1:$PORT",
  "outdir": "/reports",
  "cases": [$cases],
  "exclude-cases": [],
  "exclude-agent-cases": {}
}
JSON
rm -f "$OUT"/reports/*.json "$OUT"/reports/*.html
docker rm -f mojo-http-autobahn-server >/dev/null 2>&1
docker run -d --rm --name mojo-http-autobahn-server --network host \
    -v "$OUT/config:/config" -v "$OUT/reports:/reports" "$IMAGE" \
    wstest -m fuzzingserver -s /config/fuzzingserver.json >/dev/null || { echo "starting the fuzzing server failed"; exit 1; }
trap 'docker rm -f mojo-http-autobahn-server >/dev/null 2>&1' EXIT
i=0
until python3 -c "import socket; socket.create_connection(('127.0.0.1', $PORT), 1)" 2>/dev/null; do
    i=$((i + 1))
    [ $i -lt 40 ] || { echo "the fuzzing server didn't come up"; exit 1; }
    sleep 0.5
done
echo "== Autobahn fuzzingserver, cases: $*"
"$OUT/ws_client" "$PORT" >"$OUT/client.log" 2>&1
status=$?
docker logs mojo-http-autobahn-server >"$OUT/wstest.log" 2>&1
if [ $status -ne 0 ] || grep -q "AddressSanitizer\|ABORT" "$OUT/client.log"; then
    echo "FAIL the client (see $OUT/client.log):"
    grep -m 5 "ERROR\|SUMMARY\|ABORT\|failed" "$OUT/client.log" | sed 's/^/       /'
    exit 1
fi
if [ ! -f "$OUT/reports/index.json" ]; then
    echo "no report (see $OUT/wstest.log)"
    exit 1
fi
python3 -I tests/ws/autobahn_summary.py "$OUT/reports/index.json"
