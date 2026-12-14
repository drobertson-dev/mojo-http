"""Serve an ASGI application with mojo-http, from the Python environment the
application is installed in, the way uvicorn is run:

    pip install mojo-http-asgi                    # once, into that environment
    mojo-http main:app --port 8000 --workers 4

The server is mojo-http's `asgi_server` program (examples/asgi_server.mojo).
The wheel carries it, with the libraries it needs (`pixi run package-wheel`);
an editable install from a checkout (`pip install -e python/`) uses the one
`pixi run build-examples` builds. It loads CPython as a library, so this
finds the running interpreter's shared libpython and replaces itself with
the server, handing over what the bridge needs to become this interpreter
before it imports the application: its executable, prefixes and `sys.path`
(a venv's packages, editable installs included). docs/ASGI.md has the
details.

Standard library only.
"""

import argparse
import json
import os
import site
import sys
import sysconfig
from pathlib import Path

from . import __version__

SERVER_ENV = "MOJO_HTTP_ASGI_SERVER"
LAUNCH_ENV = "MOJO_HTTP_LAUNCH"


def parser():
    p = argparse.ArgumentParser(
        prog="mojo-http",
        description="Serve an ASGI application (FastAPI, Starlette, ...) with mojo-http.",
    )
    p.add_argument("app", metavar="MODULE:APP", help="the application, as uvicorn takes it: main:app")
    p.add_argument("--host", default="127.0.0.1",
                   help="the address to listen on, IPv4 or IPv6 (default: 127.0.0.1; :: for both families)")
    p.add_argument("--port", type=int, default=8000, help="the port (default: 8000)")
    p.add_argument("--uds", metavar="PATH", help="listen on this Unix-domain socket instead (as uvicorn's --uds)")
    p.add_argument(
        "--workers", type=int, default=1,
        help="processes, each with its own interpreter and a copy of the application (default: 1); "
        "with --worker-mode thread, event loops on threads of one free-threaded interpreter",
    )
    p.add_argument(
        "--worker-mode", choices=("process", "thread"), default="process",
        help="process (the default, as uvicorn's --workers), or thread, which needs a free-threaded "
        "CPython such as python3.14t and implies --require-free-threaded",
    )
    p.add_argument("--app-dir", default="", help="the directory to import the application from (default: the current one)")
    p.add_argument(
        "--require-free-threaded", action="store_true",
        help="refuse to serve unless the GIL is off once the application has been imported and has "
        "started (an extension module that doesn't declare it can run without the GIL turns it on)",
    )
    p.add_argument("--ssl-certfile", metavar="FILE", help="serve HTTPS (TLS 1.3) with this PEM certificate chain")
    p.add_argument("--ssl-keyfile", metavar="FILE", help="the certificate's unencrypted PEM private key")
    p.add_argument(
        "--http2", action=argparse.BooleanOptionalAction, default=True,
        help="HTTP/2: offered in TLS's ALPN, and taken in cleartext with prior knowledge (default: on)",
    )
    p.add_argument(
        "--root-path", default="",
        help="the path the application is mounted at behind a proxy that strips it, as uvicorn's",
    )
    p.add_argument(
        "--max-body", type=int, metavar="BYTES",
        help="the largest request body the application may receive (default: 1 MiB); past it, 413. "
        "uvicorn has no such limit: raise it for large uploads",
    )
    p.add_argument(
        "--ws-max-size", type=int, metavar="BYTES",
        help="the largest WebSocket message, received or sent (default: 16777216, as uvicorn's option of that name)",
    )
    p.add_argument(
        "--timeout-graceful-shutdown", type=int, metavar="SECONDS",
        help="how long a stop (SIGTERM, Ctrl-C) lets requests in progress finish before cancelling them "
        "(default: 10; uvicorn's option of that name waits without end by default)",
    )
    p.add_argument(
        "--config", metavar="FILE",
        help="a settings file for the server's other limits and timeouts, a line each "
        "(ws_message_timeout_ms = 600000); the options given here come on top of it",
    )
    p.add_argument(
        "--ws-per-message-deflate", action=argparse.BooleanOptionalAction, default=False,
        help="accept a WebSocket client's permessage-deflate offer, as uvicorn's option of that name "
        "(default: off; uvicorn's is on)",
    )
    p.add_argument(
        "--proxy-headers", action=argparse.BooleanOptionalAction, default=True,
        help="take the client and scheme from X-Forwarded-For and X-Forwarded-Proto, from the peers in "
        "--forwarded-allow-ips (default: on, as in uvicorn)",
    )
    p.add_argument(
        "--forwarded-allow-ips", metavar="LIST",
        help="trusted proxies: comma-separated IP addresses and networks, or '*' "
        "(default: $FORWARDED_ALLOW_IPS, else 127.0.0.1)",
    )
    p.add_argument(
        "--loop", choices=("auto", "asyncio", "uvloop"), default="auto",
        help="the event loop, as uvicorn's: auto (uvloop if it is installed), asyncio or uvloop (default: auto)",
    )
    p.add_argument(
        "--access-log", action=argparse.BooleanOptionalAction, default=False,
        help="a line per request on standard output (default: off)",
    )
    p.add_argument(
        "--server", metavar="PATH",
        help=f"mojo-http's asgi_server program (default: ${SERVER_ENV}, else build/asgi_server in the "
        "mojo-http checkout this launcher is installed from)",
    )
    p.add_argument("--version", action="version", version=f"%(prog)s {__version__}")
    return p


