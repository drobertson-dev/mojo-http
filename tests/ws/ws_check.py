"""WebSocket conformance and behaviour checks against tests/ws/ws_server.mojo
(RFC 6455), through raw frames. Run by scripts/ws-check.sh.

    python3 ws_check.py PORT [--tls] [--drain PORT FILE] [FILTER]

Standard library only. Each check opens its own connection; frames sent are
masked (as a client must) and frames received must be unmasked. With
--drain, the drain check uses a second server, which shuts down when the
check creates FILE.
"""

import base64
import hashlib
import os
import socket
import ssl
import struct
import sys
import time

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
def subprotocol(port):
    ws = Ws(port, "/proto", extra="Sec-WebSocket-Protocol: chat, superchat\r\n")
    assert ws.field("sec-websocket-protocol") == "chat", ws.fields
    assert ws.read_message() == (1, b"chat")  # ws.protocol()
    ws.close()


@check
def cookie_and_views(port):
    ws = Ws(port, "/info", extra="X-Probe: still here\r\n")
    assert ws.field("set-cookie") == "ws=1", ws.fields
    assert ws.read_message() == (1, b"/info still here")
    ws.close()


# ------------------------------------------------------------------- messages


@check
def echo_lengths(port):
    ws = Ws(port)
    for n in [0, 1, 125, 126, 127, 65535, 65536]:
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
    for extra in ["Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n", "Sec-WebSocket-Version: 13\r\n"]:
        out = raw_request(port, upgrade_text("/echo", extra=extra))
        assert out.startswith("HTTP/1.1 400"), (extra, out)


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
def fragments_at_the_cap(port):
    ws = Ws(port)
    frames = [Ws.encode(1, b"a", fin=False)] + [Ws.encode(0, b"a", fin=False)] * 4094 + [Ws.encode(0, b"a")]
    ws.s.sendall(b"".join(frames))  # 4096 frames
    assert ws.read_message() == (1, b"a" * 4096)
    ws.close()


@check
def fragments_over_the_cap(port):
    ws = Ws(port)
    frames = [Ws.encode(1, b"a", fin=False)] + [Ws.encode(0, b"a", fin=False)] * 4095 + [Ws.encode(0, b"a")]
    ws.s.sendall(b"".join(frames))  # 4097 frames
    ws.expect_close(1008)
    ws.close()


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
