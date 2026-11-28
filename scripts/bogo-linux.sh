#!/bin/sh
# Run scripts/bogo.sh in the OrbStack Linux machine (see scripts/linux.sh),
# from macOS: the runner needs Go 1.27, which the machine doesn't have, so a
# static Linux build of it is made here and copied in.
#
#   scripts/bogo-linux.sh [PATTERNS]
#   ASAN=1 scripts/bogo-linux.sh
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MACHINE=${ORB_MACHINE:-mojo-http-linux}
LINUX_HOME="$HOME/OrbStack/$MACHINE/home/$(id -un)"
DEST=${LINUX_WORKDIR:-mojo-http}
# Fetch the pinned runner source (macOS side) through bogo.sh's own logic.
pixi run -q sh -c 'BOGO_FETCH_ONLY=1 sh scripts/bogo.sh' >/dev/null 2>&1 || true
RUNNER=$ROOT/build/conformance/boringssl/ssl/test/runner
mkdir -p "$ROOT/build/linux"
(cd "$RUNNER" && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go test -c -o "$ROOT/build/linux/bogo-runner" .)
"$ROOT/scripts/linux.sh" true
mkdir -p "$LINUX_HOME/$DEST/build/conformance"
cat "$ROOT/build/linux/bogo-runner" >"$LINUX_HOME/$DEST/build/conformance/bogo-runner"
chmod +x "$LINUX_HOME/$DEST/build/conformance/bogo-runner"
"$ROOT/scripts/linux.sh" sh -c "ASAN=${ASAN:-0} BOGO_RUNNER=build/conformance/bogo-runner pixi run bogo ${1:-}"
