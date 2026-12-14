"""WebSocket conformance and behaviour checks against tests/ws/ws_server.mojo
(RFC 6455, and RFC 7692's permessage-deflate), through raw frames. Run by
scripts/ws-check.sh.

    python3 ws_check.py PORT [--tls] [--drain PORT FILE] [FILTER]

Standard library only (zlib is the client's deflate). Each check opens its
own connection; frames sent are masked (as a client must) and frames
received must be unmasked. The server at PORT runs with ws_deflate. With
--drain, the drain check uses a second server, which shuts down when the
check creates FILE; it runs with the default configuration, which also
shows compression off by default.
"""

import base64
import hashlib
import os
import random
import socket
import ssl
import struct
import sys
import time
import zlib

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
CHECKS = []
TLS = False
DRAIN_PORT = 0
DRAIN_FILE = ""


def check(fn):
    CHECKS.append(fn)
    return fn


class Closed(Exception):
    pass


class Ws:
    def __init__(self, port, path="/echo", extra="", key=None, timeout=5.0, expect=101):
        self.key = key or base64.b64encode(os.urandom(16)).decode()
        raw = socket.create_connection(("127.0.0.1", port), timeout=timeout)
        if TLS:
            ctx = ssl.create_default_context()
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
            ctx.set_alpn_protocols(["http/1.1"])
            raw = ctx.wrap_socket(raw, server_hostname="example.test")
        self.s = raw
        req = (
            "GET %s HTTP/1.1\r\nHost: example.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n%s\r\n" % (path, self.key, extra)
        )
        self.s.sendall(req.encode())
        self.buf = b""
        while b"\r\n\r\n" not in self.buf:
            d = self.s.recv(65536)
            if not d:
                raise Closed("closed during the handshake: %r" % self.buf)
            self.buf += d
        head, self.buf = self.buf.split(b"\r\n\r\n", 1)
        lines = head.decode().split("\r\n")
        self.status = int(lines[0].split()[1])
        self.fields = {}
        for line in lines[1:]:
            k, v = line.split(":", 1)
            self.fields.setdefault(k.strip().lower(), []).append(v.strip())
        if expect is not None:
            assert self.status == expect, "status %d: %r" % (self.status, head)

    def field(self, name):
        v = self.fields.get(name.lower())
        return v[0] if v else None

    def send_frame(self, op, payload=b"", fin=True, mask=True, rsv=0, length=None):
        self.s.sendall(self.encode(op, payload, fin, mask, rsv, length))

    @staticmethod
    def encode(op, payload=b"", fin=True, mask=True, rsv=0, length=None):
        b0 = (0x80 if fin else 0) | (rsv << 4) | op
        n = len(payload) if length is None else length
        head = bytes([b0])
        mbit = 0x80 if mask else 0
        if n < 126:
            head += bytes([mbit | n])
        elif n < 65536:
            head += bytes([mbit | 126]) + struct.pack("!H", n)
        else:
            head += bytes([mbit | 127]) + struct.pack("!Q", n)
        if mask:
            m = os.urandom(4)
            head += m
            payload = bytes(c ^ m[i % 4] for i, c in enumerate(payload))
        return head + payload

    def _need(self, n):
        while len(self.buf) < n:
            d = self.s.recv(65536)
            if not d:
                raise Closed("connection closed")
            self.buf += d

    def read_frame(self):
        self._need(2)
        b0, b1 = self.buf[0], self.buf[1]
        assert b1 & 0x80 == 0, "a server frame was masked"
        n = b1 & 0x7F
        h = 2
        if n == 126:
            self._need(4)
            n = struct.unpack("!H", self.buf[2:4])[0]
            h = 4
        elif n == 127:
            self._need(10)
            n = struct.unpack("!Q", self.buf[2:10])[0]
            h = 10
        self._need(h + n)
        p = self.buf[h : h + n]
        self.buf = self.buf[h + n :]
        self.rsv = (b0 >> 4) & 7
        return (b0 & 0x80) != 0, b0 & 0x0F, p

    def read_message(self):
        """The next data message; control frames before it are returned as
        they come (op, payload)."""
        fin, op, p = self.read_frame()
        assert fin, "the server fragments"
        return op, p

    def expect_close(self, code=None):
        """Read until a close frame; check its code; return (code, reason)."""
        while True:
            fin, op, p = self.read_frame()
            if op == 8:
                c = struct.unpack("!H", p[:2])[0] if len(p) >= 2 else 1005
                if code is not None:
                    assert c == code, "close code %d, wanted %d (%r)" % (c, code, p)
                return c, p[2:]

    def expect_eof(self, within=3.0):
        """The server closes the TCP connection (after the close handshake)."""
        self.s.settimeout(within)
        try:
            while True:
                d = self.s.recv(65536)
                if not d:
                    return
        except (ConnectionResetError, ssl.SSLError):
            return
        except socket.timeout:
            raise AssertionError("the server didn't close the connection")

    def close(self):
        try:
            self.s.close()
        except OSError:
            pass


def accept_for(key):
    return base64.b64encode(hashlib.sha1((key + GUID).encode()).digest()).decode()


def raw_request(port, text):
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
    if TLS:
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        ctx.set_alpn_protocols(["http/1.1"])
        s = ctx.wrap_socket(s, server_hostname="example.test")
    s.sendall(text.encode())
    out = b""
    try:
        while b"\r\n\r\n" not in out:
            d = s.recv(65536)
            if not d:
                break
            out += d
    finally:
        s.close()
    return out.decode(errors="replace")


