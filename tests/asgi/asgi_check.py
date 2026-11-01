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
import struct
import sys
import threading
import time
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # run with -I, which leaves it out

from results import Results, run  # noqa: E402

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
        """How a response ends: ("complete", status), ("aborted", status or
        None), or ("timed out", status or None). Aborted is what the server
        did: a body short of its Content-Length or chunks with no last chunk
        when it closed, a closed or reset connection. A read that times out
        proves nothing, so it isn't an abort."""
        conn = self.conn()
        conn.connect()  # a refused connection isn't the server aborting
        status = None
        try:
            conn.request(method, path)
            r = conn.getresponse()
            status = r.status
            r.read()
            return "complete", status
        except socket.timeout:
            return "timed out", status
        except (http.client.IncompleteRead, http.client.RemoteDisconnected, ConnectionError, ssl.SSLError):
            return "aborted", status
        finally:
            conn.close()

    def seen(self, name, timeout=2.0):
        """What the fixture recorded under NAME, once it has (or None)."""
        deadline = time.time() + timeout
        while True:
            value = self.json("/seen/" + name)["seen"]
            if value is not None or time.time() >= deadline:
                return value
            time.sleep(0.02)

    def responses(self, s, reader, count, timeout=3.0):
        """Up to `count` HTTP/1.1 responses read from socket `s` through
        `reader` (one per socket, as it buffers), in order, as (status,
        body); stops at the first that doesn't complete."""
        s.settimeout(timeout)
        out = []
        for _ in range(count):
            try:
                got = read_response(reader)
            except (OSError, ValueError):
                break
            if got is None:
                break
            out.append(got)
        return out

    def raw(self, target):
        """A GET with a raw request target, decoded by an HTTP parser."""
        s = self.socket()
        s.sendall(b"GET " + target + b" HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        r = http.client.HTTPResponse(s)
        r.begin()
        body = r.read()
        s.close()
        return r.status, body


def checks(r):
    base = sys.argv[1]
    max_body = int(arg("--max-body", 1024 * 1024))
    loops = int(arg("--loops", 1))
    caps = set(arg("--capabilities", ",".join(sorted(OPTIONAL))).split(",")) - {""}
    srv = Server(base)
    scheme = "https" if srv.tls else "http"

    scope_cases = ["http.scope.method", "http.scope.path_decoded", "http.scope.raw_path", "http.scope.query_string",
                   "http.scope.http_version", "http.scope.scheme", "http.scope.root_path", "http.scope.client",
                   "http.scope.header_names_lowercased", "http.scope.header_values", "http.body.assembled",
                   "asgi.version", "lifespan.state", "lifespan.spec_version"]
    with r.guard(*scope_cases):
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
    with r.guard("lifespan.per_loop"):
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

    with r.guard("http.body.echo_1mib"):
        big = bytes(range(256)) * 4096  # 1 MiB
        status, _, _, data = srv.request("POST", "/echo", {"Content-Type": "application/octet-stream"}, big)
        r.check("http.body.echo_1mib", status == 200 and data == big, f"status {status}, {len(data)} bytes")
    with r.guard("http.body.over_limit_413"):
        status, _, _, _ = srv.request("POST", "/echo", {}, b"x" * (max_body + 1))
        r.check("http.body.over_limit_413", status == 413, f"status {status}")

    # Body messages: the assembled body, however the server frames it.
    with r.guard("http.response.messages_assembled"):
        status, headers, _, data = srv.request("GET", "/chunks")
        r.check("http.response.messages_assembled", status == 201 and data == b"one,two,three" and headers.get("x-parts") == "3", f"{status} {data!r}")
    with r.guard("http.response.declared_length", "http.response.framing_fields_refused", "http.response.fields_kept"):
        status, headers, cookies, data = srv.request("GET", "/server-fields")
        r.check("http.response.declared_length", data == b"fields" and headers.get("content-length", "6") == "6", str(headers))
        r.check("http.response.framing_fields_refused", "chunked" not in headers.get("transfer-encoding", "") and headers.get("connection") != "close", str(headers))
        r.check("http.response.fields_kept", headers.get("x-kept") == "kept" and cookies == ["a=1", "b=2"], f"{headers} {cookies}")

    # Failures: a 500 before the response starts; after, it must not end
    # as a complete response (and a read that times out isn't an end).
    with r.guard("http.failure.before_start"):
        status, _, _, data = srv.request("GET", "/fail-before")
        r.check("http.failure.before_start", status == 500, f"{status} {data!r}")
    for case, path in (("http.failure.after_start", "/fail-after"), ("http.failure.unfinished", "/unfinished"),
                       ("http.length.contradiction", "/wrong-length")):
        with r.guard(case):
            how, status = srv.outcome("GET", path)
            r.check(case, how == "aborted" or (how == "complete" and status == 500), f"{how} {status}")

    # The application's Content-Length: HEAD carries it.
    with r.guard("http.length.head"):
        status, headers, _, data = srv.request("HEAD", "/sized")
        r.check("http.length.head", status == 200 and headers.get("content-length") == "123" and data == b"", f"{status} {headers} {data!r}")
    with r.guard("http.length.get"):
        status, headers, _, data = srv.request("GET", "/sized")
        r.check("http.length.get", status == 200 and len(data) == 123 and headers.get("content-length", "123") == "123", f"{status} {headers}")

    # receive() after the body, per request: a timeout or a cancelled
    # receive (Starlette's disconnect listener) touches no other request.
    with r.guard("receive.isolation_cancelled"):
        outcomes = [srv.json(p)["outcome"] for p in ("/receive-timeout", "/receive-cancelled", "/receive-timeout")]
        r.check("receive.isolation_cancelled", outcomes == ["timed out", "listener cancelled", "timed out"], str(outcomes))
    with r.guard("receive.isolation_concurrent"):
        results = []
        threads = [threading.Thread(target=lambda: results.append(srv.json("/receive-timeout")["outcome"])) for _ in range(4)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        r.check("receive.isolation_concurrent", results == ["timed out"] * 4, str(results))
    with r.guard("receive.after_response"):
        srv.request("GET", "/after-response/check")
        after = srv.seen("check", 1.0)
        r.check("receive.after_response", after == "http.disconnect", str(after))

    departures(r, srv)

    # Paths: percent-escapes decoded once; UTF-8 bytes as sent, where the
    # server takes them.
    def path_of(target):
        status, body = srv.raw(target)
        return json.loads(body)["path"] if status == 200 else status
    with r.guard("http.path.percent_utf8"):
        got = path_of(b"/scope/caf%C3%A9")
        r.check("http.path.percent_utf8", got == "/scope/café", str(got))
    with r.guard("http.path.escape_once"):
        got = path_of(b"/scope/a%2525")
        r.check("http.path.escape_once", got == "/scope/a%25", str(got))
    if "http.raw_utf8_target" in caps:
        with r.guard("http.path.raw_utf8"):
            got = path_of("/scope/café".encode())
            r.check("http.path.raw_utf8", got == "/scope/café", str(got))
    else:
        r.unsupported("http.path.raw_utf8", "the server refuses raw UTF-8 request targets (contract A15 is open on this)")

    with r.guard("http.status.204"):
        status, _, _, data = srv.request("GET", "/no-body")
        r.check("http.status.204", status == 204 and data == b"", f"{status} {data!r}")
    with r.guard("http.status.404"):
        status, _, _, _ = srv.request("GET", "/missing")
        r.check("http.status.404", status == 404, str(status))

    # Several requests on one connection, the bridge in between each time.
    with r.guard("http.keepalive_20"):
        conn = srv.conn()
        ok = True
        for i in range(20):
            conn.request("POST", "/echo", body=str(i).encode())
            resp = conn.getresponse()
            ok = ok and resp.status == 200 and resp.read() == str(i).encode()
        conn.close()
        r.check("http.keepalive_20", ok)


def read_response(reader):
    """One HTTP/1.1 response from a buffered reader, as (status, body): a
    Content-Length or chunked body (not close-delimited). None at the end
    of the stream or for a truncated response."""
    line = reader.readline()
    if not line:
        return None
    status = int(line.split()[1])
    fields = {}
    while True:
        line = reader.readline()
        if not line:
            return None
        if line in (b"\r\n", b"\n"):
            break
        name, _, value = line.decode("latin-1").partition(":")
        fields[name.strip().lower()] = value.strip()
    if "content-length" in fields:
        body = reader.read(int(fields["content-length"]))
        return (status, body) if len(body) == int(fields["content-length"]) else None
    if fields.get("transfer-encoding", "").lower() == "chunked":
        body = b""
        while True:
            size = reader.readline()
            if not size:
                return None
            n = int(size.split(b";")[0], 16)
            chunk = reader.read(n + 2)
            if len(chunk) < n + 2:
                return None
            if n == 0:
                return status, body
            body += chunk[:n]
    return status, b""


def departures(r, srv):
    """Contract case A22, over HTTP/1.1: once a request is in and its
    handler waits, a client that leaves (a FIN, a reset, over TLS a
    close_notify alone) is seen as http.disconnect within a second; bytes of
    a further request aren't taken for an end; the earlier response of a
    pipelined pair is answered whole and in order. Each waits for the
    handler to have started first, so an early close can't pass."""
    def entered(name):
        return srv.seen(name + ".entered", 2.0) is True

    def leave(case, name, close):
        with r.guard(case):
            s = srv.socket()
            s.sendall(b"GET /hold/" + name.encode() + b" HTTP/1.1\r\nHost: x\r\n\r\n")
            if not entered(name):
                r.not_run(case, "the handler didn't start")
                s.close()
                return
            close(s)
            got = srv.seen(name, 1.0)
            r.check(case, got == "http.disconnect", f"within a second: {got}")
            s.close()

    def fin(s):
        s.close()

    def half_close(s):
        s.shutdown(socket.SHUT_WR)  # still reading

    def reset(s):
        s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        s.close()

    def close_notify(s):
        # The alert only: unwrap() sends it, then waits for the server's
        # until the timeout; the TCP connection stays open meanwhile.
        s.settimeout(0.3)
        try:
            s.unwrap()
        except (ssl.SSLError, socket.timeout, OSError):
            pass

    leave("departure.fin", "fin", fin)
    leave("departure.reset", "reset", reset)
    if srv.tls:
        leave("departure.tls_close_notify", "notify", close_notify)
        r.not_run("departure.half_close", "no TLS client that reads after its own close_notify")
    else:
        leave("departure.half_close", "half", half_close)

    pipelined = ["departure.pipelined_fin", "departure.pipelined_late"]
    if srv.tls:
        # A client that half-closes over TLS and still reads needs a TLS
        # stack that keeps reading after its close_notify; Python's doesn't.
        for case in pipelined:
            r.not_run(case, "no TLS client that reads after its own close_notify")
    else:
        # Two requests sent together, then a FIN while the first one's
        # handler waits: the first answer arrives whole; the second is
        # optional. Then the second arriving while the first handler waits.
        for case, first, second, late in (("departure.pipelined_fin", "pa", "pb", False),
                                          ("departure.pipelined_late", "la", "lb", True)):
            with r.guard(case):
                s = srv.socket()
                a = b"GET /delay/" + first.encode() + b"?ms=300 HTTP/1.1\r\nHost: x\r\n\r\n"
                b = b"GET /delay/" + second.encode() + b"?ms=0 HTTP/1.1\r\nHost: x\r\n\r\n"
                s.sendall(a if late else a + b)
                if entered(first):
                    if late:
                        s.sendall(b)
                        time.sleep(0.05)
                    s.shutdown(socket.SHUT_WR)
                    got = srv.responses(s, s.makefile("rb"), 2)
                    r.check(case, got[:1] == [(200, first.encode())], str(got))
                else:
                    r.not_run(case, "the handler didn't start")
                s.close()
    # Without a FIN: both answered, and the connection stays usable (the
    # watch leaves the next request alone).
    with r.guard("departure.persistent_control"):
        s = srv.socket()
        reader = s.makefile("rb")
        s.sendall(b"GET /delay/ka?ms=200 HTTP/1.1\r\nHost: x\r\n\r\n")
        if entered("ka"):
            s.sendall(b"GET /delay/kb?ms=0 HTTP/1.1\r\nHost: x\r\n\r\n")
            got = srv.responses(s, reader, 2)
            s.sendall(b"GET /delay/kc?ms=0 HTTP/1.1\r\nHost: x\r\n\r\n")
            got += srv.responses(s, reader, 1)
            r.check("departure.persistent_control", got == [(200, b"ka"), (200, b"kb"), (200, b"kc")], str(got))
        else:
            r.not_run("departure.persistent_control", "the handler didn't start")
        s.close()


def main():
    return run(Results("asgi_check"), checks)


if __name__ == "__main__":
    sys.exit(main())
