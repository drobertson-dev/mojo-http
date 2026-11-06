"""Network fuzzing over QUIC and HTTP/3 (scripts/net-fuzz.sh's h3 lanes):
generated and mutated datagrams and HTTP/3 streams sent to a running
tests/h3/h3_server.mojo, usually an AddressSanitizer build.

    python h3_fuzz.py --port 4433 --cases 2000 --seed 1 [--retry]

Two kinds of case, mixed:
- a datagram, no connection: a client's Initial (aioquic's, real) with its
  header, lengths or token mutated, or carrying a token of its own (the
  Retry and NEW_TOKEN paths); long headers of the other types; short
  headers, some to a live connection's ID (header protection and packet
  opening on garbage, which must leave that connection as it was);
  random bytes;
- a connection (aioquic's QUIC, our HTTP/3 bytes): request streams built
  from HTTP/3 frames and QPACK field sections, some valid, some not
  (frames the stream can't carry, lengths that lie, dynamic table
  references, truncated integers, Huffman garbage), control, QPACK and
  unknown unidirectional streams, resets and STOP_SENDING, sometimes the
  stream's bytes mutated afterwards, sent in pieces.

Whatever comes back is counted and dropped. Every 25 cases a well-formed
request on a fresh connection must be answered, and so must one on the
connection kept open from the start (the one the short headers aim at), or
the run stops. The server's log says why (net-fuzz.sh checks it for
sanitizer reports). With --retry the server validates addresses with Retry
(h3_retry): the connections go through it.

Needs aioquic (the virtualenv quic-check makes).
"""

import argparse
import asyncio
import random
import socket
import ssl
import sys
import time

from aioquic.asyncio import connect
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.h3.connection import H3_ALPN, H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.connection import QuicConnection
from aioquic.quic.events import ConnectionTerminated, StreamDataReceived, StreamReset
from aioquic.quic.recovery import QuicPacketPacer

# No pacing: aioquic paces a new connection's packets from its initial RTT
# estimate (333 ms), which holds a case's bytes back for tens of
# milliseconds. Here every case would wait on it.
QuicPacketPacer.next_send_time = lambda self, now: None

PATHS = [b"/hello", b"/baseline2?a=1&b=2", b"/big", b"/t/body", b"/t/stream", b"/parts", b"/echo", b"/slow",
         b"/s/hello.txt", b"/s/rfc9204.txt", b"/u/rfc9204.txt", b"/nope", b"/s/../../etc/passwd", b"*", b""]
"""Never /drain: it shuts the server down."""

# ------------------------------------------------------------------ bytes


def mutate(rng, b):
    b = bytearray(b)
    for _ in range(rng.randint(1, 4)):
        if not b:
            b += bytes([rng.randrange(256)])
            continue
        op = rng.randrange(6)
        i = rng.randrange(len(b))
        if op == 0:
            b[i] ^= 1 << rng.randrange(8)
        elif op == 1:
            b[i] = rng.choice([0, 1, 0x3F, 0x40, 0x7F, 0x80, 0xBF, 0xC0, 0xFF])
        elif op == 2:
            del b[i:i + rng.randint(1, 16)]
        elif op == 3:
            b[i:i] = bytes(rng.randrange(256) for _ in range(rng.randint(1, 8)))
        elif op == 4:
            del b[i:]
        else:
            for j in range(i, min(len(b), i + rng.randint(1, 8))):
                b[j] = rng.randrange(256)
    return bytes(b)


def varint(v):
    if v < 1 << 6:
        return bytes([v])
    if v < 1 << 14:
        return (v | 0x4000).to_bytes(2, "big")
    if v < 1 << 30:
        return (v | 0x80000000).to_bytes(4, "big")
    return (v | 0xC000000000000000).to_bytes(8, "big")


def odd_varint(rng, v):
    """`v` in a longer encoding than it needs (allowed), or a huge value."""
    if rng.random() < 0.15:
        return rng.choice([b"\xff" * 8, (2**62 - 1 | 0xC000000000000000).to_bytes(8, "big"), b"\x80"])
    width = rng.choice([1, 2, 4, 8])
    if v >= 1 << (8 * width - 2):
        return varint(v)
    return (v | {1: 0, 2: 0x4000, 4: 0x80000000, 8: 0xC000000000000000}[width]).to_bytes(width, "big")


def qint(value, prefix, flags):
    """A QPACK/HPACK prefixed integer."""
    limit = (1 << prefix) - 1
    if value < limit:
        return bytes([flags | value])
    out = bytearray([flags | limit])
    value -= limit
    while value >= 128:
        out.append((value & 0x7F) | 0x80)
        value >>= 7
    out.append(value)
    return bytes(out)


