#!/bin/bash
# entrypoint.sh, run with a stand-in for arena-server: what the launcher
# does when a server stops by itself, and when the container is stopped.
#
#   bash bench/httparena/tools/entrypoint-check.sh
#
# The stand-in serves nothing. FAKE_<mode>_<port> says how it ends:
# "exit N [after S]" leaves with status N after S seconds (0 by default);
# unset, it runs until it is told to stop, then leaves with status 0.
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/bin"
cat > "$WORK/bin/arena-server" <<'EOF'
#!/bin/bash
plan_var="FAKE_$1_$2"
plan=${!plan_var:-}
echo "$1 $2 $3" >> "$FAKE_STARTED"
me="$1 $2"
napper=
trap 'echo "$me" >> "$FAKE_STOPPED"; kill "$napper" 2>/dev/null; exit 0' TERM
if [ -n "$plan" ]; then
    set -- $plan
    sleep "${4:-0}" &
    napper=$!
    wait "$napper"
    exit "$2"
fi
sleep 600 &
napper=$!
wait "$napper"
EOF
cat > "$WORK/bin/nproc" <<'EOF'
#!/bin/bash
echo "${FAKE_CPUS:-8}"
EOF
chmod +x "$WORK/bin/arena-server" "$WORK/bin/nproc"
: > "$WORK/cert"
: > "$WORK/key"
failed=0
# check NAME WANT_STATUS WANT_STARTED WANT_STOPPED STOP_AFTER [VAR=VALUE ...]
# (WANT_STOPPED "-": any number, where servers leave as the launcher stops them.)
check() {
    local name=$1 want=$2 want_started=$3 want_stopped=$4 stop_after=$5
    shift 5
    : > "$WORK/started"
    : > "$WORK/stopped"
    env WORKERS=1 H1_WORKERS= H1_TLS_WORKERS= "$@" PATH="$WORK/bin:$PATH" TLS_CERT="$WORK/cert" TLS_KEY="$WORK/key" \
        FAKE_STARTED="$WORK/started" FAKE_STOPPED="$WORK/stopped" \
        bash "$HERE/entrypoint.sh" 2> "$WORK/err" &
    local pid=$!
    if [ "$stop_after" != - ]; then
        sleep "$stop_after"
        kill -TERM "$pid"
    fi
    wait "$pid"
    local got=$?
    local started stopped
    started=$(wc -l < "$WORK/started")
    stopped=$(wc -l < "$WORK/stopped")
    [ "$want_stopped" != - ] || want_stopped=$stopped
    if [ "$got" = "$want" ] && [ "$started" = "$want_started" ] && [ "$stopped" = "$want_stopped" ]; then
        echo "ok   $name: status $got, $started started, $stopped stopped by the launcher"
    else
        echo "FAIL $name: status $got (want $want), $started started (want $want_started), $stopped stopped (want $want_stopped)"
        sed 's/^/     /' "$WORK/err"
        failed=1
    fi
}
check "stopped from outside" 0 4 4 1
check_workers() {
    local workers=$1 tls=$2 plain=${3:-$1}
    if ! diff -u <(printf 'h2 8443 %s\nplain 8080 %s\nplain 8082 %s\ntls 8081 %s\n' "$workers" "$plain" "$workers" "$tls") <(LC_ALL=C sort "$WORK/started"); then
        failed=1
    fi
}
check_workers 1 1
check "HTTP/1 TLS worker override" 0 4 4 1 WORKERS=4 H1_TLS_WORKERS=3
check_workers 4 3
check "automatic eight-CPU budget" 0 4 4 1 WORKERS=
check_workers 8 5
check "plain HTTP worker override" 0 4 4 1 WORKERS= H1_WORKERS=4
check_workers 8 5 4
check "automatic small budget" 0 4 4 1 WORKERS= FAKE_CPUS=4
check_workers 4 4
check "explicit global count" 0 4 4 1 WORKERS=8
check_workers 8 8
check "one server fails at once" 42 4 3 - FAKE_tls_8081="exit 42"
check "one server fails later" 7 4 3 - FAKE_plain_8082="exit 7 after 1"
check "one server leaves with status 0" 1 4 3 - FAKE_h2_8443="exit 0 after 1"
check "every server fails" 42 4 - - FAKE_plain_8080="exit 42" FAKE_plain_8082="exit 42" FAKE_tls_8081="exit 42" FAKE_h2_8443="exit 42"
exit "$failed"
