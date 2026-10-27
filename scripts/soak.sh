#!/bin/sh
# Soak lane: sustained mixed traffic against tests/soak/soak_server.mojo,
# with memory and descriptor sampling and a graceful shutdown under load
# (tests/soak/soak.py has the details and the pass conditions).
#
#   pixi run soak                 # both profiles, 30 s each
#   pixi run soak 60 http1        # one profile, 60 s
#   ASAN=1 pixi run soak          # server built with AddressSanitizer
#
# Profiles: http1 (cleartext HTTP/1.1) and h2tls (TLS: HTTP/2 and HTTP/1.1
# through ALPN). The Python client libraries are the h2-check lane's
# (hyperframe, hpack; pinned, in build/conformance/h2venv). Summaries go to
# build/soak/<profile>.json.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
SECONDS_EACH=${1:-30}
PROFILES=${2:-"http1 h2tls"}
OUT=$ROOT/build/soak
mkdir -p "$OUT"
PY=$ROOT/build/conformance/h2venv/bin/python3
if [ ! -x "$PY" ]; then
    python3 -m venv "$ROOT/build/conformance/h2venv" &&
        "$ROOT/build/conformance/h2venv/bin/pip" install -q hyperframe==6.1.0 hpack==4.1.0 ||
        { echo "virtualenv setup failed"; exit 1; }
fi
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
    RUN_ENV="$RUN_ENV ASAN_OPTIONS=detect_leaks=0:abort_on_error=1"
    echo "== server built with AddressSanitizer"
fi
# shellcheck disable=SC2086
mojo build -I . $FLAGS $LINK tests/soak/soak_server.mojo -o "$OUT/soak_server" >"$OUT/build.log" 2>&1 || {
    echo "build failed (see $OUT/build.log)"
    exit 1
}
status=0
for profile in $PROFILES; do
    # shellcheck disable=SC2086
    env $RUN_ENV "$PY" tests/soak/soak.py "$OUT/soak_server" "$profile" "$SECONDS_EACH" || status=1
done
[ $status = 0 ] && echo "== soak passed" || echo "== soak failed"
exit $status
