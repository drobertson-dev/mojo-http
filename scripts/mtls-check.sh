#!/bin/sh
# Client certificates (mutual TLS) and certificate reload against
# independent implementations: OpenSSL's s_client and s_server, Python's
# ssl and curl (the system's) over HTTP/1.1 and HTTP/2, aioquic (pinned, in
# quic-check's virtualenv) over HTTP/3. tests/tls/mtls_check.py drives
# tests/tls/mtls_server.mojo (none, optional and required, reloads) and
# tests/client/client_driver.mojo (the outbound client with a certificate).
#
#   pixi run mtls-check
#   ASAN=1 pixi run mtls-check     # server and client built with AddressSanitizer
#
# Logs: build/mtls.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
OUT=$ROOT/build/mtls
CONF=$ROOT/build/conformance
mkdir -p "$OUT"
PY=$CONF/quicvenv/bin/python3
if [ ! -x "$PY" ]; then
    python3 -m venv "$CONF/quicvenv" && "$CONF/quicvenv/bin/pip" install -q "aioquic==1.7.2" ||
        { echo "virtualenv setup failed"; exit 1; }
fi
command -v curl >/dev/null 2>&1 || { echo "curl not found"; exit 1; }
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
    echo "== server and client built with AddressSanitizer"
fi
# The check passes RUN_ENV (VAR=value ...) to the Mojo programs only.
MTLS_RUN_ENV=$RUN_ENV
export MTLS_RUN_ENV
for prog in tests/tls/mtls_server tests/client/client_driver; do
    name=$(basename "$prog")
    # shellcheck disable=SC2086
    mojo build -I . $FLAGS $LINK "$prog.mojo" -o "$OUT/$name" >"$OUT/$name-build.log" 2>&1 || {
        echo "build failed (see $OUT/$name-build.log)"
        exit 1
    }
done
# Python is the venv's (with aioquic); -I keeps the checkout off its path.
"$PY" -I tests/tls/mtls_check.py "$OUT/mtls_server" "$OUT/client_driver" "$OUT"
