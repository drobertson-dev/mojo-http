#!/bin/bash
# Which of our functions the user-mode instructions go to, under the real load (the io_uring
# path, which valgrind can't run). The counter's interrupt lands where the processor is
# stalled, so a function that misses the cache shows more than its share: read it with
# cg_run.sh's exact counts beside it.
#   iprof.sh FW PROFILE CONNS      results: ~/iprof/FW-PROFILE.txt (share by symbol)
cd ~/httparena
export LOADGEN_DOCKER=true GCANNON_CPUS=16-31 THREADS=16 H2THREADS=16 H3THREADS=16 ASYNC_THREADS=16
FW=$1; P=$2; C=$3
D=~/iprof; mkdir -p $D; B=$D/$FW-$P; L=$B.log; : > $L
ONLY_CONNS=$C ./scripts/benchmark.sh $FW $P > $L 2>&1 &
BP=$!
for i in $(seq 1 1200); do grep -q "run 2/3" $L 2>/dev/null && break; kill -0 $BP 2>/dev/null || break; sleep 0.25; done; sleep 1
sudo perf record -e instructions:u -c 200003 -C 0-15 -o $B.data -- sleep 3 >/dev/null 2>&1
wait $BP
rm -rf /tmp/symfs; mkdir -p /tmp/symfs/usr/local/bin
CID=$(docker create httparena-$FW:latest); docker cp $CID:/usr/local/bin/arena-server /tmp/symfs/usr/local/bin/ >/dev/null; docker rm $CID >/dev/null
sudo perf report -i $B.data --symfs /tmp/symfs --stdio --no-children --sort dso,sym 2>/dev/null | grep "%" | head -90 | cut -c1-230 > $B.txt
sudo rm -f $B.data
echo "$FW $P@$C: $(grep "=== Best" $L | tail -1 | cut -c1-70)"; head -5 $B.txt | cut -c1-140
