"""HTTP/2 behaviour checks against tests/h2/h2_server.mojo, with a client
made of raw frames (hyperframe) and HPACK (hpack, from python-hyper), so
each check controls exactly what is sent: windows, resets, malformed
requests, floods. h2spec covers the RFC's MUST rules; these check what
h2spec can't see (exact error codes, limits, timeouts, producers).

    python3 h2_check.py PORT [--tls] [name-filter]
"""

import json
import os
import socket
import ssl
import sys
import tempfile
from pathlib import Path
import time

import hpack
from hyperframe.frame import (
    ContinuationFrame,
    DataFrame,
    Frame,
    GoAwayFrame,
    HeadersFrame,
    PingFrame,
    RstStreamFrame,
    SettingsFrame,
    WindowUpdateFrame,
)

PREFACE = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
PATTERN = b"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ+/"
NO_ERROR, PROTOCOL_ERROR, FLOW_CONTROL_ERROR, STREAM_CLOSED, FRAME_SIZE_ERROR = 0, 1, 3, 5, 6
REFUSED_STREAM, CANCEL, COMPRESSION_ERROR, ENHANCE_YOUR_CALM = 7, 8, 9, 11


def pattern(n):
    return (PATTERN * (n // 64 + 1))[:n]


class Closed(Exception):
    pass


class Client:
    def __init__(self, port, tls, settings=None, window=None, auto_window=True):
        raw = socket.create_connection(("127.0.0.1", port), timeout=5)
        if tls:
            ctx = ssl.create_default_context()
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
            ctx.set_alpn_protocols(["h2"])
            raw = ctx.wrap_socket(raw, server_hostname="example.test")
            assert raw.selected_alpn_protocol() == "h2", raw.selected_alpn_protocol()
        self.sock = raw
        self.enc = hpack.Encoder()
        self.dec = hpack.Decoder()
        self.buf = b""
        self.auto_window = auto_window
        self.server_settings = {}
        self.goaway = None
        self.eof = False
        self.window_s = {}
        self.window_c = 65535
        self.answered = {}
        self.pending, self.pending_frame = b"", None
        s = SettingsFrame(0)
        for k, v in (settings or {}).items():
            s.settings[k] = v
        self.send(PREFACE, s)
        if window:
            self.send(WindowUpdateFrame(0, window))

    def send(self, *items):
        data = b"".join(i if isinstance(i, bytes) else i.serialize() for i in items)
        self.sock.sendall(data)

    def send_flood(self, *items):
        """Send what the server may stop reading partway (it then closes)."""
        try:
            self.send(*items)
        except OSError:
            pass

    def headers(self, sid, path="/", method="GET", extra=(), end=True, raw_list=None):
        if raw_list is None:
            raw_list = [(":method", method), (":scheme", "https"), (":authority", "example.test"), (":path", path)]
            raw_list += list(extra)
        f = HeadersFrame(sid, self.enc.encode(raw_list))
        f.flags.add("END_HEADERS")
        if end:
            f.flags.add("END_STREAM")
        return f

    def decode(self, block):
        """A header block's fields, as text: bytes as Latin-1, so a value
        that isn't UTF-8 (obs-text) comes through whole."""
        return [(k.decode("latin-1"), v.decode("latin-1")) for k, v in self.dec.decode(block, raw=True)]

    def frame(self, timeout=5):
        """The next frame (SETTINGS and PINGs answered, DATA acknowledged
        if auto_window); None on timeout; raises Closed at EOF."""
        deadline = time.time() + timeout
        while True:
            if len(self.buf) >= 9:
                f, length = Frame.parse_frame_header(memoryview(self.buf[:9]))
                if len(self.buf) >= 9 + length:
                    f.parse_body(memoryview(self.buf[9 : 9 + length]))
                    self.buf = self.buf[9 + length :]
                    if isinstance(f, SettingsFrame) and "ACK" not in f.flags:
                        self.server_settings.update(f.settings)
                        self.send(SettingsFrame(0, flags=["ACK"]))
                    if isinstance(f, DataFrame) and self.auto_window and f.flow_controlled_length:
                        self.send(
                            WindowUpdateFrame(0, f.flow_controlled_length),
                            WindowUpdateFrame(f.stream_id, f.flow_controlled_length),
                        )
                    if isinstance(f, GoAwayFrame):
                        self.goaway = f
                    # Every header block is decoded here, in order: the
                    # server's HPACK dynamic table depends on it. A block's
                    # fields go on its last frame (and its HEADERS frame).
                    if isinstance(f, HeadersFrame):
                        if "END_HEADERS" in f.flags:
                            f.fields = self.decode(f.data)
                        else:
                            self.pending, self.pending_frame = f.data, f
                    elif isinstance(f, ContinuationFrame):
                        self.pending += f.data
                        if "END_HEADERS" in f.flags:
                            f.fields = self.decode(self.pending)
                            self.pending_frame.fields = f.fields
                    if isinstance(f, WindowUpdateFrame):
                        if f.stream_id == 0:
                            self.window_c += f.window_increment
                        else:
                            self.window_s[f.stream_id] = self.window_s.get(f.stream_id, 65535) + f.window_increment
                    return f
            left = deadline - time.time()
            if left <= 0:
                return None
            self.sock.settimeout(left)
            try:
                chunk = self.sock.recv(65536)
            except socket.timeout:
                return None
            except (ConnectionResetError, ssl.SSLError):
                chunk = b""
            if not chunk:
                self.eof = True
                raise Closed()
            self.buf += chunk

    def response(self, sid, timeout=5):
        """Collect stream `sid`: {status, headers, body, rst, trailers}."""
        r = {"status": None, "headers": [], "body": b"", "rst": None, "frames": []}
        deadline = time.time() + timeout
        while time.time() < deadline:
            f = self.frame(deadline - time.time())
            if f is None:
                break
            if f.stream_id != sid:
                continue
            r["frames"].append(f)
            if isinstance(f, HeadersFrame) or isinstance(f, ContinuationFrame):
                block = f.data
                while "END_HEADERS" not in f.flags:
                    f = self.frame(deadline - time.time())
                    assert isinstance(f, ContinuationFrame) and f.stream_id == sid, f
                    r["frames"].append(f)
                    block += f.data
                fields = f.fields
                if r["status"] is None:
                    r["status"] = int(dict(fields)[":status"])
                    r["headers"] = fields
                if "END_STREAM" in r["frames"][-1].flags or "END_STREAM" in f.flags:
                    return r
            elif isinstance(f, DataFrame):
                r["body"] += f.data
                if "END_STREAM" in f.flags:
                    return r
            elif isinstance(f, RstStreamFrame):
                r["rst"] = f.error_code
                return r
        r["timeout"] = True
        return r

    def responses(self, ids, timeout=5):
        """Statuses (or ("rst", code)) of several streams, in any order."""
        out = {}
        deadline = time.time() + timeout
        while len(out) < len(ids) and time.time() < deadline:
            f = self.frame(deadline - time.time())
            if f is None:
                break
            if f.stream_id not in ids:
                continue
            if isinstance(f, HeadersFrame):
                assert "END_HEADERS" in f.flags  # our pages' heads fit a frame
                fields = dict(f.fields)
                out.setdefault(f.stream_id, int(fields[":status"]))
            elif isinstance(f, RstStreamFrame):
                out.setdefault(f.stream_id, ("rst", f.error_code))
        return out

    def until(self, pred, timeout=5):
        """Read frames until pred(frame) holds: that frame, None on timeout
        or EOF."""
        deadline = time.time() + timeout
        try:
            while time.time() < deadline:
                f = self.frame(deadline - time.time())
                if f is None:
                    return None
                if pred(f):
                    return f
        except Closed:
            return None
        return None

    def goaway_code(self, timeout=5):
        if self.goaway is None:
            self.until(lambda f: isinstance(f, GoAwayFrame), timeout)
        return None if self.goaway is None else self.goaway.error_code

    def close(self):
        self.sock.close()


def header(r, name):
    for k, v in r["headers"]:
        if k == name:
            return v
    return None


def get(c, sid, path, **kw):
    c.send(c.headers(sid, path, **kw))
    return c.response(sid)


# --------------------------------------------------------------------------

CHECKS = []


def check(fn):
    CHECKS.append(fn)
    return fn


@check
def basic(port, tls):
    c = Client(port, tls)
    r = get(c, 1, "/")
    assert r["status"] == 200 and r["body"] == b"Hello, World!", r
    assert header(r, "content-length") == "13" and header(r, "content-type") == "text/plain", r["headers"]
    assert header(r, "date") is not None
    assert c.server_settings.get(3) == 100, c.server_settings  # MAX_CONCURRENT_STREAMS
    r = get(c, 3, "/info?x=1")
    assert r["body"].startswith(b"h2=True method=GET target=/info?x=1 body=0"), r["body"]


@check
def multiplexed(port, tls):
    c = Client(port, tls)
    ids = list(range(1, 100, 2))
    c.send(*[c.headers(i, "/big?n=%d" % (1000 * k)) for k, i in enumerate(ids)])
    bodies = {i: b"" for i in ids}
    done = set()
    while len(done) < len(ids):
        f = c.frame()
        assert f is not None, "timed out with %d done" % len(done)
        if isinstance(f, DataFrame):
            bodies[f.stream_id] += f.data
            if "END_STREAM" in f.flags:
                done.add(f.stream_id)
        elif isinstance(f, HeadersFrame):
            pass  # decoded by the client
            if "END_STREAM" in f.flags:
                done.add(f.stream_id)
    for k, i in enumerate(ids):
        assert bodies[i] == pattern(1000 * k), (i, len(bodies[i]))


@check
def large_upload_and_download(port, tls):
    c = Client(port, tls)
    body = bytes(range(256)) * 3500  # 896,000 bytes
    c.send(c.headers(1, "/echo", "POST", [("content-length", str(len(body)))], end=False))
    # Send within the server's windows: 65,535 per stream until it opens more.
    sent, window_s, window_c = 0, 65535, 65535
    while sent < len(body):
        n = min(16384, len(body) - sent, window_s, window_c)
        if n > 0:
            f = DataFrame(1, body[sent : sent + n])
            if sent + n == len(body):
                f.flags.add("END_STREAM")
            c.send(f)
            sent += n
            window_s -= n
            window_c -= n
            continue
        f = c.frame()
        assert f is not None, "no WINDOW_UPDATE after %d bytes" % sent
        if isinstance(f, WindowUpdateFrame):
            if f.stream_id == 0:
                window_c += f.window_increment
            elif f.stream_id == 1:
                window_s += f.window_increment
    r = c.response(1, timeout=10)
    assert r["status"] == 200 and r["body"] == body, (r["status"], len(r["body"]))
    assert header(r, "x-body-len") == str(len(body))


@check
def small_client_window(port, tls):
    # INITIAL_WINDOW_SIZE 1000: DATA never exceeds what was granted.
    c = Client(port, tls, settings={4: 1000}, auto_window=False)
    c.send(c.headers(1, "/big?n=20000"))
    got, granted = b"", 1000
    while True:
        f = c.frame()
        assert f is not None, "stalled at %d" % len(got)
        if isinstance(f, HeadersFrame):
            pass  # decoded by the client
        if isinstance(f, DataFrame):
            got += f.data
            assert len(got) <= granted, (len(got), granted)
            if "END_STREAM" in f.flags:
                break
            if len(got) == granted:
                c.send(WindowUpdateFrame(1, 3000))
                granted += 3000
    assert got == pattern(20000)


@check
def response_continuation(port, tls):
    # 200 fields of ~110 bytes: the block needs CONTINUATION frames.
    c = Client(port, tls)
    r = get(c, 1, "/headers?n=200")
    assert r["status"] == 200 and r["body"] == b"headers", r["status"]
    assert any(isinstance(f, ContinuationFrame) for f in r["frames"])
    assert header(r, "x-h-199") == pattern(100).decode()


@check
def request_continuation(port, tls):
    c = Client(port, tls)
    block = c.enc.encode(
        [(":method", "GET"), (":scheme", "https"), (":authority", "a"), (":path", "/info"), ("x-big", "y" * 12000)]
    )
    h = HeadersFrame(1, block[:100], flags=["END_STREAM"])
    c1 = ContinuationFrame(1, block[100:6000])
    c2 = ContinuationFrame(1, block[6000:], flags=["END_HEADERS"])
    c.send(h, c1, c2)
    r = c.response(1)
    assert r["status"] == 200 and b"headers=2" in r["body"], r  # x-big and host


@check
def host_and_cookies(port, tls):
    c = Client(port, tls)
    r = get(c, 1, "/req-header?name=host")
    assert r["body"] == b"example.test", r["body"]
    r = get(c, 3, "/req-header?name=cookie", extra=[("cookie", "a=1"), ("x-other", "o"), ("cookie", "b=2")])
    assert r["body"] == b"a=1; b=2", r["body"]
    # They are joined in the buffer they were decoded into; large ones outgrow
    # it while that happens.
    for sid, (n, size) in ((5, (4, 900)), (7, (12, 1200)), (9, (3, 1900))):
        cookies = ["k%d=%s" % (k, chr(97 + k) * size) for k in range(n)]
        r = get(c, sid, "/req-header?name=cookie", extra=[("cookie", v) for v in cookies])
        assert r["body"] == "; ".join(cookies).encode(), (n, size, len(r["body"]))


@check
def head_204_304(port, tls):
    c = Client(port, tls)
    r = get(c, 1, "/big?n=5000", method="HEAD")
    assert r["status"] == 200 and r["body"] == b"" and header(r, "content-length") == "5000", r
    assert "END_STREAM" in r["frames"][0].flags
    for sid, code in ((3, 204), (5, 304)):
        r = get(c, sid, "/status?code=%d" % code)
        assert r["status"] == code and r["body"] == b"" and header(r, "content-length") is None, r
    r = get(c, 7, "/status?code=418")
    assert r["status"] == 418 and r["body"] == b"s"
    # Methods are case-sensitive: "head" is not HEAD, and its answer has its body.
    r = get(c, 9, "/big?n=5000", method="head")
    assert r["status"] == 200 and len(r["body"]) == 5000 and header(r, "content-length") == "5000", (r["status"], len(r["body"]))


@check
def connection_specific_response_fields(port, tls):
    c = Client(port, tls)
    r = get(c, 1, "/conn-headers")
    names = [k for k, _ in r["headers"]]
    for bad in ("connection", "keep-alive", "transfer-encoding", "upgrade", "proxy-connection"):
        assert bad not in names, names
    assert header(r, "x-mixed-case") is None, r["headers"]  # outer spaces: refused (header-values.json)


@check
def too_large_header_list(port, tls):
    # Past max_head (16 KiB): 431 on the stream, and the connection lives.
    c = Client(port, tls)
    c.send(c.headers(1, "/", extra=[("x-a", "a" * 9000), ("x-b", "b" * 9000)]))
    r = c.response(1)
    assert r["status"] == 431, r
    r = get(c, 3, "/")
    assert r["status"] == 200


@check
def body_too_large(port, tls):
    c = Client(port, tls)
    # Declared too large: answered at once, the stream reset with NO_ERROR.
    c.send(c.headers(1, "/echo", "POST", [("content-length", "2000000")], end=False))
    r = c.response(1)
    assert r["status"] == 413, r
    f = c.until(lambda f: isinstance(f, RstStreamFrame) and f.stream_id == 1)
    assert f is not None and f.error_code == NO_ERROR
    # Undeclared: 413 once the body passes max_body (1 MiB), sent within
    # the windows the server opens.
    c.send(c.headers(3, "/echo", "POST", end=False))
    sent, status, window = 0, None, 65535
    while sent < 1100000 and status is None:
        n = min(16384, window)
        if n > 0:
            c.send(DataFrame(3, b"z" * n))
            sent += n
            window -= n
        f = c.frame(0.001 if window > 0 else 1)
        while f is not None:
            if isinstance(f, WindowUpdateFrame) and f.stream_id == 3:
                window += f.window_increment
            if isinstance(f, HeadersFrame) and f.stream_id == 3:
                status = int(dict(f.fields)[":status"])
            f = c.frame(0.001)
    assert status == 413 and sent > 1048576, (sent, status)
    r = get(c, 5, "/")
    assert r["status"] == 200


@check
def body_budget(port, tls):
    # Five 700 kB uploads at once on one connection (3.5 MB, past the 2 MiB
    # body budget): past the budget only the oldest request gets window, so
    # they complete one after another instead of stalling each other.
    c = Client(port, tls)
    ids = [1, 3, 5, 7, 9]
    size = 700000
    c.send(*[c.headers(i, "/echo", "POST", [("content-length", str(size))], end=False) for i in ids])
    window = {i: 65535 for i in ids}
    left = {i: size for i in ids}
    conn_window = 65535
    status, echoed = {}, {i: 0 for i in ids}
    deadline = time.time() + 20
    while len(status) < len(ids) or sum(echoed.values()) < size * len(ids):
        assert time.time() < deadline, (status, left, echoed)
        moved = False
        for i in ids:
            n = min(16384, window[i], left[i], conn_window)
            if n > 0:
                f = DataFrame(i, b"u" * n)
                left[i] -= n
                if left[i] == 0:
                    f.flags.add("END_STREAM")
                c.send(f)
                window[i] -= n
                conn_window -= n
                moved = True
        f = c.frame(0.001 if moved else 0.2)
        while f is not None:
            if isinstance(f, WindowUpdateFrame):
                if f.stream_id == 0:
                    conn_window += f.window_increment
                elif f.stream_id in window:
                    window[f.stream_id] += f.window_increment
            elif isinstance(f, HeadersFrame) and f.stream_id in window:
                fields = dict(f.fields)
                status[f.stream_id] = (int(fields[":status"]), fields.get("x-body-len"))
            elif isinstance(f, DataFrame) and f.stream_id in window:
                echoed[f.stream_id] += len(f.data)
            elif isinstance(f, RstStreamFrame):
                raise AssertionError(("reset", f.stream_id, f.error_code))
            f = c.frame(0.001)
    assert status == {i: (200, str(size)) for i in ids}, status
    r = get(c, 11, "/")
    assert r["status"] == 200


@check
def content_length_mismatch(port, tls):
    c = Client(port, tls)
    c.send(c.headers(1, "/echo", "POST", [("content-length", "10")], end=False), DataFrame(1, b"abc", flags=["END_STREAM"]))
    r = c.response(1)
    assert r["rst"] == PROTOCOL_ERROR, r


@check
def trailers(port, tls):
    c = Client(port, tls)
    c.send(c.headers(1, "/echo", "POST", end=False), DataFrame(1, b"payload"))
    t = HeadersFrame(1, c.enc.encode([("x-checksum", "1234")]), flags=["END_HEADERS", "END_STREAM"])
    c.send(t)
    r = c.response(1)
    assert r["status"] == 200 and r["body"] == b"payload", r


@check
def malformed_requests(port, tls):
    c = Client(port, tls)
    cases = [
        [(":method", "GET"), (":scheme", "https"), (":path", "/"), ("Upper", "x")],
        [(":method", "GET"), (":scheme", "https"), (":path", "/"), ("connection", "close")],
        [(":method", "GET"), (":scheme", "https"), (":path", "/"), ("te", "gzip")],
        [(":method", "GET"), (":scheme", "https")],
        [(":method", "GET"), (":scheme", "https"), (":path", "/"), (":path", "/")],
        [(":method", "GET"), ("x", "y"), (":scheme", "https"), (":path", "/")],
        [(":method", "GET"), (":scheme", "https"), (":path", "/"), ("x", " leading")],
        # An :authority or a host that is no host and port (RFC 9110 7.2).
        [(":method", "GET"), (":scheme", "https"), (":authority", "one two"), (":path", "/")],
        [(":method", "GET"), (":scheme", "https"), (":authority", "user@example.test"), (":path", "/")],
        [(":method", "GET"), (":scheme", "https"), (":authority", "example.test:bad"), (":path", "/")],
        [(":method", "GET"), (":scheme", "https"), (":authority", "[::1"), (":path", "/")],
        [(":method", "GET"), (":scheme", "https"), (":authority", ""), (":path", "/")],
        [(":method", "GET"), (":scheme", "https"), (":path", "/"), ("host", "example.test/path")],
        # Nor is a host whose IP literal holds what no address does: a field
        # value's bytes are any bytes (RFC 9110 5.5).
        [(":method", "GET"), (":scheme", "https"), (":path", "/"), ("host", b"[\x80.]")],
        [(":method", "GET"), (":scheme", "https"), (":path", "/"), ("host", b"[::\xbf.1]:443")],
        # A :method that is no token (RFC 9110 9.1). Whatever forwards the
        # request writes it into an HTTP/1.1 request line.
        [(":method", "G ET"), (":scheme", "https"), (":path", "/")],
        [(":method", "GET /x HTTP/1.1\r\nHost: other.test\r\n\r\nGET"), (":scheme", "https"), (":path", "/")],
        [(":method", "GET\t"), (":scheme", "https"), (":path", "/")],
        [(":method", "GE\x00T"), (":scheme", "https"), (":path", "/")],
        [(":method", "GET@"), (":scheme", "https"), (":path", "/")],
        [(":method", "G\u00c9T"), (":scheme", "https"), (":path", "/")],
        [(":method", ""), (":scheme", "https"), (":path", "/")],
        # A Host that names another host than :authority, or a second Host
        # (RFC 9113 8.3.1; RFC 9112 3.2).
        [(":method", "GET"), (":scheme", "https"), (":authority", "example.test"), (":path", "/"), ("host", "other.test")],
        [(":method", "GET"), (":scheme", "https"), (":authority", "example.test"), (":path", "/"), ("host", "example.test:8443")],
        [(":method", "GET"), (":scheme", "https"), (":path", "/"), ("host", "example.test"), ("host", "example.test")],
    ]
    sid = 1
    for fields in cases:
        c.send(c.headers(sid, raw_list=fields))
        r = c.response(sid)
        assert r["rst"] == PROTOCOL_ERROR, (fields, r)
        sid += 2
    r = get(c, sid, "/")
    assert r["status"] == 200
    # The same host in both, whatever its letters' case, is one host.
    r = get(c, sid + 2, "/req-header?name=host", extra=[("host", "EXAMPLE.test")])
    assert r["status"] == 200 and r["body"] == b"EXAMPLE.test", r


@check
def refused_past_concurrency(port, tls):
    c = Client(port, tls)
    # 100 streams left open (no END_STREAM), then one more.
    c.send(*[c.headers(i, "/", end=False) for i in range(1, 202, 2)])
    f = c.until(lambda f: isinstance(f, RstStreamFrame))
    assert f is not None and f.stream_id == 201 and f.error_code == REFUSED_STREAM, f
    # Finishing one makes room.
    c.send(DataFrame(1, b"", flags=["END_STREAM"]))
    r = c.response(1)
    assert r["status"] == 200
    r = get(c, 203, "/")
    assert r["status"] == 200


@check
def rapid_reset(port, tls):
    # Streams opened and reset at once (CVE-2023-44487).
    c = Client(port, tls)
    frames = []
    for i in range(600):
        sid = 1 + 2 * i
        frames += [c.headers(sid, "/", end=False), RstStreamFrame(sid, CANCEL)]
    c.send_flood(*frames)
    assert c.goaway_code() == ENHANCE_YOUR_CALM


def raw_frame(kind, flags, sid, payload=b""):
    """A frame hyperframe would not build (a WINDOW_UPDATE of 0, a
    PRIORITY of four bytes, a stream that depends on itself)."""
    return len(payload).to_bytes(3, "big") + bytes([kind, flags]) + sid.to_bytes(4, "big") + payload


GRPC = (("content-type", "application/grpc"), ("te", "trailers"))
SLEEP_5S = b"\x00\x00\x00\x00\x03\x08\x88\x27"  # test.Check/Sleep's Num{5000}


def asleep(c, sid):
    """A call whose handler sleeps, the request complete: half-closed (remote)."""
    return [c.headers(sid, "/test.Check/Sleep", "POST", extra=GRPC, end=False), DataFrame(sid, SLEEP_5S, flags=["END_STREAM"])]


def reading(path, length=None):
    """A request whose body is still to come (to an async route, its
    handler waiting for it), with a content-length or without."""
    extra = () if length is None else (("content-length", str(length)),)
    return lambda c, sid: [c.headers(sid, path, "POST", extra=extra, end=False)]


def trailer_frame(c, sid, fields, end=True, depends_on=None):
    flags = 0x4 | (0x1 if end else 0) | (0x20 if depends_on is not None else 0)
    priority = b"" if depends_on is None else depends_on.to_bytes(4, "big") + b"\x10"
    return raw_frame(1, flags, sid, priority + c.enc.encode(fields))


# Every way a client's frame makes the server reset a stream: what opens
# the stream, the frame that gets it reset, and the code it is reset with.
# One for each place the server does it, and for each condition where a
# place has several.
PROVOKED = [
    ("window_update_of_zero", asleep, lambda c, sid: raw_frame(8, 0, sid, b"\x00\x00\x00\x00"), PROTOCOL_ERROR),
    ("window_update_past_the_maximum", asleep, lambda c, sid: raw_frame(8, 0, sid, b"\x7f\xff\xff\xff"), FLOW_CONTROL_ERROR),
    ("data_after_end_stream", asleep, lambda c, sid: DataFrame(sid, b"x"), STREAM_CLOSED),
    ("headers_after_end_stream", asleep, lambda c, sid: trailer_frame(c, sid, [("x-t", "1")]), STREAM_CLOSED),
    ("priority_on_itself", asleep, lambda c, sid: raw_frame(2, 0, sid, sid.to_bytes(4, "big") + b"\x10"), PROTOCOL_ERROR),
    ("priority_of_four_bytes", asleep, lambda c, sid: raw_frame(2, 0, sid, b"\x00\x00\x00\x00"), FRAME_SIZE_ERROR),
    ("trailers_without_end_stream", reading("/a/count"), lambda c, sid: trailer_frame(c, sid, [("x-t", "1")], end=False), PROTOCOL_ERROR),
    ("trailers_with_a_pseudo_header", reading("/a/count"), lambda c, sid: trailer_frame(c, sid, [(":path", "/")]), PROTOCOL_ERROR),
    ("trailers_that_depend_on_themselves", reading("/a/count"), lambda c, sid: trailer_frame(c, sid, [("x-t", "1")], depends_on=sid), PROTOCOL_ERROR),
    # The handler reads nothing for half a second: the window is not reopened.
    ("data_past_the_window", reading("/a/slow-count"), lambda c, sid: [DataFrame(sid, bytes(16384))] * 5, FLOW_CONTROL_ERROR),
    ("data_past_content_length", reading("/a/count", 8), lambda c, sid: DataFrame(sid, b"123456789"), PROTOCOL_ERROR),
    ("body_short_of_content_length", reading("/a/count", 8), lambda c, sid: DataFrame(sid, b"123", flags=["END_STREAM"]), PROTOCOL_ERROR),
    ("body_short_of_content_length_no_handler_yet", reading("/echo", 8), lambda c, sid: DataFrame(sid, b"123", flags=["END_STREAM"]), PROTOCOL_ERROR),
    # And requests that are reset as they come, no handler started.
    ("request_that_depends_on_itself", None, lambda c, sid: raw_frame(1, 0x25, sid, sid.to_bytes(4, "big") + b"\x10" + c.enc.encode(
        [(":method", "GET"), (":scheme", "https"), (":authority", "example.test"), (":path", "/")])), PROTOCOL_ERROR),
    ("malformed_request", None, lambda c, sid: c.headers(sid, raw_list=[
        (":method", "G ET"), (":scheme", "https"), (":authority", "example.test"), (":path", "/")]), PROTOCOL_ERROR),
    ("content_length_without_a_body", None, lambda c, sid: c.headers(sid, "/echo", "POST", extra=(("content-length", "8"),)), PROTOCOL_ERROR),
]


def provoked(name, opener, ender, code):
    # Streams the server is made to reset cost what the client's own resets
    # cost (CVE-2025-8671): 256 at once and 128 a second, then GOAWAY
    # (ENHANCE_YOUR_CALM). A hundred streams at a time (the stream limit),
    # each reset by the frame of this case, the next hundred once those
    # are reset. What is counted is the RST_STREAMs with the case's code
    # before the GOAWAY: no fewer than the 256 let by, and no more than
    # the allowance had time to refill. Without the charge there is no
    # GOAWAY and all 600 are reset.
    def run(port, tls):
        c = Client(port, tls)
        sid, resets, others = 1, 0, {}
        started = time.time()
        for batch in range(6):
            frames = []
            for _ in range(100):
                frames += opener(c, sid) if opener else []
                made = ender(c, sid)
                frames += made if isinstance(made, list) else [made]
                sid += 2
            c.send_flood(*frames)
            seen = 0
            while seen < 100 and c.goaway is None:
                f = c.until(lambda f: isinstance(f, (RstStreamFrame, GoAwayFrame)), 5)
                if f is None:
                    break
                if isinstance(f, RstStreamFrame):
                    seen += 1
                    if f.error_code == code:
                        resets += 1
                    else:
                        others[f.error_code] = others.get(f.error_code, 0) + 1
            if c.goaway is not None or seen < 100:
                break
        allowed = 256 + int(128 * (time.time() - started)) + 1
        assert c.goaway_code(1) == ENHANCE_YOUR_CALM, (resets, others, c.goaway)
        assert 256 <= resets <= allowed, (resets, allowed, others)

    run.__name__ = "provoked_resets_" + name
    return run


for _case in PROVOKED:
    check(provoked(*_case))


@check
def resets_at_a_normal_rate(port, tls):
    # 300 cancelled streams over ~3 s stay under the rate.
    c = Client(port, tls)
    for i in range(300):
        sid = 1 + 2 * i
        c.send(c.headers(sid, "/slow"), RstStreamFrame(sid, CANCEL))
        if i % 30 == 29:
            time.sleep(0.3)
    r = get(c, 601, "/")
    assert r["status"] == 200 and c.goaway is None, (r, c.goaway)


@check
def ping_flood(port, tls):
    c = Client(port, tls)
    c.send_flood(*[PingFrame(0, b"%08d" % i) for i in range(3000)])
    assert c.goaway_code(10) == ENHANCE_YOUR_CALM


@check
def ping(port, tls):
    c = Client(port, tls)
    c.send(PingFrame(0, b"12345678"))
    f = c.until(lambda f: isinstance(f, PingFrame))
    assert f is not None and "ACK" in f.flags and f.opaque_data == b"12345678"


@check
def continuation_flood(port, tls):
    c = Client(port, tls)
    block = c.enc.encode([(":method", "GET"), (":scheme", "https"), (":path", "/")])
    frames = [HeadersFrame(1, block)] + [ContinuationFrame(1, b"\x40\x01x\x01y") for _ in range(500)]
    c.send_flood(*frames)
    assert c.goaway_code() == ENHANCE_YOUR_CALM


@check
def table_size_update(port, tls):
    # After SETTINGS_HEADER_TABLE_SIZE changes, the next block starts with a
    # dynamic table size update.
    c = Client(port, tls, settings={1: 0})
    c.send(c.headers(1, "/"))
    f = c.until(lambda f: isinstance(f, HeadersFrame))
    assert f.data[0] & 0xE0 == 0x20, f.data[:4]


@check
def response_fields_indexed(port, tls):
    # Response fields go into the HPACK dynamic table: a repeated response
    # costs a few bytes of header block. The client's decoder must stay in
    # step through eviction (big header sets) and a table size change made
    # mid-connection.
    c = Client(port, tls)
    sizes = []
    dates = []
    for k in range(4):
        sid = 1 + 2 * k
        c.send(c.headers(sid, "/"))
        f = c.until(lambda f: isinstance(f, HeadersFrame) and f.stream_id == sid)
        sizes.append(len(f.data))
        fields = dict(f.fields)
        dates.append(fields["date"])
        assert fields[":status"] == "200" and fields["content-type"] == "text/plain", fields
        c.response(sid)
    # A repeat costs a few bytes, unless the clock reached a new second
    # in between (a new date can't come from the table).
    small = [k for k in range(1, 4) if sizes[k] <= 6]
    assert sizes[0] > 20 and len(small) >= 2, (sizes, dates)
    assert all(sizes[k] <= 6 or dates[k] != dates[k - 1] for k in range(1, 4)), (sizes, dates)
    for k in range(4):  # 40 fields of 100 bytes each: the table churns
        sid = 9 + 2 * k
        r = get(c, sid, "/headers?n=40")
        assert r["status"] == 200 and r["body"] == b"headers" and len(r["headers"]) >= 42, r["status"]
    c.send(SettingsFrame(0, settings={1: 256}))
    r = get(c, 17, "/headers?n=3")
    assert r["status"] == 200 and header(r, "x-h-2") is not None, r
    r = get(c, 19, "/")
    assert r["status"] == 200 and r["body"] == b"Hello, World!", r
    assert c.goaway is None


@check
def alternating_blocks(port, tls):
    # Vary length, then change the field bytes without changing their
    # length. Repeat after a table resize and with indexing disabled.
    c = Client(port, tls, window=262144, auto_window=False)
    sid = 1
    for capacity in (4096, 0, 256, 4096):
        c.send(SettingsFrame(0, settings={1: capacity}))
        for tag in ("red", "tan", "red"):
            for n in [13, 257, 31, 4096, 31, 13, 257] * 2 + list(range(1, 12)):
                r = get(c, sid, f"/tagged?n={n}&tag={tag}")
                assert r["status"] == 200 and r["body"] == pattern(n), r["status"]
                assert header(r, "x-tag") == tag and header(r, "content-length") == str(n), r["headers"]
                sid += 2
        r = get(c, sid, "/")
        assert r["body"] == b"Hello, World!" and header(r, "x-tag") is None, r["headers"]
        sid += 2
    assert c.goaway is None


@check
def cookies_never_indexed(port, tls):
    c = Client(port, tls)
    for sid in (1, 3):
        c.send(c.headers(sid, "/cookie"))
        f = c.until(lambda f: isinstance(f, HeadersFrame) and f.stream_id == sid)
        raw = f.data
        fields = f.fields
        assert ("set-cookie", "session=s3cr3t") in fields, fields
        c.response(sid)
    assert all(e[0] != b"set-cookie" for e in c.dec.header_table.dynamic_entries), "set-cookie indexed"


@check
def stream_producer(port, tls):
    c = Client(port, tls)
    r = get(c, 1, "/stream?n=300&size=4000")
    assert r["status"] == 200 and header(r, "content-length") is None
    assert r["body"] == pattern(4000) * 300, len(r["body"])


@check
def stream_producer_slow_reader(port, tls):
    # A 1 MB stream to a reader granting 8 KB at a time: the producer waits
    # (the connection buffers at most ~64 KB for it), and the bytes all come.
    c = Client(port, tls, settings={4: 8192}, auto_window=False)
    c.send(c.headers(1, "/stream?n=250&size=4000"))
    got = 0
    while True:
        f = c.frame()
        assert f is not None, "stalled at %d" % got
        if isinstance(f, HeadersFrame):
            pass  # decoded by the client
        elif isinstance(f, DataFrame):
            got += len(f.data)
            if "END_STREAM" in f.flags:
                break
            c.send(WindowUpdateFrame(0, len(f.data)), WindowUpdateFrame(1, len(f.data)))
    assert got == 1000000, got


@check
def reset_producer(port, tls):
    c = Client(port, tls)
    c.send(c.headers(1, "/slow"))
    f = c.until(lambda f: isinstance(f, DataFrame) and f.stream_id == 1)
    assert f is not None
    c.send(RstStreamFrame(1, CANCEL))
    time.sleep(0.2)
    r = get(c, 3, "/")
    assert r["status"] == 200


@check
def close_connection(port, tls):
    c = Client(port, tls)
    r = get(c, 1, "/close")
    assert r["status"] == 200 and r["body"] == b"bye"
    assert c.goaway_code() == NO_ERROR
    assert c.goaway.last_stream_id == 1


@check
def frames_after_goaway_ignored(port, tls):
    # After a GOAWAY, a stream the peer opens anyway gets no response and no
    # RST_STREAM: its header block still updates HPACK and its DATA still
    # counts against the connection window (RFC 9113 6.8).
    # Stream 1 (an endless producer) keeps the connection open after the
    # GOAWAY that /close on stream 3 causes.
    c = Client(port, tls)
    c.send(c.headers(1, "/slow"))
    assert c.until(lambda f: isinstance(f, DataFrame) and f.stream_id == 1) is not None
    r = get(c, 3, "/close")
    assert r["status"] == 200, r
    assert c.goaway_code() == NO_ERROR and c.goaway.last_stream_id == 3, c.goaway
    c.send(c.headers(5, "/echo", "POST", end=False), DataFrame(5, b"late", flags=["END_STREAM"]), PingFrame(0, b"pingpong"))
    f = c.until(lambda f: f.stream_id == 5 or isinstance(f, PingFrame))
    assert isinstance(f, PingFrame), f
    c.send(RstStreamFrame(1, CANCEL))


@check
def idle_timeout(port, tls):
    c = Client(port, tls)
    get(c, 1, "/")
    t = time.time()
    assert c.goaway_code(5) == NO_ERROR
    assert 1.5 < time.time() - t < 4, time.time() - t


@check
def request_timeout(port, tls):
    c = Client(port, tls)
    c.send(c.headers(1, "/echo", "POST", end=False))
    r = c.response(1, timeout=5)
    assert r["status"] == 408, r


@check
def stalled_response(port, tls):
    # The client never opens the window: the stream is reset (CANCEL)
    # after the write timeout, and the connection serves others meanwhile.
    c = Client(port, tls, settings={4: 0}, auto_window=False)
    c.send(c.headers(1, "/big?n=1000"))
    f = c.until(lambda f: isinstance(f, RstStreamFrame) and f.stream_id == 1, timeout=5)
    assert f is not None and f.error_code == CANCEL, f


@check
def dribbled_window(port, tls):
    # The client opens the window a byte at a time: each byte goes out, and
    # the stream is reset all the same once the write timeout has passed
    # without a frame's worth having gone (a slow reader is held to a rate).
    c = Client(port, tls, settings={4: 0}, auto_window=False)
    c.send(c.headers(1, "/big?n=1000000"))
    reset = None
    started = time.time()
    while reset is None and time.time() - started < 6:
        c.send(WindowUpdateFrame(1, 1))
        reset = c.until(lambda f: isinstance(f, RstStreamFrame) and f.stream_id == 1, timeout=0.3)
    assert reset is not None and reset.error_code == CANCEL, (reset, time.time() - started)
    # And one that takes a frame's worth each time is no slow reader.
    c = Client(port, tls, settings={4: 0}, auto_window=False)
    c.send(c.headers(1, "/big?n=100000"))
    got = 0
    while got < 100000:
        c.send(WindowUpdateFrame(1, 16384), WindowUpdateFrame(0, 16384))
        time.sleep(0.5)
        while got < 100000:
            f = c.until(lambda f: isinstance(f, (DataFrame, RstStreamFrame)) and f.stream_id == 1, timeout=0.2)
            if f is None:
                break
            assert isinstance(f, DataFrame), f
            got += len(f.data)
    assert got == 100000, got


@check
def blocked_once_then_quiet(port, tls):
    # A streamed response whose first piece is larger than the window
    # (70,000 bytes against 65,535), then nothing for longer than the write
    # timeout, then a last line. The client gives back every byte's window
    # as it comes and so took all there was: the stream is not reset for
    # the quiet that follows.
    c = Client(port, tls)
    c.send(c.headers(1, "/burst?n=70000&quiet=2500"))
    r = c.response(1, timeout=10)
    assert r["rst"] is None and "timeout" not in r, (r["rst"], len(r["body"]))
    assert r["body"] == pattern(70000) + b"end\n", len(r["body"])
    # The same with a window of five bytes and a line every 50 ms: forty
    # lines come, each one stopped by the window on its way.
    c = Client(port, tls, settings={4: 5})
    c.send(c.headers(1, "/slow"))
    lines = 0
    while lines < 40:
        f = c.until(lambda f: isinstance(f, (DataFrame, RstStreamFrame)) and f.stream_id == 1, timeout=5)
        assert isinstance(f, DataFrame), (f, lines)
        lines += f.data.count(b"\n")
    c.send(RstStreamFrame(1, CANCEL))


@check
def dribbled_connection_window(port, tls):
    # The dribble by the connection's window: the streams' own are wide
    # open, the connection's is used up and then opened a byte at a time.
    # The ten responses wait for it together, and all ten are reset.
    n = 10
    c = Client(port, tls, settings={4: 0x7FFFFFFF}, auto_window=False)
    c.send(*[c.headers(1 + 2 * k, "/big?n=200000") for k in range(n)])
    resets, got = {}, 0
    started = time.time()
    while len(resets) < n and time.time() - started < 8:
        c.send(WindowUpdateFrame(0, 1))
        pause = time.time() + 0.3
        while len(resets) < n and time.time() < pause:
            f = c.frame(max(pause - time.time(), 0.001))
            if isinstance(f, DataFrame):
                got += len(f.data)
            elif isinstance(f, RstStreamFrame):
                resets[f.stream_id] = f.error_code
    assert sorted(resets) == [1 + 2 * k for k in range(n)] and set(resets.values()) == {CANCEL}, resets
    assert got < 65535 + 30, got


@check
def slow_connection_keeps_what_it_takes(port, tls):
    # Eight responses share a connection whose window comes back in small
    # pieces: about a frame's worth for four or five of them in a write
    # timeout, and each stream gets its share in turn, less than a frame's
    # worth for any one. It is the connection that is timed: the newest
    # responses, which it did not take enough for, are reset, and the
    # oldest are kept and complete once the window opens.
    n, size = 8, 150000
    c = Client(port, tls, settings={4: 0x7FFFFFFF}, auto_window=False)
    c.send(*[c.headers(1 + 2 * k, "/big?n=%d" % size) for k in range(n)])
    got, resets, done = {}, {}, set()

    def take(f):
        if isinstance(f, DataFrame):
            got[f.stream_id] = got.get(f.stream_id, 0) + len(f.data)
            if "END_STREAM" in f.flags:
                done.add(f.stream_id)
        elif isinstance(f, RstStreamFrame):
            resets[f.stream_id] = f.error_code

    started = time.time()
    while not resets and time.time() - started < 6:
        c.send(WindowUpdateFrame(0, 2048))
        pause = time.time() + 0.04
        while time.time() < pause:
            take(c.frame(max(pause - time.time(), 0.001)))
    c.send(WindowUpdateFrame(0, 1 << 24))
    while len(done) + len(resets) < n:
        f = c.frame(5)
        assert f is not None, (sorted(done), resets)
        take(f)
    assert 1 <= len(resets) < n and set(resets.values()) == {CANCEL}, (sorted(done), resets)
    assert max(done) < min(resets), (sorted(done), resets)
    assert all(got[sid] == size for sid in done), got


@check
def frames_on_closed_streams(port, tls):
    c = Client(port, tls)
    get(c, 1, "/")
    c.send(DataFrame(1, b"late"))
    f = c.until(lambda f: isinstance(f, RstStreamFrame))
    assert f is not None and f.stream_id == 1 and f.error_code == STREAM_CLOSED, f
    # A stream the server reset: frames still in flight are ignored.
    c.send(c.headers(3, "/echo", "POST", [("content-length", "2000000")], end=False))
    c.until(lambda f: isinstance(f, RstStreamFrame) and f.stream_id == 3)
    c.send(DataFrame(3, b"in flight"), PingFrame(0, b"pingpong"))
    f = c.until(lambda f: isinstance(f, (RstStreamFrame, PingFrame)))
    assert isinstance(f, PingFrame), f
    # HEADERS on a closed stream: connection error.
    c.send(c.headers(1, "/"))
    assert c.goaway_code() == STREAM_CLOSED


@check
def resets_remembered(port, tls):
    # Every stream of a full burst of resets is remembered: here all 100
    # concurrent uploads are refused (413, then RST NO_ERROR), and frames
    # the client sent before seeing that, trailers included, are ignored.
    c = Client(port, tls)
    ids = [1 + 2 * i for i in range(100)]
    c.send(*[c.headers(sid, "/echo", "POST", [("content-length", "2000000")], end=False) for sid in ids])
    reset = set()
    while len(reset) < len(ids):
        f = c.until(lambda f: isinstance(f, RstStreamFrame))
        assert f is not None, len(reset)
        reset.add(f.stream_id)
    trailers = HeadersFrame(1, c.enc.encode([("x-checksum", "0")]), flags=["END_HEADERS", "END_STREAM"])
    c.send(trailers, DataFrame(3, b"in flight"), PingFrame(0, b"pingpong"))
    f = c.until(lambda f: isinstance(f, (RstStreamFrame, PingFrame, GoAwayFrame)))
    assert isinstance(f, PingFrame), f
    r = get(c, 201, "/")
    assert r["status"] == 200 and c.goaway is None, (r, c.goaway)


@check
def bad_hpack(port, tls):
    c = Client(port, tls)
    c.send(HeadersFrame(1, b"\x80", flags=["END_HEADERS", "END_STREAM"]))  # index 0
    assert c.goaway_code() == COMPRESSION_ERROR


@check
def window_overflow(port, tls):
    c = Client(port, tls)
    c.send(WindowUpdateFrame(0, 0x7FFFFFFF))
    assert c.goaway_code() == FLOW_CONTROL_ERROR


# Async handlers (h2_server.mojo's /a/ routes) ------------------------------


def acc(data):
    """Length and hash of a body, as h2_server's acc_add computes them."""
    h = 0
    for b in data:
        h = (h * 131 + b) & 0xFFFFFFFFFFFF
    return "%d %d" % (len(data), h)


def upload(c, sid, body, end=True, until=None):
    """Send `body` on `sid` within the windows the server opens; with
    `until`, stop as soon as `until()` holds. Stops too if the server
    answers the stream first (its status goes to c.answered). Bytes sent."""
    sent = 0
    c.window_s.setdefault(sid, 65535)
    while sent < len(body) and sid not in c.answered:
        if until is not None and until():
            break
        n = min(16384, len(body) - sent, c.window_s[sid], c.window_c)
        if n > 0:
            f = DataFrame(sid, body[sent : sent + n])
            if end and sent + n == len(body):
                f.flags.add("END_STREAM")
            c.send(f)
            sent += n
            c.window_s[sid] -= n
            c.window_c -= n
            continue
        f = c.frame(0.05 if until is not None else 5)
        if f is None:
            if until is None:
                raise AssertionError("no WINDOW_UPDATE after %d bytes" % sent)
            continue
        if isinstance(f, HeadersFrame) and f.stream_id == sid:
            c.answered[sid] = int(dict(f.fields)[":status"])
    return sent


@check
def async_responses(port, tls):
    c = Client(port, tls)
    r = get(c, 1, "/a/later")
    assert r["status"] == 200 and r["body"] == b"later" and header(r, "content-length") == "5", r
    r = get(c, 3, "/a/parts")
    assert r["status"] == 200 and r["body"] == b"p0;p1;p2;p3;", r
    assert header(r, "content-length") is None, r["headers"]
    r = get(c, 5, "/a/fail")
    assert r["status"] == 500, r
    r = get(c, 7, "/a/fail-mid")
    # Reset with INTERNAL_ERROR; DATA still queued is dropped with it.
    assert r["status"] == 200 and b"partial;".startswith(r["body"]) and r["rst"] == 2, r
    r = get(c, 9, "/")
    assert r["status"] == 200 and c.goaway is None


@check
def async_upload_beyond_max_body(port, tls):
    # 2.5 MB, past max_body (1 MiB): streamed to the handler, never buffered.
    c = Client(port, tls)
    body = bytes((i * 7) & 0xFF for i in range(2_500_000))
    c.send(c.headers(1, "/a/count", "POST", end=False))
    upload(c, 1, body)
    r = c.response(1, timeout=10)
    assert r["status"] == 200 and r["body"] == (acc(body) + " 0").encode(), r


@check
def async_reader_holds_the_window(port, tls):
    # The handler reads nothing for 500 ms: meanwhile the client can send no
    # more than the stream's initial window as the server advertised it
    # (SETTINGS_INITIAL_WINDOW_SIZE, 65,535 if absent): no credit before
    # consumption. Then it all gets through.
    c = Client(port, tls)
    body = pattern(400_000)
    c.send(c.headers(1, "/a/slow-count", "POST", end=False))
    t0 = time.time()
    early = upload(c, 1, body, until=lambda: time.time() - t0 > 0.3)
    assert early <= c.server_settings.get(4, 65535), (early, c.server_settings)
    rest = upload(c, 1, body[early:])
    assert early + rest == len(body)
    r = c.response(1, timeout=10)
    assert r["status"] == 200 and r["body"] == (acc(body) + " 0").encode(), r


@check
def async_read_body_limit(port, tls):
    c = Client(port, tls)
    small = pattern(5000)
    c.send(c.headers(1, "/a/echo", "POST", end=False))
    upload(c, 1, small)
    r = c.response(1)
    assert r["status"] == 200 and r["body"] == small, r
    c.send(c.headers(3, "/a/echo", "POST", end=False))
    sent = upload(c, 3, b"z" * 1_200_000)
    assert c.answered.get(3) == 413 and 1048576 < sent < 1_200_000, (c.answered, sent)
    r = get(c, 5, "/")
    assert r["status"] == 200


@check
def async_duplex(port, tls):
    # Each piece comes back before the next is sent: the response streams
    # while the request is still open.
    c = Client(port, tls)
    c.send(c.headers(1, "/a/duplex", "POST", end=False))
    got = b""
    for k in range(3):
        piece = b"piece %d;" % k
        c.send(DataFrame(1, piece))
        while not got.endswith(piece):
            f = c.frame()
            assert f is not None, (k, got)
            if isinstance(f, HeadersFrame) and f.stream_id == 1:
                assert dict(f.fields)[":status"] == "200"
            elif isinstance(f, DataFrame) and f.stream_id == 1:
                got += f.data
    c.send(DataFrame(1, b"", flags=["END_STREAM"]))
    r = c.response(1)
    assert r["rst"] is None and got == b"piece 0;piece 1;piece 2;", (r, got)


@check
def request_targets(port, tls):
    # The shared target cases (tests/compat/request-targets.json): a
    # :path with HTTP/1.1's target rules. One that breaks them makes the
    # request malformed, and the connection carries on.
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "compat", "request-targets.json")
    with open(path) as f:
        cases = json.load(f)["cases"]
    c = Client(port, tls)
    sid = 1
    for case in cases:
        target = bytes.fromhex(case["target_hex"])
        c.send(c.headers(sid, target))
        r = c.response(sid)
        if case["accepted"]:
            assert r["status"] == 200 and r["body"] == target, (case["name"], r)
        else:
            assert r["rst"] == PROTOCOL_ERROR, (case["name"], r)
        sid += 2
    # The shared target-form cases (tests/compat/request-target-forms.json):
    # :path is origin-form or OPTIONS's "*", never absolute-form.
    with open(os.path.join(os.path.dirname(path), "request-target-forms.json")) as f:
        forms = json.load(f)["cases"]
    for case in forms:
        target = bytes.fromhex(case["target_hex"])
        c.send(c.headers(sid, target, method=case["method"], extra=[("x-views", "1")]))
        r = c.response(sid)
        if case["h2_accepted"]:
            views = f"{case['path']}|{case['query']}".encode()
            assert r["status"] == 200 and r["body"] == views, (case["name"], r)
        else:
            assert r["rst"] == PROTOCOL_ERROR, (case["name"], r)
        sid += 2
    r = get(c, sid, "/")
    assert r["status"] == 200


@check
def header_values(port, tls):
    # The shared header-value cases (tests/compat/header-values.json): obs-text
    # kept as bytes, the text view empty unless UTF-8, other controls and
    # outer whitespace malformed; response values sent as given, or refused.
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "compat", "header-values.json")
    with open(path) as f:
        doc = json.load(f)
    c = Client(port, tls)
    sid = 1
    for case in doc["cases"]:
        c.send(c.headers(sid, "/hv", extra=[("x-v", bytes.fromhex(case["value_hex"]))]))
        r = c.response(sid)
        if case["h2_accepted"]:
            text = case["bytes_hex"] if case["text"] is not None else ""
            want = f"{case['bytes_hex']}|{text}|True".encode()
            assert r["status"] == 200 and r["body"] == want, (case["name"], r)
        else:
            assert r["rst"] == PROTOCOL_ERROR, (case["name"], r)
        sid += 2
    for case in doc["response_cases"]:
        r = get(c, sid, "/rv?" + case["value_hex"])
        got = header(r, "x-v")
        if case["sent"]:
            assert got is not None and got.encode("latin-1").hex() == case["value_hex"], (case["name"], r["headers"])
        else:
            assert r["status"] == 200 and got is None and header(r, "x-evil") is None, (case["name"], r["headers"])
        sid += 2


