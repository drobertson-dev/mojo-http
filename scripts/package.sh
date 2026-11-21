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
#
# Installed into an environment's lib/mojo, the packages import with no -I.
# A consumer that serves TLS links AWS-LC's libcrypto, as the tests do:
#   mojo build -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc \
#       -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib app.mojo
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PREFIX_DIR=$ROOT/build/package
CHECK=1
while [ $# -gt 0 ]; do
    case $1 in
        --prefix) PREFIX_DIR=$2; shift 2 ;;
        --no-check) CHECK=0; shift ;;
        *) echo "usage: package.sh [--prefix DIR] [--no-check]" >&2; exit 2 ;;
    esac
done
LIB=$PREFIX_DIR/lib/mojo
SHARE=$PREFIX_DIR/share/mojo-http
BIN=$PREFIX_DIR/bin
for p in mojo_http mojo_http_toolchain http_client http_app; do
    rm -f "$LIB/$p.mojoc"
done
mkdir -p "$LIB" "$SHARE" "$BIN"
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
for p in mojo_http mojo_http_toolchain http_client http_app; do
    mojo package "$SRC/$p" -I "$SRC" -o "$LIB/$p.mojoc" >"$WORK/$p.log" 2>&1 || {
        echo "FAIL packaging $p (see $WORK/$p.log)"
        exit 1
    }
done
mojo build -I "$SRC" "$ROOT/tools/lint.mojo" -o "$BIN/mojo-http-lint" >"$WORK/lint.log" 2>&1 || {
    echo "FAIL building mojo-http-lint (see $WORK/lint.log)"
    exit 1
}
sha256() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}
{
    echo "mojo-http $(sed -n 's/^version = "\(.*\)"/\1/p' pixi.toml | head -1)"
    COMMIT=${MOJO_HTTP_COMMIT:-$(git rev-parse --short HEAD 2>/dev/null || echo unknown)}
    if git rev-parse --is-inside-work-tree >/dev/null 2>&1 && ! git diff --quiet HEAD -- mojo_http mojo_http_toolchain http_client http_app; then
        COMMIT="$COMMIT-dirty"
    fi
    echo "commit $COMMIT"
    echo "compiler $(mojo --version 2>&1 | head -1)"
    echo "platform $(uname -s)-$(uname -m)"
    for p in http_app http_client mojo_http_toolchain mojo_http; do
        echo "sha256 $(sha256 "$LIB/$p.mojoc") $p.mojoc"
    done
} >"$SHARE/MANIFEST"
cat "$SHARE/MANIFEST"
rm -rf "$WORK"

if [ "$CHECK" = 1 ]; then
    sh "$ROOT/scripts/package-check.sh" "$LIB"
fi
