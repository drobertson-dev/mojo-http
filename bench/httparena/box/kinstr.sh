#!/bin/bash
# kinstr.sh FW PROFILE CPUS [EVENT=instructions:k] [PERIOD]: the kernel's (or EVENT's) counts on the server's CPUs by symbol, for one request, while a
# fixed-rate profile runs (FW a framework in place; CPUS as perf's -C takes them). Results: ~/kinstr/FW-PROFILE.txt
cd ~/httparena
export LOADGEN_DOCKER=true GCANNON_CPUS=16-31 THREADS=16 H2THREADS=16 H3THREADS=16 ASYNC_THREADS=16
FW=$1; P=$2; CPUS=$3; EV=${4:-instructions:k}; PER=${5:-1000003}; TAG=$(echo $EV | tr -c "a-z0-9\n" "_")
D=~/kinstr; mkdir -p $D; B=$D/$FW-$P-$TAG; L=$B.log; : > $L
./scripts/benchmark.sh $FW $P > $L 2>&1 &
BP=$!
for i in $(seq 1 1200); do grep -q "run 2/3" $L 2>/dev/null && break; kill -0 $BP 2>/dev/null || break; sleep 0.25; done; sleep 3
sudo perf record -e $EV -c $PER -C $CPUS -o $B.data -- sleep 8 >/dev/null 2>&1
wait $BP
sudo perf report -i $B.data --kallsyms=/proc/kallsyms --stdio --no-children --sort sym 2>/dev/null | grep "%\|Event count" | head -400 | cut -c1-120 > $B.raw.txt
sudo rm -f $B.data
RATE=$(grep -a "=== Best" $L | tail -1 | sed "s/.*Best: \([0-9]*\).*/\1/")
python3 - $B.raw.txt $RATE > $B.txt <<'PY'
import re, sys
raw, rate = sys.argv[1], float(sys.argv[2])
total = 0; rows = []
for l in open(raw):
    m = re.search(r"Event count \(approx\.\): (\d+)", l)
    if m: total = int(m.group(1)); continue
    m = re.match(r"\s*([\d.]+)%\s+\[.\]\s+(\S+)", l)
    if m: rows.append((float(m.group(1)), m.group(2)))
per = total / (rate * 8)
print("a request: %.1f (rate %.0f)" % (per, rate))
for pct, sym in rows[:300]:
    print("%9.2f  %s" % (pct * per / 100, sym))
PY
echo "$FW $P: $(head -1 $B.txt)"
