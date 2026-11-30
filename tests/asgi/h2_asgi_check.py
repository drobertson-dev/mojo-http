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
- GOAWAY(NO_ERROR) with the connection kept: admitted work finishes;
- WebSockets over HTTP/2 (RFC 8441's extended CONNECT): accepted with the
  subprotocol, messages echoed, the client's close reaching the
  application as websocket.disconnect, the scope (http_version "2"), a
  denial answered 403, and streams reset after the accept: the requests
  that follow them are answered as any other;
- eight WebSockets on a connection that then ends, each way a connection
  can (its streams reset, closed, reset at TCP, GOAWAY and closed): the
  bridge holds none of their ids once their handlers have ended, whether
  they returned or raised (mojo-http's bridge only: the fixture's
  /bridge-gone counts them).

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
import struct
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
    "h2.websocket.echo", "h2.websocket.scope", "h2.websocket.deny", "h2.websocket.reset_forgotten",
    "h2.websocket.left_forgotten.returned", "h2.websocket.left_forgotten.raised",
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
    websockets(r, c, seen)
    left_forgotten(r, c, base)
    c.close()


def ws_frame(op, payload):
    """A masked WebSocket frame (a client's: RFC 6455 5.3), under 64 KiB."""
    mask = os.urandom(4)
    n = len(payload)
    head = bytes([0x80 | op, 0x80 | n]) if n < 126 else bytes([0x80 | op, 0x80 | 126]) + struct.pack("!H", n)
    return head + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload))


def ws_open(c, path, fields=()):
    """An extended CONNECT for a WebSocket: its stream, once the answer's
    fields are in."""
    sid = c.send(path, [(":protocol", "websocket"), ("sec-websocket-version", "13")] + list(fields), end=False,
                 method="CONNECT")
    c.streams[sid]["pos"] = 0
    while not c.streams[sid]["headers"] and not c.streams[sid]["done"]:
        c._one()
    return sid


def ws_read(c, sid):
    """The next frame the server sent on `sid` (opcode, payload), or None
    once the stream is over."""
    s = c.streams[sid]
    while True:
        b, p = s["body"], s["pos"]
        if len(b) - p >= 2:
            n, h = b[p + 1] & 0x7F, 2
            if n == 126 and len(b) - p >= 4:
                n, h = struct.unpack("!H", b[p + 2:p + 4])[0], 4
            if n < 126 or h == 4:
                if len(b) - p >= h + n:
                    s["pos"] = p + h + n
                    return b[p] & 0x0F, b[p + h:p + h + n]
        if s["done"]:
            return None
        c._one()


def websockets(r, c, seen):
    """WebSockets over HTTP/2: the same application, through the extended
    CONNECT (the bridge sees `is_websocket`, as for an HTTP/1.1 upgrade)."""
    with r.guard("h2.websocket.echo"):
        sid = ws_open(c, "/ws/echo/h2ws?protocol=chat", [("sec-websocket-protocol", "chat")])
        fields = dict(c.streams[sid]["headers"])
        c.sock.sendall(_data(sid, ws_frame(1, "héllo".encode())))
        echo = ws_read(c, sid)
        c.sock.sendall(_data(sid, ws_frame(8, struct.pack("!H", 1000) + b"bye")))
        close = ws_read(c, sid)
        c.sock.sendall(_data(sid, b"", end=True))
        while not c.streams[sid]["done"]:
            c._one()
        got = seen("h2ws", 1.0)
        r.check("h2.websocket.echo", fields.get(":status") == "200" and fields.get("sec-websocket-protocol") == "chat"
                and echo == (1, "héllo".encode()) and close is not None and close[1][:2] == struct.pack("!H", 1000)
                and got == [1000, "bye"], f"{fields} {echo} {close} {got}")
    with r.guard("h2.websocket.scope"):
        sid = ws_open(c, "/ws/scope")
        got = ws_read(c, sid)
        scope = json.loads(got[1]) if got and got[0] == 1 else {}
        c.sock.sendall(_data(sid, ws_frame(8, struct.pack("!H", 1000)), end=True))
        r.check("h2.websocket.scope", scope.get("type") == "websocket" and scope.get("http_version") == "2"
                and scope.get("scheme") == ("wss" if c.scheme == "https" else "ws") and scope.get("path") == "/ws/scope",
                str(scope))
    with r.guard("h2.websocket.deny"):
        sid = ws_open(c, "/ws/deny")
        r.check("h2.websocket.deny", dict(c.streams[sid]["headers"]).get(":status") == "403",
                str(c.streams[sid]["headers"]))
    # WebSockets reset after the accept are over for the application
    # (websocket.disconnect) and for the server: the requests that come
    # next, as many at a time and more, twice, are all answered. (Each was
    # taken for one of the clients that left, and answered 500.)
    with r.guard("h2.websocket.reset_forgotten"):
        sids = [ws_open(c, "/ws/echo/h2reset%d" % k) for k in range(16)]
        accepted = [dict(c.streams[sid]["headers"]).get(":status") for sid in sids]
        for sid in sids:
            c.reset(sid)
        statuses, ended = [], None
        deadline = time.time() + 2.0
        while ended is None and time.time() < deadline:
            fields, body = c.get("/seen/h2reset15")
            statuses.append(dict(fields).get(":status"))
            if statuses[-1] == "200":
                ended = json.loads(body)["seen"]
            if ended is None:
                time.sleep(0.02)
        for _ in range(2):
            burst = [c.send("/seen/h2reset0") for _ in range(32)]
            statuses += [dict(c.wait(sid)[0]).get(":status") for sid in burst]
        counts = {status: statuses.count(status) for status in sorted(set(statuses), key=str)}
        r.check("h2.websocket.reset_forgotten", accepted == ["200"] * 16 and ended is not None and list(counts) == ["200"],
                f"accepted {accepted.count('200')} of 16, the last one's end {ended}, then answers {counts}")