@check
def async_binary_body(port, tls):
    c = Client(port, tls)
    body = bytes(range(256)) * 10
    c.send(c.headers(1, "/a/echo", "POST", end=False))
    upload(c, 1, body)
    r = c.response(1)
    assert r["status"] == 200 and r["body"] == body, (r["status"], len(r["body"]))


@check
def declared_length(port, tls):
    c = Client(port, tls)
    r = get(c, 1, "/a/declared?exact")
    assert r["status"] == 200 and r["body"] == b"0123456789" and header(r, "content-length") == "10", r
    r = get(c, 3, "/a/declared?long")
    assert r["status"] == 200 and r["body"] == b"0123456789" and r["rst"] is None, r
    r = get(c, 5, "/a/declared?short")
    assert r["rst"] == 2, r  # fewer bytes than declared: INTERNAL_ERROR
    # A first send over the declared length commits nothing.
    r = get(c, 7, "/a/declared-edges?overflow")
    assert r["status"] == 200 and r["body"] == b"a" and header(r, "content-length") == "1", r
    assert int(header(r, "x-send")) < 0, r["headers"]
    r = get(c, 9, "/a/declared-edges?zero")
    assert r["status"] == 200 and r["body"] == b"" and header(r, "content-length") == "0", r
    r = get(c, 11, "/a/declared-edges?mismatch")
    assert r["status"] == 500, r  # a buffered body contradicting it
    r = get(c, 13, "/a/declared?exact", method="HEAD")
    assert r["status"] == 200 and r["body"] == b"" and header(r, "content-length") == "10", r


