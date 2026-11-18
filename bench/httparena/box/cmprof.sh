#!/bin/bash
# cmprof.sh FW PROFILE CONNS NAME: user-mode cycles and cache misses by function under the real load.
cd ~/httparena
export LOADGEN_DOCKER=true GCANNON_CPUS=16-31 THREADS=16 H2THREADS=16 H3THREADS=16 ASYNC_THREADS=16
FW=$1; P=$2; C=$3; N=$4
D=~/iprof; mkdir -p $D; B=$D/$N-$P; L=$B.log; : > $L
ONLY_CONNS=$C ./scripts/benchmark.sh $FW $P > $L 2>&1 &
BP=$!
for i in $(seq 1 1200); do grep -q "run 1/3" $L 2>/dev/null && break; kill -0 $BP 2>/dev/null || break; sleep 0.25; done; sleep 3
sudo perf record -e cycles:u -c 100003 -C 0-15 -o $B.c.data -- sleep 8 >/dev/null 2>&1
for i in $(seq 1 1200); do grep -q "run 2/3" $L 2>/dev/null && break; kill -0 $BP 2>/dev/null || break; sleep 0.25; done; sleep 3
sudo perf record -e cache-misses:u -c 1009 -C 0-15 -o $B.m.data -- sleep 8 >/dev/null 2>&1
wait $BP
rm -rf /tmp/symfs; mkdir -p /tmp/symfs/usr/local/bin
CID=$(docker create httparena-$FW:latest); docker cp $CID:/usr/local/bin/arena-server /tmp/symfs/usr/local/bin/ >/dev/null; docker rm $CID >/dev/null
for e in c m; do
  sudo perf report -i $B.$e.data --symfs /tmp/symfs --stdio --no-children --sort dso,sym 2>/dev/null | grep "%" | head -70 | cut -c1-230 > $B.$e.txt
  sudo rm -f $B.$e.data
done
