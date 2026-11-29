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
- `--processes N`: server processes sharing the port. With two or more,
  the cases that read the fixture's state (a later request on another
  connection, which may reach another process) are not_run.
- `--capabilities`: the optional behaviour the server has, comma-separated
  (default: all): `asgi.lifespan_per_loop`, `asgi.streaming`,
  `asgi.websocket`. A case needing one that's missing is unsupported.

Standard library only. Results follow tests/asgi/results.py. FastAPI's own
behaviour through the bridge is checked by tests/api/api_check.py --exact,
and HTTP/2 and the server options by h2_asgi_check.py and options_check.py
(scripts/asgi-check.sh runs them all).
"""

import hashlib
import http.client
import io
import json
import os
import select
import socket
import ssl
import struct
import sys
import threading
import time
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # run with -I, which leaves it out

from results import NotRun, Results, run  # noqa: E402
from tlshalf import TlsHalf  # noqa: E402
from wsclient import Closed, WsClient  # noqa: E402

OPTIONAL = {"asgi.lifespan_per_loop", "asgi.streaming", "asgi.websocket", "asgi.header_bytes"}
HEADER_VALUES = os.path.join(HERE, "..", "compat", "header-values.json")
TARGETS = os.path.join(HERE, "..", "compat", "request-targets.json")
TARGET_FORMS = os.path.join(HERE, "..", "compat", "request-target-forms.json")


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

    def half_socket(self):
        """A connection `half_close` can end the sending side of while it
        still reads: over TLS, with a close_notify (tlshalf.py)."""
        if self.tls:
            return TlsHalf(self.host, self.port, self.context(), "example.test")
        return self.socket()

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

    def duplex(self, s, data, timeout):
        """Sends `data` on socket `s` while reading what comes back, from one
        thread: an SSL socket can't be written in one thread while another
        reads it (OpenSSL's rule). The bytes read once they hold a complete
        response, or at the deadline."""
        s.setblocking(False)
        waiting = (BlockingIOError, ssl.SSLWantReadError, ssl.SSLWantWriteError)
        view, got = memoryview(data), bytearray()
        deadline = time.time() + timeout
        while time.time() < deadline:
            if view:
                try:
                    view = view[s.send(view[:65536]):]
                except waiting:
                    pass
            try:
                piece = s.recv(65536)
                if not piece:
                    break
                got += piece
                if not view and parsed_response(bytes(got)) is not None:
                    break
                continue
            except waiting:
                pass
            select.select([s], [s] if view else [], [], 0.05)
        return bytes(got)

    def raw(self, target, method=b"GET", fields=b""):
        """A request with a raw request target, decoded by an HTTP parser."""
        s = self.socket()
        s.sendall(method + b" " + target + b" HTTP/1.1\r\nHost: x\r\n" + fields + b"Connection: close\r\n\r\n")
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
    srv.processes = int(arg("--processes", 1))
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

    # Field bytes: obs-text goes out as given; a name that isn't a token, or
    # a value with a control byte but HTAB (DEL too), makes send() raise
    # ValueError, so the response is a 500.
    with r.guard("http.response.field_obs_text"):
        status, headers, _, data = srv.request("GET", "/field?kind=latin1")
        r.check("http.response.field_obs_text", status == 200 and headers.get("x-v") == "caf\xe9", f"{status} {headers}")
    with r.guard("http.response.field_refused"):
        outcomes = {}
        for kind in ("ctl", "del", "crlf", "name"):
            status, headers, _, _ = srv.request("GET", "/field?kind=" + kind)
            outcomes[kind] = (status, srv.seen("field." + kind), "x-evil" in headers)
        r.check("http.response.field_refused", all(v == (500, "ValueError", False) for v in outcomes.values()), str(outcomes))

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
        if srv.processes > 1:
            raise NotRun("the fixture's state is per process")
        srv.request("GET", "/after-response/check")
        after = srv.seen("check", 1.0)
        r.check("receive.after_response", after == "http.disconnect", str(after))

    departures(r, srv)
    streaming(r, srv, caps, max_body)

    # Paths: percent-escapes decoded once.
    def path_of(target):
        status, body = srv.raw(target)
        return json.loads(body)["path"] if status == 200 else status
    with r.guard("http.path.percent_utf8"):
        got = path_of(b"/scope/caf%C3%A9")
        r.check("http.path.percent_utf8", got == "/scope/café", str(got))
    with r.guard("http.path.escape_once"):
        got = path_of(b"/scope/a%2525")
        r.check("http.path.escape_once", got == "/scope/a%25", str(got))
    targets(r, srv)
    target_forms(r, srv)
    websockets(r, srv, caps)
    header_bytes(r, srv, caps)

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


def targets(r, srv):
    """The shared target cases (tests/compat/request-targets.json): ASCII
    path and query with valid percent triplets reach the application, the
    escapes kept in raw_path and decoded once in path; anything else (raw
    UTF-8, a malformed escape, a fragment...) is a 400."""
    with open(TARGETS) as f:
        cases = json.load(f)["cases"]
    for case in cases:
        name = "http.target." + case["name"]
        with r.guard(name):
            target = bytes.fromhex(case["target_hex"])
            status, body = srv.raw(target)
            if not case["accepted"]:
                r.check(name, status == 400, f"{status} for {target!r}")
                continue
            seen = json.loads(body) if status == 200 else {}
            path, _, query = target.decode("ascii").partition("?")
            r.check(name, status == 200 and seen["raw_path"] == path and seen["query_string"] == query
                    and seen["path"] == urllib.parse.unquote(path),
                    f"{status} {seen.get('raw_path')!r} {seen.get('query_string')!r} {seen.get('path')!r}")


def target_forms(r, srv):
    """The shared target-form cases (tests/compat/request-target-forms.json),
    over HTTP/1.1: absolute-form's path follows the authority ("/" when
    there is none), and is what path, raw_path and query_string carry;
    "*" is OPTIONS's only; the other forms are a 400."""
    with open(TARGET_FORMS) as f:
        cases = json.load(f)["cases"]
    for case in cases:
        name = "http.target_form." + case["name"]
        with r.guard(name):
            target = bytes.fromhex(case["target_hex"])
            status, body = srv.raw(target, case["method"].encode(), b"X-Scope: 1\r\n")
            if not case["h1_accepted"]:
                r.check(name, status == 400, f"{status} for {target!r}")
                continue
            seen = json.loads(body) if status == 200 else {}
            r.check(name, status == 200 and seen["raw_path"] == case["path"] and seen["query_string"] == case["query"]
                    and seen["path"] == urllib.parse.unquote(case["path"]),
                    f"{status} {seen.get('raw_path')!r} {seen.get('query_string')!r} {seen.get('path')!r}")


