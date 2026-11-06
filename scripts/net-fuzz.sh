#!/bin/sh
# Network fuzzing (tests/fuzz/net_fuzz.py): generated and mutated HTTP/1.1,
# HTTP/2 (cleartext and over TLS) and WebSocket conversations against
# AddressSanitizer builds of tests/h2/h2_server.mojo and
# tests/ws/ws_server.mojo; then QUIC datagrams and HTTP/3 streams
# (tests/fuzz/h3_fuzz.py, on aioquic) against tests/h3/h3_server.mojo, as
# it starts and with Retry. A server must keep answering a well-formed
# request between cases, and its log must hold no sanitizer report.
#
#   pixi run net-fuzz                # 2000 cases per lane, seed 1
#   pixi run net-fuzz 20000 7        # CASES SEED
#   ASAN=0 pixi run net-fuzz         # without the sanitizer
set -u
: "${CONDA_PREFIX:?run through pixi}"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
CASES=${1:-2000}
SEED=${2:-1}
PORT=${NET_FUZZ_PORT:-18660}
OUT=$ROOT/build/fuzz/net
D=tests/tls/data
mkdir -p "$OUT"
LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
FLAGS=""
RUN_ENV=""
if [ "${ASAN:-1}" = 1 ]; then
    if [ "$(uname -s)" = Linux ]; then
        FLAGS="-g1 --sanitize address"
    else
        RT=${ASAN_RT:-${COMPILER_LAB:-$ROOT/../http-mojo}/build/compiler-lab/sanitizer/.pixi/envs/default/lib/libclang_rt.asan_osx_dynamic.dylib}
        [ -f "$RT" ] || { echo "ASAN runtime not found ($RT); set ASAN_RT, or ASAN=0"; exit 1; }
        FLAGS="-g1 --sanitize address -Xlinker $RT"
        RUN_ENV="DYLD_LIBRARY_PATH=$(dirname "$RT")"
    fi
    RUN_ENV="$RUN_ENV ASAN_OPTIONS=detect_leaks=0:abort_on_error=1:detect_stack_use_after_return=1"
fi
for s in h2/h2_server ws/ws_server h3/h3_server; do
    name=$(basename $s)
    # shellcheck disable=SC2086
    mojo build -I . $FLAGS $LINK tests/$s.mojo -o "$OUT/$name" >"$OUT/$name.build.log" 2>&1 ||
        { echo "building $s failed:"; grep -E error -A3 "$OUT/$name.build.log" | head; exit 1; }
done
start() { # binary log args...
    bin=$1
    log=$2
    shift 2
    perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
        "$RUN_ENV" "$OUT/$bin" "$@" >"$log" 2>&1 &
    echo $!
}
H2_PID=$(start h2_server "$OUT/h2_server.log" $PORT)
TLS_PID=$(start h2_server "$OUT/h2_server-tls.log" $((PORT + 1)) $D/test_ecdsa_cert.pem $D/test_ecdsa_key.pem)
WS_PID=$(start ws_server "$OUT/ws_server.log" $((PORT + 2)) -)
H3_PID=$(start h3_server "$OUT/h3_server.log" $D/test_ecdsa_cert.pem $D/test_ecdsa_key.pem 1)
RETRY_PID=$(start h3_server "$OUT/h3_server-retry.log" $D/test_ecdsa_cert.pem $D/test_ecdsa_key.pem 1 retry)
trap 'kill $H2_PID $TLS_PID $WS_PID $H3_PID $RETRY_PID 2>/dev/null' EXIT
# aioquic for the HTTP/3 lanes: quic-check's virtualenv (made here if not).
QPY=$ROOT/build/conformance/quicvenv/bin/python3
if [ ! -x "$QPY" ]; then
    python3 -m venv "$ROOT/build/conformance/quicvenv" && "$ROOT/build/conformance/quicvenv/bin/pip" install -q "aioquic==1.7.2" ||
        { echo "virtualenv setup failed"; exit 1; }
fi
sleep 2
echo "== network fuzzing: $CASES cases per lane, seed $SEED$([ "${ASAN:-1}" = 1 ] && echo ', AddressSanitizer')"
failed=0
lane() { # target port [--tls]
    perl -e 'alarm 3600; exec @ARGV' python3 -I tests/fuzz/net_fuzz.py --target "$1" --port "$2" ${3:-} \
        --cases "$CASES" --seed "$SEED" --keep "$OUT/cases" --stats || failed=$((failed + 1))
}
lane h1 $PORT
lane h2 $PORT
lane h2 $((PORT + 1)) --tls
lane ws $((PORT + 2))
h3_lane() { # log [--retry]
    port=$(awk '/^ready/ {print $2}' "$1")
    [ -n "$port" ] || { echo "FAIL: $(basename "$1") didn't start"; failed=$((failed + 1)); return; }
    perl -e 'alarm 3600; exec @ARGV' "$QPY" -I tests/fuzz/h3_fuzz.py --port "$port" ${2:-} \
        --cases "$CASES" --seed "$SEED" --stats || failed=$((failed + 1))
}
h3_lane "$OUT/h3_server.log"
h3_lane "$OUT/h3_server-retry.log" --retry
kill -TERM $H2_PID $TLS_PID $WS_PID $H3_PID $RETRY_PID 2>/dev/null
sleep 2
for log in "$OUT/h2_server.log" "$OUT/h2_server-tls.log" "$OUT/ws_server.log" "$OUT/h3_server.log" "$OUT/h3_server-retry.log"; do
    if grep -qE "ERROR: AddressSanitizer|Assert Error|SUMMARY: AddressSanitizer|Segmentation|ABORT" "$log"; then
        echo "FAIL $(basename "$log"):"
        grep -E "ERROR: AddressSanitizer|Assert Error|SUMMARY|#[0-9] " "$log" | head -12
        failed=$((failed + 1))
    fi
done
[ "$failed" = 0 ] && echo "servers: no sanitizer reports" || { echo "$failed problem(s)"; exit 1; }
