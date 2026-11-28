#!/usr/bin/env python3
"""tests/asgi/middleware_app.py through the ASGI bridge: Starlette's own
middleware around a FastAPI application behaves as it does under uvicorn
(what each case expects is what uvicorn 0.54.0 gave for the same requests
with FastAPI 0.162.0, Starlette 1.10.0, 2026-11-27).

    python3 tests/asgi/middleware_check.py http://127.0.0.1:8000

Results follow tests/asgi/results.py (--json PATH writes them).
"""

import http.client
import json
import os
import sys
import urllib.parse
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # run with -I, which leaves it out

from results import Results  # noqa: E402

PIECES = "piece 0;piece 1;piece 2;piece 3;piece 4;"
ORIGIN = "https://app.example.org"


class Client:
    """One request a connection, and the session cookie kept as a browser
    keeps it."""

    def __init__(self, base):
        u = urllib.parse.urlsplit(base)
        self.host, self.port = u.hostname, u.port
        self.cookie = ""

    def ask(self, method, path, headers=None, keep=True):
        c = http.client.HTTPConnection(self.host, self.port, timeout=10)
        h = dict(headers or {})
        if self.cookie and "Cookie" not in h:
            h["Cookie"] = self.cookie
        c.request(method, path, headers=h)
        r = c.getresponse()
        body = r.read()
        fields = {}
        for k, v in r.getheaders():
            fields.setdefault(k.lower(), v)
        c.close()
        if fields.get("content-encoding") == "gzip":
            body = zlib.decompress(body, 31)
        set_cookie = fields.get("set-cookie", "")
        if keep and set_cookie.startswith("session="):
            value = set_cookie.split(";")[0]
            self.cookie = "" if value == "session=null" else value
        return r.status, fields, body.decode("utf-8", "replace")


def main():
    r = Results("middleware_check")
    c = Client(sys.argv[1])

    # Sessions: Starlette signs and reads its own cookie; the server carries it.
    status, f, body = c.ask("GET", "/me")
    r.check("session.none_yet", status == 200 and json.loads(body) == {"user": None, "visits": 1}, body)
    r.check("session.cookie_set", f.get("set-cookie", "").startswith("session="), f.get("set-cookie"))
    attrs = [p.strip().lower() for p in f.get("set-cookie", "").split(";")[1:]]
    r.check("session.cookie_attributes", attrs == ["path=/", "max-age=3600", "httponly", "samesite=lax"], attrs)
    status, f, body = c.ask("GET", "/login?name=grace")
    r.check("session.login", status == 200 and json.loads(body) == {"logged_in": "grace"}, body)
    status, f, body = c.ask("GET", "/me")
    r.check("session.comes_back", json.loads(body) == {"user": "grace", "visits": 1}, body)
    status, f, body = c.ask("GET", "/me")
    r.check("session.counts", json.loads(body) == {"user": "grace", "visits": 2}, body)
    forged = "session=eyJ1c2VyIjogImV2aWwifQ==.aaaaaa.bbbbbbbbbbbbbbbbbbbbbbbbbbb"
    status, f, body = c.ask("GET", "/me", {"Cookie": forged}, keep=False)
    r.check("session.forged_cookie_is_no_session", json.loads(body) == {"user": None, "visits": 1}, body)
    status, f, body = c.ask("GET", "/logout")
    r.check("session.logout_clears_the_cookie", "session=null" in f.get("set-cookie", ""), f.get("set-cookie"))
    status, f, body = c.ask("GET", "/me")
    r.check("session.after_logout", json.loads(body) == {"user": None, "visits": 1}, body)

    # The function middleware: on every response, answering itself, raising.
    status, f, body = c.ask("GET", "/big")
    r.check("function.stamps", f.get("x-stamp") == "through the middleware", f.get("x-stamp"))
    status, f, body = c.ask("GET", "/blocked")
    r.check("function.answers", status == 403 and json.loads(body) == {"detail": "blocked by a middleware"}, (status, body))
    status, f, body = c.ask("GET", "/raises")
    r.check("function.raises_is_a_500", status == 500 and body == "Internal Server Error", (status, body))

    # CORS by pattern, credentials on.
    status, f, body = c.ask("GET", "/big", {"Origin": ORIGIN})
    r.check("cors.pattern_matches", f.get("access-control-allow-origin") == ORIGIN
            and f.get("access-control-allow-credentials") == "true", f)
    status, f, body = c.ask("GET", "/big", {"Origin": ORIGIN + ".evil.test"})
    r.check("cors.pattern_whole_origin_only", status == 200 and "access-control-allow-origin" not in f, f)
    status, f, body = c.ask("OPTIONS", "/me", {"Origin": ORIGIN, "Access-Control-Request-Method": "GET"})
    r.check("cors.preflight", status == 200 and body == "OK" and f.get("access-control-allow-origin") == ORIGIN, (status, f))

    # gzip, of a buffered body and of a streamed one.
    status, f, body = c.ask("GET", "/big", {"Accept-Encoding": "gzip"})
    r.check("gzip.buffered", f.get("content-encoding") == "gzip" and json.loads(body) == {"items": list(range(400))},
            f.get("content-encoding"))
    status, f, body = c.ask("GET", "/stream-async", {"Accept-Encoding": "gzip"})
    r.check("gzip.streamed", f.get("content-encoding") == "gzip" and body == PIECES, (f.get("content-encoding"), body))

    # Streaming under the function middleware, from a synchronous route and an async one.
    status, f, body = c.ask("GET", "/stream")
    r.check("stream.sync_route", status == 200 and body == PIECES and f.get("x-stamp") == "through the middleware",
            (status, body))
    status, f, body = c.ask("GET", "/stream-async")
    r.check("stream.async_route", status == 200 and body == PIECES, (status, body))

    # Trusted hosts, and what no route has.
    status, f, body = c.ask("GET", "/me", {"Host": "evil.test"}, keep=False)
    r.check("hosts.refused", status == 400 and body == "Invalid host header", (status, body))
    status, f, body = c.ask("GET", "/nowhere")
    r.check("not_found", status == 404 and json.loads(body) == {"detail": "Not Found"}, (status, body))
    return r.finish()


if __name__ == "__main__":
    sys.exit(main())