@check
def websocket_route_is_400(port, tls):
    # A GET isn't a WebSocket handshake over HTTP/2 (that's the extended
    # CONNECT of RFC 8441, which the SETTINGS offer; tests/ws/ws_h2_check.py
    # has those): a WebSocket route's accept answers 400 on the stream, and
    # the connection goes on.
    c = Client(port, tls)
    r = get(c, 1, "/a/ws")
    assert r["status"] == 400, r["status"]
    assert c.server_settings.get(8) == 1, c.server_settings  # SETTINGS_ENABLE_CONNECT_PROTOCOL
    r = get(c, 3, "/a/ws")
    assert r["status"] == 400, r["status"]


@check
def static_files(port, tls):
    with open(__file__.replace("h2_check.py", "data/rfc7541.txt"), "rb") as f:
        data = f.read()
    c = Client(port, tls)
    r = get(c, 1, "/s/rfc7541.txt")
    assert r["status"] == 200 and r["body"] == data, (r["status"], len(r["body"]))
    assert header(r, "content-length") == str(len(data)) and header(r, "content-type") == "text/plain; charset=utf-8"
    etag = header(r, "etag")
    r = get(c, 3, "/s/rfc7541.txt", extra=[("range", "bytes=10-19")])
    assert r["status"] == 206 and r["body"] == data[10:20], r["status"]
    assert header(r, "content-range") == "bytes 10-19/%d" % len(data)
    assert etag.startswith('W/"'), etag  # mtime + size: a weak validator
    r = get(c, 5, "/s/rfc7541.txt", extra=[("if-none-match", etag)])
    assert r["status"] == 304 and r["body"] == b"", r
    r = get(c, 7, "/s/rfc7541.txt", method="HEAD")
    assert r["status"] == 200 and r["body"] == b"" and header(r, "content-length") == str(len(data)), r
    r = get(c, 9, "/s/../h2_check.py")
    assert r["status"] == 404, r["status"]


