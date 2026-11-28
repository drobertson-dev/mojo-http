#!/bin/bash
# lowprof.sh FW PROFILE: which user-mode functions the instructions, cycles and cache
# misses go to while a fixed-rate profile runs (one event a run; the sampling slows the
# server, so the run's own figures are no use). Results: ~/lowprof/FW-PROFILE.{i,c,m}.txt
cd ~/httparena
export LOADGEN_DOCKER=true GCANNON_CPUS=16-31 THREADS=16 H2THREADS=16 H3THREADS=16 ASYNC_THREADS=16
FW=$1; P=$2
D=~/lowprof; mkdir -p $D; B=$D/$FW-$P; L=$B.log; : > $L
./scripts/benchmark.sh $FW $P > $L 2>&1 &
BP=$!
wait_run() { for i in $(seq 1 1200); do grep -q "run $1/3" $L 2>/dev/null && break; kill -0 $BP 2>/dev/null || break; sleep 0.25; done; sleep 3; }
if echo $P | grep -q 10k; then ci=4001; cc=4001; cm=67; else ci=300007; cc=150001; cm=1501; fi
wait_run 1; sudo perf record -e instructions:u -c $ci -C 0-15 -o $B.i.data -- sleep 8 >/dev/null 2>&1
wait_run 2; sudo perf record -e cycles:u -c $cc -C 0-15 -o $B.c.data -- sleep 8 >/dev/null 2>&1
wait_run 3; sudo perf record -e cache-misses:u -c $cm -C 0-15 -o $B.m.data -- sleep 8 >/dev/null 2>&1
wait $BP
rm -rf /tmp/symfs; mkdir -p /tmp/symfs
CID=$(docker create httparena-$FW:latest)
for dso in $(sudo perf script -i $B.i.data --show-mmap-events 2>/dev/null | grep "r-xp /" | grep -o "r-xp /[^ ]*" | awk '{print $2}' | sort -u | grep -v "^/usr/bin/\(docker\|containerd\|perf\)" | head -40); do
  mkdir -p /tmp/symfs$(dirname $dso); docker cp -L $CID:$dso /tmp/symfs$dso >/dev/null 2>&1
done
docker rm $CID >/dev/null
find /tmp/symfs -type f | head -20 > $B.dsos.txt
for e in i c m; do
  sudo perf report -i $B.$e.data --symfs /tmp/symfs --stdio --no-children --sort dso,sym 2>/dev/null | grep "%\|Event count\|Samples" | head -130 | cut -c1-200 > $B.$e.txt
done
sudo chown ubuntu $B.*.data
grep "=== Fixed-rate\|=== Best" $L | tail -2 > $B.rates.txt
echo "$FW $P: $(tail -1 $B.rates.txt | cut -c1-100)"
