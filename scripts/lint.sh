#!/bin/sh
# The lint for what the compiler accepts and the program then gets wrong
# (tools/lint.mojo: an address taken where its value is last mentioned):
# built, run over this repository's sources, and then checked itself
# against tests/lint/cases.mojo.txt (every shape that must be reported is,
# and nothing else).
#
#   pixi run lint              # the repository, then the lint's own cases
#   pixi run lint PATH...      # those files and directories only
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
mkdir -p build/lint
mojo build -I . tools/lint.mojo -o build/lint/mojo-http-lint >build/lint/build.log 2>&1 || {
    echo "building the lint failed (see build/lint/build.log)"
    exit 1
}
if [ $# -gt 0 ]; then
    exec build/lint/mojo-http-lint "$@"
fi
build/lint/mojo-http-lint
python3 tests/lint/check.py build/lint/mojo-http-lint
