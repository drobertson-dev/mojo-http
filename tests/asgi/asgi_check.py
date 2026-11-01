#!/usr/bin/env python3
"""ASGI HTTP semantics against tests/asgi/asgi_app.py, over HTTP/1.1 (in
cleartext or TLS): what the application is given, and what the server makes
of what it sends. The checks don't assume how a server frames or buffers:
bodies are compared once assembled, and a broken response must only fail
to complete (a 500 before its start, an abort after it).

    python3 tests/asgi/asgi_check.py http://127.0.0.1:8000 [--max-body N] [--loops N]
        [--capabilities LIST] [--json PATH]

- `--loops N`: the event loops the server runs (several on a free-threaded
  CPython). With two or more, the lifespan-per-loop cases need every loop to
  have started and served; one that didn't is reported not_run, not passed.
- `--capabilities`: the optional behaviour the server has, comma-separated
  (default: all): `asgi.lifespan_per_loop`, `http.raw_utf8_target`. A case
  needing one that's missing is unsupported.

Standard library only. Results follow tests/asgi/results.py. FastAPI's own
behaviour through the bridge is checked by tests/api/api_check.py --exact,
and HTTP/2 and the server options by h2_asgi_check.py and options_check.py
(scripts/asgi-check.sh runs them all).
"""

import http.client
import json
import os
import socket
import ssl
import sys
import threading
import time
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # run with -I, which leaves it out

from results import Results  # noqa: E402

OPTIONAL = {"asgi.lifespan_per_loop", "http.raw_utf8_target"}


def arg(name, default=None):
    return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else default


