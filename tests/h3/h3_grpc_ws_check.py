"""Two things over HTTP/3 that the other lanes check over HTTP/2: gRPC
calls and their deadlines, and WebSockets through the reverse proxy.
aioquic is the client (h3_check.py's `Client`).

    python h3_grpc_ws_check.py grpc PORT     # tests/h2/h2_server.mojo started with `h3`
    python h3_grpc_ws_check.py ws PORT       # tests/ws/ws_proxy.mojo started with `--h3`,
                                             # in front of tests/ws/ws_server.mojo
    python h3_grpc_ws_check.py proxy PORT    # tests/grpc/proxy/gateway.mojo over TLS, in
                                             # front of that h2_server (HTTP/2 over TLS)

gRPC: a unary call and its trailers; a call past its `grpc-timeout`
answered DEADLINE_EXCEEDED when the time is up, its handler stopped
there; one within its deadline; a stream cut by its deadline, what it had
sent kept; a call with no deadline.

`proxy`: the gRPC checks again, asked of the gateway over HTTP/3, which
passes each call on over HTTP/2; then both ways at once (a message sent
only when the last one's answer has come), and a call its client resets,
which stops the upstream's handler.

WebSockets: an extended CONNECT (RFC 9220) to the proxy, which asks its
HTTP/1.1 upstream and carries the messages: text and 300 KB of binary
echoed, fifty messages in order, a ping answered, the subprotocol the
upstream chose, each side's close reaching the other with its code and
reason, an upstream that answers the handshake with a 403, and five at
once.
"""

import asyncio
import ssl
import struct
import sys
import time

sys.path.insert(0, "tests/h3")
from h3_check import H3_ALPN, Client, QuicConfiguration, Ws, check, connect  # noqa: E402


def varint(n):
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        out.append(b | 0x80 if n else b)
        if not n:
            return bytes(out)


def frame(data):
    return b"\x00" + len(data).to_bytes(4, "big") + data


def messages(data):
    out = []
    while len(data) >= 5:
        n = int.from_bytes(data[1:5], "big")
        out.append(bytes(data[5 : 5 + n]))
        data = data[5 + n :]
    return out


def fields_of(data):
    """A message of varint fields: {number: value}."""
    out = {}
    i = 0
    while i < len(data):
        key = data[i]
        i += 1
        v = 0
        shift = 0
        while True:
            b = data[i]
            i += 1
            v |= (b & 0x7F) << shift
            shift += 7
            if not b & 0x80:
                break
        out[key >> 3] = v
    return out


async def call(c, path, message, timeout=None):
    """A gRPC call: its status (from the trailers, or the fields of a
    response that is nothing else) and its messages."""
    extra = [(b"content-type", b"application/grpc"), (b"te", b"trailers")]
    if timeout:
        extra.append((b"grpc-timeout", timeout))
    r = await c.request(b"POST", path, frame(message), extra=extra)
    if "reset" in r:
        return "reset %x" % r["reset"], []
    status = r["trailers"].get("grpc-status", r["headers"].get("grpc-status"))
    return status, messages(bytes(r["body"]))


async def stops(c):
    """What became of the server's sleeping calls: slept through, woken
    early, and how long the last one woken had slept (ms)."""
    _, got = await call(c, b"/test.Check/Stops", b"")
    f = fields_of(got[0]) if got else {}
    return f.get(1, 0), f.get(2, 0), f.get(3, 0)


