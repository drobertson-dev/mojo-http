"""The QUIC Interop Runner's server (tests/quic/interop_server.mojo), without the
runner: aioquic asks it for files over HTTP/0.9 on ALPN `hq-interop`.

    python interop_check.py <port> <www> [retry]

Needs aioquic (pip install aioquic). Exits non-zero on a failure.
"""

import asyncio
import os
import ssl
import sys

from aioquic.asyncio import connect
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import StreamDataReceived, StreamReset
from aioquic.quic.packet import QuicProtocolVersion


class Files(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.waiters = {}
        self.data = {}

    def quic_event_received(self, event):
        if isinstance(event, StreamDataReceived):
            self.data.setdefault(event.stream_id, bytearray()).extend(event.data)
            if event.end_stream:
                self.waiters.pop(event.stream_id).set_result(bytes(self.data.pop(event.stream_id)))
        elif isinstance(event, StreamReset):
            self.waiters.pop(event.stream_id).set_exception(ConnectionError("reset"))

    async def get(self, path):
        stream_id = self._quic.get_next_available_stream_id()
        waiter = asyncio.get_running_loop().create_future()
        self.waiters[stream_id] = waiter
        self._quic.send_stream_data(stream_id, b"GET " + path.encode() + b"\r\n", end_stream=True)
        self.transmit()
        return await waiter


def make_files(www):
    sizes = {"small": 1024, "large": 3 * 1024 * 1024}
    for i in range(20):
        sizes[f"many{i}"] = 1024 + i
    want = {}
    for name, size in sizes.items():
        body = os.urandom(size)
        with open(os.path.join(www, name), "wb") as f:
            f.write(body)
        want[name] = body
    return want


def config(tickets=None, **kwargs):
    c = QuicConfiguration(is_client=True, alpn_protocols=["hq-interop"], server_name="localhost", **kwargs)
    c.verify_mode = ssl.CERT_NONE
    return c


async def main(port, www, retry):
    want = make_files(www)
    tickets = []
    async with connect(
        "127.0.0.1", port, configuration=config(), create_protocol=Files, session_ticket_handler=tickets.append
    ) as client:
        got = await asyncio.wait_for(client.get("/small"), 5)
        assert got == want["small"], len(got)
        print("ok   a small file")
        if retry:
            assert client._quic._retry_source_connection_id is not None, "no Retry"
            print("ok   after a Retry")
        got = await asyncio.wait_for(client.get("/large"), 30)
        assert got == want["large"], len(got)
        print("ok   3 MB")
        names = [f"many{i}" for i in range(20)]
        results = await asyncio.wait_for(asyncio.gather(*[client.get("/" + n) for n in names]), 20)
        assert results == [want[n] for n in names]
        print("ok   20 files at once")
        assert await asyncio.wait_for(client.get("/nothing-here"), 5) == b""
        assert await asyncio.wait_for(client.get("/../etc/passwd"), 5) == b""
        print("ok   no such file, and none above the directory: nothing")
        for _ in range(10):
            if tickets:
                break
            await asyncio.sleep(0.1)
        assert tickets, "no session ticket"
        print("ok   a session ticket")
    resumed = config()
    resumed.session_ticket = tickets[0]
    async with connect("127.0.0.1", port, configuration=resumed, create_protocol=Files) as client:
        got = await asyncio.wait_for(client.get("/small"), 5)
        assert got == want["small"], len(got)
        assert client._quic.tls.session_resumed, "not resumed"
        print("ok   resumed with it")
    v1, v2 = QuicProtocolVersion.VERSION_1, QuicProtocolVersion.VERSION_2
    direct = config(supported_versions=[v2])
    async with connect("127.0.0.1", port, configuration=direct, create_protocol=Files) as client:
        got = await asyncio.wait_for(client.get("/large"), 30)
        assert got == want["large"], len(got)
        assert client._quic._version == v2, client._quic._version
        print("ok   QUIC v2 from the start")
    switched = config(supported_versions=[v2, v1], original_version=v1)
    async with connect("127.0.0.1", port, configuration=switched, create_protocol=Files) as client:
        got = await asyncio.wait_for(client.get("/large"), 30)
        assert got == want["large"], len(got)
        assert client._quic._version == v2, client._quic._version
        print("ok   started in v1, and v2 chosen for it")
    prefers_v1 = config(supported_versions=[v1, v2])
    async with connect("127.0.0.1", port, configuration=prefers_v1, create_protocol=Files) as client:
        got = await asyncio.wait_for(client.get("/small"), 5)
        assert got == want["small"], len(got)
        assert client._quic._version == v1, client._quic._version
        print("ok   a client that would take v2 but lists v1 first gets v1")
    only_v1 = config(supported_versions=[v1])
    async with connect("127.0.0.1", port, configuration=only_v1, create_protocol=Files) as client:
        got = await asyncio.wait_for(client.get("/small"), 5)
        assert got == want["small"], len(got)
        assert client._quic._version == v1, client._quic._version
        print("ok   a client that only speaks v1 stays there")
    print("== all passed")


if __name__ == "__main__":
    asyncio.run(main(int(sys.argv[1]), sys.argv[2], len(sys.argv) > 3 and sys.argv[3] == "retry"))
