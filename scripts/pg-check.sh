#!/bin/sh
# The PostgreSQL driver against a real server: postgres:18 in Docker,
# seeded from tests/pg/data, then tests/pg/pg_check.mojo against it.
#
#   pixi run pg-check            # ASAN=1 for an ASAN build
#
# PG_PORT picks the port it publishes on 127.0.0.1 (55432). The container
# is removed afterwards. Logs: build/pg-check.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
command -v docker >/dev/null || { echo "pg-check needs Docker"; exit 1; }
PORT=${PG_PORT:-55432}
NAME=mojo-http-pg-check
OUT=$ROOT/build/pg-check
mkdir -p "$OUT"
LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
FLAGS=""
RUN_ENV=""
if [ "${ASAN:-0}" = 1 ]; then
    if [ "$(uname -s)" = Linux ]; then
        FLAGS="-g1 --sanitize address"
    else
        RT=${ASAN_RT:-${COMPILER_LAB:-$ROOT/../http-mojo}/build/compiler-lab/sanitizer/.pixi/envs/default/lib/libclang_rt.asan_osx_dynamic.dylib}
        FLAGS="-g1 --sanitize address -Xlinker $RT"
        RUN_ENV="DYLD_LIBRARY_PATH=$(dirname "$RT")"
    fi
    RUN_ENV="$RUN_ENV ASAN_OPTIONS=detect_leaks=0:abort_on_error=1:detect_stack_use_after_return=1"
    echo "== built with AddressSanitizer"
fi
docker rm -f -v "$NAME" >/dev/null 2>&1
docker run -d --rm --name "$NAME" -p "127.0.0.1:$PORT:5432" --tmpfs /var/lib/postgresql:rw,size=512m \
    -e POSTGRES_USER=bench -e POSTGRES_PASSWORD=bench -e POSTGRES_DB=benchmark \
    -v "$ROOT/tests/pg/data/seed.sql:/docker-entrypoint-initdb.d/seed.sql:ro" \
    -v "$ROOT/tests/pg/data/auth.sh:/docker-entrypoint-initdb.d/zz-auth.sh:ro" \
    postgres:18 -c max_connections=64 >/dev/null || { echo "starting postgres:18 failed"; exit 1; }
trap 'docker rm -f -v "$NAME" >/dev/null 2>&1' EXIT
# shellcheck disable=SC2086
mojo build -I . $FLAGS $LINK tests/pg/pg_check.mojo -o "$OUT/pg_check" >"$OUT/build.log" 2>&1 || {
    echo "build failed (see $OUT/build.log)"
    exit 1
}
ready=0
for _ in $(seq 1 60); do
    # The image restarts its server after seeding; wait for the users too.
    if docker exec "$NAME" psql -U bench -d benchmark -tAc "SELECT 1 FROM pg_roles WHERE rolname = 'trustuser'" 2>/dev/null | grep -q 1 &&
        docker exec "$NAME" pg_isready -h 127.0.0.1 -U bench >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 1
done
[ $ready = 1 ] || { echo "postgres didn't come up"; docker logs "$NAME" | tail -20; exit 1; }
sleep 1
perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } alarm 300; exec @ARGV' \
    "$RUN_ENV" "$OUT/pg_check" localhost "$PORT" >"$OUT/pg_check.log" 2>&1
status=$?
cat "$OUT/pg_check.log"
exit $status
