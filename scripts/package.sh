#!/bin/sh
# The library as precompiled Mojo packages, for depending on it without its
# source: mojo_http, mojo_http_toolchain (its stock seam), http_client and http_app as `.mojoc` files, built by the
# pinned compiler (a `.mojoc` works only with the compiler that built it).
# They go into a prefix laid out as a conda environment is: PREFIX/lib/mojo/,
# beside the standard library, and PREFIX/share/mojo-http/MANIFEST, with the
# version, commit, compiler, platform and digests. PREFIX/bin/mojo-http-lint
# is the lint for an application's own sources (tools/lint.mojo: what Mojo
# 1.2 gets wrong without saying so). Then, unless --no-check,
# scripts/package-check.sh builds two examples against them alone.
#
#   pixi run package                 # into build/package, then the check
#   sh scripts/package.sh --prefix "$PREFIX" --no-check   # the conda recipe
#   pixi run package --patched       # the patched build, into build/package-patched
#
# --patched packages the same sources for the patched toolchain: its seam
# (toolchain/patched/mojo_http_toolchain) in place of the stock one, built
# by the patched compiler (MOJO, or `mojo-patched` on the PATH, or the
# archive `pixi run toolchain-install` unpacked), into
# PREFIX/opt/mojo-http-toolchain/lib/mojo: beside that compiler's standard
# library, where the conda package of the toolchain has it, so the two
# builds of the library can share an environment. Its lint is
# PREFIX/bin/mojo-http-patched-lint: the same lint built for the patched
# toolchain, which by default reports only what that compiler does not
# repair (tools/lint.mojo).
#
# Installed into an environment's lib/mojo, the packages import with no -I.
# A consumer that serves TLS links AWS-LC's libcrypto, as the tests do:
#   mojo build -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc \
#       -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib app.mojo
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PREFIX_DIR=
CHECK=1
PATCHED=0
while [ $# -gt 0 ]; do
    case $1 in
        --prefix) PREFIX_DIR=$2; shift 2 ;;
        --no-check) CHECK=0; shift ;;
        --patched) PATCHED=1; shift ;;
        *) echo "usage: package.sh [--patched] [--prefix DIR] [--no-check]" >&2; exit 2 ;;
    esac
done
if [ "$PATCHED" = 1 ]; then
    NAME=mojo-http-patched
    PREFIX_DIR=${PREFIX_DIR:-$ROOT/build/package-patched}
    LIB=$PREFIX_DIR/opt/mojo-http-toolchain/lib/mojo
    if [ -z "${MOJO:-}" ]; then
        if command -v mojo-patched >/dev/null 2>&1; then
            MOJO=mojo-patched
        else
            MOJO=$(python3 "$ROOT/toolchain/dist.py" installed) || {
                echo "no patched compiler: pixi run toolchain-install unpacks the pinned one, or set MOJO" >&2
                exit 1
            }
        fi
    fi
else
    NAME=mojo-http
    PREFIX_DIR=${PREFIX_DIR:-$ROOT/build/package}
    LIB=$PREFIX_DIR/lib/mojo
    MOJO=${MOJO:-mojo}
fi
SHARE=$PREFIX_DIR/share/$NAME
BIN=$PREFIX_DIR/bin
for p in mojo_http mojo_http_toolchain http_client http_app; do
    rm -f "$LIB/$p.mojoc"
done
mkdir -p "$LIB" "$SHARE"
cd "$ROOT"
# Package the tracked sources (with any edits), not whatever else sits in the
# tree: `mojo package` compiles every .mojo file it finds, a scratch file or
# the ._ files macOS's tar adds to a copy. Outside git (a recipe's copy of
# the source), the .mojo files minus ._ files.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/mojo-http-package.XXXXXX")
SRC=$WORK/src
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git ls-files -- mojo_http mojo_http_toolchain http_client http_app
else
    find mojo_http mojo_http_toolchain http_client http_app -name '*.mojo' ! -name '._*'
