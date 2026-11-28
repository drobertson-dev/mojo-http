#!/bin/sh
# The two conda packages, built by rattler-build into build/conda for this
# platform and tested there. Nothing is uploaded.
#
#   mojo-http-toolchain   the pinned archive of this project's toolchain
#                         (toolchain/dist.lock.json), unchanged, as
#                         `mojo-patched` (recipe/toolchain)
#   mojo-http             the library precompiled by it (recipe/recipe.yaml);
#                         depends on exactly that toolchain
#
#   pixi run package-conda
#
# The archive is fetched from its release if it is not on disk, and checked
# and unpacked by toolchain/dist.py, whose tree is the toolchain package's
# source. The toolchain's version is Mojo's with the pin's revision
# (1.2.0.1), and its build string carries the recipe's hash.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
LAUNCHER=$(python3 toolchain/dist.py install | tail -1)
TOOLCHAIN_TREE=$(dirname "$(dirname "$LAUNCHER")")
python3 toolchain/dist.py check --pinned "$TOOLCHAIN_TREE"
TOOLCHAIN_VERSION=$(python3 -c "
import json
pin = json.load(open('toolchain/dist.lock.json'))
recipe = json.load(open('toolchain/toolchain.lock.json'))
print(recipe['bootstrap_mojo'] + '.' + str(pin['toolchain']['revision']))")
TOOLCHAIN_RECIPE=$(python3 -c "
import json
print(json.load(open('toolchain/dist.lock.json'))['toolchain']['recipe_sha256'][:12])")
MOJO_HTTP_VERSION=$(sed -n 's/^version = "\(.*\)"/\1/p' pixi.toml | head -1)
MOJO_HTTP_COMMIT=$(git rev-parse --short HEAD 2>/dev/null || echo unknown)
if git rev-parse --is-inside-work-tree >/dev/null 2>&1 && ! git diff --quiet HEAD -- mojo_http http_client http_app; then
    MOJO_HTTP_COMMIT="$MOJO_HTTP_COMMIT-dirty"
fi
export TOOLCHAIN_TREE TOOLCHAIN_VERSION TOOLCHAIN_RECIPE MOJO_HTTP_VERSION MOJO_HTTP_COMMIT
case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) SUBDIR=linux-64 ;;
    Linux-aarch64) SUBDIR=linux-aarch64 ;;
    *) echo "the packages are built on Linux for now (toolchain/README.md: platforms)" >&2; exit 1 ;;
esac
# An earlier build of the same version goes first, from the channel and
# from rattler's package cache: rattler-build keeps the index entry of a
# package it finds under the same file name (the channel would describe a
# file that is no longer there; scripts/conda-channel-check.py), and may
# test the copy it unpacked before (an old test, on new files;
# scripts/conda-cache-forget.sh). So does the package of the same library
# under its earlier name, mojo-http-patched.
find "build/conda/$SUBDIR" -maxdepth 1 -type f \( \
    -name "mojo-http-toolchain-$TOOLCHAIN_VERSION-r${TOOLCHAIN_RECIPE}_0.conda" \
    -o -name "mojo-http-$MOJO_HTTP_VERSION-*.conda" \
    -o -name "mojo-http-patched-*.conda" \) -delete 2>/dev/null || true
sh scripts/conda-cache-forget.sh "mojo-http-toolchain-$TOOLCHAIN_VERSION-r${TOOLCHAIN_RECIPE}_0" "mojo-http-$MOJO_HTTP_VERSION-" "mojo-http-patched-"
echo "== mojo-http-toolchain $TOOLCHAIN_VERSION r${TOOLCHAIN_RECIPE}_0"
rattler-build build --recipe recipe/toolchain/recipe.yaml --output-dir build/conda \
    -c conda-forge "$@"
echo "== mojo-http $MOJO_HTTP_VERSION"
rattler-build build --recipe recipe/recipe.yaml --output-dir build/conda \
    -c conda-forge "$@"
python3 scripts/conda-channel-check.py "build/conda/$SUBDIR"
