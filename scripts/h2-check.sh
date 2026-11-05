#!/bin/sh
# HTTP/2 conformance and behaviour: h2spec, tests/h2/h2_check.py and curl
# against tests/h2/h2_server.mojo, in cleartext (prior knowledge) and over
# TLS (ALPN h2).
#
#   pixi run h2-check            # everything
#   pixi run h2-check rapid      # only h2_check.py checks containing "rapid"
#   ASAN=1 pixi run h2-check     # server built with AddressSanitizer
#
# h2spec (MIT) is fetched at a pinned commit into build/conformance and built
# with Go; h2_check.py's client libraries (hyperframe, hpack, both MIT) go
# into a virtualenv there, at pinned versions, as does grpcio (Apache-2.0)
# for tests/grpc/grpc_check.py. Nothing is vendored. An h2spec
# failure is accepted only when tests/h2/h2spec-expected.txt lists it.
# Logs: build/conformance/logs.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
CONF=$ROOT/build/conformance
LOGS=$CONF/logs
EXPECTED=$ROOT/tests/h2/h2spec-expected.txt
FILTER=${1:-}
PORT=${H2_PORT:-18560}
TLS_PORT=$((PORT + 1))
H2SPEC_REV=af83a65f0b6273ef38bf778d400d98892e7653d8
D=tests/tls/data

fetch() { # dir url commit
    if [ ! -d "$1/.git" ]; then
        mkdir -p "$1" && git -C "$1" init -q && git -C "$1" fetch -q --depth 1 "$2" "$3" &&
            git -C "$1" checkout -q FETCH_HEAD || { echo "fetching $2 failed"; exit 1; }
    fi
    [ "$(git -C "$1" rev-parse HEAD)" = "$3" ] || { echo "$1 is not at $3"; exit 1; }
}
# H2SPEC_BIN: a prebuilt h2spec, for machines without Go (h2-check-linux.sh).
H2SPEC=${H2SPEC_BIN:-$CONF/h2spec-bin}
if [ -z "${H2SPEC_BIN:-}" ]; then
    fetch "$CONF/h2spec" https://github.com/summerwind/h2spec.git $H2SPEC_REV
    if [ ! -x "$H2SPEC" ]; then
        (cd "$CONF/h2spec" && go build -o "$H2SPEC" ./cmd/h2spec) || { echo "building h2spec failed"; exit 1; }
    fi
fi
[ "${H2SPEC_FETCH_ONLY:-0}" = 1 ] && exit 0
PY=$CONF/h2venv/bin/python3
if [ ! -x "$PY" ]; then
    python3 -m venv "$CONF/h2venv" && "$CONF/h2venv/bin/pip" install -q hyperframe==6.1.0 hpack==4.1.0 ||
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
mkdir -p "$LOGS"
# shellcheck disable=SC2086
mojo build -I . $FLAGS $LINK tests/h2/h2_server.mojo -o "$CONF/h2_server" >"$LOGS/h2-build.log" 2>&1 || {
    echo "build failed (see $LOGS/h2-build.log)"
    exit 1
}

start() { # log args...
    log=$1
    shift
    perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
        "$RUN_ENV" "$CONF/h2_server" "$@" >"$log" 2>&1 &
    echo $!
}
PLAIN_PID=$(start "$LOGS/h2-server.log" $PORT)
TLS_PID=$(start "$LOGS/h2-server-tls.log" $TLS_PORT $D/test_ecdsa_cert.pem $D/test_ecdsa_key.pem)
trap 'kill $PLAIN_PID $TLS_PID 2>/dev/null' EXIT
sleep 1
failed=0

if [ -z "$FILTER" ]; then
    for lane in h2c tls; do
        if [ $lane = tls ]; then args="-p $TLS_PORT -t -k"; else args="-p $PORT"; fi
        log=$LOGS/h2spec-$lane.log
        # shellcheck disable=SC2086
        perl -e 'alarm 300; exec @ARGV' "$H2SPEC" -h 127.0.0.1 $args -o 3 >"$log" 2>&1
        summary=$(grep -E '^[0-9]+ tests' "$log")
        if [ -z "$summary" ]; then
            echo "FAIL h2spec ($lane): no summary (see $log)"
            failed=$((failed + 1))
            continue
        fi
        # Failures are listed after "Failures:" as "× N: description".
        unexpected=""
        known=0
        for name in $(sed -n '/^Failures:/,$p' "$log" | sed -n 's/^ *× [0-9]*: //p' | tr ' ' '_'); do
            if grep -v '^#' "$EXPECTED" | grep -qx "$lane $(echo "$name" | tr '_' ' ')"; then
                known=$((known + 1))
            else
                unexpected="$unexpected
       $(echo "$name" | tr '_' ' ')"
            fi
        done
        if [ -z "$unexpected" ]; then
            printf 'ok   %-40s %s, %s expected failure(s)\n' "h2spec ($lane)" "$summary" "$known"
        else
            echo "FAIL h2spec ($lane): unexpected failures:$unexpected"
            failed=$((failed + 1))
        fi
    done
fi

