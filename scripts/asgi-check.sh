#!/bin/sh
# The ASGI bridge (mojo_http/asgi): examples/asgi_server.mojo serving
#   - tests/asgi/asgi_app.py, a raw ASGI application, checked by
#     tests/asgi/asgi_check.py;
#   - tests/api/fastapi_app.py, FastAPI itself, whose answers must be
#     FastAPI's exactly (tests/api/api_check.py --exact);
#   - FastAPI with Starlette's own middleware: tests/asgi/middleware_app.py
#     (sessions, CORS, gzip, trusted hosts, a function middleware, routes
#     that stream; tests/asgi/middleware_check.py), and the CORS reference
#     of the API layer's comparison, whose answers must be Starlette's
#     exactly (--suite cors --exact);
#   - both again through the launcher (python/: `mojo-http APP`), run from a
#     venv as uvicorn would be, with tests/asgi/launch_check.py checking that
#     the application sees the venv's interpreter; and, on a free-threaded
#     CPython, the GIL check (tests/asgi/gil_ext.c turns the GIL on);
#   - the server options (tests/asgi/options_check.py): HTTPS with HTTP/2,
#     the root path, trusted proxy headers and the access log, through the
#     launcher; an untrusted proxy and cleartext HTTP/2 with worker threads;
#   - HTTP/2 against the scope (tests/asgi/h2_asgi_check.py, with hyperframe
#     and hpack in the venv): the shared Cookie cases (tests/compat), the
#     Host first, repeated Set-Cookie, and a stream reset only that
#     request's receive() hears; in cleartext and over TLS.
#
#   pixi run asgi-check
#   ASAN=1 pixi run asgi-check      # the server built with AddressSanitizer
#   ASGI_PYTHON=$(uv python find 3.14t) pixi run asgi-check
#                                   # free-threaded CPython: two event loops
#
# The bridge loads the Pixi environment's CPython, or ASGI_PYTHON's
# (MOJO_PYTHON_LIBRARY). A venv for it, build/asgi-venv-<version>, has
# FastAPI and the launcher (with uv if present, else venv and pip). The
# servers run two workers, so a free-threaded CPython gets two event loops.
# Logs: build/conformance/logs.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
CONF=$ROOT/build/conformance
LOGS=$CONF/logs
PORT=${ASGI_PORT:-18590}
FASTAPI=${FASTAPI:-fastapi==0.162.0}
MULTIPART=${MULTIPART:-python-multipart==0.0.33}  # for FastAPI's Form (the inputs suite)
SESSIONS=${SESSIONS:-itsdangerous==2.2.0}  # for Starlette's SessionMiddleware (middleware_app.py)
H2_CLIENT="hyperframe==6.1.0 hpack==4.1.0"  # for h2_asgi_check.py, as in h2-check.sh
PY=${ASGI_PYTHON:-$CONDA_PREFIX/bin/python3}
VENV=$ROOT/build/asgi-venv-$("$PY" -c 'import sysconfig; print(sysconfig.get_config_var("LDVERSION"))')
FT=$("$PY" -c 'import sysconfig; print(1 if sysconfig.get_config_var("Py_GIL_DISABLED") else 0)')

RUN_ENV=""
FLAGS=""
if [ "${ASAN:-0}" = 1 ]; then
    FLAGS="-g1 --sanitize address"
    RUN_ENV="$RUN_ENV ASAN_OPTIONS=detect_leaks=0:abort_on_error=1:detect_stack_use_after_return=1"
    echo "== server built with AddressSanitizer"
fi
mkdir -p "$LOGS"