# ------------------------------------------------------------------ HTTP/3

H3_TYPES = [0, 1, 3, 4, 5, 7, 0x0D, 2, 6, 8, 9, 0x21, 0x40, 0x1F * 7 + 0x21]


def h3_frame(rng, kind, payload, lie=False):
    n = len(payload)
    if lie:
        n = rng.choice([0, n + 1, n + rng.randint(2, 5000), max(n - 1, 0), 2**30])
    return odd_varint(rng, kind) if rng.random() < 0.1 else varint(kind) + varint(n) + payload


def literal(rng, s, huffman_garbage=False):
    if huffman_garbage:
        g = bytes(rng.randrange(256) for _ in range(rng.randint(1, 12)))
        return qint(len(g), 7, 0x80) + g
    return qint(len(s), 7, 0) + s


def field_section(rng, path, method, fault):
    """A QPACK field section (static table and literals only, as the
    server's table capacity is 0), with `fault` one of its ways to be
    wrong, or None."""
    out = bytearray()
    if fault == "insert-count":
        out += qint(rng.randint(1, 300), 8, 0) + qint(rng.randint(0, 9), 7, 0)
    else:
        out += b"\x00\x00"
    fields = [(":method", method), (":scheme", b"https"), (":authority", b"localhost"), (":path", path)]
    if rng.random() < 0.3:
        fields.append((rng.choice(["accept-encoding", "content-length", "te", "connection", "x-a", "range", "cookie"]),
                       rng.choice([b"gzip", b"5", b"trailers", b"close", b"bytes=0-10", b"a=b", b""])))
    if fault == "pseudo":
        fields = rng.sample(fields, len(fields))
        fields.append((rng.choice([":status", ":protocol", ":method", ":foo"]), b"x"))
    for name, value in fields:
        r = rng.random()
        if name == ":method" and value == b"GET" and r < 0.5:
            out += qint(17, 6, 0xC0)  # indexed, static 17
        elif name == ":scheme" and r < 0.5:
            out += qint(23, 6, 0xC0)
        elif name == ":path" and r < 0.5:
            out += qint(1, 4, 0x50) + literal(rng, value, fault == "huffman" and rng.random() < 0.5)
        else:
            out += qint(len(name), 3, 0x20) + name.encode() + literal(rng, value, fault == "huffman" and rng.random() < 0.3)
    if fault == "dynamic":
        out += rng.choice([qint(rng.randint(0, 5), 6, 0x80), qint(0, 4, 0x40), qint(0, 4, 0x10), qint(0, 3, 0x00)])
    elif fault == "static-index":
        out += qint(rng.randint(99, 5000), 6, 0xC0)
    elif fault == "truncated":
        out += b"\xff"
    elif fault == "uppercase":
        out += qint(5, 3, 0x20) + b"X-Bad" + literal(rng, b"v")
    return bytes(out)


def request_stream(rng):
    """The bytes a client sends on one request stream."""
    method = rng.choice([b"GET", b"GET", b"POST", b"HEAD", b"PUT", b"CONNECT", b"get", b""])
    fault = rng.choice([None, None, None, "insert-count", "pseudo", "huffman", "dynamic", "static-index", "truncated", "uppercase"])
    out = bytearray()
    if rng.random() < 0.1:
        out += h3_frame(rng, 0, b"data before headers")
    out += h3_frame(rng, 1, field_section(rng, rng.choice(PATHS), method, fault), lie=rng.random() < 0.08)
    for _ in range(rng.choice([0, 0, 1, 2, 5])):
        kind = rng.choice([0, 0, 0, 1, 4, 7, 3, 5, 2, 0x21, 0x40])
        if kind == 0:
            payload = bytes(rng.randrange(256) for _ in range(rng.choice([0, 1, 100, 1500, 5000])))
        elif kind == 1:
            payload = field_section(rng, b"/", b"GET", rng.choice([None, "pseudo", "dynamic"]))
        else:
            payload = bytes(rng.randrange(256) for _ in range(rng.randint(0, 20)))
        out += h3_frame(rng, kind, payload, lie=rng.random() < 0.05)
    if rng.random() < 0.15:
        out = bytearray(mutate(rng, bytes(out)))
    return bytes(out)


