"""HTTP/3 against an independent client: aioquic's HTTP/3 implementation
drives tests/h3/h3_server.mojo (start_tls with config.h3).

    python h3_check.py <port>

Needs aioquic (pip install aioquic). Exits non-zero on a failure.
"""

import asyncio
import gzip
import ssl
import sys

from aioquic.asyncio import connect
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.h3.connection import H3_ALPN, H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration


class Client(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.http = H3Connection(self._quic)
        self.waiters = {}
        self.responses = {}

    def quic_event_received(self, event):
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

    async def request(self, method, path, body=b"", gzip_ok=False):
        sid = self._quic.get_next_available_stream_id()
        headers = [(b":method", method), (b":scheme", b"https"), (b":authority", b"localhost"), (b":path", path)]
        if gzip_ok:
            headers.append((b"accept-encoding", b"gzip"))
        if body:
            headers.append((b"content-length", str(len(body)).encode()))
        self.http.send_headers(sid, headers, end_stream=not body)
        if body:
            self.http.send_data(sid, body, end_stream=True)
        waiter = asyncio.get_running_loop().create_future()
        self.waiters[sid] = waiter
        self.transmit()
        return await asyncio.wait_for(waiter, 10)


def check(cond, what):
    if not cond:
        print("FAIL", what)
        sys.exit(1)
    print("ok  ", what)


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
    print("== all passed")


if __name__ == "__main__":
    asyncio.run(main(int(sys.argv[1])))
