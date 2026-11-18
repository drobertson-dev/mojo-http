#!/bin/bash
# resid.sh FW PROFILE [PORT=8080]: how long a request stays in the server, in two parts, from the kernel's side: from its
# bytes reaching the server's socket to the server reading them, and from that read to the server's send on the same
# socket. Traced for 5 s of the second run (the tracing slows every entry alike). Results: ~/resid/FW-PROFILE.txt
cd ~/httparena
export LOADGEN_DOCKER=true GCANNON_CPUS=16-31 THREADS=16 H2THREADS=16 H3THREADS=16 ASYNC_THREADS=16
FW=$1; P=$2; PORT=${3:-8080}
D=~/resid; mkdir -p $D; B=$D/$FW-$P; L=$B.log; : > $L
./scripts/benchmark.sh $FW $P > $L 2>&1 &
BP=$!
for i in $(seq 1 1200); do grep -q "run 2/3" $L 2>/dev/null && break; kill -0 $BP 2>/dev/null || break; sleep 0.25; done; sleep 4
sudo timeout 20 bpftrace -e '
kprobe:sock_def_readable { $sk = (struct sock *)arg0; if ($sk->__sk_common.skc_num == '$PORT') { if (@arr[$sk] == 0) { @arr[$sk] = nsecs; } } }
kprobe:tcp_recvmsg { $sk = (struct sock *)arg0; if ($sk->__sk_common.skc_num == '$PORT') { $t = @arr[$sk]; if ($t != 0) { @arrive_to_read_us = hist((nsecs - $t) / 1000); @arrive_to_read_avg_ns = avg(nsecs - $t); @rd[$sk] = nsecs; delete(@arr[$sk]); } } }
kprobe:tcp_sendmsg { $sk = (struct sock *)arg0; if ($sk->__sk_common.skc_num == '$PORT') { $t = @rd[$sk]; if ($t != 0) { @read_to_send_us = hist((nsecs - $t) / 1000); @read_to_send_avg_ns = avg(nsecs - $t); delete(@rd[$sk]); } } }
interval:s:5 { clear(@arr); clear(@rd); exit(); }
' > $B.txt 2>&1
wait $BP
echo "== $FW $P: $(grep "=== Fixed-rate" $L | tail -1 | cut -c1-90)"
grep -a "\"mean\"\|\"p50\"" $L | cut -c1-120
grep -v "^$\|^Attaching" $B.txt | cut -c1-110
