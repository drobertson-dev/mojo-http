#!/bin/sh
# Standard HTTP benchmark of examples/hello_server.mojo in the OrbStack Linux
# machine (see scripts/linux.sh), from macOS:
#
#   scripts/bench-linux.sh            # 3 s per run
#   SECONDS_PER_RUN=5 scripts/bench-linux.sh
#
# Runs 64 connections at pipeline depths 1 and 8 on 1 and 4 workers, plus
# connection-per-request load on 4 workers, with the load generator inside
# the same machine. Every OrbStack machine shares the Mac's cores and none
# can see the others' load, so the Mac's load average is recorded before and
# after the runs, with a warning when the host was busy: compare numbers only
# from quiet runs, or interleave the builds being compared.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
DUR=${SECONDS_PER_RUN:-3}
MACHINE=${ORB_MACHINE:-mojo-http-linux}
LINUX_HOME="$HOME/OrbStack/$MACHINE/home/$(id -un)"
DEST=${LINUX_WORKDIR:-mojo-http}

# The load generator, cross-compiled for the machine (Go; dev tooling only).
mkdir -p "$ROOT/build/linux"
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -C "$ROOT/bench/tools" \
    -o "$ROOT/build/linux/httpload" ./httpload
mkdir -p "$LINUX_HOME/$DEST/build"
cp "$ROOT/build/linux/httpload" "$LINUX_HOME/$DEST/build/httpload" 2>/dev/null ||
    cat "$ROOT/build/linux/httpload" >"$LINUX_HOME/$DEST/build/httpload"
chmod +x "$LINUX_HOME/$DEST/build/httpload"

host_load() { sysctl -n vm.loadavg | tr -d '{}' | awk '{print $1}'; }
before=$(host_load)
echo "== $(date '+%Y-%m-%d %H:%M') host load before: $before; machines: $(orb list 2>/dev/null | awk '$2 == "running" {print $1}' | tr '\n' ' ')"
"$ROOT/scripts/linux.sh" sh -c "
    set -e
    pixi run mojo build -I . examples/hello_server.mojo -o build/hello_server >/dev/null
    echo \"== guest: \$(nproc) CPUs, \$(uname -r)\"
    run() { # label workers httpload-flags...
        label=\$1; w=\$2; shift 2
        ./build/hello_server 18080 \$w >/dev/null 2>&1 & pid=\$!; sleep 0.5
        out=\$(./build/httpload -addr 127.0.0.1:18080 -c 64 -d ${DUR}s \"\$@\")
        kill \$pid; wait \$pid 2>/dev/null || true
        printf '%-28s %s %s %s\n' \"\$label\" \
            \"\$(echo \"\$out\" | grep -o 'throughput: [0-9]* req/s')\" \
            \"\$(echo \"\$out\" | grep -o 'p99=[^ ]*')\" \
            \"\$(echo \"\$out\" | grep -o 'errors=[0-9]*')\"
    }
    run '1 worker' 1
    run '1 worker, pipelined x8' 1 -p 8
    run '4 workers' 4
    run '4 workers, pipelined x8' 4 -p 8
    run '4 workers, conn/request' 4 -close
" 2>&1 | grep -v "^ WARN"
after=$(host_load)
echo "== host load after: $after"
awk -v a="$before" -v b="$after" 'BEGIN { if (a > 2 || b > 2) print "WARNING: the host was busy (load average above 2); these numbers are not comparable with quiet runs" }'
