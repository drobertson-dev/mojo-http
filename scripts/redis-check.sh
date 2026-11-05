#!/bin/sh
# The Redis client against real servers: redis:7 in Docker three times, one
# open, one with a password, one over TLS only (tests/tls/data's ECDSA
# certificate, for example.test), then tests/redis/redis_check.mojo
# against them.
#
#   pixi run redis-check            # ASAN=1 for an ASAN build
#
# REDIS_PORT and REDIS_AUTH_PORT pick the ports published on 127.0.0.1
# (56379, 56380). The containers are removed afterwards. Logs:
# build/redis-check.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
command -v docker >/dev/null || { echo "redis-check needs Docker"; exit 1; }
PORT=${REDIS_PORT:-56379}
AUTH_PORT=${REDIS_AUTH_PORT:-56380}
TLS_PORT=${REDIS_TLS_PORT:-56381}
OUT=$ROOT/build/redis-check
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
docker rm -f mojo-http-redis-check mojo-http-redis-auth mojo-http-redis-tls >/dev/null 2>&1
docker run -d --rm --name mojo-http-redis-check -p "127.0.0.1:$PORT:6379" redis:7-alpine >/dev/null &&
    docker run -d --rm --name mojo-http-redis-auth -p "127.0.0.1:$AUTH_PORT:6379" redis:7-alpine \
        redis-server --requirepass sesame >/dev/null &&
    docker run -d --rm --name mojo-http-redis-tls -p "127.0.0.1:$TLS_PORT:6379" \
        -v "$ROOT/tests/tls/data:/certs:ro" redis:7-alpine \
        redis-server --port 0 --tls-port 6379 --tls-cert-file /certs/test_ecdsa_cert.pem \
        --tls-key-file /certs/test_ecdsa_key.pem --tls-ca-cert-file /certs/test_ecdsa_cert.pem \
        --tls-auth-clients no >/dev/null || { echo "starting redis:7 failed"; exit 1; }
trap 'docker rm -f mojo-http-redis-check mojo-http-redis-auth mojo-http-redis-tls >/dev/null 2>&1' EXIT
# shellcheck disable=SC2086
mojo build -I . $FLAGS $LINK tests/redis/redis_check.mojo -o "$OUT/redis_check" >"$OUT/build.log" 2>&1 || {
    echo "build failed (see $OUT/build.log)"
    exit 1
}
for _ in $(seq 1 30); do
    docker exec mojo-http-redis-check redis-cli ping 2>/dev/null | grep -q PONG &&
        docker exec mojo-http-redis-auth redis-cli -a sesame ping 2>/dev/null | grep -q PONG && break
    sleep 1
done
perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } alarm 300; exec @ARGV' \
    "$RUN_ENV REDIS_TLS_PORT=$TLS_PORT" "$OUT/redis_check" "$PORT" "$AUTH_PORT" >"$OUT/redis_check.log" 2>&1
status=$?
cat "$OUT/redis_check.log"
exit $status
