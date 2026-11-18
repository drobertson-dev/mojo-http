#!/bin/bash
# kprof.sh FW PROFILE: where the kernel's cycles go on the server's cores while a fixed-rate profile runs,
# by task and symbol. Results: ~/kprof/FW-PROFILE.txt
cd ~/httparena
export LOADGEN_DOCKER=true GCANNON_CPUS=16-31 THREADS=16 H2THREADS=16 H3THREADS=16 ASYNC_THREADS=16
FW=$1; P=$2
D=~/kprof; mkdir -p $D; B=$D/$FW-$P; L=$B.log; : > $L
./scripts/benchmark.sh $FW $P > $L 2>&1 &
BP=$!
for i in $(seq 1 1200); do grep -q "run 2/3" $L 2>/dev/null && break; kill -0 $BP 2>/dev/null || break; sleep 0.25; done; sleep 3
c=20011; echo $P | grep -q 10k || c=400009
sudo perf record -e cycles:k -c $c -C 0-15 -o $B.data -- sleep 8 >/dev/null 2>&1
wait $BP
sudo perf report -i $B.data --kallsyms=/proc/kallsyms --stdio --no-children --sort comm,sym 2>/dev/null | grep "%\|Event count" | head -120 | cut -c1-150 > $B.txt
sudo perf report -i $B.data --kallsyms=/proc/kallsyms --stdio --no-children --sort comm 2>/dev/null | grep "%" | head -8 | cut -c1-100 > $B.comm.txt
sudo rm -f $B.data
echo "$FW $P: $(grep "=== Fixed-rate" $L | tail -1 | cut -c1-100)"