# ------------------------------------------------------------------ handshake


@check
def handshake(port):
    ws = Ws(port)
    assert ws.field("sec-websocket-accept") == accept_for(ws.key), ws.fields
    assert ws.field("upgrade").lower() == "websocket" and ws.field("connection").lower() == "upgrade", ws.fields
    assert ws.field("content-length") is None and ws.field("transfer-encoding") is None, ws.fields
    ws.close()


@check
def rfc_example_key(port):
    # RFC 6455, 1.3: this key gives this accept value.
    ws = Ws(port, key="dGhlIHNhbXBsZSBub25jZQ==")
    assert ws.field("sec-websocket-accept") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", ws.fields
    ws.close()


def upgrade_text(path, version="13", key="dGhlIHNhbXBsZSBub25jZQ==", method="GET", proto="HTTP/1.1", extra=""):
    lines = ["%s %s %s" % (method, path, proto), "Host: t", "Upgrade: websocket", "Connection: Upgrade"]
    if key:
        lines.append("Sec-WebSocket-Key: " + key)
    if version:
        lines.append("Sec-WebSocket-Version: " + version)
    return "\r\n".join(lines) + "\r\n" + extra + "\r\n"


@check
def bad_handshakes_refused(port):
    cases = [
        (upgrade_text("/echo", key=None), "400"),
        (upgrade_text("/echo", key="short=="), "400"),
        (upgrade_text("/echo", version="8"), "426"),
        (upgrade_text("/echo", method="POST", extra="Content-Length: 0\r\n"), "405"),  # the router's
        (upgrade_text("/echo", proto="HTTP/1.0"), "400"),
        ("GET /echo HTTP/1.1\r\nHost: t\r\n\r\n", "400"),
    ]
    for text, code in cases:
        out = raw_request(port, text)
        assert out.startswith("HTTP/1.1 " + code), (text, out)
    out = raw_request(port, upgrade_text("/echo", version="8"))
    assert "Sec-WebSocket-Version: 13" in out, out


@check
def connection_tokens(port):
    # Connection lists other tokens too; field names in any case.
    text = (
        "GET /echo HTTP/1.1\r\nHost: t\r\nupgrade: WebSocket\r\nconnection: keep-alive, Upgrade\r\n"
        "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\nsec-websocket-version: 13\r\n\r\n"
    )
    out = raw_request(port, text)
    assert out.startswith("HTTP/1.1 101"), out


@check
def handler_refuses(port):
    ws = Ws(port, "/refuse", expect=403)
    ws.close()


