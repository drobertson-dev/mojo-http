#!/bin/sh
# Stage mojo-http's three entries into an HttpArena checkout:
#   frameworks/mojo-http        this directory's server, launcher, template,
#                               meta.json and the entry's README (ENTRY.md);
#   frameworks/mojo-http_nginx  nginx/: the gateway profiles and production-stack,
#                               nginx at the edge;
#   frameworks/mojo-http_caddy  caddy/: the gateway profiles, Caddy at the edge.
# The two stacks build their server from ../mojo-http, so all three are staged.
#
#   sh bench/httparena/prepare.sh /path/to/HttpArena [COMMIT]
#       To measure COMMIT (default HEAD), published or not. The image's
#       source is a `git archive` of it and its compiler comes from the
#       archives of the toolchain it pins (those in build/toolchain/dist:
#       `pixi run toolchain-install` leaves this platform's), both put in the
#       build context; its Dockerfile is Dockerfile.staged. caddy's
#       compose.gateway-mojo.yml is staged too: this project's comparison,
#       no profile's file.
#
#   sh bench/httparena/prepare.sh --upstream /path/to/HttpArena
#       The entries as they go into a pull request to HttpArena: text files
#       only, with the Dockerfile that fetches mojo-http at the commit it
#       pins (MOJO_HTTP_COMMIT). Refused unless that commit is on a branch
#       of this checkout's remote, and the library, its lock file and its
#       toolchain's pin are here as they are there: the server staged is
#       then the one that commit builds.
set -eu
UPSTREAM=false
if [ "${1:-}" = --upstream ]; then
    UPSTREAM=true
    shift
fi
ARENA=${1:?usage: prepare.sh [--upstream] /path/to/HttpArena [COMMIT]}
COMMIT=${2:-HEAD}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
FW=$ARENA/frameworks

if $UPSTREAM; then
    [ $# -eq 1 ] || { echo "prepare.sh --upstream takes no commit: the Dockerfile's MOJO_HTTP_COMMIT names it" >&2; exit 2; }
    PIN=$(sed -n 's/^ARG MOJO_HTTP_COMMIT=\([0-9a-f]\{40\}\)$/\1/p' "$HERE/Dockerfile")
    [ -n "$PIN" ] || { echo "bench/httparena/Dockerfile pins no commit (ARG MOJO_HTTP_COMMIT=<40 hex digits>)" >&2; exit 1; }
    git -C "$ROOT" cat-file -e "$PIN^{commit}" 2>/dev/null \
        || { echo "the commit the Dockerfile pins, $PIN, is not in this checkout" >&2; exit 1; }
    [ -n "$(git -C "$ROOT" branch -r --contains "$PIN" 2>/dev/null)" ] \
        || { echo "the commit the Dockerfile pins, $PIN, is on no branch of the remote: push it first" >&2; exit 1; }
    git -C "$ROOT" diff --quiet "$PIN" -- mojo_http http_client http_app toolchain pixi.toml pixi.lock \
        || { echo "the library, its lock file or its toolchain has changed since $PIN, the commit the Dockerfile pins: pin a published commit that has those changes" >&2; exit 1; }
fi

DEST=$FW/mojo-http
mkdir -p "$DEST"
# What an earlier staging left: the other form's source and compiler, and
# files from before the entry was split in three.
rm -rf "$DEST"/compose.*.yml "$DEST/proxy" "$DEST/proxy-production" "$DEST/mojo-http.tar"
find "$DEST" -maxdepth 1 -name 'mojo-http-toolchain-*.tar.xz' -delete
cp "$HERE/entrypoint.sh" "$HERE/server.mojo" "$HERE/meta.json" "$HERE/fortunes.html" "$DEST/"
cp "$HERE/ENTRY.md" "$DEST/README.md"
if $UPSTREAM; then
    cp "$HERE/Dockerfile" "$DEST/Dockerfile"
else
    cp "$HERE/Dockerfile.staged" "$DEST/Dockerfile"
    git -C "$ROOT" archive --format=tar -o "$DEST/mojo-http.tar" "$COMMIT"
    # The compiler the image builds with: the archives COMMIT pins, as far as
    # they are on this machine. The image installs the one for its platform and
    # stops if it is not among them.
    STAGED=0
    for name in $(git -C "$ROOT" show "$COMMIT:toolchain/dist.lock.json" | sed -n 's/^ *"archive": "\(mojo-http-toolchain-[^"]*\.tar\.xz\)",\{0,1\}$/\1/p'); do
        if [ -f "$ROOT/build/toolchain/dist/$name" ]; then
            cp "$ROOT/build/toolchain/dist/$name" "$DEST/"
            STAGED=$((STAGED + 1))
        fi
    done
    [ "$STAGED" -gt 0 ] || { echo "no archive of the toolchain $COMMIT pins is in build/toolchain/dist: pixi run toolchain-install" >&2; exit 1; }
fi

mkdir -p "$FW/mojo-http_caddy/proxy" "$FW/mojo-http_nginx/proxy" "$FW/mojo-http_nginx/proxy-h3" \
    "$FW/mojo-http_nginx/proxy-production"
cp "$HERE/caddy/meta.json" "$HERE/caddy/README.md" "$HERE/caddy/compose.gateway.yml" \
    "$HERE/caddy/compose.gateway-h3.yml" "$FW/mojo-http_caddy/"
if $UPSTREAM; then
    rm -f "$FW/mojo-http_caddy/compose.gateway-mojo.yml"
else
    cp "$HERE/caddy/compose.gateway-mojo.yml" "$FW/mojo-http_caddy/"
fi
cp "$HERE/caddy/proxy/Dockerfile" "$HERE/caddy/proxy/Caddyfile" "$FW/mojo-http_caddy/proxy/"
cp "$HERE/nginx/meta.json" "$HERE/nginx/README.md" "$HERE/nginx/compose.gateway.yml" \
    "$HERE/nginx/compose.gateway-h3.yml" "$HERE/nginx/compose.production-stack.yml" "$FW/mojo-http_nginx/"
cp "$HERE/nginx/proxy/Dockerfile" "$HERE/nginx/proxy/nginx.conf" "$FW/mojo-http_nginx/proxy/"
cp "$HERE/nginx/proxy-h3/Dockerfile" "$HERE/nginx/proxy-h3/nginx.conf" "$FW/mojo-http_nginx/proxy-h3/"
cp "$HERE/nginx/proxy-production/Dockerfile" "$HERE/nginx/proxy-production/nginx.conf" \
    "$FW/mojo-http_nginx/proxy-production/"
if $UPSTREAM; then
    echo "staged for a pull request in $DEST, mojo-http_caddy and mojo-http_nginx: mojo-http at $(git -C "$ROOT" rev-parse --short "$PIN")"
else
    echo "staged $(git -C "$ROOT" rev-parse --short "$COMMIT") in $DEST, mojo-http_caddy and mojo-http_nginx"
fi
