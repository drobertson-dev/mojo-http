"""HTTP/3 against an independent client: aioquic's HTTP/3 implementation
drives tests/h3/h3_server.mojo (start_tls with config.h3), directly, then
through a UDP proxy that drops and delays datagrams both ways (`Lossy`), so
loss detection and the frames sent again are checked too; then across key
updates aioquic asks for (`key_updates`; the server, built by quic-check
with QUIC_KEY_UPDATE_PACKETS=200, makes its own every 200 packets as well).
Last, a graceful shutdown with a request in flight (`drain`): it ends the
server.

    python h3_check.py <port>          # the server as it starts by default
    python h3_check.py <port> retry    # one started with `retry` (h3_retry)

With `retry`, address validation alone (`retry_lane`): a Retry before the
first connection, none for one that brings a NEW_TOKEN token back.

Needs aioquic (pip install aioquic). Exits non-zero on a failure.
"""

import asyncio
import gzip
import random
import shutil
import socket
import ssl
import subprocess
import sys

from aioquic.asyncio import connect
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.h3.connection import H3_ALPN, H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic import tls
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import ConnectionTerminated, StreamReset

H3_NO_ERROR = 0x100
H3_REQUEST_REJECTED = 0x10B
RFC = open("tests/h3/data/rfc9204.txt", "rb").read()
"""Served from /s/ (Static's cache: sent by reference) and /u/ (no cache:
read from the file into the stream)."""


class Client(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.http = H3Connection(self._quic)
        self.waiters = {}
        self.responses = {}
        self.terminated = None
        """The connection's ConnectionTerminated, once it comes."""

    def quic_event_received(self, event):
        if isinstance(event, StreamReset):
            waiter = self.waiters.pop(event.stream_id, None)
            if waiter is not None:
                waiter.set_result({"reset": event.error_code})
        if isinstance(event, ConnectionTerminated):
            self.terminated = event
        for ev in self.http.handle_event(event):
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
        sid = self._quic.get_next_available_stream_id()
        headers = [(b":method", method), (b":scheme", b"https"), (b":authority", b"localhost"), (b":path", path)]
        if gzip_ok:
            headers.append((b"accept-encoding", b"gzip"))
        headers.extend(extra)
        if body:
            headers.append((b"content-length", str(len(body)).encode()))
        self.http.send_headers(sid, headers, end_stream=not body)
        if body:
            self.http.send_data(sid, body, end_stream=True)
        waiter = asyncio.get_running_loop().create_future()
        self.waiters[sid] = waiter
        self.transmit()
        return await asyncio.wait_for(waiter, 10)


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


async def drain(port):
    """A graceful shutdown (SIGTERM, which /drain sends the server) while a
    request is in flight: that request is answered, one opened after the
    server's GOAWAY is refused with H3_REQUEST_REJECTED, and the connection
    then closes with H3_NO_ERROR (RFC 9114 5.2)."""
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as c:
        slow = asyncio.ensure_future(c.request(b"GET", b"/slow"))
        await asyncio.sleep(0.05)
        r = await c.request(b"GET", b"/drain")
        check(r.get("body") == b"draining", "drain: the request that starts the shutdown is answered")
        await asyncio.sleep(0.15)  # the GOAWAY arrives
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


class Watch(QuicConnectionProtocol):
    """QUIC alone (the check writes its own HTTP/3 bytes): how it ended."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.closed = asyncio.get_running_loop().create_future()

    def quic_event_received(self, ev):
        if isinstance(ev, ConnectionTerminated) and not self.closed.done():
            self.closed.set_result(ev.error_code)


async def bad_qpack(port):
    """A request whose field section doesn't decode (a dynamic table
    reference, the table being empty), with its FIN in the same packet:
    the connection closes with QPACK_DECOMPRESSION_FAILED, and the server
    goes on. (h3_fuzz.py found it running the handler, with no request to
    run it for, in the turn after the close.)"""
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Watch) as c:
        q = c._quic
        ctl = q.get_next_available_stream_id(is_unidirectional=True)
        q.send_stream_data(ctl, b"\x00\x04\x00")
        block = b"\x00\x00\x80"  # an indexed field line, dynamic index 0
        q.send_stream_data(q.get_next_available_stream_id(), bytes([1, len(block)]) + block, end_stream=True)
        c.transmit()
        code = await asyncio.wait_for(c.closed, 5)
    check(code == 0x200, f"a field section that doesn't decode, with FIN: QPACK_DECOMPRESSION_FAILED ({code:#x})")
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as c:
        r = await c.request(b"GET", b"/hello")
    check(r["headers"].get(":status") == "200", "the server answers after it")


async def new_tokens(port):
    """Without Retry: each connection gets a token, and one that brings it
    back is served (its address taken as proven)."""
    retries, tokens = await connected(port, label="NEW_TOKEN")
    check(retries == 0 and len(tokens) == 1 and tokens[0][0] == 1, f"NEW_TOKEN: a token for the next connection ({len(tokens)})")
    retries, _ = await connected(port, tokens[0], "NEW_TOKEN, presented")
    check(retries == 0, "NEW_TOKEN, presented: no Retry")


async def retry_lane(port):
    retries, tokens = await connected(port, label="Retry")
    # aioquic checks the transport parameters a Retry calls for (the
    # original and the Retry's connection IDs): the handshake fails if not.
    check(retries == 1, f"Retry: one before the first connection ({retries})")
    check(len(tokens) == 1, "Retry: then a NEW_TOKEN token")
    retries, _ = await connected(port, tokens[0], "Retry, token back")
    check(retries == 0, "Retry, token back: none")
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
        results = await asyncio.gather(*[c.request(b"GET", b"/baseline2?a=%d&b=1" % i) for i in range(20)])
        check([x["body"] for x in results] == [str(i + 1).encode() for i in range(20)], "20 requests at once")
    await asyncio.wait_for(bad_qpack(port), 30)
    await asyncio.wait_for(new_tokens(port), 30)
    await asyncio.wait_for(pmtu(port), 60)
    await asyncio.wait_for(lossy(port), 60)
    await asyncio.wait_for(key_updates(port), 60)
    alt_svc(port)
    await asyncio.wait_for(drain(port), 30)
    print("== all passed")


if __name__ == "__main__":
    if sys.argv[2:] == ["retry"]:
        asyncio.run(asyncio.wait_for(retry_lane(int(sys.argv[1])), 60))
    else:
        asyncio.run(main(int(sys.argv[1])))
