#!/bin/sh
# HTTP/2 benchmark in the OrbStack Linux machine (see scripts/linux.sh), from
# macOS: examples/hello_server.mojo against Go net/http
# (bench/tools/httpserver), hello world, with bench/tools/h2load as the
# client inside the same machine: 64 connections with 10 or 1 streams in
# flight each, h2c by prior knowledge and h2 over TLS 1.3, on 1 and 4 workers
# (GOMAXPROCS for Go). Two rounds, the servers interleaved. Server CPU per
# request from /proc/<pid>/stat.
#
#   scripts/bench-h2-linux.sh
#   SECONDS_PER_RUN=5 scripts/bench-h2-linux.sh
#
# The Mac's load average is recorded as in bench-linux.sh: compare numbers
# only within a run when the host was busy.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
DUR=${SECONDS_PER_RUN:-3}
MACHINE=${ORB_MACHINE:-mojo-http-linux}
LINUX_HOME="$HOME/OrbStack/$MACHINE/home/$(id -un)"
DEST=${LINUX_WORKDIR:-mojo-http}

mkdir -p "$ROOT/build/linux" "$LINUX_HOME/$DEST/build"
for tool in h2load httpserver; do
    GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -C "$ROOT/bench/tools" -o "$ROOT/build/linux/$tool" ./$tool
    cat "$ROOT/build/linux/$tool" >"$LINUX_HOME/$DEST/build/$tool"
    chmod +x "$LINUX_HOME/$DEST/build/$tool"
done

host_load() { sysctl -n vm.loadavg | tr -d '{}' | awk '{print $1}'; }
before=$(host_load)
echo "== $(date '+%Y-%m-%d %H:%M') host load before: $before; machines: $(orb list 2>/dev/null | awk '$2 == "running" {print $1}' | tr '\n' ' ')"
"$ROOT/scripts/linux.sh" sh -c '
    set -e
    pixi run sh -c "mojo build -I . -Xlinker -L\$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker \$CONDA_PREFIX/lib examples/hello_server.mojo -o build/hello_server" >/dev/null
    echo "== guest: $(nproc) CPUs, $(uname -r)"
    D=tests/tls/data
    TICK=$(getconf CLK_TCK)
    cpu() { awk "{print \$14 + \$15}" /proc/$1/stat; }
    run() { # label server workers m tls
        label=$1; server=$2; w=$3; m=$4; tls=$5
        if [ $server = mojo ]; then
            if [ $tls = 1 ]; then ./build/hello_server 18090 $w $D/test_ecdsa_cert.pem $D/test_ecdsa_key.pem >/dev/null 2>&1 &
            else ./build/hello_server 18090 $w >/dev/null 2>&1 & fi
        else
            if [ $tls = 1 ]; then GOMAXPROCS=$w ./build/httpserver 18090 $D/test_ecdsa_cert.pem $D/test_ecdsa_key.pem >/dev/null 2>&1 &
            else GOMAXPROCS=$w ./build/httpserver 18090 >/dev/null 2>&1 & fi
        fi
        pid=$!
        sleep 0.5
        flags=""
        [ $tls = 1 ] && flags="-tls $D/test_ecdsa_cert.pem"
        a=$(cpu $pid)
        out=$(./build/h2load -addr 127.0.0.1:18090 -c 64 -m $m -d '"$DUR"'s $flags)
        b=$(cpu $pid)
        kill $pid; wait $pid 2>/dev/null || true
        n=$(echo "$out" | sed -n "s/.*requests=\([0-9]*\).*/\1/p")
        us=$(awk -v t=$((b - a)) -v n=$n -v hz=$TICK "BEGIN { printf \"%.2f\", t * 1e6 / hz / n }")
        printf "%-34s %-24s %s us/req %s %s\n" "$label" \
            "$(echo "$out" | grep -o "throughput: [0-9]* req/s")" "$us" \
            "$(echo "$out" | grep -o "p99=[^ ]*")" "$(echo "$out" | grep -o "errors=[0-9]*")"
    }
    for round in 1 2; do
        echo "-- round $round"
        for cfg in "1 10 0 h2c" "1 10 1 h2" "1 1 1 h2" "4 10 1 h2" "4 1 1 h2"; do
            set -- $cfg
            run "mojo_http $1w, $4, m=$2" mojo $1 $2 $3
            run "go $1 procs, $4, m=$2" go $1 $2 $3
        done
    done
' 2>&1 | grep -v "^ WARN"
after=$(host_load)
echo "== host load after: $after"
awk -v a="$before" -v b="$after" 'BEGIN { if (a > 2 || b > 2) print "WARNING: the host was busy (load average above 2); these numbers are not comparable with quiet runs" }'