class Call:
    """A gRPC call whose stream stays open: messages sent and read one at
    a time (the stream's bytes gathered as a WebSocket's are, by `Ws`)."""

    def __init__(self, c, path):
        self.c = c
        self.sid = c._quic.get_next_available_stream_id()
        self.s = Ws(c, self.sid)
        c.sockets[self.sid] = self.s
        c.http.send_headers(self.sid, [(b":method", b"POST"), (b":scheme", b"https"), (b":authority", b"localhost"), (b":path", path),
                                       (b"content-type", b"application/grpc"), (b"te", b"trailers")], end_stream=False)
        c.transmit()

    def send(self, message, end=False):
        self.c.http.send_data(self.sid, frame(message), end_stream=end)
        self.c.transmit()

    def finish(self):
        self.s.finish()

    def reset(self):
        self.c._quic.reset_stream(self.sid, 0x10C)  # H3_REQUEST_CANCELLED
        self.c._quic.stop_stream(self.sid, 0x10C)
        self.c.transmit()

    async def read(self, timeout=5):
        """The next message, or None once the stream is over."""
        loop = asyncio.get_running_loop()
        deadline = loop.time() + timeout
        while True:
            b = self.s.buf
            if len(b) >= 5 and len(b) >= 5 + int.from_bytes(b[1:5], "big"):
                n = int.from_bytes(b[1:5], "big")
                m = bytes(b[5 : 5 + n])
                del b[: 5 + n]
                return m
            if self.s.ended or self.s.reset is not None:
                return None
            self.s.news.clear()
            await asyncio.wait_for(self.s.news.wait(), max(deadline - loop.time(), 0.01))


async def grpc(port, through=""):
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as c:
        status, got = await call(c, b"/test.Check/Echo", b"\x0a\x05hello")
        check(status == "0" and got == [b"\x0a\x05hello"], f"gRPC over HTTP/3{through}: a unary call, its status in the trailers ({status}, {got})")

        before = await stops(c)
        start = time.monotonic()
        status, got = await call(c, b"/test.Check/Sleep", b"\x08" + varint(5000), b"300m")
        took = time.monotonic() - start
        check(status == "4" and got == [], f"a unary call past its deadline: DEADLINE_EXCEEDED, and no message ({status}, {got})")
        check(0.25 <= took < 2.5, f"... when its time was up, not when its handler would have ended ({took:.2f} s)")
        after = await stops(c)
        check(after[1] == before[1] + 1 and 250 <= after[2] < 2500, f"... and its handler was stopped there ({before}, {after})")

        status, got = await call(c, b"/test.Check/Sleep", b"\x08" + varint(50), b"5S")
        check(status == "0" and got == [b"\x08\x01"], f"a call within its deadline: answered ({status}, {got})")
        check((await stops(c))[0] == after[0] + 1, "... its handler left to finish")

        before = await stops(c)
        start = time.monotonic()
        status, got = await call(c, b"/test.Check/Drip", b"", b"350m")
        took = time.monotonic() - start
        check(status == "4" and 2 <= len(got) <= 5 and got[0] == b"\x08\x01",
              f"a stream past its deadline: what it had sent, then DEADLINE_EXCEEDED in the trailers ({status}, {got})")
        check(0.3 <= took < 2.5, f"... when its time was up ({took:.2f} s)")
        after = await stops(c)
        check(after[1] == before[1] + 1, f"... and its handler was stopped there ({before}, {after})")

        status, got = await call(c, b"/test.Check/Sleep", b"\x08" + varint(30))
        check(status == "0" and got == [b"\x08\x01"], f"a call with no deadline: answered ({status}, {got})")

        status, got = await call(c, b"/test.Check/Deadline", b"", b"2S")
        left = fields_of(got[0]).get(1, -1) if got else -1
        check(status == "0" and 1000 < left <= 2000, f"the handler sees what its deadline leaves ({status}, {left} ms)")

        # Both ways at once: the next message goes only when the last one's
        # answer has come.
        chat = Call(c, b"/test.Check/Chat")
        got = []
        for i in range(10):
            chat.send(b"\x08" + varint(i + 1))
            got.append(await chat.read())
        chat.finish()
        last = await chat.read()
        check(got == [b"\x08" + varint(i + 1) for i in range(10)] and last is None and chat.s.ended,
              f"both ways at once: ten rounds, each answered before the next is sent ({got}, {last})")
        check(chat.s.headers.get("grpc-status") == "0", f"... and its status after them ({chat.s.headers})")

        # A call its client gives up part way.
        before = await stops(c)
        gone = Call(c, b"/test.Check/Sleep")
        gone.send(b"\x08" + varint(5000), end=True)
        await asyncio.sleep(0.2)
        gone.reset()
        for _ in range(100):
            after = await stops(c)
            if after[1] == before[1] + 1:
                break
            await asyncio.sleep(0.02)
        check(after[1] == before[1] + 1 and after[2] < 2500, f"a call its client resets: the handler is stopped ({before}, {after})")


