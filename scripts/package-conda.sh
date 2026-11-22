#!/bin/sh
# The conda package (recipe/recipe.yaml), built by rattler-build into
# build/conda for this platform, then tested there: the recipe's test builds
# two examples against the installed package and serves a request. Nothing
# is uploaded.
#
#   pixi run package-conda
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
MOJO_HTTP_COMMIT=$(git rev-parse --short HEAD 2>/dev/null || echo unknown)
if git rev-parse --is-inside-work-tree >/dev/null 2>&1 && ! git diff --quiet HEAD -- mojo_http http_client http_app; then
    MOJO_HTTP_COMMIT="$MOJO_HTTP_COMMIT-dirty"
fi
export MOJO_HTTP_COMMIT
case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) SUBDIR=linux-64 ;;
    Linux-aarch64) SUBDIR=linux-aarch64 ;;
    Darwin-arm64) SUBDIR=osx-arm64 ;;
    *) echo "unsupported host" >&2; exit 1 ;;
esac
VERSION=$(sed -n 's/^version = "\(.*\)"/\1/p' pixi.toml | head -1)
# An earlier build of this version goes first, or the channel's index would
# keep describing it (scripts/conda-channel-check.py), and rattler's cache
# might hand its unpacked copy to the test (scripts/conda-cache-forget.sh).
rm -f "build/conda/$SUBDIR"/mojo-http-"$VERSION"-*.conda
sh scripts/conda-cache-forget.sh "mojo-http-$VERSION-"
rattler-build build --recipe recipe/recipe.yaml --output-dir build/conda \
    -c https://conda.modular.com/max -c conda-forge "$@"
python3 scripts/conda-channel-check.py "build/conda/$SUBDIR"
