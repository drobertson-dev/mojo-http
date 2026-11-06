"""WebSockets over HTTP/2 (RFC 8441) against tests/ws/ws_server.mojo, with
an independent HTTP/2 client: hyper-h2 (the `h2` package) runs the
connection (settings, HPACK, flow control, stream states); the WebSocket
frames inside the stream are made here, masked as a client's must be. Run
by scripts/ws-check.sh, in cleartext (prior knowledge) and over TLS (ALPN
h2), against the same servers as ws_check.py.

    python ws_h2_check.py PORT [--tls] [--drain PORT FILE] [FILTER]

The server at PORT runs with ws_deflate and a 64 KiB message limit. With
--drain, the drain check uses a server of its own, which shuts down once
the check creates FILE.
"""

import os
import socket
import ssl
import struct
import sys
import time
import zlib

from h2.config import H2Configuration
from h2.connection import ConnectionInputs, ConnectionState, H2Connection, H2ConnectionStateMachine
from h2.events import (
    ConnectionTerminated,
    DataReceived,
    RemoteSettingsChanged,
    ResponseReceived,
    StreamEnded,
    StreamReset,
    TrailersReceived,
)
from h2.exceptions import StreamClosedError
from h2.settings import SettingCodes

# hyper-h2 takes a GOAWAY for the connection's end: nothing more may be
# received or sent. RFC 9113 6.8 lets the streams it covers go on, as the
# drain check needs (the WebSocket's 1001 comes after the GOAWAY), so frames
# on them stay allowed after one.
for _i in ConnectionInputs:
    if _i.name.startswith("RECV_") or _i.name in ("SEND_DATA", "SEND_WINDOW_UPDATE", "SEND_RST_STREAM", "SEND_PING"):
        H2ConnectionStateMachine._transitions.setdefault((ConnectionState.CLOSED, _i), (None, ConnectionState.CLOSED))

CHECKS = []
TLS = False
DRAIN_PORT = 0
DRAIN_FILE = ""
NO_ERROR, PROTOCOL_ERROR, CANCEL = 0, 1, 8
LIMIT = 64 * 1024  # the server's ws_max_message


def check(fn):
    CHECKS.append(fn)
    return fn


class Closed(Exception):
    pass


