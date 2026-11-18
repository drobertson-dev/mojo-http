#!/bin/bash
# Ours against each profile's leader, interleaved, ROUNDS times.
#   standings.sh "profile:leader ..." [ROUNDS]
cd ~/httparena
export LOADGEN_DOCKER=true GCANNON_CPUS=16-31 THREADS=16 H2THREADS=16 H3THREADS=16 ASYNC_THREADS=16
docker image inspect h2load:latest >/dev/null 2>&1 || docker tag h2load:local h2load:latest 2>/dev/null
sed -i '/^export MOJO_HTTP_IO_URING=/d' frameworks/mojo-http/entrypoint.sh
mkdir -p ~/stand; : > ~/stand/results.txt
for r in $(seq 1 ${2:-2}); do
  for pair in $1; do
    p=${pair%%:*}; lead=${pair#*:}
    # Ours first in odd rounds, the leader first in even ones (the box drifts).
    if [ $((r % 2)) = 1 ]; then order="mojo-http $lead"; else order="$lead mojo-http"; fi
    for fw in $order; do
      ./scripts/benchmark.sh $fw $p > ~/stand/$fw-$p-$r.log 2>&1
      echo "$p r$r $fw: $(grep "=== Best" ~/stand/$fw-$p-$r.log | sed "s/.*Best: \([0-9]*\).*/\1/" | tr "\n" " ")" >> ~/stand/results.txt
    done
  done
done
cat ~/stand/results.txt
echo STAND-DONE