@check
def plain_route_untouched(port):
    out = raw_request(port, "GET /plain HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    assert out.startswith("HTTP/1.1 200"), out


@check
def end_of_stream_follows_a_refused_upload_at_once(port):
    # Plain HTTP/1.1 again. A request answered without its body being read gets
    # the response and then the end of the server's side, while the connection
    # lingers for the body (RFC 9112 9.6); this client sends no more. The worker
    # is quiet by then: its sends go with the call that puts it to sleep, and
    # their completions are reaped when it next wakes. The end must not wait for
    # that (it came 0.1 s late, before a shutdown kept its send out of that).
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
    if TLS:
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        ctx.set_alpn_protocols(["http/1.1"])
        s = ctx.wrap_socket(s, server_hostname="example.test")
    try:
        s.sendall(b"POST /plain HTTP/1.1\r\nHost: t\r\nContent-Length: 4000000000\r\n\r\nabc")
        out = s.recv(65536)
        assert out.startswith(b"HTTP/1.1 413"), out[:80]
        t = time.time()
        try:
            while s.recv(65536):
                pass
        except (ConnectionResetError, ssl.SSLError):
            pass
        assert time.time() - t < 0.05, time.time() - t
    finally:
        s.close()


@check
def subprotocol(port):
    ws = Ws(port, "/proto", extra="Sec-WebSocket-Protocol: chat, superchat\r\n")
    assert ws.field("sec-websocket-protocol") == "chat", ws.fields
    assert ws.read_message() == (1, b"chat")  # ws.protocol()
    ws.close()


@check
def cookie_and_views(port):
    # Cross pool size boundaries, then reuse a small buffer. The request
    # view must survive the 101 and multiple refills behind the handshake.
    for probe in ("still here", "a" * 3900, "b" * 5000, "again"):
        ws = Ws(port, "/info?read=1", extra="X-Probe: " + probe + "\r\n")
        assert ws.field("set-cookie") == "ws=1", ws.fields
        assert ws.read_message() == (1, b"/info " + probe.encode())
        ws.send_frame(2, b"x" * 32768)
        assert ws.read_message() == (1, probe.encode())
        ws.close()


# ------------------------------------------------------------------- messages


@check
def echo_lengths(port):
    ws = Ws(port)
    for n in [0, 1, 125, 126, 127, 511, 512, 1023, 1024, 4096, 65535, 65536]:
        payload = bytes((i * 7) & 0xFF for i in range(n))
        ws.send_frame(2, payload)
        assert ws.read_message() == (2, payload), n
    ws.send_frame(1, "héllo wörld €".encode())
    assert ws.read_message() == (1, "héllo wörld €".encode())
    ws.close()


@check
def many_messages_in_order(port):
    ws = Ws(port)
    for i in range(500):
        ws.send_frame(1, b"m%d" % i)
    for i in range(500):
        assert ws.read_message() == (1, b"m%d" % i), i
    ws.close()


@check
def a_burst_in_one_write(port):
    # Far more than the connection's input buffer has room for, handed to the socket at
    # once: messages of every short length, cut wherever the server's reads fall.
    ws = Ws(port)
    sent = [bytes((i * 31 + k) & 0xFF for k in range(i % 130)) for i in range(1500)]
    ws.s.sendall(b"".join(Ws.encode(2, m) for m in sent))
    for i, m in enumerate(sent):
        assert ws.read_message() == (2, m), i
    ws.close()


@check
def burst_with_partial_header_and_fragment(port):
    # The next short frame starts in the unread tail of the same read.
    # Split its mask across the refill, then switch to the fragment path.
    ws = Ws(port)
    first = Ws.encode(1, b"one") + Ws.encode(2, b"")
    second = Ws.encode(2, bytes(range(125)))
    ws.s.sendall(first + second[:4])
    assert ws.read_message() == (1, b"one")
    assert ws.read_message() == (2, b"")
    ws.s.sendall(second[4:] + Ws.encode(1, b"thr", fin=False) + Ws.encode(0, b"ee") + Ws.encode(1, b"four"))
    assert ws.read_message() == (2, bytes(range(125)))
    assert ws.read_message() == (1, b"three")
    assert ws.read_message() == (1, b"four")
    ws.close()


@check
def fragments_with_ping_between(port):
    ws = Ws(port)
    ws.send_frame(1, b"frag", fin=False)
    ws.send_frame(9, b"ping!")
    ws.send_frame(0, b"men", fin=False)
    ws.send_frame(0, b"ted", fin=True)
    fin, op, p = ws.read_frame()
    assert (op, p) == (10, b"ping!"), (op, p)  # the pong comes first
    assert ws.read_message() == (1, b"fragmented")
    ws.close()


@check
def text_split_inside_a_character(port):
    # UTF-8 is checked for the whole message, so a split character is fine.
    ws = Ws(port)
    e = "€".encode()
    ws.send_frame(1, b"a" + e[:1], fin=False)
    ws.send_frame(0, e[1:] + b"b")
    assert ws.read_message() == (1, b"a" + e + b"b")
    ws.close()


@check
def ping_pong(port):
    ws = Ws(port)
    ws.send_frame(10, b"unsolicited")  # ignored
    ws.send_frame(9, b"x" * 125)
    fin, op, p = ws.read_frame()
    assert (op, p) == (10, b"x" * 125), (op, len(p))
    ws.send_frame(9)
    fin, op, p = ws.read_frame()
    assert (op, p) == (10, b""), (op, p)
    ws.close()


@check
def a_reader_that_stops_for_a_while_is_kept(port):
    # A client that sends pings and reads nothing for a while (less than the
    # message timeout), then one message, then only reads: the connection
    # is kept, in cleartext and over TLS, and the message's echo comes,
    # which is queued behind the pongs that were waiting, though the client
    # sends nothing more to bring it. (Where the server reads on while its
    # socket is full, the echo and those pongs once stayed in it until the
    # client's next message.) One ping after that gets one pong: nothing
    # older was still held back. Every pong is a whole frame with its
    # ping's bytes; how many of the first pings are answered is the
    # server's to choose (it answers while little is waiting to go out).
    ws = Ws(port)
    ping = Ws.encode(9, b"p" * 100) * 200
    ws.s.setblocking(False)
    waits = (BlockingIOError, ssl.SSLWantWriteError, ssl.SSLWantReadError)
    until = time.time() + 0.4
    out = b""
    sent = 0
    held = False  # the last write is to be made again with the same bytes (TLS)
    while time.time() < until:
        if not out:
            out = ping
        try:
            n = ws.s.send(out)
        except waits:
            held = True
            time.sleep(0.01)
            continue
        held = False
        out = out[n:]
        sent += n
    assert sent > 1 << 20, "only %d bytes of pings went" % sent
    # The frame under way, to its end, and the message: without reading, if
    # the server takes them (over TLS it may read no further until the
    # client does: then they go while the client reads, below).
    if not held:
        out = out[: len(out) % len(Ws.encode(9, b"p" * 100))]
    out += Ws.encode(1, b"still here")
    try:
        while out:
            n = ws.s.send(out)
            out = out[n:]
    except waits:
        pass
    if not out:
        time.sleep(0.5)  # the server has the message, and waits, before its socket has room
    data = bytearray(ws.buf)
    pongs = 0
    echoed = False
    asked = False
    answered = 0
    until = time.time() + 10
    while answered == 0 and time.time() < until:
        idle = True
        if out:
            try:
                n = ws.s.send(out)
                out = out[n:]
                idle = False
            except waits:
                pass
        try:
            d = ws.s.recv(65536)
            if not d:
                raise Closed("closed after the client had stopped reading for a while")
            data += d
            idle = False
        except waits:
            pass
        while len(data) >= 2:
            n = data[1]
            h = 2
            if n == 126:
                if len(data) < 4:
                    break
                n = struct.unpack("!H", data[2:4])[0]
                h = 4
            if len(data) < h + n:
                break
            op, payload = data[0] & 0x0F, bytes(data[h : h + n])
            del data[: h + n]
            if op == 10 and not echoed:
                assert payload == b"p" * 100, "a pong of %d bytes" % len(payload)
                pongs += 1
            elif not echoed:
                assert (op, payload) == (1, b"still here"), (op, payload[:20])
                echoed = True
            else:
                # After the echo: the pong of the one ping, and nothing else.
                assert asked and (op, payload) == (10, b"one more"), "after the echo: opcode %d, %d bytes (%r)" % (op, len(payload), payload[:8])
                answered += 1
        if echoed and not asked:
            assert not out
            out = Ws.encode(9, b"one more")
            asked = True
        if idle:
            time.sleep(0.005)
    assert echoed, "no answer while the client only read (%d pongs; %d bytes still to send, %d read and not yet a frame: %s)" % (
        pongs, len(out), len(data), bytes(data[:8]).hex())
    assert answered == 1, "no pong for the one ping after the echo"
    assert pongs > 0
    assert not data, "%d bytes of a frame cut short" % len(data)
    ws.s.setblocking(True)
    ws.s.settimeout(5.0)
    ws.buf = bytes(data)
    ws.close()


@check
def bytes_split_across_reads(port):
    ws = Ws(port)
    m = os.urandom(4)
    payload = b"slowly"
    frame = bytes([0x81, 0x80 | len(payload)]) + m + bytes(c ^ m[i % 4] for i, c in enumerate(payload))
    for b in frame:
        ws.s.sendall(bytes([b]))
        time.sleep(0.005)
    assert ws.read_message() == (1, payload)
    ws.close()


# ------------------------------------------------------------------- closing


@check
def client_close_echoed(port):
    ws = Ws(port)
    ws.send_frame(8, struct.pack("!H", 1000) + b"bye")
    assert ws.expect_close(1000)[0] == 1000
    ws.expect_eof()


@check
def client_close_without_code(port):
    ws = Ws(port)
    ws.send_frame(8)
    fin, op, p = ws.read_frame()
    assert op == 8 and p == b"", (op, p)
    ws.expect_eof()


@check
def application_codes_echoed(port):
    for code in [1001, 1003, 1011, 3000, 4999]:
        ws = Ws(port)
        ws.send_frame(8, struct.pack("!H", code))
        ws.expect_close(code)
        ws.close()


@check
def server_closes(port):
    ws = Ws(port, "/goodbye")
    assert ws.read_message() == (1, b"bye")
    code, reason = ws.expect_close(4000)
    assert reason == b"done", reason
    ws.send_frame(8, struct.pack("!H", 4000))
    ws.expect_eof()


@check
def server_burst_crosses_send_queue(port):
    # More than twice the send queue in short frames, then a close.
    # A writer waiting for room must keep every frame in order.
    ws = Ws(port, "/count?burst=1")
    for i in range(5000):
        assert ws.read_message() == (1, b"x" * 120 + str(i).encode()), i
    ws.expect_close(1000)
    ws.send_frame(8, struct.pack("!H", 1000))
    ws.expect_eof()


@check
def handler_return_closes_1000(port):
    ws = Ws(port, "/count")
    for i in range(5):
        assert ws.read_message() == (1, b"n%d" % i)
    ws.expect_close(1000)
    ws.send_frame(8, struct.pack("!H", 1000))
    ws.expect_eof()


@check
def handler_failure_closes_1011(port):
    ws = Ws(port, "/fail")
    ws.expect_close(1011)
    ws.send_frame(8, struct.pack("!H", 1011))
    ws.expect_eof()


@check
def close_waits_then_gives_up(port):
    # The client never answers the server's close: the server closes the
    # connection itself within its two-second limit.
    ws = Ws(port, "/count")
    for i in range(5):
        ws.read_message()
    ws.expect_close(1000)
    t = time.time()
    ws.expect_eof(within=4.0)
    assert time.time() - t < 3.5, time.time() - t


@check
def data_after_client_close_is_dropped(port):
    ws = Ws(port)
    ws.send_frame(8, struct.pack("!H", 1000))
    ws.send_frame(1, b"too late")
    ws.expect_close(1000)
    ws.expect_eof()


# ----------------------------------------------------------- protocol errors


def expect_failure(port, code, send):
    ws = Ws(port)
    send(ws)
    ws.expect_close(code)
    ws.close()


@check
def unmasked_frame(port):
    expect_failure(port, 1002, lambda ws: ws.send_frame(1, b"plain", mask=False))


@check
def reserved_bits(port):
    for rsv in [1, 2, 4]:
        expect_failure(port, 1002, lambda ws: ws.send_frame(1, b"x", rsv=rsv))


@check
def reserved_opcodes(port):
    for op in [3, 7, 11, 15]:
        expect_failure(port, 1002, lambda ws: ws.send_frame(op, b"x"))


@check
def continuation_without_start(port):
    expect_failure(port, 1002, lambda ws: ws.send_frame(0, b"x"))


@check
def new_message_inside_fragmented_one(port):
    def send(ws):
        ws.send_frame(1, b"a", fin=False)
        ws.send_frame(1, b"b")

    expect_failure(port, 1002, send)


@check
def fragmented_control_frame(port):
    expect_failure(port, 1002, lambda ws: ws.send_frame(9, b"x", fin=False))


@check
def control_frame_too_long(port):
    expect_failure(port, 1002, lambda ws: ws.send_frame(9, b"x" * 126))


@check
def close_payload_of_one_byte(port):
    expect_failure(port, 1002, lambda ws: ws.send_frame(8, b"\x03"))


@check
def invalid_close_codes(port):
    for code in [0, 999, 1004, 1005, 1006, 1015, 1016, 2000, 2999, 5000]:
        expect_failure(port, 1002, lambda ws: ws.send_frame(8, struct.pack("!H", code)))


@check
def invalid_utf8_text(port):
    expect_failure(port, 1007, lambda ws: ws.send_frame(1, b"\xce\xba\xe1\xbd\xb9\xed\xa0\x80"))


@check
def invalid_utf8_close_reason(port):
    expect_failure(port, 1007, lambda ws: ws.send_frame(8, struct.pack("!H", 1000) + b"\xff\xfe"))


@check
def message_over_the_limit(port):
    # The test server allows 64 KiB per message.
    expect_failure(port, 1009, lambda ws: ws.send_frame(2, b"x" * (64 * 1024 + 1)))


@check
def fragments_over_the_limit(port):
    def send(ws):
        ws.send_frame(2, b"x" * 40000, fin=False)
        ws.send_frame(0, b"y" * 40000)

    expect_failure(port, 1009, send)


@check
def length_with_top_bit(port):
    def send(ws):
        ws.s.sendall(bytes([0x82, 0x80 | 127]) + struct.pack("!Q", 1 << 63) + os.urandom(4))

    expect_failure(port, 1002, send)


# --------------------------------------------- limits, offers, server pings


@check
def subprotocol_must_be_offered(port):
    # The handler picks "nope", which the client didn't offer: accept refuses.
    ws = Ws(port, "/proto-unoffered", extra="Sec-WebSocket-Protocol: chat\r\n", expect=500)
    ws.close()


@check
def invalid_protocol_offers_refused(port):
    many = ", ".join("p%d" % i for i in range(129))
    for offer in ["chat, chat", "a b", "chat,", "ch@t", many]:
        out = raw_request(port, upgrade_text("/proto", extra="Sec-WebSocket-Protocol: %s\r\n" % offer))
        assert out.startswith("HTTP/1.1 400"), (offer[:20], out)


@check
def repeated_key_or_version_refused(port):
    key = "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
    for extra in [key, key + "X-Test: t\r\n" + key, "Sec-WebSocket-Version: 13\r\n"]:
        out = raw_request(port, upgrade_text("/echo", extra=extra))
        assert out.startswith("HTTP/1.1 400"), (extra, out)


@check
def key_after_version(port):
    key = "dGhlIHNhbXBsZSBub25jZQ=="
    text = upgrade_text("/echo", key=None, extra="X-Test: t\r\nsEc-WebSocket-kEy: " + key + "\r\n")
    out = raw_request(port, text)
    assert out.startswith("HTTP/1.1 101"), out
    assert "Sec-WebSocket-Accept: " + accept_for(key) in out, out


@check
def server_ping(port):
    ws = Ws(port, "/pinger")
    fin, op, p = ws.read_frame()
    assert (op, p) == (9, b"hb"), (op, p)
    ws.send_frame(10, b"hb")
    assert ws.read_message() == (1, b"pinged, open True")
    ws.close()


@check
def oversized_send_refused(port):
    # Over ws_max_message: ERR_TOO_LARGE, and nothing went out before it.
    ws = Ws(port, "/big-send")
    assert ws.read_message() == (1, b"too large")
    ws.close()


@check
def message_timeout_closes_1008(port):
    # The test server allows 1 s per message. A frame's first bytes, then
    # nothing: the message never completes.
    ws = Ws(port)
    ws.s.sendall(bytes([0x81, 0x85]))
    t = time.time()
    code, reason = ws.expect_close(1008)
    assert reason == b"message timeout", reason
    assert 0.5 < time.time() - t < 3.0, time.time() - t
    ws.close()


@check
def control_frames_dont_extend_a_message(port):
    ws = Ws(port)
    ws.send_frame(1, b"part", fin=False)
    t = time.time()
    ws.s.settimeout(0.3)
    while time.time() - t < 4:
        try:
            ws.send_frame(9, b"k")  # pings keep coming; the message doesn't
        except OSError:
            break
        try:
            fin, op, p = ws.read_frame()
        except socket.timeout:
            continue
        if op == 8:
            assert struct.unpack("!H", p[:2])[0] == 1008, p
            assert time.time() - t < 2.5, time.time() - t
            ws.close()
            return
    raise AssertionError("no 1008 close while only pings arrived")


@check
def idle_between_messages_is_fine(port):
    ws = Ws(port)
    time.sleep(1.5)  # longer than the message limit, but no message is under way
    ws.send_frame(1, b"still here")
    assert ws.read_message() == (1, b"still here")
    ws.close()


@check
def many_small_fragments(port):
    # No count of fragments is kept: the message's size and its timeout bound it.
    ws = Ws(port)
    frames = [Ws.encode(1, b"a", fin=False)] + [Ws.encode(0, b"a", fin=False)] * 19998 + [Ws.encode(0, b"a")]
    ws.s.sendall(b"".join(frames))  # 20,000 frames
    assert ws.read_message() == (1, b"a" * 20000)
    ws.close()


@check
def empty_fragments_without_end_time_out(port):
    # Fragments that carry nothing never reach the size limit; the message's timeout ends it.
    ws = Ws(port)
    ws.send_frame(1, b"a", fin=False)
    deadline = time.time() + 5
    try:
        while time.time() < deadline:
            ws.s.sendall(Ws.encode(0, b"", fin=False) * 200)
            time.sleep(0.05)
    except OSError:
        pass  # the server has closed already
    ws.expect_close(1008)
    ws.close()


# --------------------------------------------------- permessage-deflate (RFC 7692)

TAIL = b"\x00\x00\xff\xff"


def pmd(port, offer="permessage-deflate", path="/echo"):
    """A WebSocket whose handshake offers `offer`."""
    return Ws(port, path, extra="Sec-WebSocket-Extensions: %s\r\n" % offer)


def compress_payload(comp, data):
    """A message's payload as a client codes it (7.2.1): a sync flush, its
    00 00 FF FF dropped. `comp` keeps its window between messages (context
    takeover) unless the caller makes a new one."""
    out = comp.compress(data) + comp.flush(zlib.Z_SYNC_FLUSH)
    assert out.endswith(TAIL)
    return out[:-4]


def new_comp(bits=15):
    return zlib.compressobj(6, zlib.DEFLATED, -bits)


def send_compressed(ws, comp, data, op=2, pieces=1):
    payload = compress_payload(comp, data)
    if pieces <= 1:
        ws.send_frame(op, payload, rsv=4)
        return payload
    step = max(1, len(payload) // pieces)
    parts = [payload[i : i + step] for i in range(0, len(payload), step)] or [b""]
    for i, part in enumerate(parts):
        last = i == len(parts) - 1
        ws.send_frame(op if i == 0 else 0, part, fin=last, rsv=4 if i == 0 else 0)
    return payload


def strict_inflate(payload, bits):
    """Decode a payload with a window of 2^bits, a byte of output per call:
    zlib then checks every distance against what its window holds ("invalid
    distance too far back")."""
    d = zlib.decompressobj(wbits=-bits)
    data = payload + TAIL
    out = b""
    while True:
        chunk = d.decompress(data, 1)
        out += chunk
        data = d.unconsumed_tail
        if not chunk and not data:
            return out


def read_echo(ws, bits=15):
    """The next data message, decoded: (op, data, compressed). The server
    codes each message on its own (server_no_context_takeover), so a new
    decoder reads each."""
    fin, op, p = ws.read_frame()
    assert fin, "the server fragments"
    if ws.rsv & 4:
        return op, zlib.decompressobj(wbits=-bits).decompress(p + TAIL), True
    assert ws.rsv == 0, ws.rsv
    return op, p, False


def text_stream(n, seed):
    rnd = random.Random(seed)
    words = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho".split()
    out = []
    size = 0
    while size < n:
        w = rnd.choice(words) + ("\n" if rnd.random() < 0.1 else " ")
        out.append(w)
        size += len(w)
    return "".join(out).encode()[:n]


@check
def deflate_negotiation(port):
    base = "permessage-deflate; server_no_context_takeover"
    cases = [
        ("permessage-deflate", base),
        ("permessage-deflate; client_max_window_bits", base),
        ("permessage-deflate; server_no_context_takeover", base),
        ("permessage-deflate; client_no_context_takeover", base + "; client_no_context_takeover"),
        ("permessage-deflate; server_max_window_bits=10", base + "; server_max_window_bits=10"),
        ('permessage-deflate; server_max_window_bits="9"', base + "; server_max_window_bits=9"),
        (
            "permessage-deflate; client_no_context_takeover; server_max_window_bits=15; client_max_window_bits=12",
            base + "; client_no_context_takeover; server_max_window_bits=15",
        ),
        # A declined offer falls back to the next (7.1.3); others are passed over.
        ("permessage-deflate; foo, permessage-deflate; client_no_context_takeover", base + "; client_no_context_takeover"),
        ("x-webkit-deflate-frame, permessage-deflate", base),
        # Declined, with nothing to fall back to: no extension.
        ("permessage-deflate; server_max_window_bits=7", None),
        ("permessage-deflate; server_max_window_bits", None),
        ("permessage-deflate; client_max_window_bits=16", None),
        ("permessage-deflate; client_no_context_takeover=1", None),
        ("permessage-deflate; server_no_context_takeover; server_no_context_takeover", None),
        ("x-webkit-deflate-frame", None),
    ]
    for offer, want in cases:
        ws = pmd(port, offer)
        assert ws.field("sec-websocket-extensions") == want, (offer, ws.fields)
        ws.close()
    # Offers in two fields, in order.
    ws = Ws(port, extra="Sec-WebSocket-Extensions: x-foo\r\nSec-WebSocket-Extensions: permessage-deflate\r\n")
    assert ws.field("sec-websocket-extensions") == base, ws.fields
    ws.close()
    # Without an offer, no answer; RSV1 is then a protocol error.
    ws = Ws(port)
    assert ws.field("sec-websocket-extensions") is None, ws.fields
    ws.send_frame(1, compress_payload(new_comp(), b"hello"), rsv=4)
    ws.expect_close(1002)
    ws.close()


@check
def deflate_off_by_default(port):
    # The drain server runs with the default configuration.
    if not DRAIN_PORT:
        return
    ws = pmd(DRAIN_PORT)
    assert ws.field("sec-websocket-extensions") is None, ws.fields
    ws.send_frame(1, compress_payload(new_comp(), b"hello"), rsv=4)
    ws.expect_close(1002)
    ws.close()


@check
def deflate_echo_with_context_takeover(port):
    # One client compressor for every message, so later messages refer
    # back into earlier ones; the server decodes with the window it kept.
    ws = pmd(port)
    comp = new_comp()
    stream = text_stream(600_000, 1)
    sizes = [1, 10, 100, 1000, 5000, 20000, 40000, 63000, 3, 700]
    at = 0
    compressed = 0
    for i, n in enumerate(sizes * 3):
        data = stream[at : at + n]
        at += n
        op = 1 if i % 2 else 2
        send_compressed(ws, comp, data, op)
        got = read_echo(ws)
        assert got[:2] == (op, data), (i, n, len(got[1]))
        compressed += got[2]
    assert compressed >= 20, compressed  # the larger echoes came back compressed
    ws.close()


@check
def deflate_window_across_many_messages(port):
    # Hundreds of messages, each repeating a piece from up to 32 KiB back
    # in what the client sent before: the server's window must hold the
    # right bytes as it slides.
    rnd = random.Random(7)
    ws = pmd(port)
    comp = new_comp()
    history = b""
    pending = []
    for i in range(400):
        fresh = bytes(rnd.getrandbits(8) for _ in range(rnd.randint(0, 200)))
        piece = b""
        if len(history) > 1000:
            back = rnd.randint(300, min(len(history), 32700))
            piece = history[len(history) - back : len(history) - back + rnd.randint(50, 250)]
        data = fresh + piece + fresh[:20]
        send_compressed(ws, comp, data, 2)
        history += data
        pending.append(data)
        if len(pending) == 20:
            for want in pending:
                assert read_echo(ws)[:2] == (2, want), i
            pending = []
    for want in pending:
        assert read_echo(ws)[:2] == (2, want)
    ws.close()


@check
def deflate_client_no_context_takeover(port):
    ws = pmd(port, "permessage-deflate; client_no_context_takeover")
    assert "client_no_context_takeover" in ws.field("sec-websocket-extensions"), ws.fields
    for i in range(20):
        data = text_stream(3000 + i, 2)
        send_compressed(ws, new_comp(), data, 1)  # a new compressor each time
        assert read_echo(ws)[:2] == (1, data), i
    ws.close()


@check
def deflate_fragmented_with_ping_between(port):
    ws = pmd(port)
    comp = new_comp()
    data = text_stream(20000, 3)
    payload = compress_payload(comp, data)
    third = len(payload) // 3
    ws.send_frame(1, payload[:third], fin=False, rsv=4)  # RSV1 on the first frame only
    ws.send_frame(9, b"ping!")
    ws.send_frame(0, payload[third : 2 * third], fin=False)
    ws.send_frame(0, b"", fin=False)  # an empty fragment
    ws.send_frame(0, payload[2 * third :])
    fin, op, p = ws.read_frame()
    assert (op, p, ws.rsv) == (10, b"ping!", 0), (op, p, ws.rsv)  # control frames: never compressed
    assert read_echo(ws)[:2] == (1, data)
    # Many small fragments, then a message after it on the same window.
    send_compressed(ws, comp, data[:5000], 2, pieces=50)
    assert read_echo(ws)[:2] == (2, data[:5000])
    send_compressed(ws, comp, data[:5000], 2)
    assert read_echo(ws)[:2] == (2, data[:5000])
    ws.close()


@check
def deflate_uncompressed_messages_between(port):
    # A message may always go uncompressed (RSV1 clear); it isn't part of
    # the window, which carries on from the last compressed one.
    ws = pmd(port)
    comp = new_comp()
    a = text_stream(4000, 4)
    send_compressed(ws, comp, a, 1)
    assert read_echo(ws)[:2] == (1, a)
    ws.send_frame(2, b"plain bytes " * 50)
    assert read_echo(ws)[:2] == (2, b"plain bytes " * 50)
    send_compressed(ws, comp, a, 1)  # all matches into the first message
    assert read_echo(ws)[:2] == (1, a)
    ws.close()


@check
def deflate_small_and_empty_messages(port):
    ws = pmd(port)
    comp = new_comp()
    # Too short to get smaller: the echo goes uncompressed.
    send_compressed(ws, comp, b"hi", 1)
    assert read_echo(ws) == (1, b"hi", False)
    # The empty message: one byte (an empty stored block's header, 7.2.3.6),
    # or no payload at all, as zlib-based decoders take it.
    send_compressed(ws, comp, b"", 2)
    assert read_echo(ws)[:2] == (2, b"")
    ws.send_frame(2, b"", rsv=4)
    assert read_echo(ws)[:2] == (2, b"")
    # A text that compresses: the echo has RSV1 set.
    big = b"0123456789" * 100
    send_compressed(ws, comp, big, 1)
    assert read_echo(ws) == (1, big, True)
    ws.close()


@check
def deflate_bfinal_message(port):
    # 7.2.3.4: a message coded as a whole stream (BFINAL set), then an
    # empty block's header; and one with nothing after the final block.
    ws = pmd(port, "permessage-deflate; client_no_context_takeover")
    data = text_stream(2000, 5)
    c = new_comp()
    whole = c.compress(data) + c.flush(zlib.Z_FINISH)
    ws.send_frame(1, whole + b"\x00", rsv=4)
    assert read_echo(ws)[:2] == (1, data)
    ws.send_frame(1, whole, rsv=4)
    assert read_echo(ws)[:2] == (1, data)
    ws.close()


@check
def deflate_rfc_frames(port):
    # 7.2.3.1's payload in one frame, then in two; 7.2.3.3's stored block;
    # 7.2.3.2's second "Hello", coded against the first.
    ws = pmd(port)
    ws.send_frame(1, bytes.fromhex("f248cdc9c90700"), rsv=4)
    assert read_echo(ws)[:2] == (1, b"Hello")
    ws.send_frame(1, bytes.fromhex("f248cd"), fin=False, rsv=4)
    ws.send_frame(0, bytes.fromhex("c9c90700"))
    assert read_echo(ws)[:2] == (1, b"Hello")
    ws.send_frame(1, bytes.fromhex("000500faff48656c6c6f00"), rsv=4)
    assert read_echo(ws)[:2] == (1, b"Hello")
    ws.send_frame(1, bytes.fromhex("f200110000"), rsv=4)
    assert read_echo(ws)[:2] == (1, b"Hello")
    ws.close()


@check
def deflate_server_max_window_bits(port):
    # The server's matches stay inside the window the client asked for: a
    # decoder with that window, checking every distance, reads its echoes.
    noise = bytes(random.Random(3).getrandbits(8) for _ in range(1500))
    for bits in (8, 9, 12):
        ws = pmd(port, "permessage-deflate; server_max_window_bits=%d" % bits)
        want = "permessage-deflate; server_no_context_takeover; server_max_window_bits=%d" % bits
        assert ws.field("sec-websocket-extensions") == want, ws.fields
        comp = new_comp()
        packed = 0
        for data in [b"abcdefgh" * 300, noise + noise, text_stream(9000, bits), noise[:200] * 12]:
            send_compressed(ws, comp, data, 2)
            fin, op, p = ws.read_frame()
            packed += ws.rsv == 4
            got = strict_inflate(p, bits) if ws.rsv & 4 else p
            assert (op, got) == (2, data), (bits, len(data))
        assert packed >= 3, (bits, packed)
        ws.close()


@check
def deflate_bomb_closes_1009(port):
    # 4 MiB of zeros in about 4 KiB: the decoder stops at the 64 KiB limit.
    ws = pmd(port)
    t = time.time()
    ws.send_frame(2, compress_payload(new_comp(), b"\x00" * (4 << 20)), rsv=4)
    ws.expect_close(1009)
    assert time.time() - t < 2.0, time.time() - t
    ws.close()
    # Just over the limit once decoded, the same; exactly at it, fine.
    ws = pmd(port)
    ws.send_frame(1, compress_payload(new_comp(), b"a" * (64 * 1024 + 1)), rsv=4)
    ws.expect_close(1009)
    ws.close()
    ws = pmd(port)
    ws.send_frame(1, compress_payload(new_comp(), b"a" * (64 * 1024)), rsv=4)
    assert read_echo(ws)[:2] == (1, b"a" * (64 * 1024))
    ws.close()
    # A compressed payload itself over the limit, in fragments.
    ws = pmd(port)
    noise = os.urandom(40000)
    ws.send_frame(2, noise, fin=False, rsv=4)
    ws.send_frame(0, noise)
    ws.expect_close(1009)
    ws.close()


@check
def deflate_protocol_errors(port):
    def run(code, send, offer="permessage-deflate"):
        ws = pmd(port, offer)
        send(ws)
        ws.expect_close(code)
        ws.close()

    payload = compress_payload(new_comp(), text_stream(3000, 6))
    # RSV1 on a continuation frame, on control frames; RSV2 and RSV3 still reserved.
    run(1002, lambda ws: (ws.send_frame(1, payload[:10], fin=False, rsv=4), ws.send_frame(0, payload[10:], rsv=4)))
    run(1002, lambda ws: ws.send_frame(9, b"x", rsv=4))
    run(1002, lambda ws: ws.send_frame(8, struct.pack("!H", 1000), rsv=4))
    run(1002, lambda ws: ws.send_frame(1, payload, rsv=6))
    run(1002, lambda ws: ws.send_frame(1, payload, rsv=2))
    # Not deflate: block type 3; cut short; a distance before the start
    # (7.2.3.2's second "Hello" on its own).
    run(1002, lambda ws: ws.send_frame(2, b"\xff\xff\xff", rsv=4))
    run(1002, lambda ws: ws.send_frame(2, payload[: len(payload) // 2], rsv=4))
    run(1002, lambda ws: ws.send_frame(2, bytes.fromhex("f200110000"), rsv=4))

    # Under client_no_context_takeover the window isn't kept between messages.
    def second_hello(ws):
        ws.send_frame(1, bytes.fromhex("f248cdc9c90700"), rsv=4)
        assert read_echo(ws)[:2] == (1, b"Hello")
        ws.send_frame(1, bytes.fromhex("f200110000"), rsv=4)

    run(1002, second_hello, "permessage-deflate; client_no_context_takeover")
    # Decoded text must be UTF-8.
    bad = b"ok \xce\xba\xe1\xbd\xb9\xed\xa0\x80"
    run(1007, lambda ws: ws.send_frame(1, compress_payload(new_comp(), bad), rsv=4))


# ------------------------------------------------------------------- draining


@check
def drain_closes_with_1001(port):
    if not DRAIN_PORT:
        return
    ws = Ws(DRAIN_PORT, "/hold", timeout=10)
    ws.send_frame(9, b"alive")
    assert ws.read_frame()[1:] == (10, b"alive")  # waiting in receive
    open(DRAIN_FILE, "w").close()
    t = time.time()
    code, _ = ws.expect_close(1001)
    assert time.time() - t < 1.0, time.time() - t  # not the grace period
    ws.send_frame(8, struct.pack("!H", 1001))
    ws.expect_eof()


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
            print("ok   %-40s %.2fs" % (fn.__name__, time.time() - t), flush=True)
        except Exception as e:  # noqa: BLE001
            failed += 1
            print("FAIL %-40s %r" % (fn.__name__, e), flush=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
