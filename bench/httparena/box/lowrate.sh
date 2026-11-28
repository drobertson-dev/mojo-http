#!/bin/bash
# lowrate.sh FW PROFILE: the server container's own counters and system calls while a fixed-rate profile runs
# (the cores' counters are no use here: other things run on them). Results: ~/low/FW-PROFILE.*
cd ~/httparena
export LOADGEN_DOCKER=true GCANNON_CPUS=16-31 THREADS=16 H2THREADS=16 H3THREADS=16 ASYNC_THREADS=16
FW=$1; P=$2
D=~/low; mkdir -p $D; B=$D/$FW-$P; L=$B.log; : > $L
./scripts/benchmark.sh $FW $P > $L 2>&1 &
BP=$!
for i in $(seq 1 1200); do grep -q "run 1/3" $L 2>/dev/null && break; kill -0 $BP 2>/dev/null || break; sleep 0.25; done; sleep 3
cid=$(docker ps -q --no-trunc --filter name=httparena-bench-$FW | head -1)
CG=system.slice/docker-$cid.scope
EV="instructions:u,instructions:k,cycles:u,cycles:k,context-switches,cpu-migrations,cache-misses:u,cache-misses:k"
G=$(printf "$CG,%.0s" 1 2 3 4 5 6 7 8); G=${G%,}
u0=$(grep usage_usec /sys/fs/cgroup/$CG/cpu.stat | awk '{print $2}')
sudo perf stat -a -e "$EV" -G "$G" -x, -o $B.stat.txt -- sleep 4 >/dev/null 2>&1
u1=$(grep usage_usec /sys/fs/cgroup/$CG/cpu.stat | awk '{print $2}')
echo "cpu_usec_4s=$((u1-u0))" > $B.cpu.txt
sudo timeout 9 bpftrace -e "tracepoint:raw_syscalls:sys_enter /cgroup == cgroupid(\"/sys/fs/cgroup/$CG\")/ { @sys[args->id] = count(); } tracepoint:sched:sched_switch /cgroup == cgroupid(\"/sys/fs/cgroup/$CG\")/ { @switch_out = count(); } interval:s:4 { exit(); }" > $B.bpf.txt 2>&1
wait $BP
grep "=== Fixed-rate\|=== Best" $L | tail -2 > $B.rates.txt
echo "$FW $P: $(tail -1 $B.rates.txt | cut -c1-90)"
