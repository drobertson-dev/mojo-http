"""HTTP/3 against an independent client: aioquic's HTTP/3 implementation
drives tests/h3/h3_server.mojo (start_tls with config.h3), directly, then
through a UDP proxy that drops and delays datagrams both ways (`Lossy`), so
loss detection and the frames sent again are checked too; then across key
updates aioquic asks for (`key_updates`; the server, built by quic-check
with QUIC_KEY_UPDATE_PACKETS=200, makes its own every 200 packets as well).
More connections than the Retry threshold held at once, none asked for a
Retry (`many_connections`). WebSockets over HTTP/3 (RFC 9220,
`websockets`): extended CONNECTs, frames in DATA both ways, closes and
refusals. Last, a graceful shutdown with a
request and a WebSocket in flight (`drain`): it ends the server.

    python h3_check.py <port>          # the server as it starts by default
    python h3_check.py <port> retry    # one started with `retry` (h3_retry)

With `retry`, address validation alone (`retry_lane`): a Retry before the
first connection, none for one that brings a NEW_TOKEN token back.

Needs aioquic (pip install aioquic). Exits non-zero on a failure.
"""

import asyncio
import contextlib
import gzip
import os
import random
import shutil
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

from aioquic.asyncio import connect
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.h3.connection import H3_ALPN, H3Connection, Setting
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic import tls
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import ConnectionTerminated, StreamDataReceived, StreamReset

H3_NO_ERROR = 0x100
H3_REQUEST_REJECTED = 0x10B
H3_MESSAGE_ERROR = 0x10E
RFC = open("tests/h3/data/rfc9204.txt", "rb").read()
"""Served from /s/ (Static's cache: sent by reference) and /u/ (no cache:
read from the file into the stream)."""


def ws_frame(op, payload=b"", fin=True, mask=True):
    """A WebSocket frame (RFC 6455 5.2), masked as a client's must be."""
    n = len(payload)
    b0 = (0x80 if fin else 0) | op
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


class Ws:
    """A WebSocket on an extended CONNECT's stream (`Client.websocket`)."""

    def __init__(self, client, sid):
        self.c = client
        self.sid = sid
        self.headers = {}
        self.buf = bytearray()
        self.ended = False
        self.reset = None
        self.news = asyncio.Event()

    def send(self, op, payload=b"", fin=True, mask=True):
        self.c.http.send_data(self.sid, ws_frame(op, payload, fin, mask), end_stream=False)
        self.c.transmit()

    def finish(self):
        self.c.http.send_data(self.sid, b"", end_stream=True)
        self.c.transmit()

    def _take(self):
        b = self.buf
        if len(b) < 2:
            return None
        assert b[1] & 0x80 == 0, "a server frame was masked"
        n, h = b[1] & 0x7F, 2
        if n == 126:
            if len(b) < 4:
                return None
            n, h = struct.unpack("!H", b[2:4])[0], 4
        elif n == 127:
            if len(b) < 10:
                return None
            n, h = struct.unpack("!Q", b[2:10])[0], 10
        if len(b) < h + n:
            return None
        f = ((b[0] & 0x80) != 0, b[0] & 0x0F, bytes(b[h : h + n]))
        del b[: h + n]
        return f

    async def read(self, timeout=5):
        """The next frame; None once the stream is over."""
        loop = asyncio.get_running_loop()
        deadline = loop.time() + timeout
        while True:
            f = self._take()
            if f is not None:
                return f
            if self.ended or self.reset is not None:
                return None
            self.news.clear()
            await asyncio.wait_for(self.news.wait(), max(deadline - loop.time(), 0.01))

    async def end(self, timeout=5):
        """Wait for the server's side to end: "fin", or ("reset", code)."""
        loop = asyncio.get_running_loop()
        deadline = loop.time() + timeout
        while not self.ended and self.reset is None:
            self.news.clear()
            await asyncio.wait_for(self.news.wait(), max(deadline - loop.time(), 0.01))
        return "fin" if self.ended else ("reset", self.reset)


def control_frames(data):
    """The types of the frames on a control stream's bytes, after its stream type."""

    def varint(i):
        n = 1 << (data[i] >> 6)
        return int.from_bytes(data[i : i + n], "big") & ((1 << (8 * n - 2)) - 1), i + n

    types = []
    i = 1
    while i < len(data):
        try:
            t, i = varint(i)
            n, i = varint(i)
        except IndexError:
            break
        types.append(t)
        i += n
    return types


