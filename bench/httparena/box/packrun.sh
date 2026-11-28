#!/bin/bash
# packrun.sh STAGE PROFILE CPUS NAME: a fixed-rate profile with the server's threads confined to CPUS (a taskset list)
# from just before its second run: what a nearly idle server would cost if its workers shared a core.
# Results: ~/pack/NAME.log, and a line a run.
cd ~/httparena
export LOADGEN_DOCKER=true GCANNON_CPUS=16-31 THREADS=16 H2THREADS=16 H3THREADS=16 ASYNC_THREADS=16
S=$1; P=$2; CPUS=$3; N=$4
mkdir -p ~/pack; L=~/pack/$N.log; : > $L
cp ~/stage-$S/* frameworks/mojo-http/
./scripts/benchmark.sh mojo-http $P > $L 2>&1 &
BP=$!
for i in $(seq 1 2400); do grep -q "run 1/3" $L 2>/dev/null && break; kill -0 $BP 2>/dev/null || break; sleep 0.25; done
if [ "$CPUS" != - ]; then
  sleep 2
  for pid in $(pgrep -f "arena-server plain 8080"); do sudo taskset -a -pc $CPUS $pid > /dev/null; done
  echo "confined to $CPUS: $(pgrep -f 'arena-server plain 8080' | head -1 | xargs -I{} sh -c 'taskset -pc {} | cut -d: -f2')" >> $L
fi
wait $BP
echo "== $N ($S $P cpus $CPUS)"
grep -a "cpu/req\|rate_ratio\|=== Best\|=== Fixed" $L | cut -c1-200 | tail -8
