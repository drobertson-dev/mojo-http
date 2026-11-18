#!/bin/bash
# pieces.sh FW PROFILE [PORT=8080]: for the server's threads, traced for 4 s of the second run: how long each stays in
# user space between two io_uring_enter calls, how long a call lasts, how many sends and reads a call makes, and from
# the call's start to each of its sends and reads. Results: ~/pieces/FW-PROFILE.txt
cd ~/httparena
export LOADGEN_DOCKER=true GCANNON_CPUS=16-31 THREADS=16 H2THREADS=16 H3THREADS=16 ASYNC_THREADS=16
FW=$1; P=$2; PORT=${3:-8080}
D=~/pieces; mkdir -p $D; B=$D/$FW-$P; L=$B.log; : > $L
./scripts/benchmark.sh $FW $P > $L 2>&1 &
BP=$!
for i in $(seq 1 1200); do grep -q "run 2/3" $L 2>/dev/null && break; kill -0 $BP 2>/dev/null || break; sleep 0.25; done; sleep 4
cid=$(docker ps -q --no-trunc --filter name=httparena-bench-$FW | head -1)
CG=/sys/fs/cgroup/system.slice/docker-$cid.scope
sudo timeout 20 bpftrace -e '
tracepoint:syscalls:sys_enter_io_uring_enter /cgroup == cgroupid("'$CG'")/ {
  if (@out[tid] != 0) { @user_us = hist((nsecs - @out[tid]) / 1000); @user_avg_ns = avg(nsecs - @out[tid]); }
  @in[tid] = nsecs; @sends[tid] = 0; @reads[tid] = 0;
}
tracepoint:syscalls:sys_exit_io_uring_enter /@in[tid] != 0/ {
  @call_us = hist((nsecs - @in[tid]) / 1000); @call_avg_ns = avg(nsecs - @in[tid]);
  @sends_a_call = lhist(@sends[tid], 0, 16, 1); @reads_a_call = lhist(@reads[tid], 0, 16, 1);
  @out[tid] = nsecs; @in[tid] = 0;
}
kprobe:tcp_sendmsg /@in[tid] != 0/ { @enter_to_send_us = hist((nsecs - @in[tid]) / 1000); @sends[tid] = @sends[tid] + 1; }
kprobe:tcp_recvmsg /@in[tid] != 0/ { $sk = (struct sock *)arg0; if ($sk->__sk_common.skc_num == '$PORT') { @reads[tid] = @reads[tid] + 1; @last_read[tid] = nsecs; } }
tracepoint:syscalls:sys_exit_io_uring_enter /@last_read[tid] != 0/ { @last_read_to_return_us = hist((nsecs - @last_read[tid]) / 1000); @last_read[tid] = 0; }
interval:s:4 { clear(@in); clear(@out); clear(@sends); clear(@reads); clear(@last_read); exit(); }
' 2>&1 | grep -v "warning:\|note:\|^$\|Attaching" > $B.txt
wait $BP
echo "== $FW $P: $(grep "=== Fixed-rate" $L | tail -1 | cut -c1-90)"
cut -c1-100 $B.txt
