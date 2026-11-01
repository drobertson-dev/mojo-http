"""A small HTTP/2 client for the ASGI checkers (hyperframe and hpack): it
sends exactly the fields it is given, with no cookie joining or splitting
of its own, over cleartext (prior knowledge) or TLS (ALPN h2).

    c = Client("http://127.0.0.1:8000")
    fields, body = c.get("/scope", [("cookie", "a=1"), ("cookie", "b=2")])

`available()` says whether the libraries are there; a checker without them
reports its HTTP/2 cases as not_run.
"""

import socket
import ssl
import urllib.parse


def available():
    try:
        import hpack  # noqa: F401
        import hyperframe  # noqa: F401
    except ImportError:
        return False
    return True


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
        self.scheme = "https" if u.scheme == "https" else "http"
        self.encoder = Encoder()
        self.decoder = Decoder()
        self.next_id = 1
        self.streams = {}
        self.blocks = {}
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

    def send(self, path, fields=(), end=True, method="GET"):
        from hyperframe.frame import HeadersFrame

        sid = self.next_id
        self.next_id += 2
        block = self.encoder.encode(
            [(":method", method), (":scheme", self.scheme), (":path", path), (":authority", "x")] + list(fields),
            huffman=False,
        )
        h = HeadersFrame(sid, block)
        h.flags.add("END_HEADERS")
        if end:
            h.flags.add("END_STREAM")
        self.sock.sendall(h.serialize())
        self.streams[sid] = {"headers": [], "body": b"", "done": False, "reset": False}
        return sid

    def data(self, sid, data, end=False):
        """DATA on stream `sid`, in frames of at most 16 KiB (the default
        SETTINGS_MAX_FRAME_SIZE), within the stream's initial window."""
        from hyperframe.frame import DataFrame

        pieces = [data[i:i + 16384] for i in range(0, len(data), 16384)] or [b""]
        for k, piece in enumerate(pieces):
            f = DataFrame(sid, piece)
            if end and k == len(pieces) - 1:
                f.flags.add("END_STREAM")
            self.sock.sendall(f.serialize())

    def first_data(self, sid):
        """Read frames until stream `sid`'s first DATA (or its end): the
        seconds it took."""
        import time

        t0 = time.time()
        while not self.streams[sid]["body"] and not self.streams[sid]["done"]:
            self._one()
        return time.time() - t0

    def goaway(self, code=0):
        """GOAWAY(last stream 0, `code`): no new streams, the connection
        kept."""
        from hyperframe.frame import GoAwayFrame

        self.sock.sendall(GoAwayFrame(0, last_stream_id=0, error_code=code).serialize())

    def reset(self, sid):
        from hyperframe.frame import RstStreamFrame

        self.sock.sendall(RstStreamFrame(sid, error_code=8).serialize())  # CANCEL
        self.streams[sid]["done"] = True

    def wait(self, sid):
        """Read frames until stream `sid` ends; its (headers, body)."""
        while not self.streams[sid]["done"]:
            self._one()
        s = self.streams[sid]
        return s["headers"], s["body"]

    def _one(self):
        """Read and handle one frame."""
        from hyperframe.frame import (
            DataFrame, GoAwayFrame, HeadersFrame, PingFrame, RstStreamFrame, SettingsFrame, WindowUpdateFrame,
            ContinuationFrame,
        )

        block = self.blocks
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
            # NO_ERROR: the server drains (streams it took still finish).
            if f.error_code != 0 or any(not v["done"] and k > f.last_stream_id for k, v in self.streams.items()):
                raise ConnectionError("GOAWAY " + str(f.error_code) + ", last stream " + str(f.last_stream_id))
        elif isinstance(f, (HeadersFrame, ContinuationFrame)) and f.stream_id in self.streams:
            block[f.stream_id] = block.get(f.stream_id, b"") + f.data
            if "END_HEADERS" in f.flags:
                self.streams[f.stream_id]["headers"] += [
                    # Latin-1: a value that isn't UTF-8 (obs-text) comes through whole.
                    (bytes(n).decode("latin-1"), bytes(v).decode("latin-1"))
                    for n, v in self.decoder.decode(block.pop(f.stream_id), raw=True)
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
            self.streams[f.stream_id]["code"] = f.error_code
        elif isinstance(f, WindowUpdateFrame):
            pass

    def get(self, path, fields=()):
        return self.wait(self.send(path, fields))

    def close(self):
        self.sock.close()
