#!/bin/sh
# gRPC code generation, checked against protobuf's own: from
# tests/grpc/codegen/kitchen.proto, tools/proto_to_mojo.py makes the Mojo
# bindings that tests/grpc/codegen/kitchen_server.mojo serves, and
# grpcio-tools (protoc) makes the Python ones that
# tests/grpc/codegen/kitchen_check.py calls it with. Also: what the
# generator refuses, and that it says so. Then the other way round: the
# client the generator makes (tests/grpc/codegen/kitchen_client.mojo, on
# mojo_http.grpc's client) calls that server, and grpcio's own
# (tests/grpc/proxy/py_kitchen_server.py, set to gzip its replies).
#
#   pixi run grpc-codegen-check
#   ASAN=1 pixi run grpc-codegen-check     # the server built with AddressSanitizer
#
# grpcio and grpcio-tools (Apache-2.0) are installed into a virtualenv
# under build/, at pinned versions. Nothing is vendored. GRPC_PORT picks
# the first of two ports (18571).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
OUT=$ROOT/build/grpc-codegen
PORT=${GRPC_PORT:-18571}
LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
FLAGS=""
if [ "${ASAN:-0}" = 1 ]; then
    FLAGS="-g1 --sanitize address"
    export ASAN_OPTIONS=detect_leaks=0:abort_on_error=1
    echo "== server built with AddressSanitizer"
fi
mkdir -p "$OUT/py"
PY=$OUT/venv/bin/python3
if [ ! -x "$PY" ] || ! "$PY" -c "import grpc_tools" 2>/dev/null; then
    python3 -m venv "$OUT/venv" && "$OUT/venv/bin/pip" install -q grpcio==1.76.0 grpcio-tools==1.76.0 ||
        { echo "grpcio virtualenv setup failed"; exit 1; }
fi
bad=0
# What the generator doesn't do, it says.
refuse() {
    printf '%s\n' "$2" >"$OUT/refused.proto"
    if python3 -I tools/proto_to_mojo.py "$OUT/refused.proto" -o "$OUT/refused.mojo" 2>"$OUT/refused.log"; then
        echo "FAIL generated for $1"
        bad=1
    elif grep -q "$3" "$OUT/refused.log"; then
        echo "ok   refused: $1"
    else
        echo "FAIL $1: $(cat "$OUT/refused.log")"
        bad=1
    fi
}
refuse "proto2" 'syntax = "proto2"; message M { optional int32 a = 1; }' "only proto3"
refuse "an import" 'syntax = "proto3"; import "other.proto"; message M { int32 a = 1; }' "imports"
refuse "a type that isn't there" 'syntax = "proto3"; message M { Other a = 1; }' "isn't defined"
refuse "a field number used twice" 'syntax = "proto3"; message M { int32 a = 1; int32 b = 1; }' "used twice"
refuse "a map keyed by a float" 'syntax = "proto3"; message M { map<double, int32> a = 1; }' "a map's key"
refuse "an enum that doesn't start at 0" 'syntax = "proto3"; enum E { A = 1; }' "first value is 0"
# A schema whose field has the name the generator would give a helper of its
# own (a oneof's reset): the field keeps its name, and the bindings build and
# read. The bytes: the field, then the oneof's `number`, its `word`, and
# `number` again, which is then the member set, alone.
mkdir -p "$OUT/names"
cat >"$OUT/names/names.proto" <<'PROTO'
syntax = "proto3";
message Choice {
  int32 _reset_value = 1;
  oneof value {
    int32 number = 2;
    string word = 3;
  }
}
PROTO
cat >"$OUT/names/names_test.mojo" <<'MOJO'
from names_pb import Choice


def main():
    var data: List[UInt8] = [8, 5, 16, 7, 26, 1, 119, 16, 9]
    var c = Choice()
    var ok = c.parse(Span(data))
    print(ok, c._reset_value, c.which_value, c.number, c.word.byte_length())
MOJO
if python3 -I tools/proto_to_mojo.py "$OUT/names/names.proto" -o "$OUT/names/names_pb.mojo" 2>"$OUT/names/gen.log" &&
    mojo build -I . -I "$OUT/names" "$OUT/names/names_test.mojo" -o "$OUT/names/names_test" >"$OUT/names/build.log" 2>&1 &&
    [ "$("$OUT/names/names_test")" = "True 5 2 9 0" ]; then
    echo "ok   a field named as a generated helper would be: kept, and read"
