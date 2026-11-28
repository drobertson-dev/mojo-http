#!/bin/sh
# mojo_http.compress against Python's zlib: tests/compress/zlib_check.py
# round-trips a corpus both ways at levels 1, 4, 6 and 9 (ours read by
# zlib, zlib's read by ours) and sets size and speed beside zlib's.
#
#   pixi run compress-check [DATASET.json]
set -eu
: "${CONDA_PREFIX:?run through pixi}"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
mkdir -p build
mojo build -I "$ROOT" tests/compress/gz.mojo -o build/gz >build/gz.build.log 2>&1 || {
    echo "FAIL building tests/compress/gz.mojo (see build/gz.build.log)"
    exit 1
}
python3 tests/compress/zlib_check.py build/gz "$@"
