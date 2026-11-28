#!/usr/bin/env python3
"""WebSocket echo on CONNS connections, one small masked text frame at a time, each echo read
before the next is sent: for counting, not timing.  cg_ws.py PORT TOTAL CONNS"""
import socket, sys, os, struct
port, total, conns = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
def connect():
    s = socket.create_connection(("127.0.0.1", port))
    s.sendall(b"GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
              b"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
    d = b""
    while b"\r\n\r\n" not in d:
        got = s.recv(4096)
        if not got: raise SystemExit("closed in handshake")
        d += got
    if not d.startswith(b"HTTP/1.1 101"): raise SystemExit(d[:80])
    return s
socks = [connect() for _ in range(conns)]
payload = b"hello"
mask = b"\x11\x22\x33\x44"
frame = bytes([0x81, 0x80 | len(payload)]) + mask + bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
want = bytes([0x81, len(payload)]) + payload
done = 0
while done < total:
    for s in socks: s.sendall(frame)
    for s in socks:
        d = b""
        while len(d) < len(want):
            got = s.recv(4096)
            if not got: raise SystemExit("closed")
            d += got
        if d != want: raise SystemExit(repr(d))
    done += len(socks)
print("echoes", done)
