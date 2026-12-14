#!/bin/sh
# The wheel as a Python user gets it: installed into a fresh venv of a
# CPython from uv (not Pixi's), and run with an environment emptied of
# Pixi's paths, so the server's libraries can only come from the wheel. It
# serves tests/asgi/asgi_app.py (a raw ASGI application that also imports
# hashlib, so Python's OpenSSL loads beside the bundled AWS-LC) on CPython
# 3.12, 3.13 and 3.14 with a worker process, and on 3.14t with worker
# threads. Fails if a library the server loaded came from a Pixi
# environment or from the toolchain's own directory, or if any file in the
# wheel names this machine (the checkout's path, the home directory).
#
#   sh scripts/package-wheel-check.sh build/wheel/mojo_http_asgi-*.whl
set -eu
WHEEL=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
ROOT=$(cd "$(dirname "$0")/.." && pwd)
UV=$(command -v uv) || { echo "FAIL the wheel check needs uv"; exit 1; }
CHECK=$(mktemp -d "${TMPDIR:-/tmp}/mojo-http-wheel-check.XXXXXX")
cp "$ROOT/tests/asgi/asgi_app.py" "$CHECK/"
PORT=${WHEEL_PORT:-18698}
status=0
mkdir "$CHECK/unpacked"
python3 -c "import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])" "$WHEEL" "$CHECK/unpacked"
named=$(grep -r -a -l -F -e "$ROOT/" -e "${HOME:-/nonexistent}/" "$CHECK/unpacked" || true)
if [ -z "$named" ]; then
    echo "ok   no file in the wheel names this machine ($ROOT, $HOME)"
else
    echo "FAIL files in the wheel name this machine ($ROOT or $HOME):"
    printf '%s\n' "$named" | sed "s|^$CHECK/unpacked/|       |"
    status=1
fi
for python in 3.12 3.13 3.14 3.14t; do
    venv=$CHECK/venv-$python
    # uv's own CPython, downloaded if it has none: left to choose, uv takes a
    # python on the path first, and under `pixi run` that is Pixi's.
    UV_PYTHON_PREFERENCE=only-managed "$UV" venv -q --python "$python" "$venv"
    "$UV" pip install -q --python "$venv/bin/python" "$WHEEL"
    case $python in
        *t) mode="--worker-mode thread --workers 2" ;;
        *) mode="--workers 1" ;;
    esac
    # A bare environment: no CONDA_PREFIX, PATH without Pixi, no loader paths.
    # shellcheck disable=SC2086
    env -i HOME="$HOME" PATH=/usr/bin:/bin DYLD_PRINT_LIBRARIES=1 \
        "$venv/bin/mojo-http" asgi_app:app --app-dir "$CHECK" --port "$PORT" $mode \
        >"$CHECK/server-$python.log" 2>&1 &
    server=$!
    i=0
    until "$venv/bin/python" -c "import socket,sys; socket.create_connection(('127.0.0.1', int(sys.argv[1])), 1)" "$PORT" 2>/dev/null; do
        i=$((i + 1))
        [ $i -gt 80 ] && break
        sleep 0.25
    done
    answer=$("$venv/bin/python" -c "
import http.client, json, sys
c = http.client.HTTPConnection('127.0.0.1', int(sys.argv[1]), timeout=5)
c.request('GET', '/scope')
r = c.getresponse()
print(r.status, json.loads(r.read())['http_version'])" "$PORT" 2>/dev/null || echo none)
    # Where the server's libraries came from: the loader's log on macOS, the
    # process's mappings on Linux (the launcher becomes the server).
    if [ -r "/proc/$server/maps" ]; then
        libs=$(grep -o '/[^ ]*\.so[^ ]*' "/proc/$server/maps" | sort -u)
    else
        libs=$(grep -o '/[^ ]*\.dylib' "$CHECK/server-$python.log" | sort -u)
    fi
    # (A server that has already gone is the failure reported below, not this script's.)
    kill "$server" 2>/dev/null || true
    wait "$server" 2>/dev/null || true
    stray=$(printf '%s\n' "$libs" | grep -e '/\.pixi/' -e 'conda' -e '/build/toolchain/' -e 'mojo-http-toolchain' || true)
    bundled=$(printf '%s\n' "$libs" | grep -c -e 'mojo_http_asgi' || true)
    if [ "$answer" = "200 1.1" ] && [ -z "$stray" ] && [ "$bundled" -gt 0 ]; then
        echo "ok   wheel on CPython $python ($mode): GET /scope -> 200; $bundled libraries from the wheel, none from Pixi or the toolchain"
    else
        echo "FAIL wheel on CPython $python: GET /scope -> $answer; from Pixi or the toolchain: ${stray:-none}; from the wheel: $bundled (see $CHECK)"
        echo "     what the server said:"
        tail -n 30 "$CHECK/server-$python.log" | sed 's/^/       /'
        status=1
    fi
done
[ $status = 0 ] && rm -rf "$CHECK"
exit $status
