#!/bin/sh
# stage.sh REV NAME: REV's entry and source as ~/stage-NAME on the bench box
# (Dockerfile rewritten to start from the box's mojo-http-base:local), with
# the archives of the toolchain REV pins that are on this machine
# (build/toolchain/dist). The image installs the one for the box's platform
# and stops if it is not among them: the box is ARM64, so until an ARM64
# toolchain is pinned nothing from REV builds there.
set -eu
REV=$1; NAME=$2
IP=${BOX_IP:?set BOX_IP to the address of the box}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
T=$(mktemp -d)
git -C $ROOT archive --format=tar -o $T/mojo-http.tar $REV
for f in entrypoint.sh server.mojo meta.json fortunes.html; do
  git -C $ROOT show $REV:bench/httparena/$f > $T/$f
done
# The Dockerfile that builds from the staged source (before the entry had
# two, it was the only one).
git -C $ROOT show $REV:bench/httparena/Dockerfile.staged > $T/Dockerfile 2>/dev/null \
  || git -C $ROOT show $REV:bench/httparena/Dockerfile > $T/Dockerfile
STAGED=0
for name in $(git -C $ROOT show $REV:toolchain/dist.lock.json 2>/dev/null | sed -n 's/^ *"archive": "\(mojo-http-toolchain-[^"]*\.tar\.xz\)",\{0,1\}$/\1/p'); do
  if [ -f "$ROOT/build/toolchain/dist/$name" ]; then cp "$ROOT/build/toolchain/dist/$name" $T/; STAGED=$((STAGED + 1)); fi
done
if git -C $ROOT cat-file -e $REV:toolchain/bin/mojo 2>/dev/null && [ $STAGED -eq 0 ]; then
  echo "no archive of the toolchain $REV pins is in build/toolchain/dist" >&2; rm -rf $T; exit 1
fi
sed -i '' -e 's|^FROM ubuntu:24.04|FROM mojo-http-base:local|' -e '/^ARG PIXI_VERSION/,/tar -xz -C \/usr\/local\/bin pixi/d' $T/Dockerfile
chmod +x $T/entrypoint.sh
ssh ${BOX_SSH:-} ubuntu@$IP "rm -rf ~/stage-$NAME && mkdir -p ~/stage-$NAME"
scp -q ${BOX_SSH:-} $T/* ubuntu@$IP:stage-$NAME/
rm -rf $T
echo "staged $(git -C $ROOT rev-parse --short $REV) as stage-$NAME"
