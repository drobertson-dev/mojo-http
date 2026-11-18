#!/bin/bash
# faults.sh FW PROFILE: for the server's threads, for 4 s of the second run: page faults (taken in user code and in the
# kernel), interrupts and softirqs that landed while they ran in user space, and io_uring_enter calls, each a second.
# Results: ~/faults/FW-PROFILE.txt
cd ~/httparena
export LOADGEN_DOCKER=true GCANNON_CPUS=16-31 THREADS=16 H2THREADS=16 H3THREADS=16 ASYNC_THREADS=16
FW=$1; P=$2
D=~/faults; mkdir -p $D; B=$D/$FW-$P; L=$B.log; : > $L
./scripts/benchmark.sh $FW $P > $L 2>&1 &
BP=$!
for i in $(seq 1 1200); do grep -q "run 2/3" $L 2>/dev/null && break; kill -0 $BP 2>/dev/null || break; sleep 0.25; done; sleep 4
cid=$(docker ps -q --no-trunc --filter name=httparena-bench-$FW | head -1)
CG=/sys/fs/cgroup/system.slice/docker-$cid.scope
sudo timeout 20 bpftrace -e '
tracepoint:exceptions:page_fault_user /cgroup == cgroupid("'$CG'")/ { @faults_in_user = count(); }
tracepoint:exceptions:page_fault_kernel /cgroup == cgroupid("'$CG'")/ { @faults_in_kernel = count(); }
tracepoint:syscalls:sys_enter_io_uring_enter /cgroup == cgroupid("'$CG'")/ { @enters = count(); @inside[tid] = 1; }
tracepoint:syscalls:sys_exit_io_uring_enter /cgroup == cgroupid("'$CG'")/ { @inside[tid] = 0; }
tracepoint:irq:softirq_entry /cgroup == cgroupid("'$CG'") && @inside[tid] == 0/ { @softirqs_in_user_phase[args->vec] = count(); }
tracepoint:irq_vectors:local_timer_entry /cgroup == cgroupid("'$CG'") && @inside[tid] == 0/ { @timer_irqs_in_user_phase = count(); }
tracepoint:irq_vectors:reschedule_entry /cgroup == cgroupid("'$CG'") && @inside[tid] == 0/ { @resched_ipis_in_user_phase = count(); }
tracepoint:irq_vectors:call_function_single_entry /cgroup == cgroupid("'$CG'") && @inside[tid] == 0/ { @call_ipis_in_user_phase = count(); }
tracepoint:sched:sched_switch /cgroup == cgroupid("'$CG'") && @inside[tid] == 0/ { @switched_out_in_user_phase = count(); }
interval:s:4 { clear(@inside); exit(); }
' 2>&1 | grep -v "warning:\|note:\|^$\|Attaching\|^@inside" > $B.txt
wait $BP
echo "== $FW $P (over 4 s): $(grep "=== Fixed-rate" $L | tail -1 | cut -c1-90)"
cat $B.txt
