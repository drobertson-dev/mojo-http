#!/usr/bin/env python3
"""The ASGI bridge (mojo_http/asgi) against tests/asgi/asgi_app.py: what the
application is given, and what the server makes of what it sends.

    python3 tests/asgi/asgi_check.py http://127.0.0.1:8000 [MAX_BODY]

Standard library only. FastAPI's own behaviour through the bridge is
checked separately, by tests/api/api_check.py --exact (scripts/asgi-check.sh
runs both).
"""

import http.client
import json
import socket
import sys
import threading
import time
import urllib.parse

failures = []


def check(name, cond, detail=""):
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else "  " + detail))
    if not cond:
        failures.append(name)


def request(base, method, path, headers=None, body=None):
    u = urllib.parse.urlsplit(base)
    conn = http.client.HTTPConnection(u.hostname, u.port, timeout=10)
    conn.request(method, path, body=body, headers=headers or {})
    r = conn.getresponse()
    data = r.read()
    out = (r.status, {k.lower(): v for k, v in r.getheaders()}, r.getheader("set-cookie"), r.msg.get_all("set-cookie"), data)
    conn.close()
    return out


def main():
    base = sys.argv[1]
    max_body = int(sys.argv[2]) if len(sys.argv) > 2 else 1024 * 1024
    u = urllib.parse.urlsplit(base)

    status, headers, _, _, data = request(base, "POST", "/scope/a%20b?x=1&y=%2F", {"X-Mixed-Case": "V", "Content-Type": "text/plain"}, b"hello")
    seen = json.loads(data)
    check("scope: method", seen["method"] == "POST", str(seen))
    check("scope: path is percent-decoded", seen["path"] == "/scope/a b", seen["path"])
    check("scope: raw_path is not", seen["raw_path"] == "/scope/a%20b", seen["raw_path"])
    check("scope: query_string as sent", seen["query_string"] == "x=1&y=%2F", seen["query_string"])
    check("scope: http_version", seen["http_version"] == "1.1", seen["http_version"])
    check("scope: scheme", seen["scheme"] == "http", seen["scheme"])
    check("scope: root_path empty", seen["root_path"] == "", seen["root_path"])
    client = seen["client"]
    check("scope: client is the peer", client[0] == "127.0.0.1" and isinstance(client[1], int) and client[1] > 0, str(client))
    names = [n for n, _ in seen["headers"]]
    check("scope: header names lowercased", "x-mixed-case" in names and all(n == n.lower() for n in names), str(names))
    check("scope: header values kept", ["x-mixed-case", "V"] in seen["headers"], str(seen["headers"]))
    check("scope: whole body in one message", seen["body_length"] == 5 and seen["more_body"] is False, str(seen))
    check("scope: lifespan state reaches requests", seen["state"] == "yes", str(seen["state"]))
    check("scope: ASGI 3.0", seen["asgi"] == "3.0", seen["asgi"])
    check("lifespan: spec_version 2.0", seen["lifespan_spec"] == "2.0", str(seen["lifespan_spec"]))
    # Each event loop has its own lifespan: a request's state is its loop's.
    # Several connections, so with two loops both serve.
    loops_ok = []
    loops = set()
    for i in range(16):
        _, _, _, _, data = request(base, "GET", "/scope", {"Connection": "close"})
        loops_ok.append(json.loads(data)["state_loop_ok"])
        loops.add(json.loads(data)["loop"])
    check(f"lifespan: a request's state is from its own loop ({len(loops)} loop(s) served)", all(loops_ok), str(loops_ok))

    big = bytes(range(256)) * 4096  # 1 MiB
    status, headers, _, _, data = request(base, "POST", "/echo", {"Content-Type": "application/octet-stream"}, big)
    check("1 MiB body echoed intact", status == 200 and data == big, f"status {status}, {len(data)} bytes")
    status, _, _, _, _ = request(base, "POST", "/echo", {}, b"x" * (max_body + 1))
    check("body over max_body: 413", status == 413, f"status {status}")

    status, headers, _, _, data = request(base, "GET", "/chunks")
    check("body messages joined", status == 201 and data == b"one,two,three" and headers.get("x-parts") == "3", f"{status} {data!r}")
    check("joined body gets a Content-Length", headers.get("content-length") == "13", str(headers))

    status, headers, _, cookies, data = request(base, "GET", "/server-fields")
    check("Content-Length once, the body's", headers.get("content-length") == "6" and data == b"fields", str(headers))
    check("Transfer-Encoding and Connection refused", "transfer-encoding" not in headers and headers.get("connection") != "close", str(headers))
    check("other fields kept, repeated ones too", headers.get("x-kept") == "kept" and cookies == ["a=1", "b=2"], f"{headers} {cookies}")

    status, headers, _, _, data = request(base, "GET", "/fail-before")
    check("exception before the response: 500", status == 500 and data == b"Internal Server Error", f"{status} {data!r}")

    # After the response started, the connection is abandoned: no response.
    s = socket.create_connection((u.hostname, u.port), timeout=10)
    s.sendall(b"GET /fail-after HTTP/1.1\r\nHost: x\r\n\r\n")
    got = b""
    try:
        while True:
            chunk = s.recv(4096)
            if not chunk:
                break
            got += chunk
    except (ConnectionResetError, socket.timeout):
        pass
    s.close()
    check("exception after the response started: connection closed, no response", not got.startswith(b"HTTP/1.1 200"), repr(got[:80]))

    s = socket.create_connection((u.hostname, u.port), timeout=10)
    s.sendall(b"GET /unfinished HTTP/1.1\r\nHost: x\r\n\r\n")
    got = b""
    try:
        while True:
            chunk = s.recv(4096)
            if not chunk:
                break
            got += chunk
    except (ConnectionResetError, socket.timeout):
        pass
    s.close()
    check("returned before the last body message: connection closed, no response", not got.startswith(b"HTTP/1.1 200"), repr(got[:80]))

    # The application's Content-Length: HEAD carries it; a wrong one is a 500.
    status, headers, _, _, data = request(base, "HEAD", "/sized")
    check("HEAD: the application's Content-Length, no body", status == 200 and headers.get("content-length") == "123" and data == b"", f"{status} {headers} {data!r}")
    status, headers, _, _, data = request(base, "GET", "/sized")
    check("GET: the same length, and the body", status == 200 and headers.get("content-length") == "123" and len(data) == 123, f"{status} {headers}")
    status, _, _, _, data = request(base, "GET", "/wrong-length")
    check("a Content-Length the body contradicts: 500", status == 500, f"{status} {data!r}")

    # receive() after the body, per request: a timeout or a cancelled
    # receive (Starlette's disconnect listener) touches no other request.
    outcomes = [json.loads(request(base, "GET", p)[4])["outcome"] for p in ("/receive-timeout", "/receive-cancelled", "/receive-timeout")]
    check("receive(): a cancelled one leaves the others alone", outcomes == ["timed out", "listener cancelled", "timed out"], str(outcomes))
    results = []
    threads = [threading.Thread(target=lambda: results.append(json.loads(request(base, "GET", "/receive-timeout")[4])["outcome"])) for _ in range(4)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    check("receive(): concurrent timeouts, each its own", results == ["timed out"] * 4, str(results))
    request(base, "GET", "/after-response/check")
    seen_after = None
    for _ in range(50):
        seen_after = json.loads(request(base, "GET", "/seen/check")[4])["seen"]
        if seen_after:
            break
        time.sleep(0.02)
    check("receive() after the response: http.disconnect at once", seen_after == "http.disconnect", str(seen_after))

    # Paths: UTF-8 as sent, or percent-encoded; escapes decoded once.
    def raw_path(target):
        s = socket.create_connection((u.hostname, u.port), timeout=10)
        s.sendall(b"GET " + target + b" HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        got = b""
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            got += chunk
        s.close()
        return json.loads(got.split(b"\r\n\r\n", 1)[1])["path"]
    paths = [raw_path(t) for t in ("/scope/café".encode(), b"/scope/caf%C3%A9", b"/scope/a%2525")]
    check("path: UTF-8, percent-decoded once", paths == ["/scope/café", "/scope/café", "/scope/a%25"], str(paths))

    status, headers, _, _, data = request(base, "GET", "/no-body")
    check("204: no body", status == 204 and data == b"", f"{status} {data!r}")

    status, _, _, _, _ = request(base, "GET", "/missing")
    check("the application's 404", status == 404, str(status))

    # Several requests on one connection, the bridge in between each time.
    conn = http.client.HTTPConnection(u.hostname, u.port, timeout=10)
    ok = True
    for i in range(20):
        conn.request("POST", "/echo", body=str(i).encode())
        r = conn.getresponse()
        ok = ok and r.status == 200 and r.read() == str(i).encode()
    conn.close()
    check("keep-alive: 20 requests on one connection", ok)

    print(f"{'all passed' if not failures else str(len(failures)) + ' failed'}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
