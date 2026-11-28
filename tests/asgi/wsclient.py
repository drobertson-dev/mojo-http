"""A small WebSocket client (RFC 6455) for the ASGI checkers: raw frames
over a connected socket (plain or TLS), so each case controls exactly what
is sent. Standard library only."""

import base64
import os
import socket
import struct


class Closed(Exception):
    pass


class WsClient:
    def __init__(self, sock, path, extra=b"", key=None):
        """Send the opening handshake for `path` and read the response head:
        `status` and `fields` (lowercased names, lists of values)."""
        self.s = sock
        self.key = key or base64.b64encode(os.urandom(16)).decode()
        head = (b"GET " + path.encode() + b" HTTP/1.1\r\nHost: example.test\r\nUpgrade: websocket\r\n"
                + b"Connection: Upgrade\r\nSec-WebSocket-Key: " + self.key.encode()
                + b"\r\nSec-WebSocket-Version: 13\r\n" + extra + b"\r\n")
        self.s.sendall(head)
        self.buf = b""
        while b"\r\n\r\n" not in self.buf:
            data = self.s.recv(65536)
            if not data:
                raise Closed("closed during the handshake: %r" % self.buf)
            self.buf += data
        head, self.buf = self.buf.split(b"\r\n\r\n", 1)
        lines = head.decode("latin-1").split("\r\n")
        self.status = int(lines[0].split()[1])
        self.fields = {}
        for line in lines[1:]:
            k, v = line.split(":", 1)
            self.fields.setdefault(k.strip().lower(), []).append(v.strip())

    def field(self, name):
        values = self.fields.get(name)
        return values[0] if values else None

    def send(self, op, payload=b"", fin=True):
        """One masked frame."""
        n = len(payload)
        head = bytes([(0x80 if fin else 0) | op])
        if n < 126:
            head += bytes([0x80 | n])
        elif n < 65536:
            head += bytes([0x80 | 126]) + struct.pack("!H", n)
        else:
            head += bytes([0x80 | 127]) + struct.pack("!Q", n)
        mask = os.urandom(4)
        key = (mask * (n // 4 + 1))[:n]
        data = (int.from_bytes(payload, "little") ^ int.from_bytes(key, "little")).to_bytes(n, "little")
        self.s.sendall(head + mask + data)

    def close(self, code=1000, reason=b""):
        self.send(8, struct.pack("!H", code) + reason)

    def _need(self, n):
        while len(self.buf) < n:
            data = self.s.recv(65536)
            if not data:
                raise Closed("connection closed")
            self.buf += data

    def frame(self):
        """(fin, opcode, payload) of the next frame."""
        self._need(2)
        b0, b1 = self.buf[0], self.buf[1]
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
        payload = self.buf[h:h + n]
        self.buf = self.buf[h + n:]
        return (b0 & 0x80) != 0, b0 & 0x0F, payload

    def message(self):
        """The next message, as (opcode, payload), fragments joined; a close
        frame as (8, (code, reason)). Pongs are skipped."""
        parts = []
        first = None
        while True:
            fin, op, payload = self.frame()
            if op == 8:
                code = struct.unpack("!H", payload[:2])[0] if len(payload) >= 2 else 1005
                return 8, (code, payload[2:].decode("utf-8", "replace"))
            if op == 10:
                continue
            if op != 0:
                first = op
            parts.append(payload)
            if fin:
                return first, b"".join(parts)

    def eof(self, within=3.0):
        """Whether the server closes the connection within `within` seconds
        (what's still sent is read and dropped)."""
        self.s.settimeout(within)
        try:
            while self.s.recv(65536):
                pass
            return True
        except socket.timeout:
            return False
        except OSError:
            return True  # reset, or TLS ended without close_notify