# The shared libpython (LDLIBRARY may name the static one).
LIBPY=$("$PY" -c 'import os, sys, sysconfig; print(os.path.join(sysconfig.get_config_var("LIBDIR"), "libpython" + sysconfig.get_config_var("LDVERSION") + (".dylib" if sys.platform == "darwin" else ".so")))')
if [ ! -x "$VENV/bin/mojo-http" ]; then
    echo "== creating $(basename "$VENV"): $("$PY" --version), $FASTAPI and the launcher"
    rm -rf "$VENV"
    if command -v uv >/dev/null 2>&1; then
        uv venv -q --python "$PY" "$VENV" && uv pip install -q --python "$VENV/bin/python" "$FASTAPI" "$MULTIPART" $H2_CLIENT -e python
    else
        "$PY" -m venv "$VENV" && "$VENV/bin/python" -m pip install -q "$FASTAPI" "$MULTIPART" $H2_CLIENT -e python
    fi >"$LOGS/asgi-install.log" 2>&1 || {
        echo "creating the venv failed (it needs uv, https://docs.astral.sh/uv/, or venv and pip): $(tail -1 "$LOGS/asgi-install.log")"
        exit 1
    }
fi
if ! "$VENV/bin/python" -c "import hyperframe, hpack" 2>/dev/null; then
    # shellcheck disable=SC2086
    if command -v uv >/dev/null 2>&1; then
        uv pip install -q --python "$VENV/bin/python" $H2_CLIENT
    else
        "$VENV/bin/python" -m pip install -q $H2_CLIENT
    fi >>"$LOGS/asgi-install.log" 2>&1 || echo "installing $H2_CLIENT failed: the HTTP/2 checks won't run"
fi
if ! "$VENV/bin/python" -c "import itsdangerous" 2>/dev/null; then
    if command -v uv >/dev/null 2>&1; then
        uv pip install -q --python "$VENV/bin/python" "$SESSIONS"
    else
        "$VENV/bin/python" -m pip install -q "$SESSIONS"
    fi >>"$LOGS/asgi-install.log" 2>&1 || echo "installing $SESSIONS failed: Starlette's sessions won't work"
fi
if ! "$VENV/bin/python" -c "import python_multipart" 2>/dev/null; then
    if command -v uv >/dev/null 2>&1; then
        uv pip install -q --python "$VENV/bin/python" "$MULTIPART"
    else
        "$VENV/bin/python" -m pip install -q "$MULTIPART"
    fi >>"$LOGS/asgi-install.log" 2>&1 || echo "installing $MULTIPART failed: FastAPI's forms won't work"
fi
SITE=$("$VENV/bin/python" -c 'import sysconfig; print(sysconfig.get_path("purelib"))')
LINK="-Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib"
# shellcheck disable=SC2086
mojo build -I . $FLAGS $LINK examples/asgi_server.mojo -o "$CONF/asgi_server" >"$LOGS/asgi-build.log" 2>&1 || {
    echo "build failed (see $LOGS/asgi-build.log)"
    exit 1
}

wait_for() { # port, or uds:PATH
    i=0
    while [ $i -lt 120 ]; do
        case $1 in
            uds:*) [ -S "${1#uds:}" ] && return 0 ;;
            *) python3 -c "import socket,sys; socket.create_connection(('127.0.0.1', int(sys.argv[1])), 1)" "$1" 2>/dev/null && return 0 ;;
        esac
        sleep 0.25
        i=$((i + 1))
    done
    return 1
}

# perl -e "$WITH_ENV" 'NAME=VALUE ...' COMMAND...: COMMAND with those variables set.
WITH_ENV='for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } alarm($ENV{ALARM} || 0); exec @ARGV'

