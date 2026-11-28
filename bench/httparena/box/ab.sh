#!/bin/bash
# The focused comparison: two staged trees, a few profiles, the cost per request from the
# hardware counters beside the rate.
#   ab.sh OLD NEW "profile[@conns] ..." [ROUNDS=2] [RUNS=3]
# OLD and NEW name ~/stage-* directories ("-" keeps what's in place). Results: ~/ab/results.txt
# with a line per run: rate, application and kernel instructions per request, cycles per
# request, each for the profile's one connection count when @conns names it.
OLD=$1; NEW=$2; PROFILES=$3; ROUNDS=${4:-2}; export RUNS=${5:-3}
cd ~/httparena || exit 1
[ "$OLD" = - ] || cp ~/stage-$OLD/* frameworks/mojo-old/
[ "$NEW" = - ] || cp ~/stage-$NEW/* frameworks/mojo-http/
export LOADGEN_DOCKER=true GCANNON_CPUS=16-31 THREADS=16 H2THREADS=16 H3THREADS=16 ASYNC_THREADS=16
mkdir -p ~/ab; : > ~/ab/results.txt
start=$(date +%s)
for r in $(seq 1 "$ROUNDS"); do
  for spec in $PROFILES; do
    p=${spec%@*}; [ "$p" = "$spec" ] && c="" || c=${spec#*@}
    # Old first in odd rounds, new first in even ones: the box drifts within an
    # hour, and whichever always ran second would carry it.
    if [ $((r % 2)) = 1 ]; then order="mojo-old mojo-http"; else order="mojo-http mojo-old"; fi
    for fw in $order; do
      log=~/ab/$fw-$p-$r.log; perf=~/ab/$fw-$p-$r.perf
      sudo perf stat -I 1000 -C 0-15 -x, -e instructions:u,instructions:k,cycles,context-switches -o "$perf" sleep 3600 &
      pp=$!
      ONLY_CONNS=$c ./scripts/benchmark.sh $fw $p > "$log" 2>&1
      sudo pkill -INT -f "perf stat -I 1000 -C 0-15" ; wait $pp 2>/dev/null
      python3 ~/ab_line.py "$p" "$r" "$fw" "$log" "$perf" >> ~/ab/results.txt
    done
  done
done
cat ~/ab/results.txt
echo "AB-DONE in $(( $(date +%s) - start ))s"