class Server:
    def __init__(self, base):
        u = urllib.parse.urlsplit(base)
        self.host, self.port, self.tls = u.hostname, u.port, u.scheme == "https"

    def context(self):
        context = ssl.create_default_context()
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE
        context.set_alpn_protocols(["http/1.1"])
        return context

    def conn(self):
        if self.tls:
            return http.client.HTTPSConnection(self.host, self.port, timeout=10, context=self.context())
        return http.client.HTTPConnection(self.host, self.port, timeout=10)

    def socket(self):
        s = socket.create_connection((self.host, self.port), timeout=10)
        return self.context().wrap_socket(s, server_hostname="example.test") if self.tls else s

    def request(self, method, path, headers=None, body=None):
        """(status, fields, set-cookies, body) of a complete response."""
        conn = self.conn()
        conn.request(method, path, body=body, headers=headers or {})
        r = conn.getresponse()
        data = r.read()
        out = (r.status, {k.lower(): v for k, v in r.getheaders()}, r.msg.get_all("set-cookie"), data)
        conn.close()
        return out

    def json(self, path, headers=None):
        return json.loads(self.request("GET", path, headers)[3])

    def outcome(self, method, path):
        """How a response ends: ("complete", status) or ("aborted", status
        or None). A truncated body (short of its Content-Length, or chunks
        with no last chunk) and a closed connection are aborted."""
        conn = self.conn()
        status = None
        try:
            conn.request(method, path)
            r = conn.getresponse()
            status = r.status
            r.read()
            return "complete", status
        except (http.client.IncompleteRead, http.client.RemoteDisconnected, ConnectionError, socket.timeout, ssl.SSLError):
            return "aborted", status
        finally:
            conn.close()

    def raw(self, target):
        """A GET with a raw request target, decoded by an HTTP parser."""
        s = self.socket()
        s.sendall(b"GET " + target + b" HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        r = http.client.HTTPResponse(s)
        r.begin()
        body = r.read()
        s.close()
        return r.status, body


def main():
    base = sys.argv[1]
    max_body = int(arg("--max-body", 1024 * 1024))
    loops = int(arg("--loops", 1))
    caps = set(arg("--capabilities", ",".join(sorted(OPTIONAL))).split(",")) - {""}
    srv = Server(base)
    scheme = "https" if srv.tls else "http"
    r = Results("asgi_check")

    status, headers, _, data = srv.request("POST", "/scope/a%20b?x=1&y=%2F", {"X-Mixed-Case": "V", "Content-Type": "text/plain"}, b"hello")
    seen = json.loads(data)
    r.check("http.scope.method", seen["method"] == "POST", seen["method"])
    r.check("http.scope.path_decoded", seen["path"] == "/scope/a b", seen["path"])
    r.check("http.scope.raw_path", seen["raw_path"] == "/scope/a%20b", seen["raw_path"])
    r.check("http.scope.query_string", seen["query_string"] == "x=1&y=%2F", seen["query_string"])
    r.check("http.scope.http_version", seen["http_version"] == "1.1", seen["http_version"])
    r.check("http.scope.scheme", seen["scheme"] == scheme, seen["scheme"])
    r.check("http.scope.root_path", seen["root_path"] == "", seen["root_path"])
    client = seen["client"]
    r.check("http.scope.client", client[0] == "127.0.0.1" and isinstance(client[1], int) and client[1] > 0, str(client))
    names = [n for n, _ in seen["headers"]]
    r.check("http.scope.header_names_lowercased", "x-mixed-case" in names and all(n == n.lower() for n in names), str(names))
    r.check("http.scope.header_values", ["x-mixed-case", "V"] in seen["headers"], str(seen["headers"]))
    r.check("http.body.assembled", seen["body_length"] == 5, str(seen["body_length"]))
    r.check("asgi.version", seen["asgi"] == "3.0", seen["asgi"])
    r.check("lifespan.state", seen["state"] == "yes", str(seen["state"]))
    r.check("lifespan.spec_version", seen["lifespan_spec"] == "2.0", str(seen["lifespan_spec"]))

    # A lifespan per loop: every request's state is its own loop's. With
    # several loops, that needs each to have started and served.
    probes = []
    def probe():
        probes.append(srv.json("/scope", {"Connection": "close"}))
    for _ in range(4):
        batch = [threading.Thread(target=probe) for _ in range(8)]
        for t in batch:
            t.start()
        for t in batch:
            t.join()
    served = {p["loop"] for p in probes}
    mismatched = sum(1 for p in probes if not p["state_loop_ok"])
    starts = srv.json("/lifespans")
    evidence = {"loops_expected": loops, "loops_served": len(served), "startups": starts["startups"], "probes": len(probes), "mismatched": mismatched}
    if loops >= 2 and "asgi.lifespan_per_loop" not in caps:
        r.unsupported("lifespan.per_loop", "the server doesn't run a lifespan per loop", evidence)
    elif loops >= 2 and len(served) < loops:
        r.not_run("lifespan.per_loop", f"only {len(served)} of {loops} loops served the {len(probes)} probes", evidence)
    else:
        r.check("lifespan.per_loop", mismatched == 0 and starts["startups"] == loops and starts["loops"] == loops,
                f"{mismatched} requests with another loop's state; {starts['startups']} startups on {starts['loops']} loops for {loops}", evidence)

    big = bytes(range(256)) * 4096  # 1 MiB
    status, _, _, data = srv.request("POST", "/echo", {"Content-Type": "application/octet-stream"}, big)
    r.check("http.body.echo_1mib", status == 200 and data == big, f"status {status}, {len(data)} bytes")
    status, _, _, _ = srv.request("POST", "/echo", {}, b"x" * (max_body + 1))
    r.check("http.body.over_limit_413", status == 413, f"status {status}")

    # Body messages: the assembled body, however the server frames it.
    status, headers, _, data = srv.request("GET", "/chunks")
    r.check("http.response.messages_assembled", status == 201 and data == b"one,two,three" and headers.get("x-parts") == "3", f"{status} {data!r}")
    status, headers, cookies, data = srv.request("GET", "/server-fields")
    r.check("http.response.declared_length", data == b"fields" and headers.get("content-length", "6") == "6", str(headers))
    r.check("http.response.framing_fields_refused", "chunked" not in headers.get("transfer-encoding", "") and headers.get("connection") != "close", str(headers))
    r.check("http.response.fields_kept", headers.get("x-kept") == "kept" and cookies == ["a=1", "b=2"], f"{headers} {cookies}")

    # Failures: a 500 before the response starts; after, it must not end
    # as a complete response.
    status, _, _, data = srv.request("GET", "/fail-before")
    r.check("http.failure.before_start", status == 500, f"{status} {data!r}")
    how, status = srv.outcome("GET", "/fail-after")
    r.check("http.failure.after_start", how == "aborted" or status == 500, f"{how} {status}")
    how, status = srv.outcome("GET", "/unfinished")
    r.check("http.failure.unfinished", how == "aborted" or status == 500, f"{how} {status}")

    # The application's Content-Length: HEAD carries it; a body that
    # contradicts it must not complete as a success.
    status, headers, _, data = srv.request("HEAD", "/sized")
    r.check("http.length.head", status == 200 and headers.get("content-length") == "123" and data == b"", f"{status} {headers} {data!r}")
    status, headers, _, data = srv.request("GET", "/sized")
    r.check("http.length.get", status == 200 and len(data) == 123 and headers.get("content-length", "123") == "123", f"{status} {headers}")
    how, status = srv.outcome("GET", "/wrong-length")
    r.check("http.length.contradiction", how == "aborted" or status == 500, f"{how} {status}")

    # receive() after the body, per request: a timeout or a cancelled
    # receive (Starlette's disconnect listener) touches no other request.
    outcomes = [srv.json(p)["outcome"] for p in ("/receive-timeout", "/receive-cancelled", "/receive-timeout")]
    r.check("receive.isolation_cancelled", outcomes == ["timed out", "listener cancelled", "timed out"], str(outcomes))
    results = []
    threads = [threading.Thread(target=lambda: results.append(srv.json("/receive-timeout")["outcome"])) for _ in range(4)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    r.check("receive.isolation_concurrent", results == ["timed out"] * 4, str(results))
    srv.request("GET", "/after-response/check")
    after = None
    for _ in range(50):
        after = srv.json("/seen/check")["seen"]
        if after:
            break
        time.sleep(0.02)
    r.check("receive.after_response", after == "http.disconnect", str(after))

    # A client that closes its connection while the application waits in
    # receive() has left: that receive() says http.disconnect.
    s = srv.socket()
    s.sendall(b"GET /hold/left HTTP/1.1\r\nHost: x\r\n\r\n")
    time.sleep(0.3)
    s.close()
    left = None
    for _ in range(100):
        left = srv.json("/seen/left")["seen"]
        if left:
            break
        time.sleep(0.02)
    r.check("receive.client_left", left == "http.disconnect", str(left))

    # Paths: percent-escapes decoded once; UTF-8 bytes as sent, where the
    # server takes them.
    def path_of(target):
        status, body = srv.raw(target)
        return json.loads(body)["path"] if status == 200 else status
    r.check("http.path.percent_utf8", path_of(b"/scope/caf%C3%A9") == "/scope/café", str(path_of(b"/scope/caf%C3%A9")))
    r.check("http.path.escape_once", path_of(b"/scope/a%2525") == "/scope/a%25", str(path_of(b"/scope/a%2525")))
    if "http.raw_utf8_target" in caps:
        got = path_of("/scope/café".encode())
        r.check("http.path.raw_utf8", got == "/scope/café", str(got))
    else:
        r.unsupported("http.path.raw_utf8", "the server refuses raw UTF-8 request targets (contract A15 is open on this)")

    status, _, _, data = srv.request("GET", "/no-body")
    r.check("http.status.204", status == 204 and data == b"", f"{status} {data!r}")
    status, _, _, _ = srv.request("GET", "/missing")
    r.check("http.status.404", status == 404, str(status))

    # Several requests on one connection, the bridge in between each time.
    conn = srv.conn()
    ok = True
    for i in range(20):
        conn.request("POST", "/echo", body=str(i).encode())
        resp = conn.getresponse()
        ok = ok and resp.status == 200 and resp.read() == str(i).encode()
    conn.close()
    r.check("http.keepalive_20", ok)
    return r.finish()


if __name__ == "__main__":
    sys.exit(main())
