#!/bin/bash
# firstrun.sh FW: what a server does in the first second of its first fixed-rate run (latency-1m), a tenth of a
# second at a time: its system calls by number, page faults, context switches. Results: ~/first/FW.*
cd ~/httparena
export LOADGEN_DOCKER=true GCANNON_CPUS=16-31 THREADS=16 H2THREADS=16 H3THREADS=16 ASYNC_THREADS=16
FW=$1; P=latency-1m
D=~/first; mkdir -p $D; B=$D/$FW; L=$B.log; : > $L
RUNS=2 ./scripts/benchmark.sh $FW $P > $L 2>&1 &
BP=$!
# The server's container is up well before the first run: attach to it then, and keep watching through the run's start.
for i in $(seq 1 2400); do cid=$(docker ps -q --no-trunc --filter name=httparena-bench-$FW | head -1); [ -n "$cid" ] && break; sleep 0.25; done
CG=system.slice/docker-$cid.scope
sudo timeout 60 bpftrace -e "
tracepoint:raw_syscalls:sys_enter /cgroup == cgroupid(\"/sys/fs/cgroup/$CG\")/ { @sys[args->id] = count(); }
software:page-faults:1 /cgroup == cgroupid(\"/sys/fs/cgroup/$CG\")/ { @faults = count(); }
tracepoint:sched:sched_switch /cgroup == cgroupid(\"/sys/fs/cgroup/$CG\")/ { @out = count(); }
interval:ms:100 { time(\"%H:%M:%S \"); print(@faults); print(@out); print(@sys); clear(@sys); clear(@faults); clear(@out); }
" > $B.bpf.txt 2>&1 &
TP=$!
for i in $(seq 1 1200); do grep -q "run 1/" $L 2>/dev/null && break; kill -0 $BP 2>/dev/null || break; sleep 0.05; done
date -u +"%H:%M:%S.%N run1-line-seen" > $B.mark.txt
wait $BP
sudo kill $TP 2>/dev/null
grep -A14 "max_schedule_lag_us" $L | grep "max_schedule_lag_us\|\"mean\"\|p99_9" | head -8 > $B.runs.txt
echo "$FW: $(cat $B.mark.txt)"; cat $B.runs.txt
