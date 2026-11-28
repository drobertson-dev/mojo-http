#!/bin/sh
# The PostgreSQL driver against real servers: postgres:18 in Docker, seeded
# from tests/pg/data, and a second with ssl=on (tests/tls/data's ECDSA
# certificate, for example.test), then tests/pg/pg_check.mojo against them.
#
#   pixi run pg-check            # ASAN=1 for an ASAN build
#
# PG_PORT picks the port it publishes on 127.0.0.1 (55432). The container
# is removed afterwards. Logs: build/pg-check.
#
# The two servers are also reached by their containers' own addresses,
# where the host can (Docker's bridge network on Linux): addresses that are
# not this machine's loopback, for what the driver does about a database on
# another machine. Where it can't, those cases are left out, and said so.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
command -v docker >/dev/null || { echo "pg-check needs Docker"; exit 1; }
PORT=${PG_PORT:-55432}
TLS_PORT=${PG_TLS_PORT:-55433}
NAME=mojo-http-pg-check
TLS_NAME=mojo-http-pg-tls
OUT=$ROOT/build/pg-check
mkdir -p "$OUT"
LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
FLAGS=""
RUN_ENV=""
if [ "${ASAN:-0}" = 1 ]; then
    FLAGS="-g1 --sanitize address"
    RUN_ENV="$RUN_ENV ASAN_OPTIONS=detect_leaks=0:abort_on_error=1:detect_stack_use_after_return=1"
    echo "== built with AddressSanitizer"
fi
docker rm -f -v "$NAME" "$TLS_NAME" >/dev/null 2>&1
docker run -d --rm --name "$NAME" -p "127.0.0.1:$PORT:5432" --tmpfs /var/lib/postgresql:rw,size=512m \
    -e POSTGRES_USER=bench -e POSTGRES_PASSWORD=bench -e POSTGRES_DB=benchmark \
    -v "$ROOT/tests/pg/data/seed.sql:/docker-entrypoint-initdb.d/seed.sql:ro" \
    -v "$ROOT/tests/pg/data/auth.sh:/docker-entrypoint-initdb.d/zz-auth.sh:ro" \
    postgres:18 -c max_connections=64 >/dev/null || { echo "starting postgres:18 failed"; exit 1; }
# The key copied in, the server's own and private: PostgreSQL refuses one
# others can read.
docker run -d --rm --name "$TLS_NAME" -p "127.0.0.1:$TLS_PORT:5432" --tmpfs /var/lib/postgresql:rw,size=256m \
    -e POSTGRES_USER=bench -e POSTGRES_PASSWORD=bench -e POSTGRES_DB=benchmark \
    -v "$ROOT/tests/tls/data:/certs:ro" --entrypoint sh postgres:18 -c \
    'cp /certs/test_ecdsa_cert.pem /certs/test_ecdsa_key.pem /tmp/ && chown postgres /tmp/test_ecdsa_*.pem &&
     chmod 600 /tmp/test_ecdsa_key.pem && exec docker-entrypoint.sh postgres -c ssl=on \
     -c ssl_cert_file=/tmp/test_ecdsa_cert.pem -c ssl_key_file=/tmp/test_ecdsa_key.pem' >/dev/null ||
    { echo "starting postgres:18 with TLS failed"; exit 1; }
trap 'docker rm -f -v "$NAME" "$TLS_NAME" >/dev/null 2>&1' EXIT
# shellcheck disable=SC2086
mojo build -I . $FLAGS $LINK tests/pg/pg_check.mojo -o "$OUT/pg_check" >"$OUT/build.log" 2>&1 || {
    echo "build failed (see $OUT/build.log)"
    exit 1
}
ready=0
for _ in $(seq 1 60); do
    # The image restarts its server after seeding; wait for the users too.
    if docker exec "$NAME" psql -U bench -d benchmark -tAc "SELECT 1 FROM pg_roles WHERE rolname = 'trustuser'" 2>/dev/null | grep -q 1 &&
        docker exec "$NAME" pg_isready -h 127.0.0.1 -U bench >/dev/null 2>&1 &&
        docker exec "$TLS_NAME" pg_isready -h 127.0.0.1 -U bench >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 1
done
[ $ready = 1 ] || { echo "postgres didn't come up"; docker logs "$NAME" | tail -20; docker logs "$TLS_NAME" | tail -20; exit 1; }
sleep 1
address() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1" 2>/dev/null; }
reachable() { python3 -c 'import socket, sys; socket.create_connection((sys.argv[1], 5432), 2)' "$1" 2>/dev/null; }
REMOTE=$(address "$NAME")
TLS_REMOTE=$(address "$TLS_NAME")
OTHER=
if [ -n "$REMOTE" ] && [ -n "$TLS_REMOTE" ] && reachable "$REMOTE" && reachable "$TLS_REMOTE"; then
    OTHER="PG_REMOTE=$REMOTE:5432 PG_TLS_REMOTE=$TLS_REMOTE:5432"
else
    echo "note: the containers' own addresses can't be reached from here: the cases of a database on another machine are left out"
fi
perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } alarm 300; exec @ARGV' \
    "$RUN_ENV PG_TLS_PORT=$TLS_PORT $OTHER" "$OUT/pg_check" localhost "$PORT" >"$OUT/pg_check.log" 2>&1
status=$?
cat "$OUT/pg_check.log"
exit $status
