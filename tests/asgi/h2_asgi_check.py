#!/usr/bin/env python3
"""The ASGI bridge over HTTP/2, against tests/asgi/asgi_app.py, with a small
client that sends exactly the fields it is given (no client-side cookie
joining or splitting):

- the shared Cookie cases (tests/compat/h2-cookie-cases.json): each sent
  twice on one connection, the scope's headers compared;
- the shared target cases (tests/compat/request-targets.json) as :path: a
  malformed one is RST_STREAM(PROTOCOL_ERROR), the connection kept; and
  the target-form cases (request-target-forms.json): origin-form and
  OPTIONS's "*" only;
- the Host made from :authority, first;
- repeated Set-Cookie fields in a response, kept apart;
- a stream reset: only that request's receive() says http.disconnect, as
  seen from further streams on the same connection;
- a connection closed without a reset: its streams' receive() say
  http.disconnect;
- GOAWAY(NO_ERROR) with the connection kept: admitted work finishes.

Each departure case waits for its handler to have started (the fixture's
"NAME.entered"), so a close before admission can't pass.

    python3 tests/asgi/h2_asgi_check.py http://127.0.0.1:8000    # h2c, prior knowledge
    python3 tests/asgi/h2_asgi_check.py https://127.0.0.1:8443   # TLS, ALPN h2

Needs hyperframe and hpack; without them every case is not_run. Results
follow tests/asgi/results.py (--json PATH writes them).
"""

import hashlib
import json
import os
import sys
import time
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # run with -I, which leaves it out

from h2client import Client, available  # noqa: E402
from results import Results, run  # noqa: E402

CASES = os.path.join(HERE, "..", "compat", "h2-cookie-cases.json")
TARGETS = os.path.join(HERE, "..", "compat", "request-targets.json")
TARGET_FORMS = os.path.join(HERE, "..", "compat", "request-target-forms.json")
HEADER_VALUES = os.path.join(HERE, "..", "compat", "header-values.json")
HEADER_NAMES = ["h2.header_bytes." + c["name"] for c in json.load(open(HEADER_VALUES))["cases"]] + [
    "h2.header_bytes.response." + c["name"] for c in json.load(open(HEADER_VALUES))["response_cases"]]
NAMES = HEADER_NAMES + ["h2.cookie." + c["name"] for c in json.load(open(CASES))] + [
    "h2.target." + c["name"] for c in json.load(open(TARGETS))["cases"]] + [
    "h2.target_form." + c["name"] for c in json.load(open(TARGET_FORMS))["cases"]] + [
    "h2.host_first", "h2.set_cookie_repeated", "h2.reset_isolation", "h2.connection_closed", "h2.goaway_drains",
    "h2.streaming.response_first_piece", "h2.streaming.request_pieces",
]
STREAMING = {"h2.streaming.response_first_piece", "h2.streaming.request_pieces"}


def checks(r):
    base = sys.argv[1]
    if not available():
        for name in NAMES:
            r.not_run(name, "no HTTP/2 client: hyperframe and hpack aren't installed")
        return
    cases = json.load(open(CASES))
    try:
        c = Client(base)
    except (OSError, RuntimeError) as error:
        for name in NAMES:
            r.add(name, "fail", f"no HTTP/2 connection: {type(error).__name__}: {error}")
        return

    def seen(name, timeout=2.0):
        deadline = time.time() + timeout
        while True:
            value = json.loads(c.get("/seen/" + name)[1])["seen"]
            if value is not None or time.time() >= deadline:
                return value
            time.sleep(0.02)

    # Each Cookie case twice on one connection: the scope's headers after
    # the Host made from :authority are the case's expected fields.
    for case in cases:
        with r.guard("h2.cookie." + case["name"]):
            got = []
            for _ in range(2):
                _, body = c.get("/scope", [tuple(f) for f in case["headers"]])
                got.append(json.loads(body)["headers"])
            want = [list(f) for f in case["expected"]]
            r.check("h2.cookie." + case["name"], all(g[1:] == want for g in got), f"expected {want}, got {got}",
                    {"scope_headers": got})
    # Each target case as :path, all on one connection: a malformed request
    # resets only its own stream.
    for case in json.load(open(TARGETS))["cases"]:
        name = "h2.target." + case["name"]
        with r.guard(name):
            target = bytes.fromhex(case["target_hex"])
            sid = c.send(target)
            fields, body = c.wait(sid)
            if not case["accepted"]:
                code = c.streams[sid].get("code")
                r.check(name, code == 1, f"{fields} {body[:80]!r} reset code {code}")
                continue
            ok = (":status", "200") in fields
            scope = json.loads(body) if ok else {}
            path, _, query = target.decode("ascii").partition("?")
            r.check(name, ok and scope["raw_path"] == path and scope["query_string"] == query
                    and scope["path"] == urllib.parse.unquote(path), f"{fields} {scope}")
    # The target-form cases: :path is origin-form or OPTIONS's "*", never
    # absolute-form (tests/compat/request-target-forms.json).
    for case in json.load(open(TARGET_FORMS))["cases"]:
        name = "h2.target_form." + case["name"]
        with r.guard(name):
            target = bytes.fromhex(case["target_hex"])
            sid = c.send(target, [("x-scope", "1")], method=case["method"])
            fields, body = c.wait(sid)
            if not case["h2_accepted"]:
                code = c.streams[sid].get("code")
                r.check(name, code == 1, f"{fields} {body[:80]!r} reset code {code}")
                continue
            ok = (":status", "200") in fields
            scope = json.loads(body) if ok else {}
            r.check(name, ok and scope["raw_path"] == case["path"] and scope["query_string"] == case["query"]
                    and scope["path"] == urllib.parse.unquote(case["path"]), f"{fields} {scope}")
    with r.guard("h2.host_first"):
        _, body = c.get("/scope")
        headers = json.loads(body)["headers"]
        r.check("h2.host_first", headers[:1] == [["host", "x"]], str(headers))
    with r.guard("h2.set_cookie_repeated"):
        fields, body = c.get("/server-fields")
        cookies = [v for n, v in fields if n == "set-cookie"]
        r.check("h2.set_cookie_repeated", cookies == ["a=1", "b=2"] and body == b"fields", f"{cookies} {body!r}")

    # A reset reaches that request only; observed over this connection,
    # once both handlers have started.
    with r.guard("h2.reset_isolation"):
        reset = c.send("/hold/reset")
        c.send("/hold/kept")
        if seen("reset.entered") and seen("kept.entered"):
            c.reset(reset)
            got = {"reset": seen("reset", 1.0), "kept": json.loads(c.get("/seen/kept")[1])["seen"]}
            r.check("h2.reset_isolation", got["reset"] == "http.disconnect" and got["kept"] is None, str(got), got)
        else:
            r.not_run("h2.reset_isolation", "the handlers didn't start")

    # A client that closes its connection (no reset, no GOAWAY) has left:
    # its streams' receive() say http.disconnect.
    with r.guard("h2.connection_closed"):
        other = Client(base)
        other.send("/hold/conn")
        if seen("conn.entered"):
            other.close()
            got = seen("conn", 1.0)
            r.check("h2.connection_closed", got == "http.disconnect", f"within a second: {got}")
        else:
            other.close()
            r.not_run("h2.connection_closed", "the handler didn't start")

    # GOAWAY(NO_ERROR) with the connection kept: admitted work finishes.
    with r.guard("h2.goaway_drains"):
        other = Client(base)
        sid = other.send("/delay/gone?ms=300")
        if seen("gone.entered"):
            other.goaway()
            fields, body = other.wait(sid)
            r.check("h2.goaway_drains", dict(fields).get(":status") == "200" and body == b"gone", f"{fields} {body!r}")
        else:
            r.not_run("h2.goaway_drains", "the handler didn't start")
        other.close()
    streaming(r, c, base)
    header_bytes(r, c)
    c.close()


