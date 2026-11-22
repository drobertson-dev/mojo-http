#!/bin/sh
# FastAPI compatibility of mojo_http.api: tests/api/api_check.py against
# examples/api_server.mojo, compared with the answers recorded from the same
# API written in FastAPI (tests/api/fastapi_app.py,
# tests/api/fastapi_expected.json). Then tools/openapi_to_mojo.py generates
# a server from FastAPI's document, which must publish the same document
# (tests/api/codegen_check.py).
#
#   pixi run api-check               # against the recorded answers
#   REFERENCE=1 pixi run api-check   # against a live FastAPI as well (needs uv)
#   ASAN=1 pixi run api-check        # the server built with AddressSanitizer
#   MOJO=$(python3 toolchain/dist.py installed) MOJO_FLAGS="-I toolchain/patched" pixi run api-check
#                                    # the patched build (its compiler and seam)
#
# The checker uses the Python standard library only. Logs:
# build/conformance/logs.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
: "${CONDA_PREFIX:?run through pixi}"
CONF=$ROOT/build/conformance
LOGS=$CONF/logs
PORT=${API_PORT:-18580}
FASTAPI=${FASTAPI:-fastapi==0.162.0}
UVICORN=${UVICORN:-uvicorn==0.54.0}
MULTIPART=${MULTIPART:-python-multipart==0.0.33}  # for FastAPI's Form (the inputs suite)

RUN_ENV=""
MOJO=${MOJO:-mojo}
# (Before `-I .` on the build lines: the patched seam's include path has to
# come first.)
FLAGS=${MOJO_FLAGS:-}
if [ "${ASAN:-0}" = 1 ]; then
    if [ "$(uname -s)" = Linux ]; then
        FLAGS="$FLAGS -g1 --sanitize address"
    else
        RT=${ASAN_RT:-${COMPILER_LAB:-$ROOT/../http-mojo}/build/compiler-lab/sanitizer/.pixi/envs/default/lib/libclang_rt.asan_osx_dynamic.dylib}
        FLAGS="$FLAGS -g1 --sanitize address -Xlinker $RT"
        RUN_ENV="DYLD_LIBRARY_PATH=$(dirname "$RT")"
    fi
    RUN_ENV="$RUN_ENV ASAN_OPTIONS=detect_leaks=0:abort_on_error=1:detect_stack_use_after_return=1"
    echo "== server built with AddressSanitizer"
