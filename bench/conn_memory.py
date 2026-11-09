#!/usr/bin/env python3
"""Memory per held connection, by protocol, on a running server (Linux).

    sudo python3 bench/conn_memory.py --pid PID --port 8080 h1 h2c ws
    sudo python3 bench/conn_memory.py --pid PID --port 8443 --conns 2000 h2-tls

Opens CONNS connections, one at a time, sends one request on each, reads the
answer, and holds them all open. It reads the server's anonymous memory before
and after, closes them, and reads it again. Anonymous memory is the process's
own: libraries are excluded, and so is what the kernel keeps for its sockets.

The first read comes after WARMUP connections have come and gone, so pools and
the allocator's caches that fill once aren't charged to the connections. What's
left after closing shows what the server keeps for the next ones.

Workloads, all against HttpArena's routes (`GET /baseline2?a=1&b=1`, `/ws`):

    h1       HTTP/1.1
    tls      HTTP/1.1 over TLS (ALPN http/1.1)
    h2c      HTTP/2 by prior knowledge
    h2-tls   HTTP/2 over TLS (ALPN h2)
    ws       a WebSocket, one message echoed
    wait     HTTP/1.1, a request held in its handler: `GET /delay/30000`, an async
             handler sleeping (the async profile's shape; warmed up with h1)

Reading another process's memory takes root when it runs in a container.
"""
import argparse
import resource
import socket
import ssl
import struct
import sys
import time

WARMUP = 256
PATH = b"/baseline2?a=1&b=1"
PREFACE = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
FRAME_DATA = 0
FRAME_HEADERS = 1
FRAME_SETTINGS = 4
FLAG_ACK = 1
FLAG_END_STREAM = 1
FLAG_END_HEADERS = 4


def anon_kib(pid):
    with open(f"/proc/{pid}/smaps_rollup") as f:
        for line in f:
            if line.startswith("Anonymous:"):
                return int(line.split()[1])
    raise RuntimeError("no Anonymous line in smaps_rollup")


def frame(kind, flags, stream, payload=b""):
    head = struct.pack(">I", len(payload))[1:]
    return head + bytes([kind, flags]) + struct.pack(">I", stream) + payload


def literal(name, value):
    """An HPACK literal header field without indexing, new name, no Huffman."""
    return b"\x00" + bytes([len(name)]) + name + bytes([len(value)]) + value


def recv_exact(s, n):
    data = b""
    while len(data) < n:
        got = s.recv(n - len(data))
        if not got:
            raise ConnectionError("closed mid-frame")
        data += got
    return data


def h2_exchange(s):
    """Preface, SETTINGS, one GET; reads up to the response's END_STREAM."""
    block = (
        literal(b":method", b"GET")
        + literal(b":scheme", b"http")
        + literal(b":path", PATH)
        + literal(b":authority", b"localhost")
    )
    s.sendall(
        PREFACE
        + frame(FRAME_SETTINGS, 0, 0)
        + frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 1, block)
    )
    while True:
        head = recv_exact(s, 9)
        length = int.from_bytes(head[:3], "big")
        kind, flags = head[3], head[4]
        if length:
            recv_exact(s, length)
        if kind == FRAME_SETTINGS and not flags & FLAG_ACK:
            s.sendall(frame(FRAME_SETTINGS, FLAG_ACK, 0))
        if kind in (FRAME_HEADERS, FRAME_DATA) and flags & FLAG_END_STREAM:
            return


def read_head(s):
    data = b""
    while b"\r\n\r\n" not in data:
        got = s.recv(4096)
        if not got:
            raise ConnectionError("closed before the head")
        data += got
    return data


def h1_exchange(s):
    s.sendall(b"GET " + PATH + b" HTTP/1.1\r\nHost: localhost\r\n\r\n")
    if not read_head(s).startswith(b"HTTP/1.1 200"):
        raise RuntimeError("not a 200")


def ws_exchange(s):
    s.sendall(
        b"GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
        b"Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
        b"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
    )
    if not read_head(s).startswith(b"HTTP/1.1 101"):
        raise RuntimeError("not a 101")
    # One masked text frame, "hi", with a zero mask.
    s.sendall(b"\x81\x82\x00\x00\x00\x00hi")
    recv_exact(s, 4)


def wait_exchange(s):
    """A whole request first (so what the connection keeps between requests shows),
    then one whose answer is 30 s away: the connection is held mid-request."""
    h1_exchange(s)
    s.sendall(b"GET /delay/30000 HTTP/1.1\r\nHost: localhost\r\n\r\n")


WORKLOADS = {
    "h1": (h1_exchange, None),
    "tls": (h1_exchange, "http/1.1"),
    "h2c": (h2_exchange, None),
    "h2-tls": (h2_exchange, "h2"),
    "ws": (ws_exchange, None),
    "wait": (wait_exchange, None),
}


def tls_context(alpn):
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    ctx.set_alpn_protocols([alpn])
    return ctx


def open_conns(port, exchange, ctx, count):
    held = []
    for _ in range(count):
        s = socket.create_connection(("127.0.0.1", port), timeout=30)
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        if ctx is not None:
            s = ctx.wrap_socket(s, server_hostname="localhost")
        exchange(s)
        held.append(s)
    return held


def close_all(held):
    for s in held:
        s.close()
    time.sleep(1.0)  # the server notices and frees


def measure(pid, port, name, conns):
    exchange, alpn = WORKLOADS[name]
    ctx = tls_context(alpn) if alpn else None
    # A held request's warm-up would hold on in the server: warm up with whole ones.
    close_all(open_conns(port, h1_exchange if name == "wait" else exchange, ctx, WARMUP))
    before = anon_kib(pid)
    held = open_conns(port, exchange, ctx, conns)
    time.sleep(1.0)  # let any pending work on the server finish
    during = anon_kib(pid)
    close_all(held)
    after = anon_kib(pid)
    per = (during - before) / conns
    kept = (after - before) / conns
    print(
        f"{name:7s} {conns:6d} conns  {before / 1024:7.1f} -> {during / 1024:7.1f} MiB"
        f"  {per:6.1f} KiB/conn  (after close {after / 1024:7.1f} MiB,"
        f" {kept:5.1f} KiB/conn kept)",
        flush=True,
    )


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--pid", type=int, required=True)
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--conns", type=int, default=4000)
    ap.add_argument("workloads", nargs="+", choices=sorted(WORKLOADS))
    args = ap.parse_args()
    want = args.conns + WARMUP + 64
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    if soft < want:
        resource.setrlimit(resource.RLIMIT_NOFILE, (max(want, soft), max(want, hard)))
    for name in args.workloads:
        measure(args.pid, args.port, name, args.conns)


if __name__ == "__main__":
    sys.exit(main())
