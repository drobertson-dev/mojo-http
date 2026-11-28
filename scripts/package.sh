#!/bin/sh
# The library as precompiled Mojo packages, for depending on it without its
# source: mojo_http, http_client and http_app as `.mojoc` files, built by
# this project's toolchain (a `.mojoc` works only with the compiler that
# built it). They go into a prefix laid out as a conda environment with the
# toolchain's package is: PREFIX/opt/mojo-http-toolchain/lib/mojo/, beside
# that compiler's standard library, and PREFIX/share/mojo-http/MANIFEST,
# with the version, commit, compiler, toolchain, platform and digests.
# PREFIX/bin/mojo-http-lint is the lint for an application's own sources
# (tools/lint.mojo). Then, unless --no-check, scripts/package-check.sh
# builds two examples against them alone.
#
#   pixi run package                 # into build/package, then the check
#   sh scripts/package.sh --prefix "$PREFIX" --no-check   # the conda recipe
#
# The compiler: MOJO, or `mojo-patched` on the PATH (the toolchain's conda
# package), or the archive `pixi run toolchain-install` unpacked.
#
# Installed beside the toolchain's standard library, the packages import
# with no -I. A consumer that serves TLS links AWS-LC's libcrypto, as the
# tests do:
#   mojo-patched build -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc \
#       -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib app.mojo
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PREFIX_DIR=
CHECK=1
while [ $# -gt 0 ]; do
    case $1 in
        --prefix) PREFIX_DIR=$2; shift 2 ;;
        --no-check) CHECK=0; shift ;;
        *) echo "usage: package.sh [--prefix DIR] [--no-check]" >&2; exit 2 ;;
    esac
done
PREFIX_DIR=${PREFIX_DIR:-$ROOT/build/package}
LIB=$PREFIX_DIR/opt/mojo-http-toolchain/lib/mojo
if [ -z "${MOJO:-}" ]; then
    if command -v mojo-patched >/dev/null 2>&1; then
        MOJO=mojo-patched
    else
        MOJO=$(python3 "$ROOT/toolchain/dist.py" installed) || {
            echo "no compiler: pixi run toolchain-install unpacks the pinned one, or set MOJO" >&2
            exit 1
        }
    fi
fi
SHARE=$PREFIX_DIR/share/mojo-http
BIN=$PREFIX_DIR/bin
mkdir -p "$LIB" "$SHARE"
cd "$ROOT"
# Package the tracked sources (with any edits), not whatever else sits in the
# tree, compiled from a copy at a path that names no machine: what is built
# holds the paths of the files it was compiled from
# (scripts/stage-sources.sh).
WORK=$(mktemp -d "${TMPDIR:-/tmp}/mojo-http-package.XXXXXX")
SRC=$(sh "$ROOT/scripts/stage-sources.sh" mojo_http http_client http_app tools/lint.mojo) || exit 1
for p in mojo_http http_client http_app; do
    # Built aside and moved into place: a failed build leaves no package.
    "$MOJO" precompile "$SRC/$p" -I "$SRC" -o "$WORK/$p.mojoc" >"$WORK/$p.log" 2>&1 || {
        echo "FAIL packaging $p (see $WORK/$p.log)"
        exit 1
    }
done
for p in mojo_http http_client http_app; do
    mv -f "$WORK/$p.mojoc" "$LIB/$p.mojoc"
done
mkdir -p "$BIN"
"$MOJO" build -I "$SRC" "$SRC/tools/lint.mojo" -o "$BIN/mojo-http-lint" >"$WORK/lint.log" 2>&1 || {
    echo "FAIL building mojo-http-lint (see $WORK/lint.log)"
    exit 1
}
sha256() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}
{
    echo "mojo-http $(sed -n 's/^version = "\(.*\)"/\1/p' pixi.toml | head -1)"
    COMMIT=${MOJO_HTTP_COMMIT:-$(git rev-parse --short HEAD 2>/dev/null || echo unknown)}
    if git rev-parse --is-inside-work-tree >/dev/null 2>&1 && ! git diff --quiet HEAD -- mojo_http http_client http_app; then
        COMMIT="$COMMIT-dirty"
    fi
    echo "commit $COMMIT"
    echo "compiler $("$MOJO" --version 2>&1 | head -1)"
    # Which toolchain: the name and the recipe's hash in the manifest of the
    # unpacked archive the compiler is part of.
    TOOLCHAIN=$(command -v "$MOJO" || echo "$MOJO")
    TOOLCHAIN=$(dirname "$(dirname "$(readlink -f "$TOOLCHAIN")")")/share/mojo-http-toolchain/manifest.json
    if [ -f "$TOOLCHAIN" ]; then
        echo "toolchain $(sed -n 's/^ *"name": "\(.*\)",$/\1/p' "$TOOLCHAIN" | head -1)"
        echo "toolchain-recipe $(sed -n 's/^ *"recipe_sha256": "\(.*\)",$/\1/p' "$TOOLCHAIN" | head -1)"
    else
        echo "toolchain unknown (the compiler is not in an unpacked archive of this project's toolchain)"
    fi
    echo "platform $(uname -s)-$(uname -m)"
    for p in http_app http_client mojo_http; do
        echo "sha256 $(sha256 "$LIB/$p.mojoc") $p.mojoc"
    done
} >"$SHARE/MANIFEST"
cat "$SHARE/MANIFEST"
rm -rf "${WORK:?}"
sh "$ROOT/scripts/stage-sources.sh" --remove
# No package may name this machine: the checkout's path or the home
# directory. (The lint is a program: its run path names the compiler's
# libraries where they are here, which a conda build then rewrites.)
for p in mojo_http http_client http_app; do
    if grep -a -q -F -e "$ROOT/" -e "${HOME:-/nonexistent}/" "$LIB/$p.mojoc"; then
        echo "FAIL $p.mojoc holds a path of this machine ($ROOT or $HOME)"
        exit 1
    fi
done

if [ "$CHECK" = 1 ]; then
    MOJO="$MOJO" PACKAGE_LINT="$BIN/mojo-http-lint" sh "$ROOT/scripts/package-check.sh" "$LIB"
fi