fi
mkdir -p "$LOGS"
# shellcheck disable=SC2086
"$MOJO" build $FLAGS -I . examples/api_server.mojo -o "$CONF/api_server" >"$LOGS/api-build.log" 2>&1 || {
    echo "build failed (see $LOGS/api-build.log)"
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
perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
    "$RUN_ENV" "$CONF/api_server" "$PORT" 1 >"$LOGS/api-server.log" 2>&1 &
SERVER=$!
REF=""
args=""
if [ "${REFERENCE:-0}" = 1 ]; then
    uv run --no-project --with "$FASTAPI" --with "$UVICORN" uvicorn --app-dir tests/api fastapi_app:app \
        --port $((PORT + 1)) --log-level warning >"$LOGS/api-fastapi.log" 2>&1 &
    REF=$!
    args="--reference http://127.0.0.1:$((PORT + 1))"
    wait_for $((PORT + 1)) || echo "FastAPI didn't start (see $LOGS/api-fastapi.log)"
fi
wait_for "$PORT" || echo "the server didn't start (see $LOGS/api-server.log)"
log=$LOGS/api-check.log
# shellcheck disable=SC2086
if perl -e 'alarm 120; exec @ARGV' python3 -I tests/api/api_check.py "http://127.0.0.1:$PORT" $args >"$log" 2>&1; then
    printf 'ok   %-40s %s\n' "api_check.py" "$(tail -1 "$log")"
else
    echo "FAIL api_check.py:"
    grep -A 12 '^FAIL' "$log" | sed 's/^/       /'
    tail -1 "$log" | sed 's/^/       /'
    failed=$((failed + 1))
fi
# The OAuth2 redirect page's script, run in Node with a fake window
# (tests/api/redirect_check.mjs), when Node is installed.
if command -v node >/dev/null 2>&1; then
    if perl -e 'alarm 60; exec @ARGV' node tests/api/redirect_check.mjs "http://127.0.0.1:$PORT" >"$LOGS/redirect-check.log" 2>&1; then
        printf 'ok   %-40s %s\n' "redirect_check.mjs" "$(tail -1 "$LOGS/redirect-check.log")"
    else
        echo "FAIL redirect_check.mjs:"
        grep -v '^ok' "$LOGS/redirect-check.log" | sed 's/^/       /'
        failed=$((failed + 1))
    fi
else
    echo "skip redirect_check.mjs                      (no node)"
fi
kill "$SERVER" 2>/dev/null
[ -n "$REF" ] && kill "$REF" 2>/dev/null
wait "$SERVER" 2>/dev/null

# examples/portable_api.mojo: the same API through the portable names
# (http_app.api), the source mojo-native-http builds too.
# shellcheck disable=SC2086
if "$MOJO" build $FLAGS -I . examples/portable_api.mojo -o "$CONF/portable_api" >"$LOGS/portable-api-build.log" 2>&1; then
    perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
        "$RUN_ENV" "$CONF/portable_api" $((PORT + 3)) 1 >"$LOGS/portable-api-server.log" 2>&1 &
    PPID_=$!
    wait_for $((PORT + 3)) || echo "the portable server didn't start (see $LOGS/portable-api-server.log)"
    if perl -e 'alarm 120; exec @ARGV' python3 -I tests/api/api_check.py "http://127.0.0.1:$((PORT + 3))" >"$LOGS/portable-api-check.log" 2>&1; then
        printf 'ok   %-40s %s\n' "api_check.py (portable_api.mojo)" "$(tail -1 "$LOGS/portable-api-check.log")"
    else
        echo "FAIL api_check.py (portable_api.mojo):"
        grep -A 12 '^FAIL' "$LOGS/portable-api-check.log" | sed 's/^/       /'
        failed=$((failed + 1))
    fi
    kill "$PPID_" 2>/dev/null
    wait "$PPID_" 2>/dev/null
else
    echo "FAIL building examples/portable_api.mojo (see $LOGS/portable-api-build.log)"
    failed=$((failed + 1))
fi

# The inputs suite: tests/api/inputs_server.mojo against FastAPI's answers
# for tests/api/fastapi_inputs_app.py (defaults and constraints, cookies,
# forms); live with REFERENCE=1.
# shellcheck disable=SC2086
if "$MOJO" build $FLAGS -I . tests/api/inputs_server.mojo -o "$CONF/inputs_server" >"$LOGS/inputs-build.log" 2>&1; then
    perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
        "$RUN_ENV" "$CONF/inputs_server" $((PORT + 4)) 1 >"$LOGS/inputs-server.log" 2>&1 &
    IPID=$!
    IREF=""
    iargs=""
    if [ "${REFERENCE:-0}" = 1 ]; then
        uv run --no-project --with "$FASTAPI" --with "$UVICORN" --with "$MULTIPART" uvicorn --app-dir tests/api \
            fastapi_inputs_app:app --port $((PORT + 5)) --log-level warning >"$LOGS/inputs-fastapi.log" 2>&1 &
        IREF=$!
        iargs="--reference http://127.0.0.1:$((PORT + 5))"
        wait_for $((PORT + 5)) || echo "FastAPI didn't start (see $LOGS/inputs-fastapi.log)"
    fi
    wait_for $((PORT + 4)) || echo "the inputs server didn't start (see $LOGS/inputs-server.log)"
    # shellcheck disable=SC2086
    if perl -e 'alarm 120; exec @ARGV' python3 -I tests/api/api_check.py "http://127.0.0.1:$((PORT + 4))" --suite inputs $iargs >"$LOGS/inputs-check.log" 2>&1; then
        printf 'ok   %-40s %s\n' "api_check.py --suite inputs" "$(tail -1 "$LOGS/inputs-check.log")"
    else
        echo "FAIL api_check.py --suite inputs:"
        grep -A 12 '^FAIL' "$LOGS/inputs-check.log" | sed 's/^/       /'
        failed=$((failed + 1))
    fi
    kill "$IPID" 2>/dev/null
    [ -n "$IREF" ] && kill "$IREF" 2>/dev/null
    wait "$IPID" 2>/dev/null
else
    echo "FAIL building tests/api/inputs_server.mojo (see $LOGS/inputs-build.log)"
    failed=$((failed + 1))
fi

# The models suite (in the loop below): tests/api/models_server.mojo against
# FastAPI's answers for tests/api/fastapi_models_app.py (a list's length,
# times and timedeltas, a response model narrower than the value returned).
#
# The dependencies, auth, cleanup and overrides suites: tests/api/deps_server.mojo,
# tests/api/auth_server.mojo and tests/api/cleanup_server.mojo against
# FastAPI's answers for tests/api/fastapi_deps_app.py (dependencies with
# inputs, nested, cached, raising), tests/api/fastapi_auth_app.py (security
# schemes, the token form, scopes, the document's security) and
# tests/api/fastapi_cleanup_app.py (dependencies with yield, and what their
# cleanups saw); and tests/api/overrides_server.mojo against
# tests/api/fastapi_overrides_app.py (dependency overrides); live with
# REFERENCE=1.
n=6
for suite in deps auth cleanup overrides bodies routers models; do
    # shellcheck disable=SC2086
    if "$MOJO" build $FLAGS -I . tests/api/${suite}_server.mojo -o "$CONF/${suite}_server" >"$LOGS/$suite-build.log" 2>&1; then
        perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
            "$RUN_ENV" "$CONF/${suite}_server" $((PORT + n)) 1 >"$LOGS/$suite-server.log" 2>&1 &
        SPID=$!
        SREF=""
        sargs=""
        if [ "${REFERENCE:-0}" = 1 ]; then
            uv run --no-project --with "$FASTAPI" --with "$UVICORN" --with "$MULTIPART" uvicorn --app-dir tests/api \
                fastapi_${suite}_app:app --port $((PORT + n + 1)) --log-level warning >"$LOGS/$suite-fastapi.log" 2>&1 &
            SREF=$!
            sargs="--reference http://127.0.0.1:$((PORT + n + 1))"
            wait_for $((PORT + n + 1)) || echo "FastAPI didn't start (see $LOGS/$suite-fastapi.log)"
        fi
        wait_for $((PORT + n)) || echo "the $suite server didn't start (see $LOGS/$suite-server.log)"
        # shellcheck disable=SC2086
        if perl -e 'alarm 120; exec @ARGV' python3 -I tests/api/api_check.py "http://127.0.0.1:$((PORT + n))" --suite $suite $sargs >"$LOGS/$suite-check.log" 2>&1; then
            printf 'ok   %-40s %s\n' "api_check.py --suite $suite" "$(tail -1 "$LOGS/$suite-check.log")"
        else
            echo "FAIL api_check.py --suite $suite:"
            grep -A 12 '^FAIL' "$LOGS/$suite-check.log" | sed 's/^/       /'
            failed=$((failed + 1))
        fi
        kill "$SPID" 2>/dev/null
        [ -n "$SREF" ] && kill "$SREF" 2>/dev/null
        wait "$SPID" 2>/dev/null
    else
        echo "FAIL building tests/api/${suite}_server.mojo (see $LOGS/$suite-build.log)"
        failed=$((failed + 1))
    fi
    n=$((n + 2))
done

# tools/openapi_to_mojo.py: servers generated from FastAPI's documents, of
# the items app, of the inputs app and of the models app.
for suite in items inputs models; do
    GEN=$CONF/generated_$suite
    DOC=tests/api/fastapi_expected.json
    [ "$suite" = inputs ] && DOC=tests/api/fastapi_inputs_expected.json
    [ "$suite" = models ] && DOC=tests/api/fastapi_models_expected.json
    if python3 -I tools/openapi_to_mojo.py "$DOC" -o "$GEN.mojo" >"$LOGS/codegen-$suite.log" 2>&1 &&
        "$MOJO" build $FLAGS -I . "$GEN.mojo" -o "$GEN" >>"$LOGS/codegen-$suite.log" 2>&1; then
        perl -e 'for (split / /, shift) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if $k } exec @ARGV' \
            "$RUN_ENV" "$GEN" $((PORT + 2)) 1 >"$LOGS/codegen-$suite-server.log" 2>&1 &
        GPID=$!
        wait_for $((PORT + 2)) || echo "the generated server didn't start (see $LOGS/codegen-$suite-server.log)"
        if perl -e 'alarm 60; exec @ARGV' python3 -I tests/api/codegen_check.py "http://127.0.0.1:$((PORT + 2))" --suite $suite >"$LOGS/codegen-$suite-check.log" 2>&1; then
            printf 'ok   %-40s %s\n' "codegen_check.py ($suite)" "$(tail -1 "$LOGS/codegen-$suite-check.log")"
        else
            echo "FAIL codegen_check.py ($suite):"
            sed 's/^/       /' "$LOGS/codegen-$suite-check.log"
            failed=$((failed + 1))
        fi
        kill "$GPID" 2>/dev/null
        wait "$GPID" 2>/dev/null
    else
        echo "FAIL generating or building the $suite server (see $LOGS/codegen-$suite.log)"
        failed=$((failed + 1))
    fi
done
for log in api-server inputs-server deps-server auth-server cleanup-server overrides-server bodies-server routers-server models-server; do
    if grep -q "AddressSanitizer\|Assertion\|ABORT" "$LOGS/$log.log" 2>/dev/null; then
        echo "FAIL $log.log:"
        grep -m 5 "ERROR\|SUMMARY\|Assertion" "$LOGS/$log.log" | sed 's/^/       /'
        failed=$((failed + 1))
    fi
done
if [ $failed -eq 0 ]; then
    echo "== all passed"
    exit 0
fi
echo "== $failed failed"
exit 1
