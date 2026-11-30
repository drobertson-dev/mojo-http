# Serve a Python ASGI application (FastAPI, Starlette, ...) with mojo-http:
# HTTP/1.1 and HTTP/2 in Mojo workers, the application in CPython. The
# launcher (python/: `mojo-http main:app`) runs this program with the
# CPython of the environment it's run from; docs/ASGI.md has the details.
#
#   pixi run build-examples    # (TLS links AWS-LC's libcrypto; see pixi.toml)
#   ./build/asgi_server main:app 8000 4          # APP PORT WORKERS [APP_DIR] [PROCESSES]
#   ./build/asgi_server main:app 8000 1 . 4      # 4 processes of 1 worker each
#   ./build/asgi_server main:app --host 127.0.0.1 --port 8000 --processes 4
#   ASGI_INLINE=1 ./build/asgi_server main:app   # HTTP on Python's thread (the
#                                                # default with several processes)
#
# Options, after the application or among the positional arguments:
# --host (default 0.0.0.0), --port, --workers, --app-dir, --processes,
# --loops, --inline 0|1 (as ASGI_INLINE), --require-free-threaded,
# --ssl-certfile and --ssl-keyfile (HTTPS), --no-http2, --root-path,
# --no-proxy-headers, --forwarded-allow-ips LIST, --access-log,
# --loop auto|asyncio|uvloop, --max-body BYTES (1 MiB by default),
# --ws-per-message-deflate (ServerConfig.ws_deflate), --ws-max-size BYTES
# (16 MiB by default, as uvicorn's), --timeout-graceful-shutdown SECONDS
# (10 by default: how long a stop lets requests in progress finish),
# --config FILE (a settings file for every other limit and timeout of
# ServerConfig: docs/DEPLOYING.md; the options here come on top of it,
# wherever it stands among them).
#
# Without the launcher, the application's packages must be importable by
# the CPython the program loads (the Pixi environment's, or the one
# MOJO_PYTHON_LIBRARY names): PYTHONPATH can point at them.

from std.os import getenv
from std.sys import argv, exit, stderr

from mojo_http.asgi import serve_asgi
from mojo_http.http import ServerConfig
from mojo_http.http.settings import load_settings

comptime USAGE = "usage: asgi_server MODULE:APP [PORT] [WORKERS] [APP_DIR] [PROCESSES] [--host HOST] [--port PORT] [--workers N] [--app-dir DIR] [--processes N] [--loops N] [--inline 0|1] [--require-free-threaded] [--ssl-certfile FILE --ssl-keyfile FILE] [--no-http2] [--root-path PATH] [--no-proxy-headers] [--forwarded-allow-ips LIST] [--access-log] [--loop auto|asyncio|uvloop] [--max-body BYTES] [--ws-per-message-deflate] [--ws-max-size BYTES] [--timeout-graceful-shutdown SECONDS] [--config FILE]"


def serve() raises:
    var args = argv()
    var positional = List[String]()
    var host = String("0.0.0.0")
    var port = 8000
    var workers = 1
    var app_dir = String()
    var processes = 1
    var loops = 0
    var env_inline = getenv("ASGI_INLINE")
    var inline = 1 if env_inline == "1" else (0 if env_inline == "0" else -1)
    var require = False
    var config = ServerConfig.default()
    config.ws_max_message = 16 * 1024 * 1024  # uvicorn's --ws-max-size
    # A settings file first, wherever it stands: the options say otherwise.
    for k in range(1, len(args) - 1):
        if String(args[k]) == "--config":
            config = load_settings(String(args[k + 1]), config)
    var certfile = String()
    var keyfile = String()
    var root_path = String()
    var proxy_headers = True
    var allowed = String()
    var access_log = False
    var loop = String("auto")
    var i = 1
    while i < len(args):
        var arg = String(args[i])
        i += 1
        if not arg.startswith("--"):
            positional.append(arg)
            continue
        if arg == "--require-free-threaded":
            require = True
            continue
        if arg == "--no-http2":
            config.h2 = False
            continue
        if arg == "--no-proxy-headers":
            proxy_headers = False
            continue
        if arg == "--access-log":
            access_log = True
            continue
        if arg == "--ws-per-message-deflate":
            config.ws_deflate = True
            continue
        if i >= len(args):
            raise Error(arg + " needs a value")
        var value = String(args[i])
        i += 1
        if arg == "--host":
            host = value
        elif arg == "--port":
            port = Int(value)
        elif arg == "--workers":
            workers = Int(value)
        elif arg == "--app-dir":
            app_dir = value
        elif arg == "--processes":
            processes = Int(value)
        elif arg == "--loops":
            loops = Int(value)
        elif arg == "--inline":
            inline = Int(value)
        elif arg == "--ssl-certfile":
            certfile = value
        elif arg == "--ssl-keyfile":
            keyfile = value
        elif arg == "--root-path":
            root_path = value
        elif arg == "--forwarded-allow-ips":
            allowed = value
        elif arg == "--loop":
            loop = value
        elif arg == "--max-body":
            config.max_body = Int(value)
            if config.max_body <= 0:
                raise Error("--max-body takes a positive number of bytes")
        elif arg == "--ws-max-size":
            config.ws_max_message = Int(value)
            if config.ws_max_message <= 0:
                raise Error("--ws-max-size takes a positive number of bytes")
        elif arg == "--timeout-graceful-shutdown":
            if Int(value) < 0:
                raise Error("--timeout-graceful-shutdown takes a number of seconds")
            config.shutdown_grace_ms = min(Int(value), Int.MAX // 1000) * 1000  # (more seconds than there are: no limit)
        elif arg == "--config":
            pass  # read before the options
        else:
            raise Error("unknown option " + arg + "\n" + USAGE)
    if len(positional) == 0:
        raise Error(USAGE)
    if len(positional) > 1:
        port = Int(positional[1])
    if len(positional) > 2:
        workers = Int(positional[2])
    if len(positional) > 3:
        app_dir = positional[3]
    if len(positional) > 4:
        processes = Int(positional[4])
    serve_asgi(
        positional[0],
        host,
        port,
        workers=workers,
        app_dir=app_dir,
        config=config,
        loops=loops,
        processes=processes,
        inline=inline,
        require_free_threaded=require,
        certfile=certfile,
        keyfile=keyfile,
        root_path=root_path,
        proxy_headers=proxy_headers,
        forwarded_allow_ips=allowed,
        access_log=access_log,
        loop=loop,
    )


def main():
    try:
        serve()
    except e:
        print("mojo_http:", e, file=stderr)
        exit(1)
