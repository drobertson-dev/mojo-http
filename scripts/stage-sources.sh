#!/bin/sh
# A copy of the sources a packaged build compiles, at a path that says
# nothing about the machine: the compiler puts the paths of the files it
# compiles into what it builds (a program holds one for each source file
# that can report where an error was raised), so a package built from a
# checkout would carry that checkout's path, and with it a user's name.
#
#   SRC=$(sh scripts/stage-sources.sh mojo_http examples/asgi_server.mojo) || exit 1
#   mojo build -I "$SRC" "$SRC/examples/asgi_server.mojo" ...
#   sh scripts/stage-sources.sh --remove
#
# Prints the directory: /tmp/mojo-http-src, or MOJO_HTTP_STAGE (the same
# path on every machine, so that two builds of one commit compile the same
# file names). It holds the tracked files under the paths given, with any
# edits: not whatever else sits in the tree (`mojo precompile` compiles
# every .mojo file it finds). Outside git (a recipe's copy of the source):
# the files there, minus the ._ files macOS's tar adds. One packaging build
# at a time uses it: a build that finds it there replaces it.
set -eu
STAGE=${MOJO_HTTP_STAGE:-/tmp/mojo-http-src}
case $STAGE in
    /*/*) ;;
    *) echo "stage-sources: MOJO_HTTP_STAGE must be an absolute path below the root: $STAGE" >&2; exit 1 ;;
esac
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
rm -rf "${STAGE:?}"
[ "${1:-}" = --remove ] && exit 0
mkdir -p "$STAGE"
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git ls-files -- "$@"
else
    find "$@" -type f ! -name '._*'
fi | while IFS= read -r f; do
    [ -f "$f" ] || continue
    mkdir -p "$STAGE/$(dirname "$f")"
    cp "$f" "$STAGE/$f"
done
echo "$STAGE"
