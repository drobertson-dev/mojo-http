#!/bin/sh
# Stage mojo-http's three entries into an HttpArena checkout:
#   frameworks/mojo-http        this directory's files, and a `git archive` of
#                               COMMIT (default HEAD) as the image's source;
#   frameworks/mojo-http_nginx  nginx/: the gateway profiles and production-stack,
#                               nginx at the edge;
#   frameworks/mojo-http_caddy  caddy/: the gateway profiles, Caddy at the edge.
# The two stacks build their server from ../mojo-http, so stage all three.
#
#   sh bench/httparena/prepare.sh /path/to/HttpArena [COMMIT]
set -eu
ARENA=${1:?usage: prepare.sh /path/to/HttpArena [COMMIT]}
COMMIT=${2:-HEAD}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
FW=$ARENA/frameworks

DEST=$FW/mojo-http
mkdir -p "$DEST"
# Files from before the split, which would put this entry in the stacks' lane.
rm -rf "$DEST"/compose.*.yml "$DEST/proxy" "$DEST/proxy-production"
cp "$HERE/Dockerfile" "$HERE/entrypoint.sh" "$HERE/server.mojo" "$HERE/meta.json" "$HERE/fortunes.html" "$DEST/"
git -C "$ROOT" archive --format=tar -o "$DEST/mojo-http.tar" "$COMMIT"

mkdir -p "$FW/mojo-http_caddy/proxy" "$FW/mojo-http_nginx/proxy" "$FW/mojo-http_nginx/proxy-h3" \
    "$FW/mojo-http_nginx/proxy-production"
cp "$HERE/caddy/meta.json" "$HERE/caddy/compose.gateway.yml" "$HERE/caddy/compose.gateway-h3.yml" \
    "$HERE/caddy/compose.gateway-mojo.yml" "$FW/mojo-http_caddy/"
cp "$HERE/caddy/proxy/Dockerfile" "$HERE/caddy/proxy/Caddyfile" "$FW/mojo-http_caddy/proxy/"
cp "$HERE/nginx/meta.json" "$HERE/nginx/compose.gateway.yml" "$HERE/nginx/compose.gateway-h3.yml" \
    "$HERE/nginx/compose.production-stack.yml" "$FW/mojo-http_nginx/"
cp "$HERE/nginx/proxy/Dockerfile" "$HERE/nginx/proxy/nginx.conf" "$FW/mojo-http_nginx/proxy/"
cp "$HERE/nginx/proxy-h3/Dockerfile" "$HERE/nginx/proxy-h3/nginx.conf" "$FW/mojo-http_nginx/proxy-h3/"
cp "$HERE/nginx/proxy-production/Dockerfile" "$HERE/nginx/proxy-production/nginx.conf" \
    "$FW/mojo-http_nginx/proxy-production/"
echo "staged $(git -C "$ROOT" rev-parse --short "$COMMIT") in $DEST, mojo-http_caddy and mojo-http_nginx"
