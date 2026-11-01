#!/usr/bin/env python3
"""The launcher with --host :: serves both families: over IPv6 the scope's
client is ("::1", port), as uvicorn's; over IPv4 it is ("127.0.0.1",
port), the IPv4-mapped peer counting as IPv4.

    python3 tests/asgi/ipv6_check.py PORT
"""

import json
import os
import sys
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # run with -I, which leaves it out

from results import Results, run  # noqa: E402


def client(url):
    with urllib.request.urlopen(url + "/scope", timeout=5) as r:
        return json.loads(r.read())["client"]


def checks(r):
    port = sys.argv[1]
    for case, url, host in (("listen.ipv6_client", f"http://[::1]:{port}", "::1"),
                            ("listen.ipv4_on_ipv6", f"http://127.0.0.1:{port}", "127.0.0.1")):
        with r.guard(case):
            seen = client(url)
            r.check(case, seen[0] == host and isinstance(seen[1], int) and seen[1] > 0, str(seen))


def main():
    return run(Results("ipv6_check"), checks)


if __name__ == "__main__":
    sys.exit(main())