class Client(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.http = H3Connection(self._quic)
        self.waiters = {}
        self.responses = {}
        self.sockets = {}
        self.terminated = None
        """The connection's ConnectionTerminated, once it comes."""
        self.control = b""
        """The server's control stream, as it came (`control_frames`)."""

    def quic_event_received(self, event):
        if isinstance(event, StreamDataReceived) and event.stream_id == 3:
            self.control += event.data
        ws = self.sockets.get(getattr(event, "stream_id", None))
        if ws is not None and isinstance(event, StreamReset):
            ws.reset = event.error_code
            ws.news.set()
        if isinstance(event, StreamReset):
            waiter = self.waiters.pop(event.stream_id, None)
            if waiter is not None:
                waiter.set_result({"reset": event.error_code})
        if isinstance(event, ConnectionTerminated):
            self.terminated = event
        for ev in self.http.handle_event(event):
            ws = self.sockets.get(getattr(ev, "stream_id", None))
            if ws is not None:
                if isinstance(ev, HeadersReceived):
                    for k, v in ev.headers:
                        ws.headers[k.decode()] = v.decode()
                elif isinstance(ev, DataReceived):
                    ws.buf += ev.data
                if getattr(ev, "stream_ended", False):
                    ws.ended = True
                ws.news.set()
                continue
            if isinstance(ev, (HeadersReceived, DataReceived)):
                r = self.responses.setdefault(ev.stream_id, {"headers": {}, "body": bytearray(), "trailers": {}})
                if isinstance(ev, HeadersReceived):
                    # A second field section is the trailers.
                    into = r["trailers"] if ":status" in r["headers"] else r["headers"]
                    for k, v in ev.headers:
                        into[k.decode()] = v.decode()
                else:
                    r["body"] += ev.data
                if ev.stream_ended:
                    waiter = self.waiters.pop(ev.stream_id, None)
                    if waiter is not None:
                        waiter.set_result(self.responses.pop(ev.stream_id))

    async def request(self, method, path, body=b"", gzip_ok=False, extra=()):
        headers = [(b":method", method), (b":scheme", b"https"), (b":authority", b"localhost"), (b":path", path)]
        if gzip_ok:
            headers.append((b"accept-encoding", b"gzip"))
        headers.extend(extra)
        if body:
            headers.append((b"content-length", str(len(body)).encode()))
        return await self.request_fields(headers, body)


    async def request_fields(self, headers, body=b"", trailers=None):
        sid = self._quic.get_next_available_stream_id()
        self.http.send_headers(sid, headers, end_stream=not body and trailers is None)
        if body:
            self.http.send_data(sid, body, end_stream=trailers is None)
        if trailers is not None:
            self.http.send_headers(sid, trailers, end_stream=True)
        waiter = asyncio.get_running_loop().create_future()
        self.waiters[sid] = waiter
        self.transmit()
        return await asyncio.wait_for(waiter, 10)


    async def websocket(self, path, extra=(), protocol=b"websocket", version=b"13"):
        """An extended CONNECT for a WebSocket (RFC 9220): its Ws, once the
        answer's fields are in."""
        sid = self._quic.get_next_available_stream_id()
        headers = [(b":method", b"CONNECT"), (b":protocol", protocol), (b":scheme", b"https"),
                   (b":authority", b"localhost"), (b":path", path)]
        if version is not None:
            headers.append((b"sec-websocket-version", version))
        headers += list(extra)
        ws = Ws(self, sid)
        self.sockets[sid] = ws
        self.http.send_headers(sid, headers, end_stream=False)
        self.transmit()
        while ":status" not in ws.headers and ws.reset is None:
            ws.news.clear()
            await asyncio.wait_for(ws.news.wait(), 5)
        return ws


class Lossy:
    """A UDP proxy on 127.0.0.1 for one client: each datagram, either way,
    dropped with probability `drop` or held back `delay_ms` (so it arrives
    after later ones) with probability `late`. Seeded, so a failure
    repeats. With `mtu`, the server's datagrams larger than it are dropped
    too (a path that carries no more: `too_big`); `largest` is the largest
    of the server's that passed, `sizes` how many passed of each size."""

    def __init__(self, server_port, drop=0.05, late=0.05, delay_ms=4, seed=1, mtu=None):
        self.server = ("127.0.0.1", server_port)
        self.drop, self.late, self.delay = drop, late, delay_ms / 1000
        self.rng = random.Random(seed)
        self.client = None
        self.dropped = 0
        self.passed = 0
        self.mtu = mtu
        self.too_big = 0
        self.largest = 0
        self.sizes = {}

    async def start(self):
        loop = asyncio.get_running_loop()
        proxy = self

        class Front(asyncio.DatagramProtocol):
            def datagram_received(self, data, addr):
                proxy.client = addr
                proxy._pass(proxy.back, data, proxy.server)

        class Back(asyncio.DatagramProtocol):
            def datagram_received(self, data, addr):
                if proxy.mtu is not None and len(data) > proxy.mtu:
                    proxy.too_big += 1
                    return
                if proxy.client is not None:
                    proxy.largest = max(proxy.largest, len(data))
                    proxy.sizes[len(data)] = proxy.sizes.get(len(data), 0) + 1
                    proxy._pass(proxy.front, data, proxy.client)

        self.front, _ = await loop.create_datagram_endpoint(Front, local_addr=("127.0.0.1", 0))
        self.back, _ = await loop.create_datagram_endpoint(Back, local_addr=("127.0.0.1", 0))
        return self.front.get_extra_info("sockname")[1]

    def _pass(self, transport, data, addr):
        r = self.rng.random()
        if r < self.drop:
            self.dropped += 1
            return
        self.passed += 1
        if r < self.drop + self.late:
            asyncio.get_running_loop().call_later(self.delay, transport.sendto, data, addr)
        else:
            transport.sendto(data, addr)

    def close(self):
        self.front.close()
        self.back.close()


async def lossy(port):
    """Through `Lossy`: the handshake, a 100 KB upload and 300 KB downloads,
    some at once, each byte checked."""
    proxy = Lossy(port)
    via = await proxy.start()
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    async with connect("127.0.0.1", via, configuration=config, create_protocol=Client) as c:
        body = bytes(range(256)) * 400
        r = await c.request(b"POST", b"/echo", body)
        check(bytes(r["body"]) == body, "lossy: POST /echo with 100 KB")
        want = bytes(65 + (i * 7 + i // 256) % 26 for i in range(300_000))
        results = await asyncio.gather(*[c.request(b"GET", b"/big") for _ in range(4)])
        check(all(bytes(x["body"]) == want for x in results), "lossy: four 300 KB responses at once")
        results = await asyncio.gather(*[c.request(b"GET", b"/baseline2?a=%d&b=1" % i) for i in range(50)])
        check([x["body"] for x in results] == [str(i + 1).encode() for i in range(50)], "lossy: 50 requests at once")
        results = await asyncio.gather(*[c.request(b"GET", b"/s/rfc9204.txt" if i % 2 else b"/u/rfc9204.txt") for i in range(4)])
        check(all(bytes(x["body"]) == RFC for x in results), "lossy: four 99 KB static files at once, cached and read")
    proxy.close()
    check(proxy.dropped > 50, f"lossy: {proxy.dropped} of {proxy.dropped + proxy.passed} datagrams dropped")


async def pmtu(port):
    """Path MTU discovery through `Lossy` (no loss): the datagrams grow to
    1472 bytes (IPv4 over a 1500-byte link) once a probe gets through; on
    a path that carries 1400 they settle between 1350 and it, the probes
    too big dropped; on one that carries 1350, they stay there. Each byte
    of a 300 KB response checked every time."""
    want = bytes(65 + (i * 7 + i // 256) % 26 for i in range(300_000))
    for mtu, low, high in ((None, 1470, 1472), (1400, 1380, 1400), (1350, 1340, 1350)):
        proxy = Lossy(port, drop=0, late=0, mtu=mtu)
        via = await proxy.start()
        config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
        config.verify_mode = ssl.CERT_NONE
        async with connect("127.0.0.1", via, configuration=config, create_protocol=Client) as c:
            r = await c.request(b"GET", b"/baseline2?a=1&b=2")
            await asyncio.sleep(0.2)  # the probes' round trips
            r = await c.request(b"GET", b"/big")
            ok = bytes(r["body"]) == want
            r = await c.request(b"GET", b"/big")
            ok = ok and bytes(r["body"]) == want
        proxy.close()
        # The size most datagrams had (the data's): within a few bytes of
        # what the search settled on.
        common = max(proxy.sizes, key=proxy.sizes.get)
        where = f"a path of {mtu}" if mtu else "a 1500-byte path"
        check(
            ok and low <= common <= high and proxy.largest <= (mtu or 1472) and proxy.sizes[common] > 150,
            f"PMTU, {where}: 300 KB twice, most datagrams {common} bytes ({proxy.sizes[common]}; {proxy.too_big} too big)",
        )


def alt_svc(port):
    """Over TCP (the same port), the first response on a connection says
    where HTTP/3 is (Alt-Svc), the next ones don't: HTTP/1.1 here, HTTP/2
    through curl if it's there."""
    want = f'h3=":{port}"; ma=86400'
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    ctx.set_alpn_protocols(["http/1.1"])
    with ctx.wrap_socket(socket.create_connection(("127.0.0.1", port)), server_hostname="localhost") as s:
        heads = []
        for _ in range(2):
            s.sendall(b"GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n")
            data = b""
            while b"\r\n\r\n" not in data:
                data += s.recv(4096)
            head, _, rest = data.partition(b"\r\n\r\n")
            length = int([l.split(b":")[1] for l in head.split(b"\r\n") if l.lower().startswith(b"content-length")][0])
            while len(rest) < length:
                rest += s.recv(4096)
            heads.append({l.split(b":", 1)[0].lower().decode(): l.split(b":", 1)[1].strip().decode() for l in head.split(b"\r\n")[1:]})
    check(heads[0].get("alt-svc") == want and "alt-svc" not in heads[1], f"Alt-Svc on HTTP/1.1: the first response only ({heads[0].get('alt-svc')})")
    curl = shutil.which("curl")
    if curl is None:
        print("skip Alt-Svc on HTTP/2: no curl")
        return
    url = f"https://127.0.0.1:{port}/hello"
    out = subprocess.run([curl, "-sk", "--http2", "-D", "-", "-o", "/dev/null", url, "-o", "/dev/null", url],
                         capture_output=True, timeout=20).stdout.decode("latin-1")
    blocks = [b for b in out.split("\r\n\r\n") if b.strip()]
    seen = [any(l.lower().startswith("alt-svc: " + want.lower()) for l in b.split("\r\n")) for b in blocks]
    check(blocks and blocks[0].startswith("HTTP/2") and seen == [True, False], f"Alt-Svc on HTTP/2: the first response only ({seen})")


async def key_updates(port):
    """Five key updates of aioquic's, a 300 KB download after each (with the
    server's own updates on top), and requests in between. Each waits a
    moment first: aioquic's `request_key_update` updates on its next packet
    without checking that a packet of the current phase was acknowledged
    (RFC 9001 6.1's precondition), so right after taking one of the
    server's updates it would skip a phase, and its packets would carry a
    key phase bit that names keys two updates on."""
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    want = bytes(65 + (i * 7 + i // 256) % 26 for i in range(300_000))
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as c:
        crypto = c._quic._cryptos[tls.Epoch.ONE_RTT]
        ok = True
        changes = 0
        phase = crypto.key_phase
        for k in range(5):
            await asyncio.sleep(0.05)  # our ACKs in this phase go out first
            c._quic.request_key_update()
            r = await c.request(b"GET", b"/baseline2?a=%d&b=1" % k)
            ok = ok and r.get("body") == str(k + 1).encode()
            changes += crypto.key_phase != phase
            phase = crypto.key_phase
            r = await c.request(b"GET", b"/big")
            ok = ok and bytes(r.get("body", b"")) == want
            changes += crypto.key_phase != phase
            phase = crypto.key_phase
        check(ok, "key updates: the client's and the server's (every 200 packets), with 300 KB after each")
        check(changes >= 5, f"key updates: the key phase changed {changes} times")


async def worker_drain(port):
    """Finish uploads on several connections after the idle workers exit."""
    async with contextlib.AsyncExitStack() as stack:
        uploads = []
        for index in range(4):
            config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
            config.verify_mode = ssl.CERT_NONE
            c = await stack.enter_async_context(
                connect("127.0.0.1", port, configuration=config, create_protocol=Client)
            )
            sid = c._quic.get_next_available_stream_id()
            body = bytes([65 + index]) * (10000 + index)
            c.http.send_headers(sid, [(b":method", b"POST"), (b":scheme", b"https"),
                                     (b":authority", b"localhost"), (b":path", b"/echo"),
                                     (b"content-length", str(len(body)).encode())])
            c.http.send_data(sid, body[:127], end_stream=False)
            reply = asyncio.get_running_loop().create_future()
            c.waiters[sid] = reply
            uploads.append((c, sid, body, reply))
            c.transmit()
            # Make a round trip on this connection with the POST unfinished.
            greeting = await c.request(b"GET", b"/hello")
            check(greeting.get("body") == b"hello over http/3\n" and not reply.done(),
                  f"drain: upload {index} open")
        r = await uploads[0][0].request(b"GET", b"/drain")
        check(r.get("body") == b"draining", "drain: shutdown requested")
        for _ in range(100):
            if all(0x07 in control_frames(c.control) for c, _, _, _ in uploads):
                break
            await asyncio.sleep(0.01)
        check(all(0x07 in control_frames(c.control) for c, _, _, _ in uploads),
              "drain: GOAWAY on every connection")
        await asyncio.sleep(0.2)  # leave the idle workers time to exit
        for c, sid, body, _ in uploads:
            c.http.send_data(sid, body[127:], end_stream=True)
            c.transmit()
        answers = await asyncio.wait_for(asyncio.gather(*(u[3] for u in uploads)), 5)
        for index, (upload, answer) in enumerate(zip(uploads, answers)):
            check(answer.get("headers", {}).get(":status") == "200" and answer.get("body") == upload[2],
                  f"drain: upload {index} finished on its original connection")
    print("== all passed")


async def drain(port):
    """A graceful shutdown (SIGTERM, which /drain sends the server) while a
    request is in flight and a WebSocket open: that request is answered,
    the WebSocket closes with 1001, one opened after the server's GOAWAY is
    refused with H3_REQUEST_REJECTED, and the connection then closes with
    H3_NO_ERROR (RFC 9114 5.2)."""
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as c:
        ws = await c.websocket(b"/ws/echo")
        ws.send(9, b"alive")
        check(await ws.read() == (True, 10, b"alive"), "drain: a WebSocket waiting in receive")
        slow = asyncio.ensure_future(c.request(b"GET", b"/slow"))
        await asyncio.sleep(0.05)
        r = await c.request(b"GET", b"/drain")
        check(r.get("body") == b"draining", "drain: the request that starts the shutdown is answered")
        f = await ws.read()
        check(f is not None and f[1] == 8 and f[2] == struct.pack("!H", 1001), f"drain: the WebSocket closes with 1001 ({f})")
        check(await ws.end() == "fin", "drain: then its stream ends")
        ws.send(8, struct.pack("!H", 1001))
        ws.finish()
        await asyncio.sleep(0.15)  # the GOAWAY arrives
        # (On the control stream, whose SETTINGS were acknowledged long before.)
        check(control_frames(c.control) == [0x04, 0x07], f"drain: the server sends GOAWAY: {control_frames(c.control)}")
        late = await c.request(b"GET", b"/hello")
        check(late.get("reset") == H3_REQUEST_REJECTED, f"drain: a request after GOAWAY is refused (H3_REQUEST_REJECTED): {late}")
        r = await slow
        check(r.get("body") == b"slow done", "drain: the request in flight is answered")
        for _ in range(100):
            if c.terminated is not None:
                break
            await asyncio.sleep(0.05)
        t = c.terminated
        check(t is not None and t.error_code == H3_NO_ERROR, f"drain: then the connection closes with H3_NO_ERROR: {t}")


async def websockets(port):
    """WebSockets over HTTP/3 (RFC 9220): the setting, an accept (a 200
    without a length), text and binary echoed (one of 300 KB, past QUIC's
    windows and the server's send queue), fragments and pings, closes both
    ways and the stream's end after them, refusals, and several at once
    beside ordinary requests."""
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as c:
        await c.request(b"GET", b"/hello")  # the server's SETTINGS are in by its answer
        check((c.http.received_settings or {}).get(Setting.ENABLE_CONNECT_PROTOCOL) == 1,
              "websockets: SETTINGS_ENABLE_CONNECT_PROTOCOL = 1")
        ws = await c.websocket(b"/ws/echo")
        check(ws.headers.get(":status") == "200" and "content-length" not in ws.headers
              and "sec-websocket-accept" not in ws.headers, f"websockets: accepted with a 200 ({ws.headers})")
        ws.send(1, "héllo over http/3".encode())
        check(await ws.read() == (True, 1, "héllo over http/3".encode()), "websockets: text echoed")
        big = bytes((i * 7 + i // 251) % 256 for i in range(300_000))
        ws.send(2, big)
        check(await ws.read(10) == (True, 2, big), "websockets: 300 KB binary echoed")
        ws.send(1, b"frag", fin=False)
        ws.send(9, b"mid")
        ws.send(0, b"mented")
        check(await ws.read() == (True, 10, b"mid") and await ws.read() == (True, 1, b"fragmented"),
              "websockets: a ping between fragments answered, the fragments joined")
        ws.send(8, struct.pack("!H", 1000) + b"bye")
        f = await ws.read()
        check(f is not None and f[1] == 8 and f[2][:2] == struct.pack("!H", 1000), f"websockets: the client's close echoed ({f})")
        ws.finish()
        check(await ws.end() == "fin", "websockets: then the server's FIN")
        ws = await c.websocket(b"/ws/goodbye")
        f = await ws.read()
        check(f == (True, 1, b"bye from GET /ws/goodbye over http/3: True"), f"websockets: the request seen as a GET ({f})")
        f = await ws.read()
        check(f is not None and f[1] == 8 and f[2] == struct.pack("!H", 4000) + b"done", f"websockets: the server's close ({f})")
        check(await ws.end() == "fin", "websockets: FIN after it")
        ws.send(8, struct.pack("!H", 4000))
        ws.finish()
        ws = await c.websocket(b"/ws/echo")
        ws.send(1, b"unmasked", mask=False)
        f = await ws.read()
        check(f is not None and f[1] == 8 and f[2][:2] == struct.pack("!H", 1002), f"websockets: an unmasked frame closes with 1002 ({f})")
        ws.finish()
        ws = await c.websocket(b"/ws/echo", version=None)
        check(ws.headers.get(":status") == "426" and ws.headers.get("sec-websocket-version") == "13",
              f"websockets: no version: 426 ({ws.headers})")
        ws = await c.websocket(b"/ws/echo", protocol=b"connect-udp")
        check(ws.headers.get(":status") == "501", f"websockets: another :protocol: 501 ({ws.headers})")
        ws = await c.websocket(b"/hello")
        check(ws.headers.get(":status") == "501", f"websockets: a route that doesn't take them: 501 ({ws.headers})")
        socks = [await c.websocket(b"/ws/echo") for _ in range(5)]
        for k, w in enumerate(socks):
            w.send(1, b"ws %d" % k)
        rs = await asyncio.gather(*[c.request(b"GET", b"/baseline2?a=%d&b=1" % i) for i in range(10)])
        got = [await w.read() for w in socks]
        check(got == [(True, 1, b"ws %d" % k) for k in range(5)] and [r["body"] for r in rs] == [str(i + 1).encode() for i in range(10)],
              "websockets: five at once, beside ten requests")
        for w in socks:
            w.send(8, struct.pack("!H", 1000))
            w.finish()
        ends = [await w.end() for w in socks]
        check(ends == ["fin"] * 5, f"websockets: each closed ({ends})")


def check(cond, what):
    if not cond:
        print("FAIL", what)
        sys.exit(1)
    print("ok  ", what)


async def connected(port, token=b"", label=""):
    """A connection (a token from an earlier one, if given) that makes two
    requests: how many Retries it took, and the NEW_TOKEN tokens it got."""
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN, token=token)
    config.verify_mode = ssl.CERT_NONE
    tokens = []
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Client, token_handler=tokens.append) as c:
        r = await c.request(b"GET", b"/baseline2?a=13&b=42")
        r2 = await c.request(b"GET", b"/s/rfc9204.txt")
        check(r["body"] == b"55" and bytes(r2["body"]) == RFC, f"{label}: two requests, a 99 KB file")
        for _ in range(50):
            if tokens:
                break
            await asyncio.sleep(0.02)
        return c._quic._retry_count, tokens


async def keeps_answering(port, label, token=b""):
    """Packets of a key level the client has left must not go on being sent, whatever
    proved its address: they're never acknowledged, and fill a congestion window this
    connection hasn't grown."""
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN, token=token)
    config.verify_mode = ssl.CERT_NONE
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as c:
        for i in range(6):
            r = await asyncio.wait_for(c.request(b"GET", b"/baseline2?a=13&b=42"), 3)
            check(r["body"] == b"55", f"{label}: request {i} on a quiet connection")
            await asyncio.sleep(0.3)


class Watch(QuicConnectionProtocol):
    """QUIC alone (the check writes its own HTTP/3 bytes): how it ended."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.closed = asyncio.get_running_loop().create_future()

    def quic_event_received(self, ev):
        if isinstance(ev, ConnectionTerminated) and not self.closed.done():
            self.closed.set_result(ev.error_code)


async def request_errors(port):
    """A bad frame with FIN closes the connection. In particular a field
    section that fails to decode must never run a handler (h3_fuzz.py)."""
    # GET / over HTTPS, authority "a", followed by an empty trailer section.
    trailers = b"\x01\x08\x00\x00\xd1\xc1\xd7\x50\x01a\x01\x02\x00\x00"
    for frames, expected, reason in (
        (b"\x01\x03\x00\x00\x80", 0x200, "dynamic index 0 in an empty table"),
        (b"\x01\x00", 0x200, "missing field section prefix"),
        (b"\x01\x40", 0x106, "FIN in a frame length"),
        (trailers + b"\x00\x00", 0x105, "DATA after trailers"),
        (trailers + b"\x01\x02\x00\x00", 0x105, "HEADERS after trailers"),
    ):
        config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
        config.verify_mode = ssl.CERT_NONE
        async with connect("127.0.0.1", port, configuration=config, create_protocol=Watch) as c:
            q = c._quic
            ctl = q.get_next_available_stream_id(is_unidirectional=True)
            q.send_stream_data(ctl, b"\x00\x04\x00")
            q.send_stream_data(q.get_next_available_stream_id(), frames, end_stream=True)
            c.transmit()
            code = await asyncio.wait_for(c.closed, 5)
        check(code == expected, f"{reason}: expected {expected:#x}, got {code:#x}")
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as c:
        r = await c.request(b"GET", b"/hello")
    check(r["headers"].get(":status") == "200", "the server answers after it")


async def method_and_host(port):
    """A `:method` that is not a token, and a Host that names another host
    than `:authority` (or comes twice), make a request malformed over
    HTTP/3 as over HTTP/2. HTTP/3 resets the request stream before dispatch.
    What forwards a request writes its method into a request line, and
    what routes by one name must not answer by the other."""
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as c:
        for bad in (b"G ET", b"GET /other HTTP/1.1\r\nX: y", b"GET\t", b"G(E)T", b""):
            r = await c.request(bad, b"/hello")
            check(r.get("reset") == H3_MESSAGE_ERROR, f"a method of {bad!r} resets the stream")
        r = await c.request(b"PURGE", b"/hello")
        check(r.get("headers", {}).get(":status") not in (None, "400"), "a method that is a token, known or not, is no malformed request")
        for hosts, what in (((b"other.example",), "another host than :authority"),
                            ((b"localhost:8443",), "another port than :authority"),
                            ((b"localhost", b"localhost"), "twice, the same"),
                            ((b"localhost", b"other.example"), "twice, the second another")):
            r = await c.request(b"GET", b"/hello", extra=[(b"host", h) for h in hosts])
            check(r.get("reset") == H3_MESSAGE_ERROR, f"a Host {what} resets the stream")
        for name, value in ((b":method", b"GET"), (b":status", b"200"), (b"connection", b"close"),
                            (b"te", b"gzip"), (b"content-length", b"bad"), (b"content-length", b"1")):
            r = await c.request(b"GET", b"/hello", extra=[(name, value)])
            check(r.get("reset") == H3_MESSAGE_ERROR, f"invalid {name!r} {value!r} resets only the request")
        target = [(b":method", b"GET"), (b":path", b"/hello")]
        for scheme in (b"http", b"https", b"HTTPS", b"", b"1https"):
            r = await c.request_fields(target + [(b":scheme", scheme)])
            check(r.get("reset") == H3_MESSAGE_ERROR, f"invalid origin with scheme {scheme!r} resets the stream")
        host = target + [(b":scheme", b"https"), (b"host", b"localhost")]
        r = await c.request_fields(host)
        check(r["headers"][":status"] == "200", "Host alone supplies the authority")
        for name in (b":path", b"connection", b"Bad"):
            r = await c.request_fields(host, trailers=[(name, b"invalid")])
            check(r.get("reset") == H3_MESSAGE_ERROR, f"invalid trailer {name!r} resets the stream")
        r = await c.request_fields(host, trailers=[(b"x-checksum", b"abc123")])
        check(r["headers"][":status"] == "200", "a request can end with trailers")
        r = await c.request(b"GET", b"/hello", extra=[(b"host", b"LocalHost")])
        check(r["headers"].get(":status") == "200" and r["body"] == b"hello over http/3\n", "a Host that is :authority in another case: answered")
        r = await c.request(b"GET", b"/hello")
        check(r["headers"].get(":status") == "200", "and the connection goes on")


async def views_outlive_a_cancel(port):
    """A request the client gives up on (STOP_SENDING, RESET_STREAM) while its
    async handler waits: the views the handler took of the head still read as they did when
    it wakes, though other requests have come meanwhile. (The request's
    context went back to the pool at once, and the next request's head was
    decoded under the views.) /pause holds the worker while the STOP_SENDING
    and another connection's requests are sent, so that they are read in one
    turn, before the handler runs again; each connection gives up a request
    in turn, since a turn takes the connections in an order of its own. Then
    the same for a request whose body is still coming, reset by
    RESET_STREAM (its context, grown for the body, was freed rather than
    pooled), the other connection's requests having bodies coming too."""
    def head(path, tag, method=b"GET"):
        return [(b":method", method), (b":scheme", b"https"), (b":authority", b"localhost"), (b":path", path), (b"x-tag", tag)]

    def send(c, path, tag):
        sid = c._quic.get_next_available_stream_id()
        c.http.send_headers(sid, head(path, tag), end_stream=True)
        waiter = asyncio.get_running_loop().create_future()
        c.waiters[sid] = waiter
        return sid, waiter

    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as a:
        config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
        config.verify_mode = ssl.CERT_NONE
        async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as b:
            r = await a.request(b"GET", b"/hello")
            r = await b.request(b"GET", b"/views/seen")
            check(r["body"] == b"0 0", "views: none taken yet")
            for one, other in ((a, b), (b, a)):
                sid, gone = send(one, b"/views", b"the-first-request's-own-field-value-")
                one.transmit()
                await asyncio.sleep(0.1)  # its handler waits
                _, paused = send(other, b"/pause", b"-")
                other.transmit()
                await asyncio.sleep(0.03)  # the worker is held
                one._quic.stop_stream(sid, 0x10C)  # H3_REQUEST_CANCELLED
                one.transmit()
                later = [send(other, b"/hello", b"ANOTHER-REQUEST'S-FIELD-VALUE-HERE-%d" % i)[1] for i in range(3)]
                other.transmit()
                for w in [paused] + later:
                    r = await asyncio.wait_for(w, 5)
                    check(r["headers"].get(":status") == "200", "views: the other connection's request is answered")
                r = await asyncio.wait_for(gone, 5)
                check(r.get("reset") == 0x10C, f"views: the request given up is reset ({r})")
            r = await a.request(b"GET", b"/views/seen")
            check(r["body"] == b"2 0", f"views: both handlers' views read as before once they woke ({r['body']})")
            # One with a body still coming, reset by RESET_STREAM: its context,
            # grown for the body, was freed under the handler. The other
            # connection's requests, read in the same turn, have bodies
            # coming too: their contexts grow as the freed one had, into the
            # room it left, and their heads were decoded under the views
            # (the handler then counted its field as changed). Should the
            # allocator not give the room back, the sanitizer lane sees the
            # freed bytes read.
            seen = 2
            for one, other in ((a, b), (b, a)):
                sid = one._quic.get_next_available_stream_id()
                one.http.send_headers(sid, head(b"/views", b"a-request-with-a-body's-field-value-", b"POST"))
                one.http.send_data(sid, b"x" * 100, end_stream=False)
                one.transmit()
                await asyncio.sleep(0.1)  # its handler waits for more
                _, paused = send(other, b"/pause", b"-")
                other.transmit()
                await asyncio.sleep(0.03)  # the worker is held
                one._quic.reset_stream(sid, 0x10C)
                one.transmit()
                later = []
                for i in range(3):
                    lsid = other._quic.get_next_available_stream_id()
                    other.http.send_headers(lsid, head(b"/views", b"ANOTHER-REQUEST-WITH-A-BODY'S-VALUE-%d" % i, b"POST"))
                    other.http.send_data(lsid, b"y" * 100, end_stream=False)
                    waiter = asyncio.get_running_loop().create_future()
                    other.waiters[lsid] = waiter
                    later.append((lsid, waiter))
                other.transmit()
                r = await asyncio.wait_for(paused, 5)
                check(r["headers"].get(":status") == "200", "views: the worker was held meanwhile")
                await asyncio.sleep(0.1)  # the handler given up has woken
                for lsid, _ in later:
                    other.http.send_data(lsid, b"", end_stream=True)
                other.transmit()
                for _, waiter in later:
                    r = await asyncio.wait_for(waiter, 5)
                    check(r.get("headers", {}).get(":status") == "200", f"views: the other connection's request with a body is answered ({r})")
                seen += 4
                r = await other.request(b"GET", b"/views/seen")
                check(r["body"] == b"%d 0" % seen,
                      f"views: and one whose body the client gave up on, others' bodies coming ({r['body']}, {seen} 0 wanted)")


async def rapid_resets(port):
    """Requests opened and given up at once, over and over (Rapid Reset): a
    connection has an allowance of 256, filled at 128 a second, as over
    HTTP/2; past it the server closes it with H3_EXCESSIVE_LOAD. By
    RESET_STREAM (the request not yet sent whole), then by STOP_SENDING (sent
    whole). Then requests the client makes the server reset, which count
    the same (a handler was started and stopped for each): a body that ends
    short of its content-length, and one that runs past it (the client's own
    RESET_STREAM after that gives the stream's place back, and isn't counted
    a second time). The count allowed is worked out from the time the client
    took (and 250 over: requests wait their turn within the stream limit, so
    what was sent runs ahead of what the server has seen), so a slow run
    doesn't fail."""
    head = [(b":method", b"GET"), (b":scheme", b"https"), (b":authority", b"localhost"), (b":path", b"/slow")]
    post = [(b":method", b"POST"), (b":scheme", b"https"), (b":authority", b"localhost"), (b":path", b"/echo")]
    loop = asyncio.get_running_loop()
    for how in ("RESET_STREAM", "STOP_SENDING", "a body short of its length", "a body past its length"):
        config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
        config.verify_mode = ssl.CERT_NONE
        async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as c:
            sent = 0
            start = loop.time()
            allowed = 0
            while c.terminated is None:
                batch = []
                for _ in range(50):
                    sid = c._quic.get_next_available_stream_id()
                    if how == "a body short of its length":
                        c.http.send_headers(sid, post + [(b"content-length", b"5")], end_stream=True)
                    elif how == "a body past its length":
                        c.http.send_headers(sid, post + [(b"content-length", b"1")])
                        c.http.send_data(sid, b"xx", end_stream=False)
                    else:
                        c.http.send_headers(sid, head, end_stream=how == "STOP_SENDING")
                    batch.append(sid)
                c.transmit()
                await asyncio.sleep(0.01)  # the handlers start
                for sid in batch:
                    if how == "RESET_STREAM" or how == "a body past its length":
                        c._quic.reset_stream(sid, 0x10C)
                    elif how == "STOP_SENDING":
                        c._quic.stop_stream(sid, 0x10C)
                c.transmit()
                sent += 50
                await asyncio.sleep(0.02)
                if sent == 250:
                    # Within the allowance: a client may cancel requests.
                    check(c.terminated is None, f"rapid resets, {how}: 250 at once are taken")
                    r = await c.request(b"GET", b"/hello")
                    check(r["headers"].get(":status") == "200", f"rapid resets, {how}: and the connection answers")
                allowed = 256 + int(128 * (loop.time() - start + 1)) + 250
                if sent > allowed:
                    break
            for _ in range(50):
                if c.terminated is not None:
                    break
                await asyncio.sleep(0.02)
            check(c.terminated is not None and c.terminated.error_code == 0x107 and 256 <= sent <= allowed,
                  f"rapid resets, {how}: closed with H3_EXCESSIVE_LOAD past the allowance "
                  f"({sent} sent, {allowed} at most; {c.terminated})")
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as c:
        r = await c.request(b"GET", b"/hello")
    check(r["headers"].get(":status") == "200", "rapid resets: the server answers after them")


async def many_connections(port):
    """An endpoint asks every new client for a Retry while 100 of its connections
    are half open (their handshake neither complete nor failed), not while it
    holds many: 120 connections are made one after another and kept, none of
    them was asked for a Retry, and neither is the next. (A connection whose
    completed handshake left it counted would have the 101st asked.)"""
    held = contextlib.AsyncExitStack()
    async with held:
        for i in range(120):
            config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
            config.verify_mode = ssl.CERT_NONE
            c = await held.enter_async_context(connect("127.0.0.1", port, configuration=config, create_protocol=Client))
            if c._quic._retry_count != 0:
                check(False, f"many connections: connection {i + 1} made without a Retry")
        r = await c.request(b"GET", b"/hello")
        check(r["headers"].get(":status") == "200", "many connections: 120 held, none asked for a Retry")
        retries, _ = await connected(port, label="many connections, the next")
        check(retries == 0, f"many connections: nor is the next ({retries})")


async def new_tokens(port):
    """Without Retry: each connection gets a token, and one that brings it
    back is served (its address taken as proven)."""
    retries, tokens = await connected(port, label="NEW_TOKEN")
    check(retries == 0 and len(tokens) == 1 and tokens[0][0] == 1, f"NEW_TOKEN: a token for the next connection ({len(tokens)})")
    retries, again = await connected(port, tokens[0], "NEW_TOKEN, presented")
    check(retries == 0, "NEW_TOKEN, presented: no Retry")
    check(len(again) == 1 and again[0] != tokens[0], "NEW_TOKEN, presented: a new token for the one after")
    await keeps_answering(port, "NEW_TOKEN, presented", again[0])
    # A token is good once. Here nobody is asked for a Retry, so one presented again
    # is served like a client without one (what it no longer skips is the
    # amplification limit, which tests/quic/test_server.mojo counts).
    retries, _ = await connected(port, tokens[0], "NEW_TOKEN, presented again")
    check(retries == 0, "NEW_TOKEN, presented again: served, as without a token")


async def retry_lane(port):
    retries, tokens = await connected(port, label="Retry")
    # aioquic checks the transport parameters a Retry calls for (the
    # original and the Retry's connection IDs): the handshake fails if not.
    check(retries == 1, f"Retry: one before the first connection ({retries})")
    check(len(tokens) == 1, "Retry: then a NEW_TOKEN token")
    retries, again = await connected(port, tokens[0], "Retry, token back")
    check(retries == 0, "Retry, token back: none")
    check(len(again) == 1 and again[0] != tokens[0], "Retry, token back: a new token for the one after")
    await keeps_answering(port, "Retry")
    await keeps_answering(port, "Retry, token back", again[0])
    # A token is good once: presented again it is no token, and the client is asked.
    retries, _ = await connected(port, tokens[0], "Retry, token back again")
    check(retries == 1, f"Retry, token back again: taken as none, so one Retry ({retries})")
    retries, _ = await connected(port, again[0], "Retry, the second token again")
    check(retries == 1, f"Retry, the second token again: one Retry ({retries})")
    forged = bytes([1]) + bytes(random.randrange(256) for _ in range(60))
    retries, _ = await connected(port, forged, "Retry, a forged token")
    check(retries == 1, "Retry, a forged token: taken as none, so one Retry")
    # One that says it's a Retry's: the client won't take another Retry,
    # so its Initials are dropped and it gives up.
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN, token=bytes(61), idle_timeout=1.5)
    config.verify_mode = ssl.CERT_NONE
    refused = False
    try:
        async with connect("127.0.0.1", port, configuration=config, create_protocol=Client):
            pass
    except ConnectionError:
        refused = True
    check(refused, "Retry, a forged Retry token: no connection")
    print("== all passed")


async def main(port):
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as c:
        r = await c.request(b"GET", b"/hello")
        check(r["headers"].get(":status") == "200" and r["body"] == b"hello over http/3\n", "GET /hello, a synchronous handler")
        check(r["headers"].get("content-type") == "text/plain" and "date" in r["headers"], "its fields")
        r = await c.request(b"GET", b"/baseline2?a=13&b=42")
        check(r["body"] == b"55", "GET /baseline2?a=13&b=42")
        # Cookie fields are joined into one, in the buffer they were decoded
        # into; large ones outgrow it while that happens.
        for n, size in ((2, 10), (4, 900), (12, 1200)):
            cookies = [b"k%d=" % k + bytes([97 + k]) * size for k in range(n)]
            r = await c.request(b"GET", b"/cookie", extra=[(b"cookie", v) for v in cookies])
            check(bytes(r["body"]) == b"; ".join(cookies), f"{n} cookie fields of {size} bytes arrive as one, joined")
        parts = b"".join(b"part %d of a streamed response, over and over\n" % i for i in range(5))
        r = await c.request(b"GET", b"/parts")
        check(r["body"] == parts, "an async handler streaming five sends")
        r = await c.request(b"GET", b"/parts", gzip_ok=True)
        check(r["headers"].get("content-encoding") == "gzip" and gzip.decompress(bytes(r["body"])) == parts, "the same, gzip-coded as it goes (Compress)")
        body = bytes(range(256)) * 400
        r = await c.request(b"POST", b"/echo", body)
        check(r["headers"].get(":status") == "200" and bytes(r["body"]) == body, "POST /echo with 100 KB, read by an async handler")
        r = await c.request(b"GET", b"/big")
        want = bytes(65 + (i * 7 + i // 256) % 26 for i in range(300_000))
        check(bytes(r["body"]) == want and r["headers"].get("content-length") == "300000", "a 300 KB buffered response")
        r = await c.request(b"GET", b"/big", gzip_ok=True)
        coded = bytes(r["body"])
        check(r["headers"].get("content-encoding") == "gzip" and gzip.decompress(coded) == want and len(coded) < 300_000, "the same, gzip-coded (Compress)")
        r = await c.request(b"GET", b"/s/hello.txt")
        check(r["body"] == b"static over http/3\n" and r["headers"].get("etag", "").startswith('W/"'), "Static: a cached file")
        for where, what in ((b"/s/", "cached"), (b"/u/", "read from the file")):
            r = await c.request(b"GET", where + b"rfc9204.txt")
            check(bytes(r["body"]) == RFC and r["headers"].get("content-length") == str(len(RFC)), f"Static: 99 KB, {what}")
            r = await c.request(b"GET", where + b"rfc9204.txt", extra=[(b"range", b"bytes=1000-70999")])
            check(r["headers"].get(":status") == "206" and bytes(r["body"]) == RFC[1000:71000], f"Static: a range of it, {what}")
        # No HEAD here: aioquic 1.7.2 checks a response's content-length
        # against its DATA even for HEAD (it doesn't know the method), so it
        # refuses a HEAD response carrying the GET's length, as RFC 9110 9.3.2
        # allows and this server sends.
        r = await c.request(b"GET", b"/t/body")
        check(r["body"] == b"trailed body" and r["trailers"] == {"x-checksum": "abc123"}, "trailers after a buffered body")
        r = await c.request(b"GET", b"/t/stream")
        check(r["body"] == b"a;b;" and r["trailers"] == {"x-pieces": "2"}, "trailers after a streamed body")
        r = await c.request(b"GET", b"/nope")
        check(r["headers"].get(":status") == "404", "a route that isn't there: 404")
        # A host that is no host and port (RFC 9110 7.2) makes the request
        # malformed, which HTTP/3 resets (RFC 9114 4.1.2).
        # So does an IP literal holding what no address does: a field
        # value's bytes are any bytes (RFC 9110 5.5).
        for bad in (b"one two", b"user@localhost", b"localhost:bad", b"localhost/path", b"", b"[\x80.]", b"[::\xbf.1]:443"):
            r = await c.request(b"GET", b"/hello", extra=[(b"host", bad)])
            check(r.get("reset") == H3_MESSAGE_ERROR, f"a host of {bad!r} resets the stream")
        # Middleware (tests/h3/h3_server.mojo's `Seen`): `on_head` before a
        # buffered response's HEADERS and before a streamed one's; its own
        # answer; and nothing on what Static serves, which never reaches it.
        r = await c.request(b"GET", b"/hello")
        check(r["headers"].get("x-middleware") == "seen", "middleware: on_head, a buffered response")
        r = await c.request(b"GET", b"/parts")
        check(r["headers"].get("x-middleware") == "seen" and r["body"] == parts, "middleware: on_head, a response sent in pieces")
        r = await c.request(b"GET", b"/mw/stop")
        check(r["headers"].get(":status") == "403" and r["body"] == b"stopped by the middleware" and "x-middleware" not in r["headers"],
              "middleware: `before` answers, and its own on_head is not called")
        r = await c.request(b"GET", b"/s/hello.txt")
        check("x-middleware" not in r["headers"], "middleware: not around what Static serves")
        results = await asyncio.gather(*[c.request(b"GET", b"/baseline2?a=%d&b=1" % i) for i in range(20)])
        check([x["body"] for x in results] == [str(i + 1).encode() for i in range(20)], "20 requests at once")
    await asyncio.wait_for(method_and_host(port), 30)
    await asyncio.wait_for(request_errors(port), 30)
    await asyncio.wait_for(views_outlive_a_cancel(port), 30)
    await asyncio.wait_for(rapid_resets(port), 60)
    await asyncio.wait_for(many_connections(port), 60)
    await asyncio.wait_for(new_tokens(port), 30)
    await asyncio.wait_for(pmtu(port), 60)
    await asyncio.wait_for(lossy(port), 60)
    await asyncio.wait_for(key_updates(port), 60)
    alt_svc(port)
    await asyncio.wait_for(websockets(port), 60)
    await asyncio.wait_for(drain(port), 30)
    print("== all passed")


class Mute(Client):
    """A client that can stop listening: what the server sends it is dropped unread, so
    nothing is acknowledged and the server goes on holding what it sent."""

    mute = False

    def datagram_received(self, data, addr):
        if not self.mute:
            super().datagram_received(data, addr)


async def budget_lane(port):
    """The memory budget (`ServerConfig.memory_budget`) over HTTP/3: 24 connections ask
    for eight 300 KB responses each and stop listening, which is 57 MiB the server holds
    for them against a budget with room for 20. The connections holding the most are
    closed (H3_EXCESSIVE_LOAD) and freed; an ordinary request on a connection of its own
    is answered all the while."""

    def cfg():
        c = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
        c.verify_mode = ssl.CERT_NONE
        return c

    async with connect("127.0.0.1", port, configuration=cfg(), create_protocol=Client) as w:
        r = await w.request(b"GET", b"/shed")
        if r["body"] == b"-1":
            print("ok   budget: nothing to measure memory with here, so no budget is kept")
            print("== all passed")
            return
        check(r["body"] == b"0", f"budget: nothing shed before the load: {r['body']}")
    async with contextlib.AsyncExitStack() as stack:
        hoarders = []
        for _ in range(24):
            hoarders.append(await stack.enter_async_context(connect("127.0.0.1", port, configuration=cfg(), create_protocol=Mute)))
        for c in hoarders:
            for _ in range(8):
                sid = c._quic.get_next_available_stream_id()
                c.http.send_headers(
                    sid,
                    [(b":method", b"GET"), (b":scheme", b"https"), (b":authority", b"localhost"), (b":path", b"/big")],
                    end_stream=True,
                )
            c.transmit()
            c.mute = True
        answered = 0
        shed = 0
        for _ in range(15):
            async with connect("127.0.0.1", port, configuration=cfg(), create_protocol=Client) as w:
                r = await w.request(b"GET", b"/hello")
                answered += r["headers"].get(":status") == "200"
                shed = int((await w.request(b"GET", b"/shed"))["body"])
            await asyncio.sleep(0.1)
        check(answered == 15, f"budget: ordinary requests answered throughout ({answered} of 15)")
        check(1 <= shed <= 24, f"budget: the connections holding the most were closed ({shed} of 24)")
    print("== all passed")


async def static_lane(port):
    """Cached bodies around the boundary of one file send, over a lossy link."""
    proxy = Lossy(port)
    via = await proxy.start()
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    with tempfile.TemporaryDirectory(dir=Path(__file__).with_name("data")) as root:
        paths = []
        for n in [0, 1, 16384, 65535, 65536, 65537]:
            f = Path(root) / f"{n}.bin"
            data = bytes((i * 37 + n) % 251 for i in range(n))
            f.write_bytes(data)
            paths.append((f"/s/{f.parent.name}/{f.name}".encode(), data))
        async with connect("127.0.0.1", via, configuration=config, create_protocol=Client) as c:
            results = await asyncio.gather(*(c.request(b"GET", path) for path, _ in paths))
            for (_, data), r in zip(paths, results):
                check(r["headers"].get("content-length") == str(len(data)) and r["body"] == data,
                      f"static file of {len(data)} bytes survives loss and reordering")
            path, data = paths[-2]
            r = await c.request(b"GET", path, extra=[(b"range", b"bytes=321-65000")])
            check(r["headers"].get(":status") == "206" and r["body"] == data[321:65001], "cached range")
            r = await c.request(b"GET", path, extra=[(b"if-none-match", r["headers"]["etag"].encode())])
            check(r["headers"].get(":status") == "304" and not r["body"], "cached validator")
            r = await c.request(b"GET", path, extra=[(b"content-length", b"3")])
            check(r.get("reset") == H3_MESSAGE_ERROR, "missing body rejected before sending the file")
            r = await c.request(b"GET", path, body=b"abc")
            check(r["body"] == data, "request with a body retains streaming behavior")

            # After each completed reply, a new stream must see the next
            # change. Use both the lossy link and a direct connection.
            file = Path(root) / "65536.bin"
            async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as other:
                for v in range(1, 4):
                    replacement = bytes([v]) * len(data)
                    stage = Path(root) / "next"
                    stage.write_bytes(replacement)
                    stage.replace(file)
                    replies = await asyncio.gather(
                        *(client.request(b"GET", path) for client in (c, other) for _ in range(2))
                    )
                    check(all(r["body"] == replacement for r in replies),
                          "Static sees a replacement on both connections")
                file.write_bytes(data)
                r = await other.request(b"GET", path, extra=[(b"range", b"bytes=91-190")])
                check(r["headers"].get(":status") == "206" and r["body"] == data[91:191],
                      "Static sees an in-place edit before serving a range")
                file.unlink()
                replies = await asyncio.gather(c.request(b"GET", path), other.request(b"GET", path))
                check(all(r["headers"].get(":status") == "404" for r in replies),
                      "Static sees removal on both connections")
                file.write_bytes(b"back")
                r = await c.request(b"GET", path)
                check(r["body"] == b"back", "Static sees the recreated file")
    proxy.close()
    print("== all passed")


async def nodate_lane(port):
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as c:
        r = await c.request(b"GET", b"/hello")
        check(r["headers"].get(":status") == "200" and r["body"] == b"hello over http/3\n", "date_header off: GET /hello")
        check("date" not in r["headers"], "date_header off: no date field")
    print("== all passed")


if __name__ == "__main__":
    if sys.argv[2:] == ["retry"]:
        asyncio.run(asyncio.wait_for(retry_lane(int(sys.argv[1])), 60))
    elif sys.argv[2:] == ["workers"]:
        asyncio.run(asyncio.wait_for(worker_drain(int(sys.argv[1])), 30))
    elif sys.argv[2:] == ["static"]:
        asyncio.run(asyncio.wait_for(static_lane(int(sys.argv[1])), 60))
    elif sys.argv[2:] == ["nodate"]:
        asyncio.run(asyncio.wait_for(nodate_lane(int(sys.argv[1])), 60))
    elif sys.argv[2:] == ["budget"]:
        asyncio.run(asyncio.wait_for(budget_lane(int(sys.argv[1])), 60))
    else:
        asyncio.run(main(int(sys.argv[1])))
