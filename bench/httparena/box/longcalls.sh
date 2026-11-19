#!/bin/bash
# longcalls.sh FW: in a server's first fixed-rate run (latency-1m), every system call of its threads that took
# over 3 ms once it had begun accepting (its number, when it began, how long), every wait of over 2 ms between
# being woken and running, and its accepts by thread and hundredth of a second. Results: ~/first/FW.long.txt
cd ~/httparena
export LOADGEN_DOCKER=true GCANNON_CPUS=16-31 THREADS=16 H2THREADS=16 H3THREADS=16 ASYNC_THREADS=16
FW=$1; P=latency-1m
D=~/first; mkdir -p $D; B=$D/$FW; L=$B.long.log; : > $L
RUNS=1 ./scripts/benchmark.sh $FW $P > $L 2>&1 &
BP=$!
for i in $(seq 1 2400); do cid=$(docker ps -q --no-trunc --filter name=httparena-bench-$FW | head -1); [ -n "$cid" ] && break; sleep 0.25; done
CG=system.slice/docker-$cid.scope
sudo timeout 50 bpftrace -e "
BEGIN { @t0 = nsecs; @acc = 0; }
tracepoint:raw_syscalls:sys_enter /cgroup == cgroupid(\"/sys/fs/cgroup/$CG\")/ { @s[tid] = nsecs; @id[tid] = args->id; }
tracepoint:raw_syscalls:sys_exit /cgroup == cgroupid(\"/sys/fs/cgroup/$CG\") && @s[tid]/ {
  \$d = nsecs - @s[tid];
  if ((@id[tid] == 43 || @id[tid] == 288) && args->ret >= 0) { @acc = @acc + 1; @accepts[tid, (nsecs - @t0) / 10000000] = count(); }
  if (\$d > 3000000 && @acc > 0) { printf(\"long tid %d sys %d began %d ms took %d ms ret %d\\n\", tid, @id[tid], (@s[tid] - @t0) / 1000000, \$d / 1000000, args->ret); }
  delete(@s[tid]);
}
tracepoint:sched:sched_switch /cgroup == cgroupid(\"/sys/fs/cgroup/$CG\") && @acc > 0/ { @off[tid] = nsecs; }
tracepoint:sched:sched_wakeup /@off[args->pid]/ { @woke[args->pid] = nsecs; }
tracepoint:sched:sched_switch /@woke[args->next_pid]/ {
  \$w = nsecs - @woke[args->next_pid];
  if (\$w > 2000000) { printf(\"runq tid %d at %d ms waited %d ms\\n\", args->next_pid, (nsecs - @t0) / 1000000, \$w / 1000000); }
  delete(@woke[args->next_pid]); delete(@off[args->next_pid]);
}
" > $B.long.txt 2>&1 &
TP=$!
wait $BP
sleep 1; sudo pkill -INT bpftrace; wait $TP 2>/dev/null
python3 ~/latdist.py $P $L
grep -c "^long\|^runq" $B.long.txt
