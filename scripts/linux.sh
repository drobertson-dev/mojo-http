#!/bin/sh
# Run a command for this repo on Linux, from macOS, in an OrbStack machine.
#
#   scripts/linux.sh pixi run check
#   scripts/linux.sh pixi run test test_tcp
#
# The working tree is copied (rsync, from the macOS side) into the machine's
# own filesystem first, leaving out .pixi/ and build/, so the Linux
# environment and outputs never overwrite the macOS ones. ORB_MACHINE selects
# the machine (default mojo-http-linux). One-time setup:
#   orb create ubuntu:noble mojo-http-linux
#   orb -m mojo-http-linux sh -c 'curl -fsSL https://pixi.sh/install.sh | sh'
#   orb -m mojo-http-linux sudo apt-get install -y build-essential
#   orb -m mojo-http-linux sudo apt-get install -y python3-venv git   # tlsfuzzer
# (Mojo links through the system C toolchain on Linux.)
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MACHINE=${ORB_MACHINE:-mojo-http-linux}
DEST=${LINUX_WORKDIR:-mojo-http}
if [ $# -eq 0 ]; then
    echo "usage: scripts/linux.sh COMMAND [ARGS...]" >&2
    exit 2
fi
# Copy from the macOS side into the machine's own disk (OrbStack mounts it at
# ~/OrbStack/<machine>). Reading the macOS tree from inside the machine
# instead can see stale metadata right after an edit, so rsync would skip
# the file. Excluded paths on the Linux side (its .pixi/ and build/) are
# left alone by --delete. --inplace: rsync's temporary file for
# `__init__.mojo` would be named `.__init__.mojo.XXXXXX`, and OrbStack's
# file sharing refuses to create names starting with `._` (macOS
# AppleDouble files).
LINUX_HOME="$HOME/OrbStack/$MACHINE/home/$(id -un)"
if [ ! -d "$LINUX_HOME" ]; then
    echo "OrbStack machine '$MACHINE' not found (expected $LINUX_HOME)" >&2
    exit 1
fi
mkdir -p "$LINUX_HOME/$DEST"
rsync -a --inplace --delete --exclude .pixi/ --exclude build/ --exclude .git/ --exclude .DS_Store \
    "$ROOT/" "$LINUX_HOME/$DEST/"
# Quote the command for the remote shell.
CMD=""
for arg in "$@"; do
    CMD="$CMD '$(printf '%s' "$arg" | sed "s/'/'\\\\''/g")'"
done
exec orb -m "$MACHINE" sh -c "
    set -e
    export PATH=\"\$HOME/.pixi/bin:\$PATH\"
    cd \"\$HOME/$DEST\"
    $CMD
"