failed=0
start() { # log-name env command...: a server in the background ($pid)
    name=$1 envs=$2
    shift 2
    perl -e "$WITH_ENV" "$RUN_ENV $envs" "$@" >"$LOGS/asgi-$name-server.log" 2>&1 &
    pid=$!
}
run() { # label log-name inline app app_dir port checker... ($SERVER_OPTS: the server's own options)
    label=$1 name=$2 inline=$3 app=$4 dir=$5 port=$6
    shift 6
    # shellcheck disable=SC2086
    start "$name" "MOJO_PYTHON_LIBRARY=$LIBPY PYTHONPATH=$SITE ASGI_INLINE=$inline" "$CONF/asgi_server" "$app" "$port" 2 "$dir" ${SERVER_OPTS:-}
    check "$label" "$name" "$port" "$@"
}
launched() { # label log-name port env app app_dir launcher-option... -- checker...
    label=$1 name=$2 port=$3 envs=$4 app=$5 dir=$6
    shift 6
    opts=""
    while [ $# -gt 0 ] && [ "$1" != -- ]; do
        opts="$opts $1"
        shift
    done
    shift
    # shellcheck disable=SC2086
    start "$name" "$envs" "$VENV/bin/mojo-http" "$app" --app-dir "$dir" --port "$port" --server "$CONF/asgi_server" $opts
    check "$label" "$name" "$port" "$@"
}
launched_uds() { # label log-name path app app_dir launcher-option... -- checker...: then the file must be gone
    label=$1 name=$2 path=$3 app=$4 dir=$5
    shift 5
    opts=""
    while [ $# -gt 0 ] && [ "$1" != -- ]; do
        opts="$opts $1"
        shift
    done
    shift
    rm -f "$path"
    # shellcheck disable=SC2086
    start "$name" "" "$VENV/bin/mojo-http" "$app" --app-dir "$dir" --uds "$path" --server "$CONF/asgi_server" $opts
    check "$label" "$name" "uds:$path" "$@"
    if [ -e "$path" ]; then
        echo "FAIL $label: the socket file is still there after the stop"
        failed=$((failed + 1))
    fi
    if [ -e "$path.lock" ]; then
        echo "FAIL $label: its lock file is still there after the stop"
        failed=$((failed + 1))
    fi
}
refused() { # label log-name env expected-message app app_dir launcher-option...: must not serve
    label=$1 name=$2 envs=$3 expect=$4 app=$5 dir=$6
    shift 6
    log=$LOGS/asgi-$name-server.log
    if perl -e "$WITH_ENV" "$RUN_ENV $envs ALARM=60" "$VENV/bin/mojo-http" "$app" --app-dir "$dir" --port "$PORT" \
        --server "$CONF/asgi_server" "$@" >"$log" 2>&1; then
        echo "FAIL $label: it served (see $log)"
        failed=$((failed + 1))
    elif grep -q "$expect" "$log"; then
        printf 'ok   %-40s %s\n' "$label" "$(grep -m 1 "$expect" "$log" | cut -c1-100)"
    else
        echo "FAIL $label: no \"$expect\" in $log:"
        tail -3 "$log" | sed 's/^/       /'
        failed=$((failed + 1))
    fi
}
check() { # label log-name port checker...: run the checker against the server ($pid), then stop it
    label=$1 name=$2 port=$3
    shift 3
    wait_for "$port" || echo "the server didn't start (see $LOGS/asgi-$name-server.log)"
    log=$LOGS/asgi-$name.log
    if perl -e 'alarm 120; exec @ARGV' "$VENV/bin/python" -I "$@" >"$log" 2>&1; then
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
# Two workers: two event loops on a free-threaded CPython, else one.
LOOPS=$([ "$FT" = 1 ] && echo 2 || echo 1)
run "asgi_check.py (raw ASGI)" raw "" asgi_app:app tests/asgi "$PORT" tests/asgi/asgi_check.py "http://127.0.0.1:$PORT" --loops "$LOOPS"
run "api_check.py --exact (FastAPI)" fastapi "" fastapi_app:app tests/api $((PORT + 1)) tests/api/api_check.py "http://127.0.0.1:$((PORT + 1))" --exact
run "asgi_check.py (worker threads)" raw-threads 0 asgi_app:app tests/asgi $((PORT + 2)) tests/asgi/asgi_check.py "http://127.0.0.1:$((PORT + 2))" --loops "$LOOPS"
run "api_check.py --exact (worker threads)" fastapi-threads 0 fastapi_app:app tests/api $((PORT + 3)) tests/api/api_check.py "http://127.0.0.1:$((PORT + 3))" --exact
# The inputs suite has a 2.5 MiB upload: past the bridge's 1 MiB default.
SERVER_OPTS="--max-body 8388608"
run "api_check.py --suite inputs --exact (FastAPI)" fastapi-inputs "" fastapi_inputs_app:app tests/api $((PORT + 17)) tests/api/api_check.py "http://127.0.0.1:$((PORT + 17))" --suite inputs --exact
SERVER_OPTS=
# Starlette's own middleware around FastAPI: it is the application's, and
# the server carries what it says.
run "middleware_check.py (Starlette's middleware)" middleware "" middleware_app:app tests/asgi $((PORT + 18)) tests/asgi/middleware_check.py "http://127.0.0.1:$((PORT + 18))"
run "api_check.py --suite cors --exact (CORSMiddleware)" fastapi-cors "" fastapi_cors_app:app tests/api $((PORT + 19)) tests/api/api_check.py "http://127.0.0.1:$((PORT + 19))" --suite cors --exact

# The launcher: FastAPI, processes (its default; the raw checks, since
# api_check.py keeps state in the application and on Linux connections are
# spread between the processes), the application's interpreter, and an
# application that doesn't import (the supervisor must stop and say so), and
# one process killed once it serves (the supervisor must replace it).
launched "launcher (FastAPI)" launch-fastapi $((PORT + 4)) "" fastapi_app:app tests/api -- \
    tests/api/api_check.py "http://127.0.0.1:$((PORT + 4))" --exact
# With a settings file whose body limit is one byte past the 1 MiB default:
# a body streamed to it passes only if the file reached the processes. Its
# WebSocket limit is 1 KiB, which the checks' messages pass only if the
# option on the command line came on top of the file.
launched "launcher, 2 processes, --config (raw ASGI)" launch-processes $((PORT + 8)) "" asgi_app:app tests/asgi --workers 2 \
    --config tests/asgi/settings.toml --ws-max-size 16777216 -- \
    tests/asgi/asgi_check.py "http://127.0.0.1:$((PORT + 8))" --processes 2 --max-body 1048577
# A settings file with a mistake, and one that isn't there: no server.
printf 'max_body = 4096\nmax_bdy = 1\n' >"$LOGS/asgi-bad-settings.toml"
refused "launcher: a settings file with a mistake" launch-bad-settings "" "settings, line 2" asgi_app:app tests/asgi \
    --config "$LOGS/asgi-bad-settings.toml"
refused "launcher: no settings file there" launch-no-settings "" "no settings file at" asgi_app:app tests/asgi \
    --config "$LOGS/asgi-no-such-settings.toml"
launched "launcher: the venv's interpreter" launch-env $((PORT + 5)) "" asgi_app:app tests/asgi -- \
    tests/asgi/launch_check.py "http://127.0.0.1:$((PORT + 5))" "$VENV/bin/python"
refused "launcher: an app that doesn't import" launch-missing "" "a server process exited with status 1" nosuch:app tests/asgi --workers 2
launched "launcher: a crashed process is replaced" launch-restart $((PORT + 15)) "" asgi_app:app tests/asgi --workers 2 -- \
    tests/asgi/restart_check.py "http://127.0.0.1:$((PORT + 15))" "$LOGS/asgi-launch-restart-server.log"
launched "launcher: --host :: (IPv6 and IPv4)" launch-ipv6 $((PORT + 16)) "" asgi_app:app tests/asgi --host :: -- \
    tests/asgi/ipv6_check.py $((PORT + 16))
launched_uds "launcher: --uds" launch-uds "$CONF/asgi-uds.sock" asgi_app:app tests/asgi -- \
    tests/asgi/uds_check.py "$CONF/asgi-uds.sock"
launched_uds "launcher: --uds, 2 processes" launch-uds-processes "$CONF/asgi-uds2.sock" asgi_app:app tests/asgi --workers 2 -- \
    tests/asgi/uds_check.py "$CONF/asgi-uds2.sock"
# A failed lifespan startup stops the server (its workers too), inline or not.
if ! "$VENV/bin/python" -c "import uvloop" 2>/dev/null; then
    refused "--loop uvloop, without uvloop" loop-missing "" "uvloop isn't installed" asgi_app:app tests/asgi --loop uvloop
fi
refused "lifespan startup failed (inline)" startup-failed "" "lifespan startup failed: no database" startup_failed_app:app tests/asgi
refused "lifespan startup failed (threads)" startup-failed-threads "ASGI_INLINE=0" "lifespan startup failed: no database" \
    startup_failed_app:app tests/asgi

# Server options, each over one transport: HTTPS with ALPN h2, a root path,
# 127.0.0.1 trusted as a proxy (the default), the access log and asyncio;
# then a peer that isn't trusted, over HTTP/1.1 with worker threads (where
# the workers resolve the client) and over cleartext HTTP/2 inline; and the
# HTTP semantics again over TLS.
CERT="--ssl-certfile tests/tls/data/test_ecdsa_cert.pem --ssl-keyfile tests/tls/data/test_ecdsa_key.pem"
# shellcheck disable=SC2086
launched "options: TLS (h2), root path, proxies" options-tls $((PORT + 9)) "" asgi_app:app tests/asgi $CERT \
    --root-path /api --access-log --loop asyncio -- tests/asgi/options_check.py "https://127.0.0.1:$((PORT + 9))" \
    --transport tls-alpn --root-path /api --loop asyncio
for line in "^127\.0\.0\.1:[0-9]* GET /scope/x?q=1 HTTP/2 200 " "^203\.0\.113\.7 GET /scope HTTP/2 200 "; do
    if ! grep -q "$line" "$LOGS/asgi-options-tls-server.log"; then
        echo "FAIL options: no access log line like \"$line\" (see $LOGS/asgi-options-tls-server.log)"
        failed=$((failed + 1))
    fi
done
start options-untrusted "MOJO_PYTHON_LIBRARY=$LIBPY PYTHONPATH=$SITE ASGI_INLINE=0" "$CONF/asgi_server" asgi_app:app $((PORT + 10)) 2 tests/asgi \
    --forwarded-allow-ips 10.0.0.0/8
check "options: untrusted proxy, h1, threads" options-untrusted $((PORT + 10)) tests/asgi/options_check.py "http://127.0.0.1:$((PORT + 10))" \
    --transport h1 --untrusted
start options-untrusted-h2c "MOJO_PYTHON_LIBRARY=$LIBPY PYTHONPATH=$SITE" "$CONF/asgi_server" asgi_app:app $((PORT + 13)) 2 tests/asgi \
    --forwarded-allow-ips 10.0.0.0/8
check "options: untrusted proxy, h2c" options-untrusted-h2c $((PORT + 13)) tests/asgi/options_check.py "http://127.0.0.1:$((PORT + 13))" \
    --transport h2c --untrusted
# shellcheck disable=SC2086
start tls-h1 "MOJO_PYTHON_LIBRARY=$LIBPY PYTHONPATH=$SITE" "$CONF/asgi_server" asgi_app:app $((PORT + 14)) 2 tests/asgi $CERT
check "asgi_check.py (TLS, HTTP/1.1)" tls-h1 $((PORT + 14)) tests/asgi/asgi_check.py "https://127.0.0.1:$((PORT + 14))" --loops "$LOOPS"
start h2-scope "MOJO_PYTHON_LIBRARY=$LIBPY PYTHONPATH=$SITE" "$CONF/asgi_server" asgi_app:app $((PORT + 11)) 2 tests/asgi
check "h2_asgi_check.py (h2c)" h2-scope $((PORT + 11)) tests/asgi/h2_asgi_check.py "http://127.0.0.1:$((PORT + 11))"
# shellcheck disable=SC2086
start h2-scope-tls "MOJO_PYTHON_LIBRARY=$LIBPY PYTHONPATH=$SITE" "$CONF/asgi_server" asgi_app:app $((PORT + 12)) 2 tests/asgi $CERT
check "h2_asgi_check.py (TLS, ALPN)" h2-scope-tls $((PORT + 12)) tests/asgi/h2_asgi_check.py "https://127.0.0.1:$((PORT + 12))"
if [ "$FT" = 1 ]; then
    launched "launcher, 2 event loops (FastAPI)" launch-threads $((PORT + 6)) "" fastapi_app:app tests/api --workers 2 --worker-mode thread -- \
        tests/api/api_check.py "http://127.0.0.1:$((PORT + 6))" --exact
    refused "GIL on (PYTHON_GIL=1): threads refuse" gil-env "PYTHON_GIL=1" "PYTHON_GIL=1 turns it on" asgi_app:app tests/asgi --worker-mode thread
    refused "a lifespan per loop: the second's fails" startup-second "" "the second loop has no database" \
        startup_second_fails_app:app tests/asgi --worker-mode thread --workers 2
    if ! grep -q "shutdown on a loop that started" "$LOGS/asgi-startup-second-server.log"; then
        echo "FAIL a lifespan per loop: the first loop's shutdown didn't run (see $LOGS/asgi-startup-second-server.log)"
        failed=$((failed + 1))
    fi
    # A real extension module that turns the GIL on, if there's a C compiler.
    mkdir -p "$CONF/gil"
    INC=$("$PY" -c 'import sysconfig; print(sysconfig.get_paths()["include"])')
    EXT=$("$PY" -c 'import sysconfig; print(sysconfig.get_config_var("EXT_SUFFIX"))')
    if [ "$(uname -s)" = Darwin ]; then LINK="-bundle -undefined dynamic_lookup"; else LINK="-shared -fPIC"; fi
    # shellcheck disable=SC2086
    if command -v cc >/dev/null 2>&1 && cc $LINK -I"$INC" tests/asgi/gil_ext.c -o "$CONF/gil/gil_ext$EXT" >"$LOGS/asgi-gil-ext.log" 2>&1; then
        refused "gil_ext turns the GIL on: threads refuse" gil-ext "PYTHONPATH=$CONF/gil" "importing gil_ext turned it on" \
            gil_app:app tests/asgi --worker-mode thread --workers 2
        refused "... in the app's startup: threads refuse" gil-ext-late "PYTHONPATH=$CONF/gil" \
            "the GIL is on (after the application's startup): importing gil_ext" gil_late_app:app tests/asgi --worker-mode thread --workers 2
        refused "... in the app's startup: one loop refuses" gil-ext-late-1 "PYTHONPATH=$CONF/gil" \
            "the GIL is on (after the application's startup): importing gil_ext" gil_late_app:app tests/asgi --worker-mode thread --workers 1
        launched "gil_ext turns the GIL on: processes serve" gil-ext-notice $((PORT + 7)) "PYTHONPATH=$CONF/gil" gil_app:app tests/asgi -- \
            tests/asgi/asgi_check.py "http://127.0.0.1:$((PORT + 7))"
        if ! grep -q "mojo_http: the GIL is on (after importing gil_app:app): importing gil_ext turned it on" "$LOGS/asgi-gil-ext-notice-server.log"; then
            echo "FAIL gil_ext turns the GIL on: the server didn't say so (see $LOGS/asgi-gil-ext-notice-server.log)"
            failed=$((failed + 1))
        fi
    else
        echo "skip gil_ext checks: no C compiler for $(basename "$INC") (see $LOGS/asgi-gil-ext.log)"
    fi
else
    refused "--require-free-threaded, with a GIL" require-gil "" "has a GIL" asgi_app:app tests/asgi --require-free-threaded
    refused "--worker-mode thread, with a GIL" thread-gil "" "needs a free-threaded CPython" asgi_app:app tests/asgi --worker-mode thread
fi
if [ $failed -eq 0 ]; then
    echo "== all passed"
    exit 0
fi
echo "== $failed failed"
exit 1