def header_bytes(r, srv, caps):
    """The shared header-value cases (tests/compat/header-values.json,
    capability asgi.header_bytes), over HTTP/1.1: a request value reaches
    the scope as received, obs-text included, and control bytes are a 400;
    a response value goes out as given, or send() refuses it (a 500)."""
    with open(HEADER_VALUES) as f:
        doc = json.load(f)
    names = [("http.header_bytes." + c["name"], c) for c in doc["cases"]]
    names += [("http.header_bytes.response." + c["name"], c) for c in doc["response_cases"]]
    if "asgi.header_bytes" not in caps:
        for name, _ in names:
            r.unsupported(name, "request header values must be UTF-8")
        return
    for name, case in names:
        with r.guard(name):
            value = bytes.fromhex(case["value_hex"])
            if "sent" in case:
                status, headers, _, _ = srv.request("GET", "/rv?" + case["value_hex"])
                got = headers.get("x-v")
                if case["sent"]:
                    r.check(name, status == 200 and got is not None and got.encode("latin-1") == value, f"{status} {got!r}")
                else:
                    r.check(name, status == 500 and got is None and "x-evil" not in headers, f"{status} {headers}")
                continue
            s = srv.socket()
            s.sendall(b"GET /hv HTTP/1.1\r\nHost: x\r\nX-V:" + value + b"\r\nConnection: close\r\n\r\n")
            got = srv.responses(s, s.makefile("rb"), 1, timeout=5)
            s.close()
            status = got[0][0] if got else None
            if not case["h1_accepted"]:
                r.check(name, status == 400, f"{status}")
                continue
            seen = json.loads(got[0][1]) if status == 200 else {}
            r.check(name, status == 200 and seen.get("bytes") == case["bytes_hex"], f"{status} {seen}")


