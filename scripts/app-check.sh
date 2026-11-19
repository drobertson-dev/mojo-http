#!/bin/sh
# The Forms application (examples/forms), checked as one: PostgreSQL 18 in
# Docker, the summarizer, the API on two workers and the gateway in front
# of it, then tests/app/forms_check.py: what examples/forms/README.md
# lists under "What it has to pass". These passing is the project's
# feature freeze for 1.0.
#
#   pixi run app-check
#   ASAN=1 pixi run app-check        # the three programs built with AddressSanitizer
#
# Needs Docker (postgres:18). grpcio and grpcio-tools (Apache-2.0) are
# installed into a virtualenv under build/, at pinned versions; nothing is
# vendored. FORMS_PORT is the first of four ports used (18590: gateway,
# API, summarizer, PostgreSQL).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
OUT=$ROOT/build/forms
BASE=${FORMS_PORT:-18590}
GATEWAY=$BASE
API=$((BASE + 1))
SUMMARIZER=$((BASE + 2))
PGPORT=$((BASE + 3))
PG=mojo-http-forms-pg
LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
FLAGS=""
if [ "${ASAN:-0}" = 1 ]; then
    FLAGS="-g1 --sanitize address"
    export ASAN_OPTIONS=detect_leaks=0:abort_on_error=1
    echo "== built with AddressSanitizer"
fi
mkdir -p "$OUT/py"
# The generated bindings in the tree are what the generator makes now.
python3 -I tools/proto_to_mojo.py examples/forms/forms.proto -o "$OUT/forms_pb.mojo" || exit 1
if ! cmp -s "$OUT/forms_pb.mojo" examples/forms/forms_pb.mojo; then
    echo "FAIL examples/forms/forms_pb.mojo isn't what tools/proto_to_mojo.py generates from forms.proto: regenerate it"
    exit 1
fi
for prog in summarizer api gateway; do
    # shellcheck disable=SC2086
    mojo build -I . -I examples/forms $FLAGS $LINK examples/forms/$prog.mojo -o "$OUT/forms_$prog" >"$OUT/$prog.build.log" 2>&1 || {
        echo "FAIL building examples/forms/$prog.mojo (see $OUT/$prog.build.log)"
        exit 1
    }
done
PY=$ROOT/build/grpc-codegen/venv/bin/python3
if [ ! -x "$PY" ] || ! "$PY" -c "import grpc_tools" 2>/dev/null; then
    mkdir -p "$ROOT/build/grpc-codegen"
    python3 -m venv "$ROOT/build/grpc-codegen/venv" && "$ROOT/build/grpc-codegen/venv/bin/pip" install -q grpcio==1.76.0 grpcio-tools==1.76.0 ||
        { echo "grpcio virtualenv setup failed"; exit 1; }
fi
"$PY" -m grpc_tools.protoc -I examples/forms --python_out="$OUT/py" --grpc_python_out="$OUT/py" examples/forms/forms.proto || exit 1

PIDS=""
cleanup() {
    for p in $PIDS; do kill "$p" 2>/dev/null; done
    docker rm -f $PG >/dev/null 2>&1
}
trap cleanup EXIT
docker rm -f $PG >/dev/null 2>&1
docker run -d --name $PG -e POSTGRES_USER=forms -e POSTGRES_PASSWORD=forms -e POSTGRES_DB=forms \
    -p "127.0.0.1:$PGPORT:5432" postgres:18 >/dev/null || { echo "starting postgres:18 failed"; exit 1; }
i=0
until docker exec $PG psql -U forms -d forms -h 127.0.0.1 -c 'select 1' >/dev/null 2>&1; do
    i=$((i + 1))
    [ $i -lt 120 ] || { echo "PostgreSQL didn't come up"; exit 1; }
    sleep 0.5
done
wait_for() {
    i=0
    until grep -q "listening" "$1" 2>/dev/null; do
        i=$((i + 1))
        [ $i -lt 100 ] || { echo "$1: not listening"; cat "$1"; exit 1; }
        sleep 0.1
    done
}
"$OUT/forms_summarizer" $SUMMARIZER >"$OUT/summarizer.log" 2>&1 &
SUMMARIZER_PID=$!
FORMS_DATABASE_URL="postgres://forms:forms@127.0.0.1:$PGPORT/forms" FORMS_SUMMARIZER_URL="http://127.0.0.1:$SUMMARIZER" \
    FORMS_IDLE_SECONDS=2 "$OUT/forms_api" $API 2 >"$OUT/api.log" 2>&1 &
API_PID=$!
PIDS="$SUMMARIZER_PID $API_PID"
wait_for "$OUT/summarizer.log"
wait_for "$OUT/api.log"
"$OUT/forms_gateway" $GATEWAY "http://127.0.0.1:$API" 2 >"$OUT/gateway.log" 2>&1 &
PIDS="$PIDS $!"
wait_for "$OUT/gateway.log"

bad=0
if perl -e 'alarm 300; exec @ARGV' "$PY" -I tests/app/forms_check.py $GATEWAY $API $SUMMARIZER "$OUT/py" $API_PID $SUMMARIZER_PID $PG >"$OUT/check.log" 2>&1; then
    printf 'ok   %-40s %s checks\n' "forms_check.py" "$(grep -c '^ok' "$OUT/check.log")"
else
    echo "FAIL forms_check.py:"
    grep -v '^ok' "$OUT/check.log" | head -30 | cut -c1-700 | sed 's/^/       /'
    bad=1
fi
if [ $bad -eq 0 ]; then
    # (The check's last act was to ask the API to stop.)
    wait $API_PID 2>/dev/null
    code=$?
    if [ $code -ne 0 ]; then
        echo "FAIL the API's exit status after SIGTERM: $code"
        bad=1
    fi
fi
for log in api gateway summarizer; do
    if grep -q "AddressSanitizer\|ABORT\|Segmentation" "$OUT/$log.log"; then
        echo "FAIL $log's log:"
        grep -m 5 "ERROR\|SUMMARY\|ABORT\|Segmentation" "$OUT/$log.log" | sed 's/^/       /'
        bad=1
    fi
done
[ $bad -eq 0 ] && echo "== all passed"
exit $bad
