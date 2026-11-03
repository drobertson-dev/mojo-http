"""QUIC against an independent client: aioquic drives
tests/quic/quic_echo_server.mojo (ALPN "echo") through a handshake, small
and large streams, and many streams at once.

    python quic_check.py <port>

Needs aioquic (pip install aioquic). Exits non-zero on a failure.
"""

import asyncio
import ssl
import sys

from aioquic.asyncio import connect
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import StreamDataReceived


class Echo(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.waiters = {}
        self.data = {}

    def quic_event_received(self, event):
        if isinstance(event, StreamDataReceived):
            self.data.setdefault(event.stream_id, bytearray()).extend(event.data)
            if event.end_stream:
                waiter = self.waiters.pop(event.stream_id, None)
                if waiter is not None:
                    waiter.set_result(bytes(self.data.pop(event.stream_id)))

    async def echo(self, payload):
        stream_id = self._quic.get_next_available_stream_id()
        waiter = asyncio.get_running_loop().create_future()
        self.waiters[stream_id] = waiter
        self._quic.send_stream_data(stream_id, payload, end_stream=True)
        self.transmit()
        return await waiter


async def main(port):
    config = QuicConfiguration(is_client=True, alpn_protocols=["echo"])
    config.verify_mode = ssl.CERT_NONE
    async with connect("127.0.0.1", port, configuration=config, create_protocol=Echo) as client:
        got = await asyncio.wait_for(client.echo(b"hello quic"), 5)
        assert got == b"hello quic", got
        print("ok   handshake and a stream")
        big = bytes(range(256)) * 800
        got = await asyncio.wait_for(client.echo(big), 20)
        assert got == big, (len(got), len(big))
        print("ok   200 KB through one stream")
        payloads = [(b"stream %d " % i) * 50 for i in range(50)]
        results = await asyncio.wait_for(asyncio.gather(*[client.echo(p) for p in payloads]), 20)
        assert results == payloads
        print("ok   50 streams at once")
    print("== all passed")


if __name__ == "__main__":
    asyncio.run(main(int(sys.argv[1])))
