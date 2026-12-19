#!/bin/sh
# The launcher's wheel, mojo-http-asgi, with the server inside: python/'s
# launcher, examples/asgi_server.mojo built for this platform by this
# project's toolchain, and the libraries the server loads (the toolchain's
# Mojo runtime, AWS-LC's libcrypto) beside it, with their license files. One wheel per platform, for any CPython 3.12+
# (free-threaded too): the server loads the running interpreter's libpython.
# delocate (macOS) or auditwheel (Linux) bundles the libraries and drops the
# paths into this environment, so the wheel needs no Mojo or Pixi to run.
# Into build/wheel; then scripts/package-wheel-check.sh installs it into a
# fresh venv and serves an ASGI application with it. Nothing is uploaded.
#
#   pixi run package-wheel
set -eu
: "${CONDA_PREFIX:?run through pixi}"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=$ROOT/build/wheel
WORK=$(mktemp -d "${TMPDIR:-/tmp}/mojo-http-wheel.XXXXXX")
PKG=$WORK/py
SERVER=$PKG/mojo_http_asgi/_server
cd "$ROOT"
mkdir -p "$OUT" "$SERVER/licenses" "$WORK/dist"
rm -f "$OUT"/mojo_http_asgi-*.whl

# The package: the launcher and its metadata, this project's license (the
# wheel's own), and the server.
cp python/pyproject.toml python/README.md LICENSE "$PKG/"
cp python/mojo_http_asgi/*.py "$PKG/mojo_http_asgi/"
# For a baseline machine, not this one (mojo build targets the host's CPU and
# OS release): Apple silicon from the M1 on macOS 13 (as Modular's own
# wheels), Graviton2-class ARM64 (ARMv8.2), x86-64-v3 (AVX2) with every
# function on a cache line's boundary, so that a release's speed does not
# follow where its functions happened to fall (docs/BUILDING.md; measured
# on x86-64 only so far). WHEEL_TARGET overrides.
case $(uname -s)-$(uname -m) in
    Darwin-arm64)
        TARGET="--target-triple arm64-apple-macosx13.0 --target-cpu apple-m1"
        export MACOSX_DEPLOYMENT_TARGET=13.0 # the linker's minimum release
        ;;
    Linux-aarch64) TARGET="--target-cpu neoverse-n1" ;;
    Linux-x86_64) TARGET="--target-cpu x86-64-v3 --align-functions=64" ;;
    *) TARGET= ;;
esac
TARGET=${WHEEL_TARGET:-$TARGET}
# Compiled from a copy at a path that names no machine: the server holds
# the paths of the files it was compiled from (scripts/stage-sources.sh).
SRC=$(sh scripts/stage-sources.sh mojo_http examples/asgi_server.mojo) || exit 1
# shellcheck disable=SC2086
mojo build $TARGET -I "$SRC" -Xlinker "-L$CONDA_PREFIX/lib" -Xlinker -lcrypto-awslc \
    -Xlinker -rpath -Xlinker "$CONDA_PREFIX/lib" "$SRC/examples/asgi_server.mojo" -o "$SERVER/asgi_server" \
    >"$WORK/server.log" 2>&1 || {
    echo "FAIL building asgi_server (see $WORK/server.log)"
    exit 1
}
sh scripts/stage-sources.sh --remove
# The CPU the server was built for, for the launcher to check before it
# runs it (a CPU without those instructions would stop it with SIGILL).
echo "$TARGET" | sed -n 's/.*--target-cpu \([^ ]*\).*/\1/p' >"$SERVER/target-cpu"

# The license files of what the server bundles, from the packages this
# environment installed them from.
package_dir() {
    python3 -c "
import glob, json, os, sys
meta = glob.glob(os.path.join(os.environ['CONDA_PREFIX'], 'conda-meta', sys.argv[1] + '-[0-9]*.json'))
print(json.load(open(meta[0]))['extracted_package_dir'])" "$1"
}
cp -R "$(package_dir aws-lc)/info/licenses" "$SERVER/licenses/aws-lc"
# The toolchain the server is built by, and whose runtime it carries: the
# unpacked archive the compiler is part of, which holds Modular's license
# files and says what it was built from.
TOOLCHAIN=${MOJO_HTTP_TOOLCHAIN:-$(dirname "$(dirname "$(python3 toolchain/dist.py installed)")")}
cp -R "$TOOLCHAIN/share/licenses/mojo" "$SERVER/licenses/modular"
cat >"$SERVER/licenses/README" <<EOF
mojo-http-asgi's server (asgi_server) is mojo-http's own code, under
Apache-2.0 WITH LLVM-exception (the wheel's LICENSE). Beside it, the wheel
carries the libraries it loads:

- The Mojo runtime (libKGENCompilerRTShared and the libraries it loads) of
  $(sed -n 's/^ *"name": "\(.*\)",$/\1/p' "$TOOLCHAIN/share/mojo-http-toolchain/manifest.json" | head -1): built by this project from
  Modular's Apache-2.0 WITH LLVM-exception sources (github.com/modular/modular,
  tag $(sed -n 's/^ *"tag": "\(.*\)",\{0,1\}$/\1/p' "$TOOLCHAIN/share/mojo-http-toolchain/manifest.json" | head -1): Mojo/lib/CompilerRT, AsyncRT, Support, and LLVM's
  Support library) with mojo-http's
  patches (its repository's toolchain/patches). It is not a release of
  Modular. Modular's license, notice and third-party notices are in
  modular/.
- AWS-LC $(python3 -c "
import glob, json, os
m = glob.glob(os.path.join(os.environ['CONDA_PREFIX'], 'conda-meta', 'aws-lc-[0-9]*.json'))[0]
d = json.load(open(m)); print(d['version'] + ' (libcrypto only): ' + d['license'])"). Its license
  and notice files are in aws-lc/.
EOF

# A wheel for any Python 3, tagged for this platform, then the libraries.
python3 -m build --wheel --no-isolation --outdir "$WORK/dist" "$PKG" >"$WORK/wheel.log" 2>&1 || {
    echo "FAIL building the wheel (see $WORK/wheel.log)"
    exit 1
}
case $(uname -s) in
    Darwin) PLAT=macosx_11_0_$(uname -m) ;;
    *) PLAT=linux_$(uname -m) ;;
esac
python3 -m wheel tags --python-tag py3 --abi-tag none --platform-tag "$PLAT" --remove "$WORK"/dist/*.whl >/dev/null
case $(uname -s) in
    Darwin) delocate-wheel --sanitize-rpaths -w "$OUT" "$WORK"/dist/*.whl >"$WORK/bundle.log" 2>&1 ;;
    *) auditwheel repair -w "$OUT" "$WORK"/dist/*.whl >"$WORK/bundle.log" 2>&1 ;;
esac || {
    echo "FAIL bundling the libraries (see $WORK/bundle.log)"
    exit 1
}
ls "$OUT"/mojo_http_asgi-*.whl
rm -rf "$WORK"
sh "$ROOT/scripts/package-wheel-check.sh" "$OUT"/mojo_http_asgi-*.whl
