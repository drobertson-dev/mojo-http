#!/usr/bin/env python3
"""The ASGI bridge over HTTP/2, against tests/asgi/asgi_app.py, with a small
client that sends exactly the fields it is given (no client-side cookie
joining or splitting):

- the shared Cookie cases (tests/compat/h2-cookie-cases.json): each sent
  twice on one connection, the scope's headers compared;
- the Host made from :authority, first;
- repeated Set-Cookie fields in a response, kept apart;
- a stream reset: only that request's receive() says http.disconnect, as
  seen from further streams on the same connection.

    python3 tests/asgi/h2_asgi_check.py http://127.0.0.1:8000    # h2c, prior knowledge
    python3 tests/asgi/h2_asgi_check.py https://127.0.0.1:8443   # TLS, ALPN h2

Needs hyperframe and hpack; without them every case is not_run. Results
follow tests/asgi/results.py (--json PATH writes them).
"""

import json
import os
import socket
import ssl
import sys
import time
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # run with -I, which leaves it out

from results import Results  # noqa: E402

CASES = os.path.join(HERE, "..", "compat", "h2-cookie-cases.json")
NAMES = ["h2.cookie." + c["name"] for c in json.load(open(CASES))] + [
    "h2.host_first", "h2.set_cookie_repeated", "h2.reset_isolation",
]


class Client:
    """One HTTP/2 connection: requests on odd streams, frames read until
    each stream ends."""

    def __init__(self, base):
        from hpack import Decoder, Encoder
        from hyperframe.frame import SettingsFrame

        u = urllib.parse.urlsplit(base)
        raw = socket.create_connection((u.hostname, u.port), timeout=10)
        if u.scheme == "https":
            context = ssl.create_default_context()
            context.check_hostname = False
            context.verify_mode = ssl.CERT_NONE
            context.set_alpn_protocols(["h2"])
            raw = context.wrap_socket(raw, server_hostname="example.test")
            if raw.selected_alpn_protocol() != "h2":
                raise RuntimeError("ALPN chose " + str(raw.selected_alpn_protocol()))
        self.sock = raw
        self.encoder = Encoder()
        self.decoder = Decoder()
        self.next_id = 1
        self.streams = {}
        self.sock.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + SettingsFrame(0).serialize())

    def _read(self, n):
        out = b""
        while len(out) < n:
            chunk = self.sock.recv(n - len(out))
            if not chunk:
                raise ConnectionError("the server closed the connection")
            out += chunk
        return out

    def _frame(self):
        from hyperframe.frame import Frame

        frame, length = Frame.parse_frame_header(memoryview(self._read(9)))
        frame.parse_body(memoryview(self._read(length)))
        return frame

    def send(self, path, fields=(), end=True):
        from hyperframe.frame import HeadersFrame

        sid = self.next_id
        self.next_id += 2
        block = self.encoder.encode(
            [(":method", "GET"), (":scheme", "http"), (":path", path), (":authority", "x")] + list(fields),
            huffman=False,
        )
        h = HeadersFrame(sid, block)
        h.flags.add("END_HEADERS")
        if end:
            h.flags.add("END_STREAM")
        self.sock.sendall(h.serialize())
        self.streams[sid] = {"headers": [], "body": b"", "done": False, "reset": False}
        return sid

    def reset(self, sid):
        from hyperframe.frame import RstStreamFrame

        self.sock.sendall(RstStreamFrame(sid, error_code=8).serialize())  # CANCEL
        self.streams[sid]["done"] = True

    def wait(self, sid):
        """Read frames until stream `sid` ends; its (headers, body)."""
        from hyperframe.frame import (
            DataFrame, GoAwayFrame, HeadersFrame, PingFrame, RstStreamFrame, SettingsFrame, WindowUpdateFrame,
            ContinuationFrame,
        )

        block = {}
        while not self.streams[sid]["done"]:
            f = self._frame()
            if isinstance(f, SettingsFrame) and "ACK" not in f.flags:
                ack = SettingsFrame(0)
                ack.flags.add("ACK")
                self.sock.sendall(ack.serialize())
            elif isinstance(f, PingFrame) and "ACK" not in f.flags:
                pong = PingFrame(0, f.opaque_data)
                pong.flags.add("ACK")
                self.sock.sendall(pong.serialize())
            elif isinstance(f, GoAwayFrame):
                raise ConnectionError("GOAWAY " + str(f.error_code))
            elif isinstance(f, (HeadersFrame, ContinuationFrame)) and f.stream_id in self.streams:
                block[f.stream_id] = block.get(f.stream_id, b"") + f.data
                if "END_HEADERS" in f.flags:
                    self.streams[f.stream_id]["headers"] += [
                        (bytes(n).decode(), bytes(v).decode()) for n, v in self.decoder.decode(block.pop(f.stream_id), raw=True)
                    ]
                if "END_STREAM" in f.flags:
                    self.streams[f.stream_id]["done"] = True
            elif isinstance(f, DataFrame) and f.stream_id in self.streams:
                self.streams[f.stream_id]["body"] += f.data
                if f.flow_controlled_length:
                    for target in (0, f.stream_id):
                        self.sock.sendall(WindowUpdateFrame(target, window_increment=f.flow_controlled_length).serialize())
                if "END_STREAM" in f.flags:
                    self.streams[f.stream_id]["done"] = True
            elif isinstance(f, RstStreamFrame) and f.stream_id in self.streams:
                self.streams[f.stream_id]["done"] = True
                self.streams[f.stream_id]["reset"] = True
            elif isinstance(f, WindowUpdateFrame):
                pass
        s = self.streams[sid]
        return s["headers"], s["body"]

    def get(self, path, fields=()):
        return self.wait(self.send(path, fields))

    def close(self):
        self.sock.close()


def main():
    base = sys.argv[1]
    r = Results("h2_asgi_check")
    try:
        import hpack  # noqa: F401
        import hyperframe  # noqa: F401
    except ImportError:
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
    c.close()
    return r.finish()


if __name__ == "__main__":
    sys.exit(main())
