#!/bin/bash
# masks.sh STAGE PROFILE NAME [TRICKLE]: a fixed-rate profile, with a note each time the number of the server's threads
# confined to two CPUs changes (sampled every 20 ms from CPU 31, off the server's cores): when its workers share cores
# and when they stop. TRICKLE: requests a second on 64 other connections throughout (0: none), which keep a server
# nearly idle between runs, so a run's load arrives while its workers share.
# Results: ~/masks/NAME.log (the run), NAME.txt (the timeline).
cd ~/httparena
export LOADGEN_DOCKER=true GCANNON_CPUS=16-31 THREADS=16 H2THREADS=16 H3THREADS=16 ASYNC_THREADS=16
S=$1; P=$2; N=$3; T=${4:-0}
mkdir -p ~/masks; L=~/masks/$N.log; : > $L
cp ~/stage-$S/* frameworks/mojo-http/
./scripts/benchmark.sh mojo-http $P > $L 2>&1 &
BP=$!
for i in $(seq 1 2400); do docker ps --format '{{.Names}}' | grep -q httparena-bench-mojo-http && break; kill -0 $BP 2>/dev/null || break; sleep 0.25; done
sleep 1
TP=""
if [ "$T" != 0 ]; then
  docker run --rm --network host --cpuset-cpus=16-30 --security-opt seccomp=unconfined --ulimit memlock=-1:-1 --ulimit nofile=1048576:1048576 zrk:local \
    -t 2 -c 64 -d 100s -R $T --format json --plain "http://localhost:8080/baseline11?a=1&b=2" > ~/masks/$N.trickle.json 2>&1 &
  TP=$!
fi
PID=$(pgrep -f "arena-server plain 8080" | head -1)
taskset -c 31 python3 - $PID $BP $L > ~/masks/$N.txt <<'PY' &
import os, sys, time
pid, bp, log = sys.argv[1], int(sys.argv[2]), sys.argv[3]
t0 = time.time(); last = None; seen = 0
while os.path.exists("/proc/%d" % bp):
    try:
        text = open(log, errors="replace").read()
        for line in text[seen:].splitlines():
            if "[run " in line or "Fixed-rate" in line or '"mean"' in line or '"p50"' in line:
                print("%8.0f ms: %s" % ((time.time() - t0) * 1000, line.strip()[:100]), flush=True)
        seen = len(text)
    except OSError: pass
    n = 0
    try:
        for t in os.listdir("/proc/%s/task" % pid):
            try:
                for l in open("/proc/%s/task/%s/status" % (pid, t)):
                    if l.startswith("Cpus_allowed:"):
                        n += l.split()[1].lstrip("0,") == "3"
            except OSError: pass
    except OSError: pass
    if n != last:
        print("%8.0f ms: %d threads on two CPUs" % ((time.time() - t0) * 1000, n), flush=True); last = n
    time.sleep(0.02)
PY
wait $BP
[ -n "$TP" ] && { kill $TP 2>/dev/null; docker ps -q --filter ancestor=zrk:local | xargs -r docker kill > /dev/null 2>&1; }
echo "== $N ($S $P trickle $T)"
grep -a "CPU [0-9.]*%\|Fixed-rate" $L | cut -c1-150
cat ~/masks/$N.txt