WS_CASES = [
    "websocket.scope", "websocket.echo_text", "websocket.echo_binary", "websocket.fragments",
    "websocket.ping", "websocket.subprotocol", "websocket.no_subprotocol", "websocket.accept_headers",
    "websocket.deny_403", "websocket.fail_before_accept_500", "websocket.return_before_accept_500",
    "websocket.fail_after_accept_1011", "websocket.return_after_accept_1000", "websocket.app_close",
    "websocket.client_close", "websocket.client_drop_1006", "websocket.send_after_disconnect",
    "websocket.send_after_return",
    "websocket.misuse_raises", "websocket.backpressure", "websocket.bad_handshake",
]


def websockets(r, srv, caps):
    """ASGI WebSocket scopes: the scope, messages both ways, the accept and
    its alternatives (403 for a close before it, 500 for a failure), how
    each side's close reaches the other, the errors send() raises, and a
    bounded send buffer."""
    if "asgi.websocket" not in caps:
        for case in WS_CASES:
            r.unsupported(case, "the server has no WebSocket scopes")
        return

    def ws(path, extra=b""):
        return WsClient(srv.socket(), path, extra)

    with r.guard("websocket.scope"):
        c = ws("/ws/scope/a%20b?x=1", b"Sec-WebSocket-Protocol: chat, v2\r\n")
        op, data = c.message()
        seen = json.loads(data)
        want = {"type": "websocket", "http_version": "1.1", "scheme": "wss" if srv.tls else "ws",
                "path": "/ws/scope/a b", "raw_path": "/ws/scope/a%20b", "query_string": "x=1", "root_path": "",
                "subprotocols": ["chat", "v2"], "state": "yes"}
        got = {k: seen.get(k) for k in want}
        spec = tuple(int(p) for p in seen["asgi"].get("spec_version", "2.0").split("."))
        r.check("websocket.scope", c.status == 101 and got == want and seen["asgi"]["version"] == "3.0"
                and spec >= (2, 3) and seen["client"][0] == "127.0.0.1"
                and ["sec-websocket-protocol", "chat, v2"] in seen["headers"], str(seen))
        c.s.close()

    def echo(case, op, payloads):
        with r.guard(case):
            c = ws("/ws/echo/" + case.split(".")[1])
            got = []
            for p in payloads:
                c.send(op, p)
                got.append(c.message())
            c.close(1000)
            end = c.message()
            r.check(case, got == [(op, p) for p in payloads] and end[0] == 8,
                    f"{[(o, len(p)) for o, p in got]} then {end}")
            c.s.close()
    echo("websocket.echo_text", 1, [b"", b"hello", "caf\u00e9 \U0001F600".encode(), b"t" * 70000])
    echo("websocket.echo_binary", 2, [b"", bytes(range(256)), b"\x00" * 126, b"b" * (1024 * 1024)])
    with r.guard("websocket.fragments"):
        c = ws("/ws/echo/fragments")
        c.send(1, b"frag", fin=False)
        c.send(0, b"ment", fin=False)
        c.send(9, b"between")  # a ping between the fragments
        c.send(0, b"ed", fin=True)
        got = c.message()
        c.close()
        r.check("websocket.fragments", got == (1, b"fragmented"), str(got))
        c.s.close()
    with r.guard("websocket.ping"):
        c = ws("/ws/echo/ping")
        c.send(9, b"are you there")
        fin, op, payload = c.frame()
        c.close()
        r.check("websocket.ping", (op, payload) == (10, b"are you there"), f"{op} {payload!r}")
        c.s.close()
    with r.guard("websocket.subprotocol"):
        c = ws("/ws/echo/subprotocol?protocol=v2", b"Sec-WebSocket-Protocol: chat, v2\r\n")
        r.check("websocket.subprotocol", c.status == 101 and c.field("sec-websocket-protocol") == "v2",
                f"{c.status} {c.fields}")
        c.s.close()
    with r.guard("websocket.no_subprotocol"):
        c = ws("/ws/echo/no_subprotocol", b"Sec-WebSocket-Protocol: chat\r\n")
        r.check("websocket.no_subprotocol", c.status == 101 and c.field("sec-websocket-protocol") is None,
                f"{c.status} {c.fields}")
        c.s.close()
    with r.guard("websocket.accept_headers"):
        c = ws("/ws/headers")
        r.check("websocket.accept_headers", c.status == 101 and c.field("x-ws") == "yes"
                and c.field("set-cookie") == "a=1", f"{c.status} {c.fields}")
        c.s.close()
    for case, path, status in (("websocket.deny_403", "/ws/deny", 403),
                               ("websocket.fail_before_accept_500", "/ws/fail-before", 500),
                               ("websocket.return_before_accept_500", "/ws/return-before", 500)):
        with r.guard(case):
            c = ws(path)
            r.check(case, c.status == status, f"{c.status} {c.fields}")
            c.s.close()
    for case, path, code in (("websocket.fail_after_accept_1011", "/ws/fail-after", 1011),
                             ("websocket.return_after_accept_1000", "/ws/return-after", 1000)):
        with r.guard(case):
            c = ws(path)
            end = c.message()
            r.check(case, c.status == 101 and end == (8, (code, "")), f"{c.status} {end}")
            c.s.close()
    # The application closes (4001, a reason), then hears the client's.
    with r.guard("websocket.app_close"):
        c = ws("/ws/close/app_close")
        first, end = c.message(), c.message()
        c.close(4001)
        seen = srv.seen("app_close")
        r.check("websocket.app_close", first == (1, b"bye") and end == (8, (4001, "done here"))
                and seen == ["websocket.disconnect", 4001] and c.eof(), f"{first} {end} {seen}")
        c.s.close()
    # The client closes: the application's websocket.disconnect has its
    # code and reason (spec 2.5), and the server answers the close.
    with r.guard("websocket.client_close"):
        c = ws("/ws/echo/client_close")
        c.close(4002, "see you".encode())
        end = c.message()
        seen = srv.seen("client_close")
        r.check("websocket.client_close", end[0] == 8 and end[1][0] == 4002 and seen == [4002, "see you"],
                f"{end} {seen}")
        c.s.close()
    with r.guard("websocket.client_drop_1006"):
        c = ws("/ws/echo/client_drop_1006")
        c.send(1, b"x")
        c.message()
        c.s.close()  # no close frame
        seen = srv.seen("client_drop_1006")
        r.check("websocket.client_drop_1006", seen == [1006, ""], str(seen))
    with r.guard("websocket.send_after_disconnect"):
        c = ws("/ws/after-close/send_after_disconnect")
        c.close(1000)
        c.message()
        seen = srv.seen("send_after_disconnect")
        r.check("websocket.send_after_disconnect", isinstance(seen, list) and seen[0] == "websocket.disconnect"
                and seen[1] != "sent", str(seen))
        c.s.close()
    # A send() the application kept past its handler's return (a
    # broadcaster's list of connections) raises, and its message reaches no
    # one: not the next WebSocket, which may have what was the first's place
    # in the server by then. Three leave and several follow, so that one of
    # those has such a place; and, whatever that memory has become, the
    # server's native half was not asked to send at all (the fixture counts
    # the bridge's calls to it while it uses the kept ones).
    with r.guard("websocket.send_after_return"):
        if srv.processes > 1:
            raise NotRun("the fixture's state is per process")
        returned = []
        for k in range(3):
            c = ws("/ws/kept/send_after_return_%d" % k)
            c.close(1000)
            c.message()
            c.s.close()
            returned.append(srv.seen("send_after_return_%d" % k))
        others = [ws("/ws/echo/after_return_%d" % k) for k in range(4)]
        answer = srv.json("/send-kept")
        got = []
        for k, other in enumerate(others):
            other.send(1, b"echo %d" % k)
            got.append(other.message())
            other.s.close()
        r.check("websocket.send_after_return", returned == ["returned"] * 3 and answer["outcomes"] == ["OSError"] * 3
                and answer["native_sends"] == 0 and got == [(1, b"echo %d" % k) for k in range(4)],
                f"{returned} {answer} {got}")
    # A subprotocol not offered, a sec-websocket-protocol field, a message
    # past 16 MiB, a send with neither text nor bytes, close code 1005, a
    # 124-byte reason: each raises ValueError.
    with r.guard("websocket.misuse_raises"):
        c = ws("/ws/errors")
        op, data = c.message()
        if op == 8:
            r.check("websocket.misuse_raises", False, f"{c.status}, then a close {data}")
        else:
            r.check("websocket.misuse_raises", json.loads(data) == ["ValueError"] * 6, data.decode())
        c.s.close()
    # A client that reads nothing: the application's sends stop at a
    # bounded backlog, and go on once it reads.
    with r.guard("websocket.backpressure"):
        if srv.processes > 1:
            raise NotRun("the fixture's state is per process")
        c = ws("/ws/push/backpressure?n=600")
        c.s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 65536)
        time.sleep(1.0)
        stalled = srv.seen("backpressure")
        got = 0
        while True:
            op, data = c.message()
            if op == 8:
                break
            got += 1
        r.check("websocket.backpressure", stalled is not None and stalled < 512 and got == 600,
                f"{stalled} sent of 600 while the client read nothing; then {got} read")
        c.s.close()
    # An invalid handshake never reaches the application: no key is a 400;
    # another version is an error, a 426 or a 400 (RFC 6455, 4.2.2: "an
    # appropriate HTTP error code (such as 426 Upgrade Required)").
    with r.guard("websocket.bad_handshake"):
        s = srv.socket()
        s.sendall(b"GET /ws/echo/bad HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                  + b"Sec-WebSocket-Version: 13\r\n\r\n")
        status, _ = read_response(s.makefile("rb"))
        s2 = srv.socket()
        s2.sendall(b"GET /ws/echo/bad HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                   + b"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 8\r\n\r\n")
        status2, _ = read_response(s2.makefile("rb"))
        r.check("websocket.bad_handshake", status == 400 and status2 in (400, 426), f"{status} {status2}")
        s.close()
        s2.close()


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


def parsed_response(data):
    """read_response of bytes: (status, body), or None while incomplete."""
    try:
        return read_response(io.BytesIO(data))
    except (ValueError, IndexError):
        return None


def half_close(s):
    """Stop sending and go on reading: a FIN, or over TLS a close_notify."""
    if isinstance(s, TlsHalf):
        s.close_notify()
    else:
        s.shutdown(socket.SHUT_WR)


def departures(r, srv):
    """Contract case A22, over HTTP/1.1: once a request is in and its
    handler waits, a client that leaves (a FIN, a reset, over TLS a
    close_notify alone) is seen as http.disconnect within a second; bytes of
    a further request aren't taken for an end; the earlier response of a
    pipelined pair is answered whole and in order. Each waits for the
    handler to have started first, so an early close can't pass."""
    if srv.processes > 1:
        for case in ("departure.fin", "departure.reset", "departure.tls_close_notify", "departure.half_close",
                     "departure.pipelined_fin", "departure.pipelined_late", "departure.persistent_control"):
            if case != "departure.tls_close_notify" or srv.tls:
                r.not_run(case, "the fixture's state is per process: run with one process")
        return

    def entered(name):
        return srv.seen(name + ".entered", 2.0) is True

    def leave(case, name, close, opener=srv.socket):
        with r.guard(case):
            s = opener()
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
    # Over TLS, the half-close is a close_notify the client goes on reading
    # after.
    leave("departure.half_close", "half", half_close, srv.half_socket)

    # Two requests sent together, then a half-close (a FIN, or a
    # close_notify) while the first one's handler waits: the first answer
    # arrives whole; the second is optional. Then the second arriving while
    # the first handler waits.
    for case, first, second, late in (("departure.pipelined_fin", "pa", "pb", False),
                                      ("departure.pipelined_late", "la", "lb", True)):
        with r.guard(case):
            s = srv.half_socket()
            a = b"GET /delay/" + first.encode() + b"?ms=300 HTTP/1.1\r\nHost: x\r\n\r\n"
            b = b"GET /delay/" + second.encode() + b"?ms=0 HTTP/1.1\r\nHost: x\r\n\r\n"
            s.sendall(a if late else a + b)
            if entered(first):
                if late:
                    s.sendall(b)
                    time.sleep(0.05)
                half_close(s)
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


STREAMING = ["streaming.spec_version", "streaming.response_first_piece", "streaming.request_pieces",
             "streaming.request_chunked", "streaming.echo_duplex", "streaming.early_response",
             "streaming.backpressure", "streaming.send_raises_after_disconnect", "streaming.over_limit",
             "streaming.call_after_its_response", "streaming.receive_after_early_response"]


def streaming(r, srv, caps, max_body):
    """Streaming HTTP (capability asgi.streaming): bodies in pieces both
    ways, with flow control: a response's first piece before its end; a
    large or chunked request body in several messages, intact; an echo
    while the client sends; a response before the upload ends; a send
    buffer that stays bounded while the client doesn't read; and send()
    raising (an OSError, ASGI 2.4) once the client has gone."""
    if "asgi.streaming" not in caps:
        for case in STREAMING:
            r.unsupported(case, "the server buffers whole bodies")
        return
    with r.guard("streaming.spec_version"):
        version = srv.json("/scope")["spec_version"]
        r.check("streaming.spec_version", version is not None and tuple(map(int, version.split("."))) >= (2, 4), str(version))

    with r.guard("streaming.response_first_piece"):
        s = srv.socket()
        s.sendall(b"GET /stream-out?n=5&size=1000&delay_ms=100 HTTP/1.1\r\nHost: x\r\n\r\n")
        reader = s.makefile("rb")
        t0 = time.time()
        line = reader.readline()
        while reader.readline() not in (b"\r\n", b""):
            pass
        first = None
        body = b""
        chunked = True
        while True:
            size = reader.readline()
            if not size:
                break
            n = int(size.split(b";")[0], 16)
            if n == 0:
                reader.readline()
                break
            piece = reader.read(n + 2)[:n]
            if first is None:
                first = time.time() - t0
            body += piece
        end = time.time() - t0
        s.close()
        want = b"".join(bytes([97 + i]) * 1000 for i in range(5))
        r.check("streaming.response_first_piece", body == want and first is not None and first < end - 0.2,
                f"first piece at {first}, end at {end:.3f}, {len(body)} bytes",
                {"first_s": first, "end_s": end, "status_line": line.decode("latin-1").strip()})

    big = bytes(i % 251 for i in range(1024 * 1024))
    digest = hashlib.sha256(big).hexdigest()
    with r.guard("streaming.request_pieces"):
        status, _, _, data = srv.request("POST", "/stream-in", {"Content-Type": "application/octet-stream"}, big)
        got = json.loads(data)
        r.check("streaming.request_pieces", status == 200 and got["bytes"] == len(big) and got["sha256"] == digest
                and got["messages"] >= 2, str(got))
    with r.guard("streaming.call_after_its_response"):
        # The application of a streamed call that has answered still runs
        # (/after sleeps); a streamed call that arrives meanwhile may get
        # its id.
        # The first one's cleanup must leave the second's body alone (it
        # once took the second's Stream, and the second waited forever).
        part = bytes(i % 251 for i in range(300_000))
        ok = 0
        for _ in range(6):
            first, _, _, _ = srv.request("POST", "/after", {"Content-Type": "application/octet-stream"}, part)
            # The second's body in two halves, the first one's cleanup between.
            s = srv.socket()
            s.sendall(b"POST /stream-in HTTP/1.1\r\nHost: x\r\nConnection: close\r\nContent-Length: %d\r\n\r\n" % len(part))
            s.sendall(part[:150_000])
            time.sleep(0.15)
            s.sendall(part[150_000:])
            got = b""
            try:
                while True:
                    chunk = s.recv(65536)
                    if not chunk:
                        break
                    got += chunk
            except OSError:
                pass
            s.close()
            ok += first == 200 and got.startswith(b"HTTP/1.1 200") and (b'"bytes": %d' % len(part)) in got
        r.check("streaming.call_after_its_response", ok == 6, f"{ok} of 6")
    with r.guard("streaming.request_chunked"):
        s = srv.socket()
        s.sendall(b"POST /stream-in HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n")
        for k in range(4):
            part = big[k * 1000:(k + 1) * 1000]
            s.sendall(b"%x\r\n" % len(part) + part + b"\r\n")
            time.sleep(0.05)
        s.sendall(b"0\r\n\r\n")
        got = srv.responses(s, s.makefile("rb"), 1)
        s.close()
        seen = json.loads(got[0][1]) if got else {}
        r.check("streaming.request_chunked", seen.get("bytes") == 4000 and seen.get("messages", 0) >= 2
                and seen.get("sha256") == hashlib.sha256(big[:4000]).hexdigest(), str(seen))

    # An echo of max_body, read while it's sent (a client that doesn't read
    # until it has sent everything deadlocks against any flow control).
    with r.guard("streaming.echo_duplex"):
        s = srv.socket()
        size = max_body
        payload = bytes(i % 241 for i in range(size))
        head = b"POST /stream-echo HTTP/1.1\r\nHost: x\r\nContent-Length: %d\r\n\r\n" % size
        got = parsed_response(srv.duplex(s, head + payload, timeout=20))
        s.close()
        r.check("streaming.echo_duplex", got == (200, payload), f"{len(got[1]) if got else None} bytes back")

    # A response before the upload ends: 256 KiB of a declared max_body.
    with r.guard("streaming.early_response"):
        s = srv.socket()
        s.sendall(b"POST /early HTTP/1.1\r\nHost: x\r\nContent-Length: %d\r\n\r\n" % max_body)
        s.sendall(big[:256 * 1024])
        got = srv.responses(s, s.makefile("rb"), 1, timeout=5)
        s.close()
        seen = json.loads(got[0][1]) if got else {}
        r.check("streaming.early_response", bool(got) and got[0][0] == 200 and seen.get("more_body") is True and seen.get("read", 0) > 0,
                str(got[:1]))

    # receive() after such a response, the upload unread: http.disconnect
    # (the request is over for the server by then, and what it kept for it
    # is gone).
    with r.guard("streaming.receive_after_early_response"):
        if srv.processes > 1:
            raise NotRun("the fixture's state is per process: run with one process")
        s = srv.socket()
        s.sendall(b"POST /early-then-receive/after_early HTTP/1.1\r\nHost: x\r\nContent-Length: %d\r\n\r\n" % max_body)
        s.sendall(big[:1000])
        got = srv.responses(s, s.makefile("rb"), 1, timeout=5)
        after = srv.seen("after_early", 3.0)
        s.close()
        r.check("streaming.receive_after_early_response", bool(got) and got[0] == (200, b"answered")
                and after == "http.disconnect", f"{got[:1]} {after}")

    # A streamed body past max_body: a 413 once it gets there, before the
    # response has started.
    with r.guard("streaming.over_limit"):
        s = srv.socket()
        s.sendall(b"POST /stream-in HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n")
        part = b"x" * 65536
        try:
            for _ in range(max_body // len(part) + 2):
                s.sendall(b"%x\r\n" % len(part) + part + b"\r\n")
        except OSError:
            pass  # the server may stop reading once it has answered
        got = srv.responses(s, s.makefile("rb"), 1, timeout=5)
        s.close()
        r.check("streaming.over_limit", bool(got) and got[0][0] == 413, str(got[:1])[:100])

    # The send buffer stays bounded: a client that reads nothing for a
    # second gets no more than socket buffers' worth sent its way; then it
    # leaves, and the application's send() raises.
    with r.guard("streaming.backpressure", "streaming.send_raises_after_disconnect"):
        if srv.processes > 1:
            raise NotRun("the fixture's state is per process: run with one process")
        s = srv.socket()
        s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 64 * 1024)
        s.sendall(b"GET /flood?mib=300 HTTP/1.1\r\nHost: x\r\n\r\n")
        time.sleep(1.0)
        sent = srv.json("/seen/flood")["seen"]
        time.sleep(0.5)
        later = srv.json("/seen/flood")["seen"]
        r.check("streaming.backpressure", sent is not None and sent <= 32 and later == sent,
                f"{sent} MiB sent while the client read nothing, {later} half a second later", {"sent_mib": sent, "later_mib": later})
        s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        s.close()
        # The fixture records only OSError subclasses, whose names are each
        # server's own (spec 2.4): ClientDisconnected, ConnectionError, ...
        end = srv.seen("flood.end", 2.0)
        r.check("streaming.send_raises_after_disconnect", end not in (None, "complete"), f"within two seconds: {end}")


def main():
    return run(Results("asgi_check"), checks)


if __name__ == "__main__":
    sys.exit(main())