def uni_stream(rng):
    """A unidirectional stream: control (a second one is an error), QPACK
    encoder or decoder (instructions for a table of capacity 0), push
    (a client can't), or an unknown type (to be ignored)."""
    kind = rng.choice([0, 2, 3, 1, 0x21, 0x54, 2**20])
    out = bytearray(varint(kind))
    if kind == 0:
        settings = bytearray()
        for _ in range(rng.randint(0, 4)):
            settings += varint(rng.choice([1, 6, 7, 0x33, 2, 3, 4, 5, 0x21])) + varint(rng.choice([0, 1, 100, 2**30]))
        out += h3_frame(rng, 4, bytes(settings), lie=rng.random() < 0.1)
        for _ in range(rng.randint(0, 3)):
            out += h3_frame(rng, rng.choice([7, 0x0D, 3, 0, 1, 4, 0x21]), varint(rng.randint(0, 1000)))
    elif kind in (2, 3):
        out += bytes(rng.choice([0x20, 0x3F, 0x80, 0xC0, 0x40, 0x00, 0x01, 0xFF]) for _ in range(rng.randint(1, 10)))
    else:
        out += bytes(rng.randrange(256) for _ in range(rng.randint(0, 50)))
    if rng.random() < 0.15:
        out = bytearray(mutate(rng, bytes(out)))
    return bytes(out)


class Raw(QuicConnectionProtocol):
    """QUIC alone: the case writes its own HTTP/3 bytes. It keeps what
    comes back, by kind."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.seen = []

    def quic_event_received(self, ev):
        if isinstance(ev, StreamDataReceived):
            self.seen.append("data" if ev.stream_id % 4 == 0 else "uni")
        elif isinstance(ev, StreamReset):
            self.seen.append(f"reset {ev.error_code:#x}")
        elif isinstance(ev, ConnectionTerminated):
            self.seen.append(f"close {ev.error_code:#x}")


async def stream_case(port, rng, counts):
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN, idle_timeout=2)
    config.verify_mode = ssl.CERT_NONE
    try:
        async with connect("127.0.0.1", port, configuration=config, create_protocol=Raw, wait_connected=True) as c:
            q = c._quic
            if rng.random() < 0.85:
                ctl = q.get_next_available_stream_id(is_unidirectional=True)
                q.send_stream_data(ctl, varint(0) + h3_frame(rng, 4, b""), end_stream=False)
            for _ in range(rng.choice([1, 1, 2, 3])):
                if rng.random() < 0.7:
                    sid = q.get_next_available_stream_id()
                    data = request_stream(rng)
                else:
                    sid = q.get_next_available_stream_id(is_unidirectional=True)
                    data = uni_stream(rng)
                fin = rng.random() < 0.85
                at = 0
                while at < len(data):
                    k = rng.randint(1, max(1, len(data) - at))
                    q.send_stream_data(sid, data[at:at + k], end_stream=fin and at + k >= len(data))
                    at += k
                    if rng.random() < 0.3:
                        c.transmit()
                        await asyncio.sleep(0)
                if not data and fin:
                    q.send_stream_data(sid, b"", end_stream=True)
                if rng.random() < 0.08:
                    q.reset_stream(sid, rng.choice([0x100, 0x10C, 0, 2**20]))
                if rng.random() < 0.05 and sid % 4 == 0:
                    q.stop_stream(sid, 0x10C)
            c.transmit()
            # Until the server closes, or 40 ms after a request stream's
            # last answer, or 250 ms: the server may be busy with the
            # handshakes a datagram case's Initials started.
            quiet = 0
            last = 0
            for _ in range(25):
                if any(s.startswith("close") for s in c.seen):
                    break
                await asyncio.sleep(0.01)
                quiet = quiet + 1 if len(c.seen) == last else 0
                last = len(c.seen)
                if quiet >= 4 and any(s in ("data", "reset") or s.startswith("reset") for s in c.seen):
                    break
            for s in c.seen:
                counts[s] = counts.get(s, 0) + 1
    except ConnectionError:
        counts["no connection"] = counts.get("no connection", 0) + 1


# ------------------------------------------------------------------ datagrams


def client_initial(rng, token=b""):
    """aioquic's first Initial datagram for a new connection."""
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN, token=token)
    config.verify_mode = ssl.CERT_NONE
    q = QuicConnection(configuration=config)
    q.connect(("127.0.0.1", 1), now=time.time())
    return q.datagrams_to_send(now=time.time())[0][0]