@check
def static_held_range(port, tls):
    # Two ranges of the original, both held at zero credit. Replacing the
    # cached file must be visible to a new stream without changing either
    # outstanding body. Reset one, unlink the replacement and drain the other.
    with tempfile.TemporaryDirectory(dir=Path(__file__).with_name("data")) as root:
        file = Path(root) / "asset.bin"
        path = "/s/" + file.parent.name + "/" + file.name
        old = pattern(60000)
        file.write_bytes(old)
        c = Client(port, tls, settings={4: 0}, auto_window=False)
        part = [("range", "bytes=111-50110")]
        c.send(c.headers(1, path, extra=part), c.headers(3, path, extra=part))
        assert c.responses([1, 3]) == {1: 206, 3: 206}
        new = file.with_suffix(".new")
        new.write_bytes(b"replacement")
        new.replace(file)
        c.send(c.headers(5, path), WindowUpdateFrame(5, 1024))
        r = c.response(5)
        assert r["status"] == 200 and r["body"] == b"replacement", r
        c.send(RstStreamFrame(3, error_code=CANCEL))
        file.unlink()
        c.send(c.headers(7, path), WindowUpdateFrame(7, 1024))
        assert c.response(7)["status"] == 404
        c.send(WindowUpdateFrame(1, 50000))
        r = c.response(1)
        assert "timeout" not in r and r["rst"] is None and r["body"] == old[111:50111], len(r["body"])