def capabilities():
    return set((sys.argv[sys.argv.index("--capabilities") + 1] if "--capabilities" in sys.argv
                else "asgi.streaming,asgi.header_bytes").split(","))


def header_bytes(r, c):
    """The shared header-value cases (capability asgi.header_bytes) over
    HTTP/2: a request value reaches the scope as received; control bytes
    and outer whitespace are a malformed request (RST_STREAM); a response
    value goes out as given, or send() refuses it (a 500)."""
    doc = json.load(open(HEADER_VALUES))
    if "asgi.header_bytes" not in capabilities():
        for name in HEADER_NAMES:
            r.unsupported(name, "request header values must be UTF-8")
        return
    for case in doc["cases"]:
        name = "h2.header_bytes." + case["name"]
        with r.guard(name):
            sid = c.send("/hv", [("x-v", bytes.fromhex(case["value_hex"]))])
            fields, body = c.wait(sid)
            if not case["h2_accepted"]:
                code = c.streams[sid].get("code")
                r.check(name, code == 1, f"{fields} {body[:80]!r} reset code {code}")
                continue
            ok = (":status", "200") in fields
            seen = json.loads(body) if ok else {}
            r.check(name, ok and seen.get("bytes") == case["bytes_hex"], f"{fields} {seen}")
    for case in doc["response_cases"]:
        name = "h2.header_bytes.response." + case["name"]
        with r.guard(name):
            sid = c.send("/rv?" + case["value_hex"])
            fields, body = c.wait(sid)
            got = dict(fields).get("x-v")
            if case["sent"]:
                r.check(name, (":status", "200") in fields and got is not None
                        and got.encode("latin-1").hex() == case["value_hex"], str(fields))
            else:
                r.check(name, (":status", "500") in fields and got is None and "x-evil" not in dict(fields), str(fields))


def streaming(r, c, base):
    """Streaming over HTTP/2 (capability asgi.streaming): a response's first
    piece before its end, and a body sent as two DATA frames (no length,
    a pause between) reaching the application in more than one message."""
    if "asgi.streaming" not in capabilities():
        for case in sorted(STREAMING):
            r.unsupported(case, "the server buffers whole bodies")
        return
    with r.guard("h2.streaming.response_first_piece"):
        t0 = time.time()
        sid = c.send("/stream-out?n=5&size=1000&delay_ms=100")
        first = c.first_data(sid)
        _, body = c.wait(sid)
        end = time.time() - t0
        want = b"".join(bytes([97 + i]) * 1000 for i in range(5))
        r.check("h2.streaming.response_first_piece", body == want and first < end - 0.2,
                f"first piece at {first:.3f}, end at {end:.3f}, {len(body)} bytes")
    with r.guard("h2.streaming.request_pieces"):
        part = bytes(range(256)) * 80  # 20 KiB
        sid = c.send("/stream-in", [], end=False, method="POST")
        c.data(sid, part)
        time.sleep(0.2)
        c.data(sid, part, end=True)
        _, body = c.wait(sid)
        got = json.loads(body)
        r.check("h2.streaming.request_pieces", got.get("bytes") == 2 * len(part) and got.get("messages", 0) >= 2
                and got.get("sha256") == hashlib.sha256(part + part).hexdigest(), str(got))


def main():
    return run(Results("h2_asgi_check"), checks)


if __name__ == "__main__":
    sys.exit(main())