fi | while IFS= read -r f; do
    [ -f "$f" ] || continue
    mkdir -p "$SRC/$(dirname "$f")"
    cp "$f" "$SRC/$f"
done
if [ "$PATCHED" = 1 ]; then
    # The patched toolchain's seam takes the stock one's place.
    rm -rf "$SRC/mojo_http_toolchain"
    mkdir -p "$SRC/mojo_http_toolchain"
    if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        git ls-files -- toolchain/patched/mojo_http_toolchain
    else
        find toolchain/patched/mojo_http_toolchain -name '*.mojo' ! -name '._*'
    fi | while IFS= read -r f; do
        [ -f "$f" ] || continue
        mkdir -p "$SRC/$(dirname "${f#toolchain/patched/}")"
        cp "$f" "$SRC/${f#toolchain/patched/}"
    done
fi
for p in mojo_http mojo_http_toolchain http_client http_app; do
    "$MOJO" precompile "$SRC/$p" -I "$SRC" -o "$LIB/$p.mojoc" >"$WORK/$p.log" 2>&1 || {
        echo "FAIL packaging $p (see $WORK/$p.log)"
        exit 1
    }
done
# The lint, built for this toolchain (its seam says which, and that is the
# lint's default): mojo-http-lint, or mojo-http-patched-lint beside it.
LINT=mojo-http-lint
[ "$PATCHED" = 1 ] && LINT=mojo-http-patched-lint
mkdir -p "$BIN"
"$MOJO" build -I "$SRC" "$ROOT/tools/lint.mojo" -o "$BIN/$LINT" >"$WORK/lint.log" 2>&1 || {
    echo "FAIL building $LINT (see $WORK/lint.log)"
    exit 1
}
sha256() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}
{
    echo "$NAME $(sed -n 's/^version = "\(.*\)"/\1/p' pixi.toml | head -1)"
    COMMIT=${MOJO_HTTP_COMMIT:-$(git rev-parse --short HEAD 2>/dev/null || echo unknown)}
    if git rev-parse --is-inside-work-tree >/dev/null 2>&1 && ! git diff --quiet HEAD -- mojo_http mojo_http_toolchain toolchain/patched http_client http_app; then
        COMMIT="$COMMIT-dirty"
    fi
    echo "commit $COMMIT"
    echo "compiler $("$MOJO" --version 2>&1 | head -1)"
    if [ "$PATCHED" = 1 ]; then
        # Which patched toolchain: the name and the recipe's hash in the
        # manifest of the unpacked archive the compiler is part of.
        TOOLCHAIN=$(command -v "$MOJO" || echo "$MOJO")
        TOOLCHAIN=$(dirname "$(dirname "$(readlink -f "$TOOLCHAIN")")")/share/mojo-http-toolchain/manifest.json
        if [ -f "$TOOLCHAIN" ]; then
            echo "toolchain $(sed -n 's/^ *"name": "\(.*\)",$/\1/p' "$TOOLCHAIN" | head -1)"
            echo "toolchain-recipe $(sed -n 's/^ *"recipe_sha256": "\(.*\)",$/\1/p' "$TOOLCHAIN" | head -1)"
        else
            echo "toolchain unknown (the compiler is not in an unpacked archive of the patched toolchain)"
        fi
    fi
    echo "platform $(uname -s)-$(uname -m)"
    for p in http_app http_client mojo_http_toolchain mojo_http; do
        echo "sha256 $(sha256 "$LIB/$p.mojoc") $p.mojoc"
    done
} >"$SHARE/MANIFEST"
cat "$SHARE/MANIFEST"
rm -rf "$WORK"

if [ "$CHECK" = 1 ]; then
    if [ "$PATCHED" = 1 ]; then
        MOJO="$MOJO" PACKAGE_SEAM=patched PACKAGE_LINT="$BIN/$LINT" sh "$ROOT/scripts/package-check.sh" "$LIB"
    else
        MOJO="$MOJO" sh "$ROOT/scripts/package-check.sh" "$LIB"
    fi
fi
