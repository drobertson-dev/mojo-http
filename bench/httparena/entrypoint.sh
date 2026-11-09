#!/bin/sh
# HttpArena's listeners, one mojo-http server each, with a worker per CPU:
# 8080 plaintext (HTTP/1.1, h2c by prior knowledge, /ws), 8082 the same
# (the h2c profiles' port), and when the certificates are mounted, 8081
# (TLS, HTTP/1.1 only) and 8443 (TLS, h2; HTTP/3 on UDP 8443).
# Workers stay on their own CPUs: only one listener is busy in a profile.
export MOJO_PIN_WORKERS=1
W=${WORKERS:-$(nproc)}
CERT=${TLS_CERT:-/certs/server.crt}
KEY=${TLS_KEY:-/certs/server.key}
arena-server plain 8080 "$W" &
pids=$!
arena-server plain 8082 "$W" &
pids="$pids $!"
if [ -r "$CERT" ] && [ -r "$KEY" ]; then
    arena-server tls 8081 "$W" "$CERT" "$KEY" &
    pids="$pids $!"
    arena-server h2 8443 "$W" "$CERT" "$KEY" &
    pids="$pids $!"
fi
# shellcheck disable=SC2086
trap 'kill -TERM $pids 2>/dev/null; wait; exit 0' TERM INT
wait