def encode(op, payload=b"", fin=True, mask=True, rsv=0):
    """A WebSocket frame (RFC 6455 5.2), masked unless told otherwise."""
    b0 = (0x80 if fin else 0) | (rsv << 4) | op
    n = len(payload)
    mbit = 0x80 if mask else 0
    if n < 126:
        head = bytes([b0, mbit | n])
    elif n < 65536:
        head = bytes([b0, mbit | 126]) + struct.pack("!H", n)
    else:
        head = bytes([b0, mbit | 127]) + struct.pack("!Q", n)
    if not mask:
        return head + payload
    m = os.urandom(4)
    full = (m * (n // 4 + 1))[:n]
    return head + m + (int.from_bytes(payload, "big") ^ int.from_bytes(full, "big")).to_bytes(n, "big")


class Stream:
    def __init__(self, conn, sid):
        self.c = conn
        self.sid = sid
        self.status = None
        self.headers = []
        self.data = bytearray()
        self.pos = 0
        self.ended = False
        self.reset = None
        self.rsv = 0

    def field(self, name):
        for k, v in self.headers:
            if k == name:
                return v
        return None

    def send_frame(self, op, payload=b"", fin=True, mask=True, rsv=0):
        self.c.send_bytes(self.sid, encode(op, payload, fin, mask, rsv))

    def send_text(self, text):
        self.send_frame(1, text.encode())

    def _frame(self):
        """The next whole frame from what came, or None."""
        d, p = self.data, self.pos
        if len(d) - p < 2:
            return None
        b0, b1 = d[p], d[p + 1]
        assert b1 & 0x80 == 0, "a server frame was masked"
        n, h = b1 & 0x7F, 2
        if n == 126:
            if len(d) - p < 4:
                return None
            n, h = struct.unpack("!H", d[p + 2 : p + 4])[0], 4
        elif n == 127:
            if len(d) - p < 10:
                return None
            n, h = struct.unpack("!Q", d[p + 2 : p + 10])[0], 10
        if len(d) - p < h + n:
            return None
        payload = bytes(d[p + h : p + h + n])
        self.pos = p + h + n
        if self.pos > 1 << 20:
            del self.data[: self.pos]
            self.pos = 0
        self.rsv = (b0 >> 4) & 7
        return (b0 & 0x80) != 0, b0 & 0x0F, payload

    def read_frame(self, timeout=5):
        deadline = time.time() + timeout
        while True:
            f = self._frame()
            if f is not None:
                return f
            if self.ended or self.reset is not None:
                raise Closed("stream over (reset %r) with %d bytes left" % (self.reset, len(self.data) - self.pos))
            if time.time() > deadline:
                raise AssertionError("no frame within %ss" % timeout)
            self.c.pump(deadline - time.time())

    def read_message(self, timeout=5):
        fin, op, p = self.read_frame(timeout)
        assert fin, "the server fragments"
        return op, p

    def expect_close(self, code=None, timeout=5):
        while True:
            fin, op, p = self.read_frame(timeout)
            if op == 8:
                c = struct.unpack("!H", p[:2])[0] if len(p) >= 2 else 1005
                if code is not None:
                    assert c == code, "close code %d, wanted %d (%r)" % (c, code, p)
                return c, p[2:]

    def expect_end(self, timeout=5):
        """The server ends the stream: ("end", None) for END_STREAM (the
        frames before it read), or ("reset", code)."""
        deadline = time.time() + timeout
        while not self.ended and self.reset is None:
            if time.time() > deadline:
                raise AssertionError("the stream didn't end within %ss" % timeout)
            self.c.pump(deadline - time.time())
        return ("end", None) if self.ended else ("reset", self.reset)

    def finish(self):
        """Our END_STREAM (ignored if the stream is already closed)."""
        try:
            self.c.h2.end_stream(self.sid)
            self.c.flush()
        except StreamClosedError:
            pass

    def close(self, code=1000, reason=b""):
        self.send_frame(8, struct.pack("!H", code) + reason)


class Conn:
    def __init__(self, port, settings=None, ack=True):
        raw = socket.create_connection(("127.0.0.1", port), timeout=5)
        if TLS:
            ctx = ssl.create_default_context()
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
            ctx.set_alpn_protocols(["h2"])
            raw = ctx.wrap_socket(raw, server_hostname="example.test")
            assert raw.selected_alpn_protocol() == "h2", raw.selected_alpn_protocol()
        self.sock = raw
        self.h2 = H2Connection(H2Configuration(client_side=True, header_encoding=None))
        self.h2.initiate_connection()
        if settings:
            self.h2.update_settings(settings)
        self.flush()
        self.ack = ack
        self.unacked = {}
        self.streams = {}
        self.server_settings = {}
        self.terminated = None
        self.eof = False
        assert self.pump_until(lambda: SettingCodes.MAX_CONCURRENT_STREAMS in self.server_settings), "no SETTINGS"

    def flush(self):
        data = self.h2.data_to_send()
        if data:
            self.sock.sendall(data)

    def pump(self, timeout=5):
        """Read once (up to `timeout`) and take the events."""
        if self.eof:
            raise Closed("connection closed")
        self.sock.settimeout(max(timeout, 0.01))
        try:
            data = self.sock.recv(65536)
        except socket.timeout:
            return
        except (ConnectionResetError, ssl.SSLError):
            data = b""
        if not data:
            self.eof = True
            raise Closed("connection closed")
        for ev in self.h2.receive_data(data):
            st = self.streams.get(getattr(ev, "stream_id", None))
            if isinstance(ev, ResponseReceived) and st:
                st.headers = [(k.decode("latin-1"), v.decode("latin-1")) for k, v in ev.headers]
                st.status = int(st.field(":status"))
            elif isinstance(ev, TrailersReceived) and st:
                st.trailers = ev.headers
            elif isinstance(ev, DataReceived):
                if st:
                    st.data += ev.data
                if ev.flow_controlled_length:
                    if self.ack:
                        self.h2.acknowledge_received_data(ev.flow_controlled_length, ev.stream_id)
                    else:
                        self.unacked[ev.stream_id] = self.unacked.get(ev.stream_id, 0) + ev.flow_controlled_length
            elif isinstance(ev, StreamEnded) and st:
                st.ended = True
            elif isinstance(ev, StreamReset) and st:
                st.reset = ev.error_code
            elif isinstance(ev, RemoteSettingsChanged):
                for code, ch in ev.changed_settings.items():
                    self.server_settings[code] = ch.new_value
            elif isinstance(ev, ConnectionTerminated):
                self.terminated = ev
        self.flush()

    def pump_until(self, pred, timeout=5):
        deadline = time.time() + timeout
        while not pred():
            if time.time() > deadline:
                return False
            self.pump(deadline - time.time())
        return True

    def acknowledge(self, sid):
        """With ack=False: give back the window for what came on `sid`."""
        n = self.unacked.pop(sid, 0)
        if n:
            self.h2.acknowledge_received_data(n, sid)
            self.flush()

    def send_bytes(self, sid, data, end=False):
        """Within the server's windows, waiting for them to open."""
        at = 0
        deadline = time.time() + 10
        while at < len(data) or end:
            room = min(self.h2.local_flow_control_window(sid), self.h2.max_outbound_frame_size)
            if room <= 0 and at < len(data):
                assert time.time() < deadline, "the server's window stayed shut"
                self.pump(0.2)
                continue
            piece = data[at : at + room]
            at += len(piece)
            last = end and at >= len(data)
            self.h2.send_data(sid, piece, end_stream=last)
            self.flush()
            if last:
                break

    def request(self, headers, end=False, validate=True):
        sid = self.h2.get_next_available_stream_id()
        st = Stream(self, sid)
        self.streams[sid] = st
        self.h2.config.validate_outbound_headers = validate
        self.h2.config.normalize_outbound_headers = validate
        self.h2.send_headers(sid, headers, end_stream=end)
        self.h2.config.validate_outbound_headers = True
        self.h2.config.normalize_outbound_headers = True
        self.flush()
        return st

    def websocket(self, path="/echo", extra=(), protocol="websocket", version="13", expect=200, end=False):
        """An extended CONNECT for a WebSocket: the stream, its answer in."""
        hs = [(":method", "CONNECT"), (":protocol", protocol), (":scheme", "https" if TLS else "http"),
              (":path", path), (":authority", "example.test")]
        if version is not None:
            hs.append(("sec-websocket-version", version))
        hs += list(extra)
        st = self.request(hs, end=end)
        assert self.pump_until(lambda: st.status is not None or st.reset is not None), "no answer"
        if expect is not None:
            assert st.status == expect, "status %r (reset %r): %r" % (st.status, st.reset, st.headers)
        return st

    def get(self, path, method="GET"):
        st = self.request([(":method", method), (":scheme", "https" if TLS else "http"), (":path", path),
                           (":authority", "example.test")], end=True)
        assert self.pump_until(lambda: st.ended or st.reset is not None), "no response to %s" % path
        return st

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


def pattern(n, seed=0):
    return bytes((i * 7 + seed + i // 251) % 256 for i in range(n))


# ------------------------------------------------------------- the handshake


@check
def settings_offer_extended_connect(port):
    c = Conn(port)
    assert c.server_settings.get(SettingCodes.ENABLE_CONNECT_PROTOCOL) == 1, c.server_settings
    c.close()


@check
def accept_answers_200(port):
    c = Conn(port)
    ws = c.websocket()
    # RFC 8441 5: a 200, none of HTTP/1.1's upgrade fields, no length.
    for name in ("sec-websocket-accept", "upgrade", "connection", "content-length"):
        assert ws.field(name) is None, ws.headers
    assert ws.field("date") is not None and not ws.ended, ws.headers
    ws.send_text("hello")
    assert ws.read_message() == (1, b"hello")
    c.close()


@check
def echo_text_and_binary(port):
    c = Conn(port)
    ws = c.websocket()
    for n in (0, 1, 125, 126, 127, 1000, 65535, LIMIT):
        data = pattern(n, n)
        ws.send_frame(2, data)
        op, got = ws.read_message()
        assert op == 2 and got == data, (n, len(got))
    text = "héllo, wörld " * 20
    ws.send_text(text)
    assert ws.read_message() == (1, text.encode())
    c.close()


@check
def fragments_with_ping_between(port):
    c = Conn(port)
    ws = c.websocket()
    ws.send_frame(1, b"frag", fin=False)
    ws.send_frame(9, b"mid")
    ws.send_frame(0, b"men", fin=False)
    ws.send_frame(0, b"ted")
    assert ws.read_frame()[1:] == (10, b"mid")
    assert ws.read_message() == (1, b"fragmented")
    c.close()


@check
def ping_pong(port):
    c = Conn(port)
    ws = c.websocket()
    ws.send_frame(9, b"are you there")
    assert ws.read_frame() == (True, 10, b"are you there")
    ws.send_frame(10, b"unsolicited")  # dropped
    ws.send_text("after")
    assert ws.read_message() == (1, b"after")
    c.close()


@check
def subprotocol_and_fields(port):
    c = Conn(port)
    ws = c.websocket("/proto", extra=[("sec-websocket-protocol", "chat, superchat")])
    assert ws.field("sec-websocket-protocol") == "chat", ws.headers
    assert ws.read_message() == (1, b"chat")
    ws = c.websocket("/info", extra=[("x-probe", "probe")])
    assert ws.field("set-cookie") == "ws=1", ws.headers
    assert ws.read_message() == (1, b"/info probe")  # the head's views after the accept
    c.close()


@check
def request_seen_as_websocket_get(port):
    # The extended CONNECT reaches the application as the GET it stands
    # for (a GET route takes it), `is_websocket` true; a GET isn't one.
    c = Conn(port)
    ws = c.websocket("/whoami?q=1")
    assert ws.read_message() == (1, b"GET /whoami?q=1 websocket=True http2=True"), ws.data
    st = c.get("/plain")
    assert st.status == 200 and bytes(st.data) == b"plain http", (st.status, st.data)
    c.close()


# ------------------------------------------------------------- refusals


@check
def bad_handshakes_refused(port):
    c = Conn(port)
    st = c.get("/echo")  # a GET over HTTP/2 isn't a handshake
    assert st.status == 400, st.status
    ws = c.websocket(version=None, expect=426)
    assert ws.field("sec-websocket-version") == "13", ws.headers
    ws = c.websocket(version="8", expect=426)
    ws = c.websocket(extra=[("sec-websocket-version", "13")], expect=400)  # repeated
    ws = c.websocket(extra=[("sec-websocket-protocol", "a b")], expect=400)  # not a token
    ws = c.websocket(end=True, expect=400)  # the client's side already ended
    ws = c.websocket(extra=[("content-length", "5")], expect=None)
    assert ws.status == 400 or ws.reset == PROTOCOL_ERROR, (ws.status, ws.reset)
    ws = c.websocket(protocol="connect-udp", expect=501)  # RFC 9220 3
    ws = c.websocket("/refuse", expect=403)  # the handler refuses
    ws.expect_end()
    assert bytes(ws.data) == b"no\n", ws.data
    ws = c.websocket("/proto-unoffered", expect=500)  # a subprotocol not offered
    ws = c.websocket("/plain", expect=501)  # a route that doesn't take WebSockets: its 200 isn't one
    ws = c.websocket("/nowhere", expect=404)
    ws = c.websocket()  # the connection carries on
    ws.send_text("still")
    assert ws.read_message() == (1, b"still")
    c.close()


@check
def data_before_the_answer_refused(port):
    # RFC 6455 4.1: the client waits for the answer before sending frames.
    c = Conn(port)
    sid = c.h2.get_next_available_stream_id()
    st = Stream(c, sid)
    c.streams[sid] = st
    hs = [(":method", "CONNECT"), (":protocol", "websocket"), (":scheme", "http"), (":path", "/echo"),
          (":authority", "example.test"), ("sec-websocket-version", "13")]
    c.h2.send_headers(sid, hs)
    c.h2.send_data(sid, encode(1, b"early"))
    c.flush()  # one write: the DATA is in before the handler runs
    assert c.pump_until(lambda: st.status is not None), "no answer"
    assert st.status == 400, st.status
    c.close()


@check
def malformed_extended_connects_reset(port):
    # RFC 8441 4: :protocol only on a CONNECT, which then has :scheme and
    # :path; malformed requests are stream errors (PROTOCOL_ERROR).
    c = Conn(port)
    base = [(":method", "CONNECT"), (":protocol", "websocket"), (":scheme", "http"), (":path", "/echo"),
            (":authority", "example.test"), ("sec-websocket-version", "13")]
    cases = {
        "no :path": [h for h in base if h[0] != ":path"],
        "no :scheme": [h for h in base if h[0] != ":scheme"],
        ":protocol on a GET": [(":method", "GET")] + base[1:],
        "two :protocol": base[:2] + [(":protocol", "websocket")] + base[2:],
        "empty :protocol": [base[0], (":protocol", "")] + base[2:],
        "connection field": base + [("connection", "upgrade"), ("upgrade", "websocket")],
    }
    for name, hs in cases.items():
        st = c.request(hs, validate=False)
        assert c.pump_until(lambda: st.reset is not None or st.status is not None), name
        assert st.reset == PROTOCOL_ERROR, (name, st.status, st.reset)
    # A CONNECT without :protocol stays a plain CONNECT: the application's
    # (this one has no such route).
    st = c.request([(":method", "CONNECT"), (":authority", "example.test:443")], end=True, validate=False)
    assert c.pump_until(lambda: st.status is not None or st.reset is not None)
    assert st.status in (404, 405), (st.status, st.reset)
    ws = c.websocket()
    ws.send_text("fine")
    assert ws.read_message() == (1, b"fine")
    c.close()


# ------------------------------------------------------------- closing


@check
def client_close_echoed_and_stream_ends(port):
    c = Conn(port)
    ws = c.websocket()
    ws.close(1000, b"bye")
    assert ws.expect_close(1000) == (1000, b"")  # the code echoed
    ws.finish()
    end = ws.expect_end()
    assert end in (("end", None), ("reset", NO_ERROR)), end  # never CANCEL
    c.close()


@check
def close_and_end_stream_together(port):
    c = Conn(port)
    ws = c.websocket()
    c.send_bytes(ws.sid, encode(8, struct.pack("!H", 4001) + b"done"), end=True)
    assert ws.expect_close(4001)[0] == 4001
    assert ws.expect_end() == ("end", None)  # our END_STREAM after the close
    c.close()


@check
def server_close_waits_for_the_client(port):
    c = Conn(port)
    ws = c.websocket("/goodbye")
    assert ws.read_message() == (1, b"bye")
    assert ws.expect_close(4000) == (4000, b"done")
    assert ws.expect_end() == ("end", None)  # END_STREAM right after the close
    time.sleep(0.2)
    assert ws.reset is None, ws.reset  # it waits for ours
    ws.close(4000)
    c.pump_until(lambda: ws.reset is not None, 1)
    assert ws.reset in (None, NO_ERROR), ws.reset
    ws = c.websocket("/count")
    assert [ws.read_message()[1] for _ in range(5)] == [b"n%d" % i for i in range(5)]
    ws.expect_close(1000)  # the handler returned 0
    ws.close(1000)
    ws.finish()
    c.close()


@check
def handler_failure_closes_1011(port):
    c = Conn(port)
    ws = c.websocket("/fail")
    ws.expect_close(1011)
    ws.close(1011)
    ws.finish()
    c.close()


@check
def close_wait_gives_up_with_cancel(port):
    c = Conn(port)
    ws = c.websocket("/count")
    ws.expect_close(1000)
    t = time.time()
    end = ws.expect_end()
    assert end == ("end", None), end
    c.pump_until(lambda: ws.reset is not None, 4)  # no close from us
    assert ws.reset == CANCEL and 1.5 < time.time() - t < 3.5, (ws.reset, time.time() - t)
    assert c.get("/plain").status == 200  # the connection carries on
    c.close()


@check
def client_end_stream_without_close(port):
    # Like TCP's end without a close frame (1006): the server ends its side.
    c = Conn(port)
    ws = c.websocket()
    ws.send_text("x")
    assert ws.read_message() == (1, b"x")
    ws.finish()
    assert ws.expect_end() == ("end", None)
    assert ws._frame() is None, "a close frame came after the client's end"
    assert c.get("/plain").status == 200
    c.close()


@check
def client_reset_mid_session(port):
    c = Conn(port)
    ws = c.websocket()
    ws.send_frame(2, b"x" * 10, fin=False)
    c.h2.reset_stream(ws.sid, CANCEL)
    c.flush()
    ws2 = c.websocket()
    ws2.send_text("other")
    assert ws2.read_message() == (1, b"other")
    assert c.terminated is None
    c.close()


@check
def protocol_errors_close(port):
    c = Conn(port)
    cases = [
        (1002, lambda ws: ws.send_frame(1, b"unmasked", mask=False)),
        (1002, lambda ws: ws.send_frame(1, b"rsv", rsv=2)),
        (1002, lambda ws: ws.send_frame(0, b"no start")),
        (1007, lambda ws: ws.send_frame(1, b"\xff\xfe")),
        (1009, lambda ws: ws.send_frame(2, b"x" * (LIMIT + 1))),
    ]
    for code, send in cases:
        ws = c.websocket()
        send(ws)
        ws.expect_close(code)
        assert ws.expect_end() == ("end", None)
        ws.close(code)
    c.close()


@check
def message_timeout_closes_1008(port):
    c = Conn(port)
    ws = c.websocket()
    c.send_bytes(ws.sid, encode(2, b"0123456789")[:6])  # a frame cut short
    t = time.time()
    ws.expect_close(1008, timeout=4)
    assert 0.7 < time.time() - t < 3, time.time() - t
    c.close()


# ------------------------------------------------------------- server sends


@check
def server_ping_and_oversized_send(port):
    c = Conn(port)
    ws = c.websocket("/pinger")
    assert ws.read_frame() == (True, 9, b"hb")
    ws.send_frame(10, b"hb")
    assert ws.read_message() == (1, b"pinged, open True")
    ws = c.websocket("/big-send")
    assert ws.read_message() == (1, b"too large")  # refused, nothing sent
    c.close()


# ------------------------------------------------------------- the connection


@check
def many_websockets_and_requests_on_one_connection(port):
    c = Conn(port)
    socks = [c.websocket() for _ in range(6)]
    for rnd in range(5):
        for k, ws in enumerate(socks):
            ws.send_text("ws %d round %d" % (k, rnd))
        assert c.get("/plain").status == 200
        for k, ws in enumerate(socks):
            assert ws.read_message() == (1, b"ws %d round %d" % (k, rnd))
    for ws in socks:
        ws.close()
    for ws in socks:
        ws.expect_close(1000)
        ws.finish()
    for ws in socks:
        assert ws.expect_end() in (("end", None), ("reset", NO_ERROR))
    assert c.get("/plain").status == 200 and c.terminated is None
    c.close()


@check
def flow_control_both_ways(port):
    # Our window for the server is 4 KiB, reopened as we read; the server's
    # for us (65,535) reopens only as its reader decodes, so each message
    # (a frame larger than that window) waits for it partway. Ten messages
    # near the limit go each way, the echoes coming back as we still send.
    c = Conn(port, settings={SettingCodes.INITIAL_WINDOW_SIZE: 4096})
    ws = c.websocket()
    sent = [pattern(LIMIT - 100 * k, k) for k in range(10)]
    for m in sent:
        ws.send_frame(2, m)  # reads (and acknowledges) while it waits
    got = [ws.read_message(timeout=20)[1] for _ in sent]
    assert got == sent, [len(g) for g in got]
    assert c.get("/plain").status == 200
    c.close()


@check
def pings_without_reading_are_held(port):
    # A client that floods pings but never opens its window: the pongs wait
    # in the server, which stops opening ours once a window of them waits.
    c = Conn(port, settings={SettingCodes.INITIAL_WINDOW_SIZE: 0}, ack=False)
    ws = c.websocket()
    frame = encode(9, b"p" * 125)
    sent = 0
    t = time.time()
    while time.time() - t < 3:
        room = c.h2.local_flow_control_window(ws.sid)
        if room < len(frame):
            c.pump(0.3)
            if c.h2.local_flow_control_window(ws.sid) < len(frame):
                break
            continue
        c.h2.send_data(ws.sid, frame)
        c.flush()
        sent += len(frame)
    print("     pings sent before the window shut: %d bytes" % sent)
    assert sent < 64 * 1024 + 2 * 65535, sent  # held to about a window of pongs, and ours
    c.h2.update_settings({SettingCodes.INITIAL_WINDOW_SIZE: 1 << 20})
    c.flush()
    c.ack = True
    c.acknowledge(ws.sid)
    pongs = 0
    while pongs * len(frame) < sent:
        fin, op, p = ws.read_frame()
        assert op == 10, op
        pongs += 1
    ws.send_text("done")
    assert ws.read_message() == (1, b"done")
    c.close()


# ------------------------------------------------------------- permessage-deflate


def deflate(comp, data):
    out = comp.compress(data) + comp.flush(zlib.Z_SYNC_FLUSH)
    assert out.endswith(b"\x00\x00\xff\xff")
    return out[:-4]


@check
def permessage_deflate(port):
    c = Conn(port)
    ws = c.websocket(extra=[("sec-websocket-extensions", "permessage-deflate; client_max_window_bits")])
    ext = ws.field("sec-websocket-extensions")
    assert ext == "permessage-deflate; server_no_context_takeover", ext
    comp = zlib.compressobj(1, zlib.DEFLATED, -15)
    for k in range(4):
        data = (b"compress me, compress me again %d " % k) * 300
        ws.send_frame(2, deflate(comp, data), rsv=4)
        fin, op, p = ws.read_frame()
        assert fin and op == 2 and ws.rsv == 4 and len(p) < len(data), (op, ws.rsv, len(p))
        assert zlib.decompressobj(-15).decompress(p + b"\x00\x00\xff\xff") == data
    ws.send_text("plain too")  # uncompressed messages between
    fin, op, p = ws.read_frame()
    assert op == 1 and (p == b"plain too" or zlib.decompressobj(-15).decompress(p + b"\x00\x00\xff\xff") == b"plain too")
    c.close()


# ------------------------------------------------------------- shutdown


@check
def drain_closes_with_1001(port):
    if not DRAIN_PORT:
        return
    c = Conn(DRAIN_PORT)
    ws = c.websocket("/hold")
    ws.send_frame(9, b"alive")
    assert ws.read_frame()[1:] == (10, b"alive")  # waiting in receive
    open(DRAIN_FILE, "w").close()
    t = time.time()
    ws.expect_close(1001)
    assert time.time() - t < 1.0, time.time() - t  # not the grace period
    assert ws.expect_end() == ("end", None)
    assert c.pump_until(lambda: c.terminated is not None, 2), "no GOAWAY"
    assert c.terminated.error_code == NO_ERROR, c.terminated
    ws.close(1001)
    ws.finish()
    try:
        c.pump_until(lambda: False, 3)
        raise AssertionError("the connection stayed open")
    except Closed:
        pass  # closed once the WebSocket's stream was over


def main():
    global TLS, DRAIN_PORT, DRAIN_FILE
    args = sys.argv[1:]
    port = int(args.pop(0))
    if "--tls" in args:
        TLS = True
        args.remove("--tls")
    if "--drain" in args:
        i = args.index("--drain")
        DRAIN_PORT = int(args[i + 1])
        DRAIN_FILE = args[i + 2]
        del args[i : i + 3]
    flt = args[0] if args else ""
    failed = 0
    for fn in CHECKS:
        if flt not in fn.__name__:
            continue
        t = time.time()
        try:
            fn(port)
            print("ok   %-44s %.2fs" % (fn.__name__, time.time() - t), flush=True)
        except Exception as e:  # noqa: BLE001
            failed += 1
            print("FAIL %-44s %r" % (fn.__name__, e), flush=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
