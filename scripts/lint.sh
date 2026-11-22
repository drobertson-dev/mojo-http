#!/bin/sh
# The lint for what Mojo 1.2 gets wrong without saying so (tools/lint.mojo,
# docs/ASYNC-ENVELOPE.md): built, run over this repository's sources, and
# then checked itself against tests/lint/cases.mojo.txt (every shape that
# must be reported is, and nothing else; for the stock toolchain, and for
# the patched one, where only the rules its compiler does not retire are).
#
#   pixi run lint              # the repository, then the lint's own cases
#   pixi run lint PATH...      # those files and directories only
#   pixi run lint --toolchain patched PATH...   # what applies to patched-only code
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
python3 tests/lint/check.py build/lint/mojo-http-lint --toolchain patched
