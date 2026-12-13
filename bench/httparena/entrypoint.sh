#!/bin/bash
# HttpArena's listeners, one mojo-http server per port.
# 8080 plaintext (HTTP/1.1, h2c by prior knowledge, /ws), 8082 the same
# (the h2c profiles' port), and when the certificates are mounted, 8081
# (TLS, HTTP/1.1 only) and 8443 (TLS, h2; HTTP/3 on UDP 8443).
#
# The servers stand or fall together: when one exits without being asked
# to, the others are stopped and the container exits with a failure, so a
# listener that could not start or that died is never a container that
# looks healthy with part of its ports answering. bash, for `wait -n`:
# the launcher sleeps in it and costs the container no CPU.
W=${WORKERS:-$(nproc)}
# The local eight-CPU run saturated the TLS client with workers to
# spare. Keep the other CPU budgets and explicit WORKERS untouched.
H1=${H1_WORKERS:-$W}
H1_TLS=$W
if [ -z "${WORKERS:-}" ] && [ "$W" = 8 ]; then
    H1_TLS=5
fi
H1_TLS=${H1_TLS_WORKERS:-$H1_TLS}
CERT=${TLS_CERT:-/certs/server.crt}
KEY=${TLS_KEY:-/certs/server.key}
pids=()
declare -A names
start() {
    arena-server "$@" &
    pids+=($!)
    names[$!]="$1 $2"
}
start plain 8080 "$H1"
start plain 8082 "$W"
if [ -r "$CERT" ] && [ -r "$KEY" ]; then
    start tls 8081 "$H1_TLS" "$CERT" "$KEY"
    start h2 8443 "$W" "$CERT" "$KEY"
fi
stopping=
trap 'stopping=1; kill -TERM "${pids[@]}" 2>/dev/null' TERM INT
gone=
wait -n -p gone "${pids[@]}"
status=$?
if [ -n "$stopping" ]; then
    wait  # asked to stop: the servers finish the requests in progress
    exit 0
fi
echo "entrypoint: the server on ${names[$gone]:-?} exited with status $status; stopping the others" >&2
kill -TERM "${pids[@]}" 2>/dev/null
wait
# A server that stops without being asked is a failure whatever it returned.
[ "$status" -ne 0 ] || status=1
exit "$status"
