#!/bin/sh
# A consumer of the packages, outside the repository: examples/api_server.mojo
# and outbound_app.mojo, copied to a temporary directory and built against
# the packages alone; the first serves a request. With an import directory
# (scripts/package.sh's lib/mojo), it is passed with -I; without one, the
# packages are the installed ones, beside the standard library (the conda
# package's test). Then the package's lint, mojo-http-lint, over the two
# examples: it must run, and find nothing.
#
#   sh scripts/package-check.sh [IMPORT_DIR]
#
# MOJO names the compiler (default `mojo`; `mojo-patched` for the patched
# package), PACKAGE_SEAM=patched says which seam the packages must carry
# (default: the stock one), and PACKAGE_LINT names the lint (default
# `mojo-http-lint`; `mojo-http-patched-lint` for the patched package, whose
# lint must say that it lints for the patched toolchain).
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
ENV_PREFIX=${CONDA_PREFIX:-${PREFIX:?run in an environment with mojo}}
MOJO=${MOJO:-mojo}
INCLUDE=
if [ $# -gt 0 ]; then
    INCLUDE="-I $1"
fi
CHECK=$(mktemp -d "${TMPDIR:-/tmp}/mojo-http-consumer.XXXXXX")
cp "$ROOT/examples/api_server.mojo" "$ROOT/examples/outbound_app.mojo" "$CHECK/"
cd "$CHECK"
for e in api_server outbound_app; do
    # shellcheck disable=SC2086
    "$MOJO" build $INCLUDE -Xlinker "-L$ENV_PREFIX/lib" -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker "$ENV_PREFIX/lib" \
        "$CHECK/$e.mojo" -o "$CHECK/$e" >"$CHECK/$e.log" 2>&1 || {
        echo "FAIL building $e against the packages (see $CHECK/$e.log)"
        exit 1
    }
done
PORT=${PACKAGE_PORT:-18697}
"$CHECK/api_server" "$PORT" 1 >"$CHECK/server.log" 2>&1 &
SERVER=$!
i=0
until python3 -c "import socket,sys; socket.create_connection(('127.0.0.1', int(sys.argv[1])), 1)" "$PORT" 2>/dev/null; do
    i=$((i + 1))
    [ $i -gt 60 ] && break
    sleep 0.25
done
STATUS=$(python3 -c "
import http.client, sys
c = http.client.HTTPConnection('127.0.0.1', int(sys.argv[1]), timeout=5)
c.request('GET', '/items')
print(c.getresponse().status)" "$PORT" 2>/dev/null || echo none)
kill "$SERVER" 2>/dev/null
wait "$SERVER" 2>/dev/null || true
if [ "$STATUS" != 200 ]; then
    echo "FAIL consumer: GET /items -> $STATUS (see $CHECK)"
    exit 1
fi
echo "ok   consumer: api_server and outbound_app built from the packages alone; GET /items -> 200"
# Which seam the packages carry: the one of the compiler they were built for.
printf 'from mojo_http_toolchain import DIRECT_HANDLERS\n\n\ndef main():\n    print("direct handlers:", DIRECT_HANDLERS)\n' >"$CHECK/seam.mojo"
# shellcheck disable=SC2086
"$MOJO" build $INCLUDE "$CHECK/seam.mojo" -o "$CHECK/seam" >"$CHECK/seam.log" 2>&1 || {
    echo "FAIL building the seam check (see $CHECK/seam.log)"
    exit 1
}
WANT="direct handlers: False"
[ "${PACKAGE_SEAM:-stock}" = patched ] && WANT="direct handlers: True"
if [ "$("$CHECK/seam")" != "$WANT" ]; then
    echo "FAIL consumer: the packaged seam says '$("$CHECK/seam")', want '$WANT'"
    exit 1
fi
echo "ok   consumer: the packages carry the ${PACKAGE_SEAM:-stock} seam ($WANT)"
# The lint, as an application would run it on its own sources: beside an
# import directory (PREFIX/lib/mojo -> PREFIX/bin), or on the PATH.
LINT=${PACKAGE_LINT:-mojo-http-lint}
if [ -z "${PACKAGE_LINT:-}" ] && [ $# -gt 0 ] && [ -x "$1/../../bin/mojo-http-lint" ]; then
    LINT=$1/../../bin/mojo-http-lint
fi
SAYS="lint: ok"
[ "${PACKAGE_SEAM:-stock}" = patched ] && SAYS="for the patched toolchain"
if "$LINT" "$CHECK/api_server.mojo" "$CHECK/outbound_app.mojo" >"$CHECK/lint.log" 2>&1 && grep -q "lint: ok" "$CHECK/lint.log" && grep -q "$SAYS" "$CHECK/lint.log"; then
    echo "ok   consumer: $(basename "$LINT") over the two examples: nothing to report ($(sed -n 's/^lint: ok (\(.*\))$/\1/p' "$CHECK/lint.log"))"
    rm -rf "$CHECK"
else
    echo "FAIL consumer: $(basename "$LINT") (see $CHECK/lint.log)"
    exit 1
fi
