#!/usr/bin/env python3
"""The ASGI bridge over HTTP/2, against tests/asgi/asgi_app.py, with a small
client that sends exactly the fields it is given (no client-side cookie
joining or splitting):

- the shared Cookie cases (tests/compat/h2-cookie-cases.json): each sent
  twice on one connection, the scope's headers compared;
- the Host made from :authority, first;
- repeated Set-Cookie fields in a response, kept apart;
- a stream reset: only that request's receive() says http.disconnect, as
  seen from further streams on the same connection;
- a connection closed without a reset: its streams' receive() say
  http.disconnect.

    python3 tests/asgi/h2_asgi_check.py http://127.0.0.1:8000    # h2c, prior knowledge
    python3 tests/asgi/h2_asgi_check.py https://127.0.0.1:8443   # TLS, ALPN h2

Needs hyperframe and hpack; without them every case is not_run. Results
follow tests/asgi/results.py (--json PATH writes them).
"""

import json
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # run with -I, which leaves it out

from h2client import Client, available  # noqa: E402
from results import Results  # noqa: E402

CASES = os.path.join(HERE, "..", "compat", "h2-cookie-cases.json")
NAMES = ["h2.cookie." + c["name"] for c in json.load(open(CASES))] + [
    "h2.host_first", "h2.set_cookie_repeated", "h2.reset_isolation", "h2.connection_closed",
]


def main():
    base = sys.argv[1]
    r = Results("h2_asgi_check")
    if not available():
        for name in NAMES:
            r.not_run(name, "no HTTP/2 client: hyperframe and hpack aren't installed")
        return r.finish()
    cases = json.load(open(CASES))
    c = Client(base)

    # Each Cookie case twice on one connection: the scope's headers after
    # the Host made from :authority are the case's expected fields.
    for case in cases:
        got = []
        for _ in range(2):
            _, body = c.get("/scope", [tuple(f) for f in case["headers"]])
            got.append(json.loads(body)["headers"])
        want = [list(f) for f in case["expected"]]
        r.check("h2.cookie." + case["name"], all(g[1:] == want for g in got), f"expected {want}, got {got}",
                {"scope_headers": got})
    _, body = c.get("/scope")
    headers = json.loads(body)["headers"]
    r.check("h2.host_first", headers[:1] == [["host", "x"]], str(headers))

    fields, body = c.get("/server-fields")
    cookies = [v for n, v in fields if n == "set-cookie"]
    r.check("h2.set_cookie_repeated", cookies == ["a=1", "b=2"] and body == b"fields", f"{cookies} {body!r}")

    # A reset reaches that request only; observed over this connection.
    reset = c.send("/hold/reset")
    c.send("/hold/kept")
    time.sleep(0.3)
    c.reset(reset)
    seen = {}
    for _ in range(100):
        for name in ("reset", "kept"):
            seen[name] = json.loads(c.get("/seen/" + name)[1])["seen"]
        if seen["reset"]:
            break
        time.sleep(0.02)
    r.check("h2.reset_isolation", seen.get("reset") == "http.disconnect" and seen.get("kept") is None, str(seen), seen)

    # A client that closes its connection (no reset, no GOAWAY) has left:
    # its streams' receive() say http.disconnect.
    other = Client(base)
    other.send("/hold/conn")
    time.sleep(0.3)
    other.close()
    closed = None
    for _ in range(100):
        closed = json.loads(c.get("/seen/conn")[1])["seen"]
        if closed:
            break
        time.sleep(0.02)
    r.check("h2.connection_closed", closed == "http.disconnect", str(closed))
    c.close()
    return r.finish()


if __name__ == "__main__":
    sys.exit(main())
