#!/bin/bash
# Inside the box's mojo-http-base:local image (pixi's environment in /src, with the project's
# toolchain installed there: `pixi run toolchain-install`), the tree to measure at /work: instructions per
# function and per source line (callgrind, one worker, an AVX2 build with line tables), or
# with CG_CACHE=1 its cache model, with enough connections that each one's state is cold.
# Valgrind refuses io_uring, so this counts the epoll path.
#   docker run --rm -e CG_NAME=base -v ~/cg:/work mojo-http-base:local bash /work/cg_run.sh
#   env: CG_NAME (output: /work/cg-NAME.{incl,lines}.txt), CG_N (requests), CG_CONNS,
#        CG_LOAD (a loader in /work: cg_load.py, cg_ws.py), CG_ARGS (its last arguments),
#        CG_CACHE (1: --cache-sim, a 32 KiB first level and a 1 MiB last)
apt-get update -qq > /dev/null 2>&1; apt-get install -y -qq valgrind python3 > /dev/null 2>&1
cd /work
if [ ! -x /work/arena-g1 ]; then
    pixi run --manifest-path /src/pixi.toml sh -c 'mojo build -g1 --target-cpu x86-64-v3 -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib -I /work bench/httparena/server.mojo -o /work/arena-g1' > /tmp/build.log 2>&1 || { tail -20 /tmp/build.log; exit 1; }
fi
N=${CG_NAME:-base}; LOAD=${CG_LOAD:-cg_load.py}; CONNS=${CG_CONNS:-8}
SIM=""; SHOW="Ir"; SORT="Ir"
if [ -n "$CG_CACHE" ]; then
    SIM="--cache-sim=yes --D1=32768,8,64 --LL=1048576,16,64"; SHOW="DLmr,DLmw,Ir"; SORT="DLmr"
fi
cd /tmp
ulimit -n 100000
DATASET_PATH=/work/raw/dataset.json ARENA_STATIC=/tmp valgrind --tool=callgrind $SIM --callgrind-out-file=/tmp/cg.out --dump-instr=no /work/arena-g1 plain 18081 1 > /tmp/cg-server.log 2>&1 &
P=$!
for i in $(seq 1 300); do python3 -c "import socket; socket.create_connection(('127.0.0.1',18081)).close()" 2>/dev/null && break; sleep 1; done
python3 /work/$LOAD 18081 $(( CONNS > 1000 ? CONNS : 1000 )) $CONNS $CG_ARGS > /dev/null
callgrind_control -z $P > /dev/null
python3 /work/$LOAD 18081 ${CG_N:-20000} $CONNS $CG_ARGS
callgrind_control -d $P > /dev/null
sleep 3
kill -INT $P; wait $P 2>/dev/null
F=$(ls -t /tmp/cg.out.* 2>/dev/null | head -1); [ -z "$F" ] && F=/tmp/cg.out
tail -3 /tmp/cg-server.log
callgrind_annotate --inclusive=yes --sort=$SORT --show=$SHOW "$F" 2>/dev/null | sed -n 8,110p | cut -c1-260 > /work/cg-$N.incl.txt
callgrind_annotate --auto=yes --show-percs=no --context=0 --threshold=100 --sort=$SORT --show=$SHOW "$F" > /work/cg-$N.lines.txt 2>/dev/null
head -14 /work/cg-$N.incl.txt | cut -c1-160
