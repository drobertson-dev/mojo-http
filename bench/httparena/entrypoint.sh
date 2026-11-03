#!/bin/sh
# HttpArena's listeners, one mojo-http server each, with a worker per CPU:
# 8080 plaintext (HTTP/1.1, h2c by prior knowledge, /ws), and when the
# certificates are mounted, 8081 (TLS, HTTP/1.1 only) and 8443 (TLS, h2).
W=${WORKERS:-$(nproc)}
CERT=${TLS_CERT:-/certs/server.crt}
KEY=${TLS_KEY:-/certs/server.key}
arena-server plain 8080 "$W" &
pids=$!
if [ -r "$CERT" ] && [ -r "$KEY" ]; then
    arena-server tls 8081 "$W" "$CERT" "$KEY" &
    pids="$pids $!"
    arena-server h2 8443 "$W" "$CERT" "$KEY" &
    pids="$pids $!"
fi
# shellcheck disable=SC2086
trap 'kill -TERM $pids 2>/dev/null; wait; exit 0' TERM INT
wait
