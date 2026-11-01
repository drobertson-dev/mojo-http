#!/bin/sh
# The ASGI bridge (mojo_http/asgi): examples/asgi_server.mojo serving
#   - tests/asgi/asgi_app.py, a raw ASGI application, checked by
#     tests/asgi/asgi_check.py;
#   - tests/api/fastapi_app.py, FastAPI itself, whose answers must be
#     FastAPI's exactly (tests/api/api_check.py --exact).
#
#   pixi run asgi-check
#   ASAN=1 pixi run asgi-check      # the server built with AddressSanitizer
#   ASGI_PYTHON=$(uv python find 3.14t) pixi run asgi-check
#                                   # free-threaded CPython: two event loops
#
# The bridge loads the Pixi environment's CPython, or ASGI_PYTHON's
# (MOJO_PYTHON_LIBRARY), and FastAPI is installed for it into
# build/asgi-site-<version> (with uv if present, else pip). The servers run
# two workers, so a free-threaded CPython gets two event loops. Logs:
# build/conformance/logs.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
CONF=$ROOT/build/conformance
LOGS=$CONF/logs
PORT=${ASGI_PORT:-18590}
FASTAPI=${FASTAPI:-fastapi==0.162.0}
PY=${ASGI_PYTHON:-$CONDA_PREFIX/bin/python3}
SITE=$ROOT/build/asgi-site-$("$PY" -c 'import sysconfig; print(sysconfig.get_config_var("LDVERSION"))')

RUN_ENV=""
FLAGS=""
if [ "${ASAN:-0}" = 1 ]; then
    if [ "$(uname -s)" = Linux ]; then
        FLAGS="-g1 --sanitize address"
    else
        RT=${ASAN_RT:-${COMPILER_LAB:-$ROOT/../http-mojo}/build/compiler-lab/sanitizer/.pixi/envs/default/lib/libclang_rt.asan_osx_dynamic.dylib}
        FLAGS="-g1 --sanitize address -Xlinker $RT"
        RUN_ENV="DYLD_LIBRARY_PATH=$(dirname "$RT")"
    fi
    RUN_ENV="$RUN_ENV ASAN_OPTIONS=detect_leaks=0:abort_on_error=1:detect_stack_use_after_return=1"
    echo "== server built with AddressSanitizer"
fi
mkdir -p "$LOGS"

# The shared libpython (LDLIBRARY may name the static one).
LIBPY=$("$PY" -c 'import os, sys, sysconfig; print(os.path.join(sysconfig.get_config_var("LIBDIR"), "libpython" + sysconfig.get_config_var("LDVERSION") + (".dylib" if sys.platform == "darwin" else ".so")))')
if [ ! -d "$SITE/fastapi" ]; then
    echo "== installing $FASTAPI for $("$PY" --version) into $(basename "$SITE")"
    if command -v uv >/dev/null 2>&1; then
        uv pip install -q --target "$SITE" --python "$PY" "$FASTAPI" >"$LOGS/asgi-install.log" 2>&1
    elif "$PY" -m pip --version >/dev/null 2>&1; then
        "$PY" -m pip install -q --target "$SITE" "$FASTAPI" >"$LOGS/asgi-install.log" 2>&1
    else
        echo "installing FastAPI needs uv (https://docs.astral.sh/uv/) or pip for $PY" >"$LOGS/asgi-install.log"
        false
    fi || {
        echo "installing FastAPI failed: $(tail -1 "$LOGS/asgi-install.log")"
        exit 1
    }
fi
# shellcheck disable=SC2086
mojo build -I . $FLAGS examples/asgi_server.mojo -o "$CONF/asgi_server" >"$LOGS/asgi-build.log" 2>&1 || {
    echo "build failed (see $LOGS/asgi-build.log)"
    exit 1
}

wait_for() { # port
    i=0
    while [ $i -lt 120 ]; do
        python3 -c "import socket,sys; socket.create_connection(('127.0.0.1', int(sys.argv[1])), 1)" "$1" 2>/dev/null && return 0
        sleep 0.25
        i=$((i + 1))
    done
    return 1
}

failed=0
run() { # label log-name inline app app_dir port checker...
    label=$1 name=$2 inline=$3 app=$4 dir=$5 port=$6
    shift 6
    perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
        "$RUN_ENV MOJO_PYTHON_LIBRARY=$LIBPY PYTHONPATH=$SITE ASGI_INLINE=$inline" "$CONF/asgi_server" "$app" "$port" 2 "$dir" \
        >"$LOGS/asgi-$name-server.log" 2>&1 &
    pid=$!
    wait_for "$port" || echo "the server didn't start (see $LOGS/asgi-$name-server.log)"
    log=$LOGS/asgi-$name.log
    if perl -e 'alarm 120; exec @ARGV' python3 -I "$@" >"$log" 2>&1; then
        printf 'ok   %-40s %s\n' "$label" "$(tail -1 "$log")"
    else
        echo "FAIL $label:"
        grep -A 12 '^FAIL' "$log" | sed 's/^/       /'
        tail -1 "$log" | sed 's/^/       /'
        failed=$((failed + 1))
    fi
    kill -TERM "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    if ! grep -q '^mojo_http: stopped' "$LOGS/asgi-$name-server.log"; then
        echo "FAIL $label: the server didn't stop cleanly (see $LOGS/asgi-$name-server.log)"
        failed=$((failed + 1))
    fi
    if grep -q "AddressSanitizer\|Assertion\|ABORT" "$LOGS/asgi-$name-server.log"; then
        echo "FAIL $label: server log:"
        grep -m 5 "ERROR\|SUMMARY\|Assertion\|ABORT" "$LOGS/asgi-$name-server.log" | sed 's/^/       /'
        failed=$((failed + 1))
    fi
}
# The default (inline: HTTP on Python's thread, or with a free-threaded
# CPython, two workers each with an event loop), then worker threads.
run "asgi_check.py (raw ASGI)" raw "" asgi_app:app tests/asgi "$PORT" tests/asgi/asgi_check.py "http://127.0.0.1:$PORT"
run "api_check.py --exact (FastAPI)" fastapi "" fastapi_app:app tests/api $((PORT + 1)) tests/api/api_check.py "http://127.0.0.1:$((PORT + 1))" --exact
run "asgi_check.py (worker threads)" raw-threads 0 asgi_app:app tests/asgi $((PORT + 2)) tests/asgi/asgi_check.py "http://127.0.0.1:$((PORT + 2))"
run "api_check.py --exact (worker threads)" fastapi-threads 0 fastapi_app:app tests/api $((PORT + 3)) tests/api/api_check.py "http://127.0.0.1:$((PORT + 3))" --exact
if [ $failed -eq 0 ]; then
    echo "== all passed"
    exit 0
fi
echo "== $failed failed"
exit 1
