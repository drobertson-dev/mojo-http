#!/bin/sh
# stage.sh REV NAME: REV's entry and source as ~/stage-NAME on the bench box
# (Dockerfile rewritten to start from the box's mojo-http-base:local).
set -eu
REV=$1; NAME=$2
IP=${BOX_IP:?set BOX_IP to the address of the box}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
T=$(mktemp -d)
git -C $ROOT archive --format=tar -o $T/mojo-http.tar $REV
for f in Dockerfile entrypoint.sh server.mojo meta.json fortunes.html; do
  git -C $ROOT show $REV:bench/httparena/$f > $T/$f
done
sed -i '' -e 's|^FROM ubuntu:24.04|FROM mojo-http-base:local|' -e '/^ARG PIXI_VERSION/,/tar -xz -C \/usr\/local\/bin pixi/d' $T/Dockerfile
chmod +x $T/entrypoint.sh
ssh ${BOX_SSH:-} ubuntu@$IP "rm -rf ~/stage-$NAME && mkdir -p ~/stage-$NAME"
scp -q ${BOX_SSH:-} $T/* ubuntu@$IP:stage-$NAME/
rm -rf $T
echo "staged $(git -C $ROOT rev-parse --short $REV) as stage-$NAME"
