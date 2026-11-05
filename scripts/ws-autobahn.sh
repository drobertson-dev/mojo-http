#!/bin/sh
# The Autobahn testsuite (crossbario/autobahn-testsuite, in Docker) against
# tests/ws/ws_server.mojo with ws_deflate and a 64 MiB message limit: every
# case by default (1-11 RFC 6455's, 12 and 13 permessage-deflate's), or the
# patterns given. tests/ws/autobahn_summary.py then counts the results.
#
#   pixi run ws-autobahn                 # every case (23 minutes on an M4,
#                                        # the amd64 image emulated; 21 in 12, 13)
#   pixi run ws-autobahn '12.*' '13.*'   # permessage-deflate's
#   ASAN=1 pixi run ws-autobahn          # the server built with AddressSanitizer
#
# Needs Docker. On macOS the container reaches the server through
# host.docker.internal; on Linux it shares the host's network. WS_PORT
# picks the server's port (18596), AUTOBAHN_OUT the directory for the
# build, logs and reports (build/autobahn; the reports' index.html there).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
OUT=${AUTOBAHN_OUT:-$ROOT/build/autobahn}
PORT=${WS_PORT:-18596}
IMAGE=${AUTOBAHN_IMAGE:-crossbario/autobahn-testsuite}
LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
FLAGS=""
RUN_ENV=""
if [ "${ASAN:-0}" = 1 ]; then
    if [ "$(uname -s)" = Linux ]; then
        FLAGS="-g1 --sanitize address"
    else
        RT=${ASAN_RT:-${COMPILER_LAB:-$ROOT/../http-mojo}/build/compiler-lab/sanitizer/.pixi/envs/default/lib/libclang_rt.asan_osx_dynamic.dylib}
        FLAGS="-g1 --sanitize address -Xlinker $RT"
        RUN_ENV="DYLD_LIBRARY_PATH=$(dirname "$RT")"
    fi
    RUN_ENV="$RUN_ENV ASAN_OPTIONS=detect_leaks=0:abort_on_error=1"
    echo "== server built with AddressSanitizer"
fi
mkdir -p "$OUT/config" "$OUT/reports"
# shellcheck disable=SC2086
mojo build -I . $FLAGS $LINK tests/ws/ws_server.mojo -o "$OUT/ws_server" >"$OUT/build.log" 2>&1 || {
    echo "build failed (see $OUT/build.log)"
    exit 1
}
if [ "$(uname -s)" = Linux ]; then
    NET="--network host"
    HOST=127.0.0.1
else
    NET=""
    HOST=host.docker.internal
fi
[ $# -gt 0 ] || set -- '*'
cases=""
for c in "$@"; do
    cases="$cases${cases:+, }\"$c\""
done
cat >"$OUT/config/fuzzingclient.json" <<EOF
{
  "outdir": "/reports",
  "servers": [{"agent": "mojo-http", "url": "ws://$HOST:$PORT/echo"}],
  "cases": [$cases],
  "exclude-cases": [],
  "exclude-agent-cases": {}
}
EOF
rm -f "$OUT"/reports/*.json "$OUT"/reports/*.html
perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
    "$RUN_ENV" "$OUT/ws_server" --deflate --max-message 67108864 "$PORT" - >"$OUT/server.log" 2>&1 &
SERVER=$!
sleep 1
echo "== Autobahn fuzzingclient, cases: $*"
# shellcheck disable=SC2086
docker run --rm $NET -v "$OUT/config:/config" -v "$OUT/reports:/reports" "$IMAGE" \
    wstest -m fuzzingclient -s /config/fuzzingclient.json >"$OUT/wstest.log" 2>&1
status=$?
kill "$SERVER" 2>/dev/null
wait "$SERVER" 2>/dev/null
if [ $status -ne 0 ] || [ ! -f "$OUT/reports/index.json" ]; then
    echo "wstest failed (see $OUT/wstest.log)"
    exit 1
fi
if grep -q "AddressSanitizer\|Assertion\|ABORT" "$OUT/server.log"; then
    echo "FAIL the server's log:"
    grep -m 5 "ERROR\|SUMMARY\|Assertion" "$OUT/server.log" | sed 's/^/       /'
    exit 1
fi
python3 -I tests/ws/autobahn_summary.py "$OUT/reports/index.json"
