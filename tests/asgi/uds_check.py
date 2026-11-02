#!/usr/bin/env python3
"""The launcher with --uds PATH: requests over the Unix-domain socket, with
the scope uvicorn gives one (client None, server (PATH, None)), and the
socket file mode 0666, as uvicorn's.

    python3 tests/asgi/uds_check.py PATH
"""

import json
import os
import socket
import stat
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # run with -I, which leaves it out

from asgi_check import read_response  # noqa: E402
from results import Results, run  # noqa: E402


def get(path, target):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(5)
    s.connect(path)
    s.sendall(b"GET " + target + b" HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    got = read_response(s.makefile("rb"))
    s.close()
    return got


def checks(r):
    path = sys.argv[1]
    with r.guard("listen.uds_scope"):
        status, body = get(path, b"/scope")
        seen = json.loads(body) if status == 200 else {}
        r.check("listen.uds_scope", status == 200 and seen.get("client") is None and seen.get("server") == [path, None],
                f"{status} client {seen.get('client')!r} server {seen.get('server')!r}")
    with r.guard("listen.uds_mode"):
        mode = os.stat(path).st_mode
        r.check("listen.uds_mode", stat.S_ISSOCK(mode) and stat.S_IMODE(mode) == 0o666, oct(mode))


def main():
    return run(Results("uds_check"), checks)


if __name__ == "__main__":
    sys.exit(main())