def python_library():
    """This interpreter's shared libpython, which the server loads."""
    var = sysconfig.get_config_var
    suffix = ".dylib" if sys.platform == "darwin" else ".so"
    names = ["libpython" + (var("LDVERSION") or sysconfig.get_python_version()) + suffix]
    for key in ("INSTSONAME", "LDLIBRARY"):
        # LDLIBRARY can name the static library (.a); only shared ones load.
        name = os.path.basename(var(key) or "")
        if name.endswith(suffix) or suffix + "." in name:
            names.append(name)
    dirs = [var("LIBDIR"), var("LIBPL"), os.path.join(sys.base_prefix, "lib")]
    if var("LIBDIR") and var("MULTIARCH"):
        dirs.insert(1, os.path.join(var("LIBDIR"), var("MULTIARCH")))
    for directory in dirs:
        for name in names:
            if directory and os.path.isfile(os.path.join(directory, name)):
                return os.path.realpath(os.path.join(directory, name))
    sys.exit(
        f"mojo-http: {sys.executable} has no shared libpython, which the server loads (CPython as a "
        "library). Python from uv, Homebrew, python.org, pyenv with --enable-shared, or a Linux "
        "distribution's libpython3.X package has one."
    )


def python_home():
    """Where this interpreter's standard library and extension modules are, as
    PYTHONHOME has it. The server starts libpython with no `python` program
    beside it to find them from, and left to itself CPython 3.12 and 3.13 then
    look beside whatever `python3` is first on PATH: another Python's, or
    nobody's. That went unnoticed while a build had its extension modules
    inside libpython; one that keeps them in lib-dynload (uv's, from December
    2026) stopped at `No module named '_socket'`."""
    if sys.base_exec_prefix == sys.base_prefix:
        return sys.base_prefix
    return sys.base_prefix + os.pathsep + sys.base_exec_prefix


def server_program(given):
    """The asgi_server program to run."""
    if given:
        candidates = [given]
    else:
        candidates = [os.environ.get(SERVER_ENV, "")]
        # The wheel's own, beside its libraries.
        candidates.append(Path(__file__).resolve().parent / "_server" / "asgi_server")
        # An editable install, from a mojo-http checkout: python/mojo_http_asgi/launcher.py.
        candidates.append(Path(__file__).resolve().parents[2] / "build" / "asgi_server")
    for candidate in candidates:
        if candidate and os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return os.path.realpath(candidate)
    if given:
        sys.exit(f"mojo-http: {given} isn't a program")
    sys.exit(
        "mojo-http: can't find mojo-http's asgi_server program. In the mojo-http checkout, "
        "`pixi run build-examples` builds it (build/asgi_server). Or pass --server PATH, "
        f"or set {SERVER_ENV}."
    )


X86_64_V3 = ("avx", "avx2", "bmi1", "bmi2", "f16c", "fma", "abm", "movbe", "xsave")
"""What x86-64-v3 has beyond x86-64-v2, as /proc/cpuinfo names it (abm: LZCNT)."""


def cpu_check(server):
    """The wheel's server is built for a baseline CPU (the file target-cpu
    beside it says which), not for the machine it runs on: say so here if
    this CPU is older, rather than let the server stop on an instruction
    the CPU does not have. A server built in a checkout has no such file."""
    try:
        target = (Path(server).parent / "target-cpu").read_text().strip()
        if target != "x86-64-v3" or not sys.platform.startswith("linux"):
            return
        flags = set()
        with open("/proc/cpuinfo") as info:
            for line in info:
                if line.startswith("flags"):
                    flags = set(line.split(":", 1)[1].split())
                    break
    except OSError:
        return
    missing = [flag for flag in X86_64_V3 if flag not in flags]
    if flags and missing:
        sys.exit(
            "mojo-http: this wheel's server is built for x86-64-v3 (AVX2: Intel from Haswell, 2013, "
            f"AMD from Excavator, 2015), and this CPU lacks {', '.join(missing)}. A server built on "
            "this machine from a mojo-http checkout runs here (--server PATH)."
        )


