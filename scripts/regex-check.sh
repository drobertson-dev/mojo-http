#!/bin/sh
# `pattern=`'s engine (mojo_http/regex/engine.mojo) against the shared corpus
# (tests/regex/corpus.jsonl, Pydantic's answers): builds the fuzz oracle,
# then runs tests/regex/check.py, which reports every row answered
# differently. Arguments go to check.py (--show N).
set -eu
: "${CONDA_PREFIX:?run through pixi}"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$ROOT/build/fuzz"
mojo build -I "$ROOT" -Xlinker "-L$CONDA_PREFIX/lib" -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker "$CONDA_PREFIX/lib" \
    "$ROOT/tests/fuzz/oracle.mojo" -o "$ROOT/build/fuzz/oracle"
exec python3 "$ROOT/tests/regex/check.py" "$ROOT/build/fuzz/oracle" "$@"
