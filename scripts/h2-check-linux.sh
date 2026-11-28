#!/bin/sh
# Run scripts/h2-check.sh in the OrbStack Linux machine (see scripts/linux.sh),
# from macOS: h2spec needs Go, which the machine doesn't have, so a static
# Linux build of it is made here and copied in.
#
#   scripts/h2-check-linux.sh [FILTER]
#   ASAN=1 scripts/h2-check-linux.sh
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MACHINE=${ORB_MACHINE:-mojo-http-linux}
LINUX_HOME="$HOME/OrbStack/$MACHINE/home/$(id -un)"
DEST=${LINUX_WORKDIR:-mojo-http}
# Fetch the pinned source (macOS side) through h2-check.sh's own logic.
pixi run -q sh -c 'H2SPEC_FETCH_ONLY=1 sh scripts/h2-check.sh' >/dev/null 2>&1 || true
mkdir -p "$ROOT/build/linux"
(cd "$ROOT/build/conformance/h2spec" && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -o "$ROOT/build/linux/h2spec" ./cmd/h2spec)
"$ROOT/scripts/linux.sh" true
mkdir -p "$LINUX_HOME/$DEST/build/conformance"
cat "$ROOT/build/linux/h2spec" >"$LINUX_HOME/$DEST/build/conformance/h2spec-linux"
chmod +x "$LINUX_HOME/$DEST/build/conformance/h2spec-linux"
"$ROOT/scripts/linux.sh" sh -c "ASAN=${ASAN:-0} H2SPEC_BIN=build/conformance/h2spec-linux pixi run h2-check ${1:-}"
