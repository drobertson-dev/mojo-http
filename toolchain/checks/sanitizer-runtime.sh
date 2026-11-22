#!/usr/bin/env bash
# Print the separately locked ASAN library path; installation chatter is stderr.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
environment="$root/build/toolchain/sanitizer"
case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) library=libclang_rt.asan_osx_dynamic.dylib ;;
    Linux-aarch64) library=libclang_rt.asan-aarch64.so ;;
    Linux-x86_64) library=libclang_rt.asan-x86_64.so ;;
    *) echo 'Unsupported sanitizer platform' >&2; exit 1 ;;
esac
runtime="$environment/.pixi/envs/default/lib/$library"
if [[ ! -f "$runtime" ]]; then
    mkdir -p "$environment"
    cp "$root/toolchain/sanitizer.toml" "$environment/pixi.toml"
    cp "$root/toolchain/sanitizer.lock" "$environment/pixi.lock"
    pixi install --locked --manifest-path "$environment/pixi.toml" >&2
fi
test -f "$runtime"
echo "$runtime"