async def ws(port):
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as c:
        r = await c.request(b"GET", b"/info")
        check(r["headers"].get(":status") in ("200", "426", "400", "404"), f"the proxy answers over HTTP/3 ({r['headers'].get(':status')})")
        w = await c.websocket(b"/echo")
        check(w.headers.get(":status") == "200", f"a WebSocket through the proxy, over HTTP/3: accepted with a 200 ({w.headers})")
        w.send(1, "héllo through the proxy".encode())
        check(await w.read() == (True, 1, "héllo through the proxy".encode()), "text echoed by the upstream")
        big = bytes((i * 7 + i // 251) % 256 for i in range(300_000))
        w.send(2, big)
        check(await w.read(10) == (True, 2, big), "300 KB of binary echoed")
        for i in range(50):
            w.send(1, b"n%d" % i)
        got = [await w.read() for _ in range(50)]
        check(got == [(True, 1, b"n%d" % i) for i in range(50)], "fifty messages, in order")
        w.send(9, b"still there?")
        check(await w.read() == (True, 10, b"still there?"), "a ping answered")
        w.send(8, struct.pack("!H", 1000) + b"bye")
        f = await w.read()
        check(f is not None and f[1] == 8 and f[2][:2] == struct.pack("!H", 1000), f"the client's close echoed ({f})")
        w.finish()
        check(await w.end() == "fin", "then the stream's end")

        w = await c.websocket(b"/goodbye")
        f = await w.read()
        check(f is not None and f[1] == 1 and f[2] == b"bye", f"the upstream's message ({f})")
        f = await w.read()
        check(f is not None and f[1] == 8 and f[2] == struct.pack("!H", 4000) + b"done", f"the upstream's close, with its code and reason ({f})")
        w.send(8, struct.pack("!H", 4000))
        w.finish()
        check(await w.end() == "fin", "then the stream's end")

        w = await c.websocket(b"/proto", extra=[(b"sec-websocket-protocol", b"chat, superchat")])
        check(w.headers.get(":status") == "200" and w.headers.get("sec-websocket-protocol") in ("chat", "superchat"),
              f"the subprotocol the upstream chose ({w.headers})")
        w.send(8, struct.pack("!H", 1000))
        w.finish()

        w = await c.websocket(b"/refuse")
        check(w.headers.get(":status") == "403", f"an upstream that answers the handshake with a 403: passed on ({w.headers})")

        socks = [await c.websocket(b"/echo") for _ in range(5)]
        for k, s in enumerate(socks):
            s.send(1, b"ws %d" % k)
        got = [await s.read() for s in socks]
        check(got == [(True, 1, b"ws %d" % k) for k in range(5)], "five at once")
        for s in socks:
            s.send(8, struct.pack("!H", 1000))
            s.finish()
        ends = [await s.end() for s in socks]
        check(ends == ["fin"] * 5, f"each closed ({ends})")


if __name__ == "__main__":
    lane, port = sys.argv[1], int(sys.argv[2])
    if lane == "ws":
        asyncio.run(asyncio.wait_for(ws(port), 120))
    else:
        asyncio.run(asyncio.wait_for(grpc(port, " through the gateway" if lane == "proxy" else ""), 120))
