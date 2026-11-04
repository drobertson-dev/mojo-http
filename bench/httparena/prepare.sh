#!/bin/sh
# Stage mojo-http's entry into an HttpArena checkout, as
# frameworks/mojo-http: this directory's files and a `git archive` of
# COMMIT (default HEAD) as the image's source.
#
#   sh bench/httparena/prepare.sh /path/to/HttpArena [COMMIT]
set -eu
ARENA=${1:?usage: prepare.sh /path/to/HttpArena [COMMIT]}
COMMIT=${2:-HEAD}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
DEST=$ARENA/frameworks/mojo-http
mkdir -p "$DEST"
cp "$HERE/Dockerfile" "$HERE/entrypoint.sh" "$HERE/server.mojo" "$HERE/meta.json" "$HERE/fortunes.html" \
    "$HERE/compose.gateway.yml" "$HERE/compose.gateway-h3.yml" "$HERE/compose.gateway-mojo.yml" \
    "$HERE/compose.production-stack.yml" "$DEST/"
mkdir -p "$DEST/proxy" "$DEST/proxy-production"
cp "$HERE/proxy/Dockerfile" "$HERE/proxy/Caddyfile" "$DEST/proxy/"
cp "$HERE/proxy-production/Dockerfile" "$HERE/proxy-production/nginx.conf" "$DEST/proxy-production/"
git -C "$ROOT" archive --format=tar -o "$DEST/mojo-http.tar" "$COMMIT"
echo "staged $(git -C "$ROOT" rev-parse --short "$COMMIT") in $DEST"