else
    echo "FAIL a field named as a generated helper would be (see $OUT/names)"
    bad=1
fi
python3 -I tools/proto_to_mojo.py tests/grpc/codegen/kitchen.proto -o "$OUT/kitchen_pb.mojo" || { echo "FAIL generating the Mojo bindings"; exit 1; }
"$PY" -m grpc_tools.protoc -I tests/grpc/codegen --python_out="$OUT/py" --grpc_python_out="$OUT/py" tests/grpc/codegen/kitchen.proto ||
    { echo "FAIL generating the Python bindings"; exit 1; }
# shellcheck disable=SC2086
mojo build -I . -I "$OUT" $FLAGS $LINK tests/grpc/codegen/kitchen_server.mojo -o "$OUT/kitchen_server" >"$OUT/build.log" 2>&1 || {
    echo "FAIL building the generated bindings (see $OUT/build.log)"
    exit 1
}
# shellcheck disable=SC2086
mojo build -I . -I "$OUT" $FLAGS $LINK tests/grpc/codegen/kitchen_client.mojo -o "$OUT/kitchen_client" >"$OUT/client-build.log" 2>&1 || {
    echo "FAIL building the generated client (see $OUT/client-build.log)"
    exit 1
}
"$OUT/kitchen_server" "$PORT" >"$OUT/server.log" 2>&1 &
SERVER=$!
trap 'kill $SERVER 2>/dev/null' EXIT
i=0
until grep -q "listening" "$OUT/server.log" 2>/dev/null; do
    i=$((i + 1))
    [ $i -lt 50 ] || { echo "the server didn't start (see $OUT/server.log)"; exit 1; }
    sleep 0.1
done
if perl -e 'alarm 180; exec @ARGV' "$PY" -I tests/grpc/codegen/kitchen_check.py "$PORT" "$OUT/py" >"$OUT/check.log" 2>&1; then
    printf 'ok   %-40s %s checks\n' "kitchen_check.py" "$(grep -c '^ok' "$OUT/check.log")"
else
    echo "FAIL kitchen_check.py:"
    grep -v '^ok' "$OUT/check.log" | head -20 | cut -c1-600 | sed 's/^/       /'
    bad=1
fi
client() { # client NAME PORT [py]
    name=$1
    shift
    if perl -e 'alarm 120; exec @ARGV' "$OUT/kitchen_client" "$@" >"$OUT/client.log" 2>&1; then
        printf 'ok   %-40s %s checks\n' "$name" "$(grep -c '^ok' "$OUT/client.log")"
    else
        echo "FAIL $name:"
        grep -v '^ok' "$OUT/client.log" | head -20 | cut -c1-600 | sed 's/^/       /'
        bad=1
    fi
    if grep -q "AddressSanitizer" "$OUT/client.log"; then
        bad=1
    fi
}
client "kitchen_client.mojo, to this server" "$PORT"
kill $SERVER 2>/dev/null
wait $SERVER 2>/dev/null
# (grpcio's server compressing every reply, so the client reads them coded.)
"$PY" -I tests/grpc/proxy/py_kitchen_server.py "$((PORT + 1))" "$OUT/py" gzip >"$OUT/py_server.log" 2>&1 &
SERVER=$!
i=0
until grep -q "listening" "$OUT/py_server.log" 2>/dev/null; do
    i=$((i + 1))
    [ $i -lt 100 ] || { echo "grpcio's server didn't start (see $OUT/py_server.log)"; exit 1; }
    sleep 0.1
done
client "kitchen_client.mojo, to grpcio's server" "$((PORT + 1))" py
kill $SERVER 2>/dev/null
wait $SERVER 2>/dev/null
if grep -q "AddressSanitizer\|ABORT" "$OUT/server.log"; then
    echo "FAIL the server's log:"
    grep -m 5 "ERROR\|SUMMARY\|ABORT" "$OUT/server.log" | sed 's/^/       /'
    bad=1
fi
[ $bad -eq 0 ] && echo "== all passed"
exit $bad
