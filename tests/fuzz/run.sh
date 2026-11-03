#!/bin/sh
# Differential fuzzing of mojo_http.api's parsers (tests/fuzz/fuzz.py): builds
# tests/fuzz/oracle.mojo, then runs the references (Starlette, Pydantic,
# FastAPI) with uv. Arguments go to fuzz.py:
#   pixi run fuzz                                  # every target, 2000 cases each
#   pixi run fuzz --target multipart --iterations 20000 --seed 7
set -eu
: "${CONDA_PREFIX:?run through pixi}"
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -p "$ROOT/build/fuzz"
mojo build -I "$ROOT" "$ROOT/tests/fuzz/oracle.mojo" -o "$ROOT/build/fuzz/oracle"
exec uv run --no-project --with fastapi==0.162.0 --with python-multipart==0.0.33 --with httpx --with h11==0.16.0 \
    python -I "$ROOT/tests/fuzz/fuzz.py" "$@" 2>/dev/null
