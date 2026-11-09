"""What happens around a QUIC connection rather than in it, against
tests/quic/interop_server.mojo, with aioquic as the client and a relay between them
playing a NAT: a client whose address changes, Version Negotiation, connection IDs,
stateless reset and ECN.

    python path_check.py <port> <www> [h3]

With `h3` the server has several workers on one port, and what's being checked as well
is that a rebound client still reaches the one with its connection. Needs aioquic.
Exits non-zero on a failure.
"""

import asyncio
import os
import socket
import ssl
import struct
import sys

from aioquic.asyncio import connect
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.h3.connection import H3_ALPN, H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.connection import QuicConnection
from aioquic.quic.events import StreamDataReceived
from aioquic.quic.packet import QuicFrameType

MIB = 1024 * 1024
challenges = 0
_handle_challenge = QuicConnection._handle_path_challenge_frame


def _count_challenge(self, context, frame_type, buf):
    global challenges
    challenges += 1
    return _handle_challenge(self, context, frame_type, buf)


QuicConnection._handle_path_challenge_frame = _count_challenge

ack_ecn_frames = 0
_handle_ack = QuicConnection._handle_ack_frame


def _count_ack_ecn(self, context, frame_type, buf):
    global ack_ecn_frames
    if frame_type == QuicFrameType.ACK_ECN:
        ack_ecn_frames += 1
    return _handle_ack(self, context, frame_type, buf)


QuicConnection._handle_ack_frame = _count_ack_ecn


class Relay(asyncio.DatagramProtocol):
    """The client's side: datagrams go on to the server from a socket that `rebind`
    replaces, so the server sees them come from a new port. The old ones stay open, as
    a NAT's old binding does for a while: closed at once, a client that has acknowledged
    everything would never send again, and the server would have no way to find it."""

    def __init__(self, target):
        self.target = target
        self.client = None
        self.to_server = None
        self.bindings = []
        self.newest_got = 0

    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, data, addr):
        self.client = addr
        if self.to_server is not None:
            self.to_server.sendto(data, self.target)

    async def rebind(self):
        loop = asyncio.get_running_loop()
        relay = self
        binding = len(self.bindings)

        class Back(asyncio.DatagramProtocol):
            def datagram_received(self, data, addr):
                if binding == len(relay.bindings) - 1:
                    relay.newest_got += 1
                if relay.client is not None:
                    relay.transport.sendto(data, relay.client)

        self.to_server, _ = await loop.create_datagram_endpoint(Back, remote_addr=None, local_addr=("127.0.0.1", 0))
        self.bindings.append(self.to_server)
        self.newest_got = 0

    def close(self):
        for b in self.bindings:
            b.close()
        self.transport.close()


