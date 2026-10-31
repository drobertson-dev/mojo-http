# Serve a Python ASGI application (FastAPI, Starlette, ...) with mojo-http:
# HTTP/1.1 and HTTP/2 in Mojo workers, the application in CPython.
#
#   pixi run mojo build -I . examples/asgi_server.mojo -o build/asgi_server
#   ./build/asgi_server main:app 8000 4          # APP PORT WORKERS [APP_DIR] [PROCESSES]
#   ./build/asgi_server main:app 8000 1 . 4      # 4 processes of 1 worker each
#
# The application's packages must be importable by the CPython the program
# loads (the Pixi environment's, or the one MOJO_PYTHON_LIBRARY names):
# PYTHONPATH can point at them. docs/ASGI.md has the details.

from std.sys import argv

from mojo_http.asgi import serve_asgi


def arg_int(i: Int, default: Int) -> Int:
    var args = argv()
    if len(args) > i:
        try:
            return Int(String(args[i]))
        except:
            pass
    return default


def main() raises:
    var args = argv()
    if len(args) < 2:
        print("usage: asgi_server MODULE:APP [PORT] [WORKERS] [APP_DIR] [PROCESSES]")
        return
    var app_dir = String(args[4]) if len(args) > 4 else String()
    serve_asgi(
        String(args[1]), "0.0.0.0", arg_int(2, 8000), workers=arg_int(3, 1), app_dir=app_dir, processes=arg_int(5, 1)
    )