for lane in h2c tls; do
    if [ $lane = tls ]; then args="$TLS_PORT --tls"; else args="$PORT"; fi
    log=$LOGS/h2-check-$lane.log
    # shellcheck disable=SC2086
    if perl -e 'alarm 600; exec @ARGV' "$PY" -I tests/h2/h2_check.py $args $FILTER >"$log" 2>&1; then
        printf 'ok   %-40s %s checks\n' "h2_check.py ($lane)" "$(grep -c '^ok' "$log")"
    else
        echo "FAIL h2_check.py ($lane):"
        grep '^FAIL' "$log" | sed 's/^/       /'
        failed=$((failed + 1))
    fi
done

# gRPC with gRPC's own client (grpcio, pinned, in its own virtualenv).
GPY=$CONF/grpcvenv/bin/python3
if [ ! -x "$GPY" ]; then
    python3 -m venv "$CONF/grpcvenv" && "$CONF/grpcvenv/bin/pip" install -q grpcio==1.76.0 ||
        { echo "grpcio virtualenv setup failed"; exit 1; }
fi
if [ -z "$FILTER" ] || [ "$FILTER" = grpc ]; then
    for lane in h2c tls; do
        if [ $lane = tls ]; then args="$TLS_PORT --tls $D/test_ecdsa_cert.pem"; else args="$PORT"; fi
        log=$LOGS/grpc-check-$lane.log
        # shellcheck disable=SC2086
        if perl -e 'alarm 120; exec @ARGV' "$GPY" -I tests/grpc/grpc_check.py $args >"$log" 2>&1; then
            printf 'ok   %-40s %s checks\n' "grpc_check.py ($lane)" "$(grep -c '^ok' "$log")"
        else
            echo "FAIL grpc_check.py ($lane):"
            grep '^FAIL\|Error' "$log" | sed 's/^/       /'
            failed=$((failed + 1))
        fi
    done
fi

if [ -z "$FILTER" ] && command -v curl >/dev/null; then
    # A message compressed with a coding the server doesn't take (br):
    # refused, as UNIMPLEMENTED (Trailers-Only). gzip and deflate are
    # grpc_check.py's.
    printf '\001\000\000\000\002\010\001' > "$CONF/grpc-compressed.bin"
    status=$(curl -s --http2-prior-knowledge -X POST --data-binary "@$CONF/grpc-compressed.bin" \
        -H 'content-type: application/grpc' -H 'grpc-encoding: br' -H 'te: trailers' -D - -o /dev/null \
        http://127.0.0.1:$PORT/benchmark.BenchmarkService/GetSum | tr -d '\r' | sed -n 's/^grpc-status: //p')
    # Trailers: after the body on HTTP/2, in the last chunk on HTTP/1.1.
    t2=$(curl -s --http2-prior-knowledge -D - http://127.0.0.1:$PORT/a/t/stream | tr -d '\r' | sed -n '/^piece/,$p' | tr '\n' '|')
    t1=$(curl -s --http1.1 --raw http://127.0.0.1:$PORT/t/body | tr -d '\r' | tr '\n' '|')
    if [ "$status" = 12 ] && [ "$t2" = "piece0;piece1;piece2;x-pieces: 3|" ] &&
        [ "$t1" = "c|trailed body|0|x-checksum: abc123|x-count: 2||" ]; then
        printf 'ok   %-40s %s\n' "curl: trailers, gRPC" "br-coded message refused, h2 and h1 trailers"
    else
        echo "FAIL curl trailers/gRPC: status '$status', h2 '$t2', h1 '$t1'"
        failed=$((failed + 1))
    fi
    # Prior knowledge, ALPN, and HTTP/1.1 on the same ports.
    out=$(curl -s --http2-prior-knowledge -w ' %{http_version}' http://127.0.0.1:$PORT/ 2>&1)
    out_tls=$(curl -s --http2 -w ' %{http_version}' --resolve example.test:$TLS_PORT:127.0.0.1 \
        --cacert $D/test_ecdsa_cert.pem https://example.test:$TLS_PORT/ 2>&1)
    out_h1=$(curl -s --http1.1 -w ' %{http_version}' --resolve example.test:$TLS_PORT:127.0.0.1 \
        --cacert $D/test_ecdsa_cert.pem https://example.test:$TLS_PORT/ 2>&1)
    if [ "$out" = "Hello, World! 2" ] && [ "$out_tls" = "Hello, World! 2" ] && [ "$out_h1" = "Hello, World! 1.1" ]; then
        printf 'ok   %-40s %s\n' "curl" "h2c, h2 (ALPN), http/1.1 (ALPN)"
    else
        echo "FAIL curl: '$out' '$out_tls' '$out_h1'"
        failed=$((failed + 1))
    fi
fi

for log in "$LOGS"/h2-server*.log; do
    if grep -q AddressSanitizer "$log"; then
        echo "FAIL server: AddressSanitizer report in $log"
        failed=$((failed + 1))
    fi
done
if [ $failed -gt 0 ]; then
    echo "== $failed lane(s) failed"
    exit 1
fi
echo "== all passed"