@check
def static_with_request_body(port, tls):
    # A file request whose HEADERS do not end the stream still goes
    # through the async handler. It can answer without waiting for DATA.
    c = Client(port, tls)
    c.send(c.headers(1, "/s/rfc7541.txt", extra=[("range", "bytes=10-19")], end=False))
    r = c.response(1)
    data = Path(__file__).with_name("data").joinpath("rfc7541.txt").read_bytes()
    assert r["status"] == 206 and r["body"] == data[10:20], r
    assert header(r, "content-length") == "10"
    r = get(c, 3, "/s/rfc7541.txt", extra=[("range", "bytes=%d-" % len(data))])
    assert r["status"] == 416 and not r["body"], r


@check
def async_reset_while_reading(port, tls):
    c = Client(port, tls)
    c.send(c.headers(1, "/a/count", "POST", end=False), DataFrame(1, b"x" * 100))
    time.sleep(0.05)
    c.send(RstStreamFrame(1, CANCEL), PingFrame(0, b"pingpong"))
    f = c.until(lambda f: isinstance(f, (PingFrame, GoAwayFrame)))
    assert isinstance(f, PingFrame), f
    r = get(c, 3, "/a/later")
    assert r["status"] == 200 and c.goaway is None, (r, c.goaway)


def main():
    port = int(sys.argv[1])
    tls = "--tls" in sys.argv
    rest = [a for a in sys.argv[2:] if a != "--tls"]
    flt = rest[0] if rest else ""
    failed = 0
    for fn in CHECKS:
        if flt not in fn.__name__:
            continue
        t = time.time()
        try:
            fn(port, tls)
            print("ok   %-40s %.2fs" % (fn.__name__, time.time() - t), flush=True)
        except Exception as e:  # noqa: BLE001
            failed += 1
            print("FAIL %-40s %r" % (fn.__name__, e), flush=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
