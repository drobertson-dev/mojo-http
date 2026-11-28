#!/bin/bash
# Where a profile's cost goes for one framework, ours or a rival: busy cores, counters and
# syscalls, send and receive sizes on the server's cores, and a profile of them. Run for
# both, then diag_sum.py PROFILE FW FW for the per-request table.
#   diag.sh FW PROFILE CONNS      results: ~/diag/FW-PROFILE.*
# The send sizes are what each tcp_sendmsg was asked to take: a send the socket takes part
# of is counted again when the rest is sent, so bytes per request read high for large
# sends. The sends per request and their size are the finding (static-h2: 16 KB then the
# rest for us, a whole batch at once for the leader).
cd ~/httparena
export LOADGEN_DOCKER=true GCANNON_CPUS=16-31 THREADS=16 H2THREADS=16 H3THREADS=16 ASYNC_THREADS=16
FW=$1; P=$2; C=$3
D=~/diag; mkdir -p $D; B=$D/$FW-$P
L=$B.log; : > $L
ONLY_CONNS=$C ./scripts/benchmark.sh $FW $P > $L 2>&1 &
BP=$!
wait_run() { for i in $(seq 1 1200); do grep -q "run $1/3" $L 2>/dev/null && break; kill -0 $BP 2>/dev/null || break; sleep 0.25; done; sleep 1; }
EV="instructions:u,instructions:k,cycles,cache-misses,dTLB-load-misses,context-switches,page-faults,raw_syscalls:sys_enter"
for s in recvfrom sendto recvmsg sendmsg read write writev epoll_wait epoll_pwait io_uring_enter futex; do EV="$EV,syscalls:sys_enter_$s"; done
wait_run 1
mpstat -P ALL 3 1 > $B.mpstat.txt &
sudo perf stat -e "$EV" -C 0-15 -x, -o $B.stat.txt -- sleep 3 >/dev/null 2>&1
wait_run 2
sudo bpftrace -e 'kprobe:tcp_sendmsg /cpu<16/ {@ssizes=hist(arg2); @sends=count(); @sbytes=sum(arg2);} kretprobe:tcp_recvmsg /cpu<16 && (int32)retval>0/ {@rsizes=hist(retval); @recvs=count(); @rbytes=sum(retval);} kprobe:udp_sendmsg /cpu<16/ {@usends=count();} interval:s:3 {exit();}' > $B.bpf.txt 2>&1
wait_run 3
sudo perf record -e cpu-clock -F 1999 -g -C 0-15 -o $B.data -- sleep 3 >/dev/null 2>&1
wait $BP
SYM=""
if [ "$FW" = mojo-http ] || [ "$FW" = mojo-old ]; then
  rm -rf /tmp/symfs; mkdir -p /tmp/symfs/usr/local/bin
  CID=$(docker create httparena-$FW:latest); docker cp $CID:/usr/local/bin/arena-server /tmp/symfs/usr/local/bin/ >/dev/null; docker rm $CID >/dev/null
  SYM="--symfs /tmp/symfs"
fi
R="sudo perf report -i $B.data --kallsyms=/proc/kallsyms --stdio --no-children -g none"
$R --sort comm,dso 2>/dev/null | grep "%" | head -12 > $B.dso.txt
$R $SYM --sort comm,dso,sym 2>/dev/null | grep "%" | grep -v swapper | head -70 > $B.sym.txt
sudo rm -f $B.data
grep "=== Best\|finished in\|requests/sec\|Requests/sec" $L | cut -c1-110 | tail -8 > $B.rates.txt
echo "$FW $P@$C: $(grep "=== Best" $L | tail -1 | cut -c1-80)"