def datagram_case(rng, live_cid):
    kind = rng.randrange(8)
    if kind == 0:
        return bytes(rng.randrange(256) for _ in range(rng.choice([1, 5, 20, 100, 1199, 1200, 1500])))
    if kind == 1:
        return mutate(rng, client_initial(rng))
    if kind == 2:
        # A token of its own: a Retry's (kind 0), NEW_TOKEN's (1), another's.
        tok = bytes([rng.choice([0, 1, 2, 0xFF])]) + bytes(rng.randrange(256) for _ in range(rng.choice([0, 10, 38, 60, 80, 300])))
        return client_initial(rng, tok)
    if kind == 3:
        # The header's fields, one by one: version, ID lengths, token length.
        d = bytearray(client_initial(rng))
        at = rng.choice([1, 5, 6, 6 + 1 + d[5], 7 + d[5] + d[6 + d[5]] if 6 + d[5] < len(d) else 5])
        if at < len(d):
            d[at] = rng.choice([0, 1, 20, 21, 0x40, 0x7F, 0xFF])
        return bytes(d)
    if kind == 4:
        # Long headers of the other types: 0-RTT, Handshake, Retry.
        t = rng.choice([1, 2, 3])
        body = bytes(rng.randrange(256) for _ in range(rng.choice([10, 100, 1200])))
        cid = live_cid if live_cid and rng.random() < 0.5 else bytes(8)
        return bytes([0xC0 | (t << 4) | rng.randrange(4)]) + b"\x00\x00\x00\x01" + bytes([len(cid)]) + cid + b"\x08" + bytes(8) + varint(len(body)) + body
    if kind in (5, 6) and live_cid:
        # Short headers to the live connection: garbage it must drop.
        body = bytes(rng.randrange(256) for _ in range(rng.choice([1, 20, 21, 40, 200, 1300])))
        return bytes([0x40 | rng.randrange(64)]) + live_cid + body
    return bytes([0x40 | rng.randrange(64)]) + bytes(rng.randrange(256) for _ in range(rng.choice([8, 30, 1200])))


# ------------------------------------------------------------------ health


class H3Client(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.http = H3Connection(self._quic)
        self.waiters = {}
        self.got = {}

    def quic_event_received(self, ev):
        for e in self.http.handle_event(ev):
            if isinstance(e, (HeadersReceived, DataReceived)):
                r = self.got.setdefault(e.stream_id, {"status": "", "body": b""})
                if isinstance(e, HeadersReceived):
                    r["status"] = dict(e.headers).get(b":status", b"").decode()
                else:
                    r["body"] += e.data
                if e.stream_ended and e.stream_id in self.waiters:
                    self.waiters.pop(e.stream_id).set_result(self.got.pop(e.stream_id))

    async def get(self, path):
        sid = self._quic.get_next_available_stream_id()
        self.http.send_headers(sid, [(b":method", b"GET"), (b":scheme", b"https"), (b":authority", b"localhost"), (b":path", path)], end_stream=True)
        w = asyncio.get_running_loop().create_future()
        self.waiters[sid] = w
        self.transmit()
        return await asyncio.wait_for(w, 5)


async def answered(c):
    try:
        r = await c.get(b"/hello")
        return r["status"] == "200" and r["body"] == b"hello over http/3\n"
    except Exception:
        return False


async def fresh_answer(port):
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    config.verify_mode = ssl.CERT_NONE
    try:
        async with connect("127.0.0.1", port, configuration=config, create_protocol=H3Client) as c:
            return await answered(c)
    except Exception:
        return False


async def run(args):
    rng = random.Random(args.seed)
    config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN, idle_timeout=600)
    config.verify_mode = ssl.CERT_NONE
    counts = {}
    sent = {"datagrams": 0, "connections": 0}
    udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    lane = "h3" + (" with Retry" if args.retry else "")
    start = time.time()
    async with connect("127.0.0.1", args.port, configuration=config, create_protocol=H3Client) as live:
        if not await answered(live) or not await fresh_answer(args.port):
            print(f"FAIL {lane}: the server doesn't answer before the first case")
            return 1
        live_cid = live._quic._peer_cid.cid
        for i in range(args.cases):
            if rng.random() < 0.5:
                udp.sendto(datagram_case(rng, live_cid), ("127.0.0.1", args.port))
                sent["datagrams"] += 1
            else:
                await stream_case(args.port, rng, counts)
                sent["connections"] += 1
            if i % 25 == 24 or i == args.cases - 1:
                await asyncio.sleep(0.01)
                if not await fresh_answer(args.port):
                    print(f"FAIL {lane}: no answer on a new connection after case {i} (seed {args.seed})")
                    return 1
                if not await answered(live):
                    print(f"FAIL {lane}: the connection kept open stopped answering after case {i} (seed {args.seed})")
                    return 1
    print(f"ok   {lane}: {args.cases} cases ({sent['datagrams']} datagrams, {sent['connections']} connections), seed {args.seed}, {time.time() - start:.0f} s")
    if args.stats:
        print("     answers: " + ", ".join(f"{k} {v}" for k, v in sorted(counts.items(), key=lambda kv: -kv[1])[:20]))
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--cases", type=int, default=2000)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--retry", action="store_true", help="the server validates addresses with Retry")
    ap.add_argument("--stats", action="store_true")
    args = ap.parse_args()
    sys.exit(asyncio.run(run(args)))


if __name__ == "__main__":
    main()
