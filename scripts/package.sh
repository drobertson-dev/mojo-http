#!/bin/sh
# The library as precompiled Mojo packages, for depending on it without its
# source: mojo_http, http_client and http_app as `.mojoc` files, built by the
# pinned compiler (a `.mojoc` works only with the compiler that built it),
# into build/package/lib/mojo/, with a MANIFEST of versions and digests.
# Then a consumer check: examples/api_server.mojo and outbound_app.mojo,
# copied out of the repository and built against those files alone; the
# first serves a request.
#
#   pixi run package
#
# A consumer builds with `-I <dir with the .mojoc files>` and links AWS-LC's
# libcrypto, as the tests do:
#   mojo build -I build/package/lib/mojo -Xlinker -L$CONDA_PREFIX/lib \
#       -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib app.mojo
set -eu
: "${CONDA_PREFIX:?run through pixi}"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=$ROOT/build/package
LIB=$OUT/lib/mojo
rm -rf "$OUT"
mkdir -p "$LIB"
cd "$ROOT"
# Package the tracked sources (with any edits), not whatever else sits in the
# tree: `mojo package` compiles every .mojo file it finds, a scratch file or
# the ._ files macOS's tar adds to a copy.
SRC=$OUT/src
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git ls-files -- mojo_http http_client http_app
else
    find mojo_http http_client http_app -name '*.mojo' ! -name '._*'
fi | while IFS= read -r f; do
    [ -f "$f" ] || continue
    mkdir -p "$SRC/$(dirname "$f")"
    cp "$f" "$SRC/$f"
done
for p in mojo_http http_client http_app; do
    mojo package "$SRC/$p" -I "$SRC" -o "$LIB/$p.mojoc" >"$OUT/$p.log" 2>&1 || {
        echo "FAIL packaging $p (see $OUT/$p.log)"
        exit 1
    }
done
{
    echo "mojo-http $(sed -n 's/^version = "\(.*\)"/\1/p' pixi.toml | head -1)"
    COMMIT=$(git rev-parse --short HEAD 2>/dev/null || echo unknown)
    git diff --quiet HEAD -- mojo_http http_client http_app 2>/dev/null || [ "$COMMIT" = unknown ] || COMMIT="$COMMIT-dirty"
    echo "commit $COMMIT"
    echo "compiler $(mojo --version 2>&1 | head -1)"
    echo "platform $(uname -s)-$(uname -m)"
    for f in "$LIB"/*.mojoc; do
        echo "sha256 $(shasum -a 256 "$f" | cut -d' ' -f1) $(basename "$f")"
    done
} >"$OUT/MANIFEST"
cat "$OUT/MANIFEST"

# The consumer: outside the repository, the packages only.
CHECK=$(mktemp -d "${TMPDIR:-/tmp}/mojo-http-consumer.XXXXXX")
cp examples/api_server.mojo examples/outbound_app.mojo "$CHECK/"
cd "$CHECK"
for e in api_server outbound_app; do
    mojo build -I "$LIB" -Xlinker "-L$CONDA_PREFIX/lib" -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker "$CONDA_PREFIX/lib" \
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
if [ "$STATUS" = 200 ]; then
    echo "ok   consumer: api_server and outbound_app built from the packages alone; GET /items -> 200"
    rm -rf "$CHECK"
else
    echo "FAIL consumer: GET /items -> $STATUS (see $CHECK)"
    exit 1
fi