class Hq(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.waiters = {}
        self.data = {}

    def quic_event_received(self, event):
        if isinstance(event, StreamDataReceived):
            self.data.setdefault(event.stream_id, bytearray()).extend(event.data)
            if event.end_stream:
                self.waiters.pop(event.stream_id).set_result(bytes(self.data.pop(event.stream_id)))

    async def get(self, path):
        stream_id = self._quic.get_next_available_stream_id()
        waiter = asyncio.get_running_loop().create_future()
        self.waiters[stream_id] = waiter
        self._quic.send_stream_data(stream_id, b"GET " + path.encode() + b"\r\n", end_stream=True)
        self.transmit()
        return await waiter


class H3(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.h3 = H3Connection(self._quic)
        self.waiters = {}
        self.data = {}

    def quic_event_received(self, event):
        for e in self.h3.handle_event(event):
            if isinstance(e, DataReceived):
                self.data.setdefault(e.stream_id, bytearray()).extend(e.data)
            if isinstance(e, (DataReceived, HeadersReceived)) and e.stream_ended:
                self.waiters.pop(e.stream_id).set_result(bytes(self.data.pop(e.stream_id, b"")))

    async def get(self, path):
        stream_id = self._quic.get_next_available_stream_id()
        waiter = asyncio.get_running_loop().create_future()
        self.waiters[stream_id] = waiter
        self.h3.send_headers(
            stream_id,
            [(b":method", b"GET"), (b":scheme", b"https"), (b":authority", b"localhost"), (b":path", path.encode())],
            end_stream=True,
        )
        self.transmit()
        return await waiter


def config(h3):
    c = QuicConfiguration(
        is_client=True, alpn_protocols=H3_ALPN if h3 else ["hq-interop"], server_name="localhost", max_stream_data=MIB
    )
    c.verify_mode = ssl.CERT_NONE
    return c


async def relay_to(port):
    loop = asyncio.get_running_loop()
    _, relay = await loop.create_datagram_endpoint(lambda: Relay(("127.0.0.1", port)), local_addr=("127.0.0.1", 0))
    await relay.rebind()
    return relay, relay.transport.get_extra_info("sockname")[1]


async def rebinding(port, want, h3):
    global challenges
    relay, front = await relay_to(port)
    async with connect("127.0.0.1", front, configuration=config(h3), create_protocol=H3 if h3 else Hq) as client:
        got = await asyncio.wait_for(client.get("/small"), 5)
        assert got == want["small"], len(got)
        challenges = 0
        await relay.rebind()
        got = await asyncio.wait_for(client.get("/small"), 10)
        assert got == want["small"], len(got)
        assert challenges >= 1, "no PATH_CHALLENGE on the new port"
        task = asyncio.ensure_future(client.get("/large"))
        for _ in range(5):
            await asyncio.sleep(0.05)
            await relay.rebind()
        got = await asyncio.wait_for(task, 60)
        assert got == want["large"], len(got)
        assert challenges >= 2, f"{challenges} PATH_CHALLENGEs for 6 ports"
        got = await asyncio.wait_for(client.get("/small"), 10)  # however fast the transfer was
        assert got == want["small"], len(got)
        assert relay.newest_got > 0, "nothing sent to the newest port"
    relay.close()


async def moved_with_new_id(port, want, h3):
    """A client that moves by itself: a new ID of ours, from a new port."""
    relay, front = await relay_to(port)
    async with connect("127.0.0.1", front, configuration=config(h3), create_protocol=H3 if h3 else Hq) as client:
        got = await asyncio.wait_for(client.get("/small"), 5)
        assert got == want["small"], len(got)
        for _ in range(20):
            if client._quic._peer_cid_available:
                break
            await asyncio.sleep(0.05)
        assert client._quic._peer_cid_available, "no NEW_CONNECTION_ID"
        given = len(client._quic._peer_cid_available)
        client._quic.change_connection_id()
        await relay.rebind()
        got = await asyncio.wait_for(client.get("/small"), 10)
        assert got == want["small"], len(got)
        await asyncio.sleep(0.2)
        # The one it retired is replaced.
        assert len(client._quic._peer_cid_available) >= given, "no replacement for the retired ID"
    relay.close()


class EcnRelay(asyncio.DatagramProtocol):
    """Marks what the client sends ECT(0), and sees how the server's datagrams are marked."""

    def __init__(self, target):
        self.target = target
        self.client = None
        self.marked = 0
        self.unmarked = 0
        self.up = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.up.setblocking(False)
        self.up.setsockopt(socket.IPPROTO_IP, socket.IP_TOS, 2)
        self.up.setsockopt(socket.IPPROTO_IP, socket.IP_RECVTOS, 1)
        self.up.bind(("127.0.0.1", 0))
        asyncio.get_running_loop().add_reader(self.up.fileno(), self.from_server)

    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, data, addr):
        self.client = addr
        self.up.sendto(data, self.target)

    def from_server(self):
        data, ancillary, _, _ = self.up.recvmsg(2048, 64)
        tos = 0
        for level, kind, value in ancillary:
            if level == socket.IPPROTO_IP and kind == socket.IP_TOS:
                tos = value[0]
        if tos & 3 == 2:
            self.marked += 1
        else:
            self.unmarked += 1
        self.transport.sendto(data, self.client)

    def close(self):
        asyncio.get_running_loop().remove_reader(self.up.fileno())
        self.up.close()
        self.transport.close()


async def ecn(port, want, h3):
    """aioquic doesn't report ECN, so the server's marks stop at its first ACK, and it
    doesn't mark, so the relay does: the server's ACKs must count them."""
    global ack_ecn_frames
    ack_ecn_frames = 0
    loop = asyncio.get_running_loop()
    _, relay = await loop.create_datagram_endpoint(lambda: EcnRelay(("127.0.0.1", port)), local_addr=("127.0.0.1", 0))
    front = relay.transport.get_extra_info("sockname")[1]
    async with connect("127.0.0.1", front, configuration=config(h3), create_protocol=H3 if h3 else Hq) as client:
        got = await asyncio.wait_for(client.get("/large"), 60)
        assert got == want["large"], len(got)
    relay.close()
    assert ack_ecn_frames > 0, "no ACK_ECN for marked packets"
    assert relay.marked > 0, "no ECT(0) from the server"
    assert relay.marked <= 64, f"{relay.marked} marked after a client that doesn't report them"
    assert relay.unmarked > 1000, relay.unmarked
    return relay.marked, ack_ecn_frames


def exchange(port, datagram):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(2)
    s.sendto(datagram, ("127.0.0.1", port))
    try:
        return s.recv(2048)
    except TimeoutError:
        return None
    finally:
        s.close()


def version_negotiation(port):
    dcid, scid = os.urandom(12), os.urandom(5)
    packet = bytes([0xC0]) + struct.pack(">I", 0x0A0A0A0A) + bytes([len(dcid)]) + dcid + bytes([len(scid)]) + scid
    packet += bytes(1200 - len(packet))
    got = exchange(port, packet)
    assert got is not None, "no Version Negotiation"
    assert got[0] & 0x80 and got[1:5] == bytes(4), got[:5]
    assert got[5] == len(scid) and got[6 : 6 + len(scid)] == scid, "not the client's Source Connection ID"
    at = 6 + len(scid)
    assert got[at] == len(dcid) and got[at + 1 : at + 1 + len(dcid)] == dcid, "not its Destination Connection ID"
    at += 1 + len(dcid)
    versions = struct.unpack(">" + "I" * ((len(got) - at) // 4), got[at:])
    assert 1 in versions, versions
    assert exchange(port, packet[:600]) is None, "an answer to a datagram too small to be a first one"


async def stateless_reset(port, want, h3):
    """A connection gone, and a packet for one of its IDs: the token we were given
    for that ID comes back, in something smaller than the packet."""
    async with connect("127.0.0.1", port, configuration=config(h3), create_protocol=H3 if h3 else Hq) as client:
        got = await asyncio.wait_for(client.get("/small"), 5)
        assert got == want["small"]
        for _ in range(20):
            if client._quic._peer_cid_available:
                break
            await asyncio.sleep(0.05)
        given = client._quic._peer_cid_available[0]
    await asyncio.sleep(0.5)  # its close is in; the server has let go of the connection
    packet = bytes([0x40]) + given.cid + os.urandom(80)
    deadline = 40
    got = None
    while got is None and deadline > 0:  # a closing connection keeps its IDs for 3 PTOs
        got = exchange(port, packet)
        deadline -= 1
    assert got is not None, "no stateless reset"
    assert len(got) < len(packet) and got[0] & 0xC0 == 0x40, (len(got), got[0])
    assert got[-16:] == given.stateless_reset_token, "not the token it gave"
    short = bytes([0x40]) + given.cid + os.urandom(11)
    assert exchange(port, short) is None, "a reset too small to be one"


async def main(port, www, h3):
    want = {"small": os.urandom(1024), "large": os.urandom(8 * MIB)}
    for name, body in want.items():
        with open(os.path.join(www, name), "wb") as f:
            f.write(body)
    version_negotiation(port)
    print("ok   Version Negotiation")
    rounds = 8 if h3 else 1  # enough to reach every worker
    for _ in range(rounds):
        await rebinding(port, want, h3)
    print(f"ok   rebound to new ports through a transfer, {rounds} connection(s)")
    await moved_with_new_id(port, want, h3)
    print("ok   moved by itself, with a new connection ID")
    await stateless_reset(port, want, h3)
    print("ok   stateless reset")
    marked, frames = await ecn(port, want, h3)
    print(f"ok   ECN: {marked} marked, then none for a client that doesn't report; {frames} ACK_ECN frames for what it sent marked")
    print("== all passed")


if __name__ == "__main__":
    asyncio.run(main(int(sys.argv[1]), sys.argv[2], len(sys.argv) > 3 and sys.argv[3] == "h3"))
