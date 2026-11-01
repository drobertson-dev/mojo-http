#!/bin/sh
# Build the benchmark tools into build/: Go load generators and reference
# servers (standard library only) and the C syscall-contention microbenchmark.
# Development tools only; the runtime itself depends on neither Go nor C.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$ROOT/build"
for tool in echoload echoserver httpload httpserver h2load wsload; do
    go build -C "$ROOT/bench/tools" -o "$ROOT/build/$tool" "./$tool"
done
clang -O2 -Wall "$ROOT/bench/tools/syscall_contention.c" -o "$ROOT/build/syscall_contention"
echo "built: echoload echoserver httpload httpserver h2load wsload syscall_contention (in build/)"