def site_dirs():
    dirs = list(site.getsitepackages())
    if site.ENABLE_USER_SITE:
        dirs.append(site.getusersitepackages())
    return dirs


def main(argv=None):
    args = parser().parse_args(argv)
    if args.workers < 1:
        sys.exit("mojo-http: --workers must be 1 or more")
    if bool(args.ssl_certfile) != bool(args.ssl_keyfile):
        sys.exit("mojo-http: HTTPS needs both --ssl-certfile and --ssl-keyfile")
    if args.root_path and (not args.root_path.startswith("/") or args.root_path.endswith("/")):
        sys.exit("mojo-http: --root-path must start with / and not end with one")
    threads = args.worker_mode == "thread"
    if threads and not sysconfig.get_config_var("Py_GIL_DISABLED"):
        sys.exit(
            f"mojo-http: --worker-mode thread needs a free-threaded CPython (such as python3.14t), "
            f"and {sys.executable} has a GIL: the event loops would take turns. Without it, "
            "--workers runs processes."
        )
    server = server_program(args.server)
    cpu_check(server)
    environ = dict(os.environ)
    changed = {}

    def put(name, value):
        changed[name] = os.environ.get(name)
        environ[name] = value

    put("MOJO_PYTHON_LIBRARY", python_library())
    # For the server's own start alone: like the rest, it is put back as it was
    # before the application runs, or the application's own `python`
    # subprocesses would lose their environment's packages to it.
    put("PYTHONHOME", python_home())
    gil = sys._xoptions.get("gil")
    if gil is not None and "PYTHON_GIL" not in os.environ:
        put("PYTHON_GIL", str(gil))  # python -X gil=0 -m mojo_http_asgi ...
    environ[LAUNCH_ENV] = json.dumps({
        "executable": sys.executable,
        "base_executable": getattr(sys, "_base_executable", sys.executable),
        "prefix": sys.prefix,
        "exec_prefix": sys.exec_prefix,
        "path": sys.path,
        "site": site_dirs(),
        "environ": changed,
    })
    host = "unix:" + os.path.abspath(args.uds) if args.uds else args.host
    command = [server, args.app, "--host", host, "--port", str(args.port)]
    if args.app_dir:
        command += ["--app-dir", args.app_dir]
    if threads:
        command += ["--workers", str(args.workers)]
    else:
        command += ["--workers", "1", "--processes", str(args.workers)]
    if threads or args.require_free_threaded:
        command.append("--require-free-threaded")
    if args.ssl_certfile:
        command += ["--ssl-certfile", args.ssl_certfile, "--ssl-keyfile", args.ssl_keyfile]
    if not args.http2:
        command.append("--no-http2")
    if args.root_path:
        command += ["--root-path", args.root_path]
    if args.max_body is not None:
        if args.max_body <= 0:
            sys.exit("mojo-http: --max-body takes a positive number of bytes")
        command += ["--max-body", str(args.max_body)]
    if args.ws_max_size is not None:
        if args.ws_max_size <= 0:
            sys.exit("mojo-http: --ws-max-size takes a positive number of bytes")
        command += ["--ws-max-size", str(args.ws_max_size)]
    if args.timeout_graceful_shutdown is not None:
        if args.timeout_graceful_shutdown < 0:
            sys.exit("mojo-http: --timeout-graceful-shutdown takes a number of seconds")
        command += ["--timeout-graceful-shutdown", str(args.timeout_graceful_shutdown)]
    if args.config:
        if not os.path.isfile(args.config):
            sys.exit(f"mojo-http: no settings file at {args.config}")
        command += ["--config", os.path.abspath(args.config)]
    if args.ws_per_message_deflate:
        command.append("--ws-per-message-deflate")
    if not args.proxy_headers:
        command.append("--no-proxy-headers")
    if args.forwarded_allow_ips is not None:
        command += ["--forwarded-allow-ips", args.forwarded_allow_ips]
    if args.access_log:
        command.append("--access-log")
    if args.loop != "auto":
        command += ["--loop", args.loop]
    sys.stdout.flush()
    sys.stderr.flush()
    os.execve(server, command, environ)