WAYS = ("streams reset", "closed", "reset", "GOAWAY(NO_ERROR) and closed", "GOAWAY(PROTOCOL_ERROR) and closed")


def _leave(other, sids, way):
    """End `other`'s WebSockets `sids` the given way; True if the
    connection is still there."""
    import socket

    if way == "streams reset":
        for sid in sids:
            other.reset(sid)
        return True
    if way == "reset":
        other.sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    if way.startswith("GOAWAY"):
        other.goaway(1 if "PROTOCOL_ERROR" in way else 0)
        time.sleep(0.1)
    other.close()
    return False


def left_forgotten(r, c, base):
    """The bridge keeps the id of a request the server let go of until
    Python has let go of it too, and an id is the request's address: one
    kept after its WebSocket was over made the next request at that address
    one whose client had left (a 500, or a handler never run). So the ids
    are counted, which doesn't wait for an address to come round again:
    none is held once the handlers have ended, and the request that asks is
    answered 200 itself.

    A WebSocket's id is let go where its handler returned and where it
    raised; a case for each. (The bridge also lets go at a streamed
    response's last piece. No request gets there with its id held: send()
    raises for a client that left before it hands a piece over, so that
    call has no case here, and none could tell it from its absence.)"""

    def ask(path):
        fields, body = c.get(path)
        status = dict(fields).get(":status")
        return status, json.loads(body) if status == "200" else {}

    for case, route in (("returned", "/ws/echo/"), ("raised", "/ws/raise-at-disconnect/")):
        name = "h2.websocket.left_forgotten." + case
        with r.guard(name):
            status, before = ask("/bridge-gone")
            if status == "200" and not before["native"]:
                r.unsupported(name, "the count is of mojo-http's bridge")
                continue
            ok = status == "200" and before["bridges"] >= 1 and before["gone"] == 0
            got = [f"before: {status} {before}"]
            for n, way in enumerate(WAYS):
                other = Client(base)
                names = ["h2left_%s_%d_%d" % (case, n, k) for k in range(8)]
                sids = [ws_open(other, route + each) for each in names]
                accepted = [dict(other.streams[sid]["headers"]).get(":status") for sid in sids].count("200")
                kept = _leave(other, sids, way)
                # Every handler has ended; then one question.
                ended, answers = 0, []
                deadline = time.time() + 3.0
                for each in names:
                    while True:
                        status, body = ask("/seen/" + each)
                        answers.append(status)
                        if body.get("seen") is not None or time.time() >= deadline:
                            break
                        time.sleep(0.02)
                    ended += body.get("seen") is not None
                status, after = ask("/bridge-gone")
                if kept:
                    other.close()
                ok = (ok and accepted == 8 and ended == 8 and set(answers) == {"200"} and status == "200"
                      and after["bridges"] >= 1 and after["gone"] == 0)
                got.append(f"{way}: accepted {accepted}, ended {ended}, answered {status}, gone {after.get('gone')}")
            r.check(name, ok, "; ".join(got), {"counts": got})


def _data(sid, payload, end=False):
    from hyperframe.frame import DataFrame

    f = DataFrame(sid, payload)
    if end:
        f.flags.add("END_STREAM")
    return f.serialize()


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
