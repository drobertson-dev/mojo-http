#!/usr/bin/env python3
"""Requests on keep-alive connections, each answer read whole by its Content-Length: for
counting, not timing.  cg_load.py PORT TOTAL CONNS [RAW_FILE ...]  (default: baseline's pair)"""
import socket, sys
port, total, conns = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
reqs = [open(f, "rb").read() for f in sys.argv[4:]] or [
    b"GET /baseline11?a=13&b=42 HTTP/1.1\r\nHost: localhost\r\n\r\n",
    b"POST /baseline11?a=13&b=42 HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\n20"]
socks = [socket.create_connection(("127.0.0.1", port)) for _ in range(conns)]
def read_response(s):
    data = b""
    while b"\r\n\r\n" not in data:
        got = s.recv(65536)
        if not got: raise SystemExit("closed")
        data += got
    head, _, body = data.partition(b"\r\n\r\n")
    if not head.startswith(b"HTTP/1.1 200"): raise SystemExit(head[:80])
    n = 0
    for line in head.split(b"\r\n")[1:]:
        k, _, v = line.partition(b":")
        if k.lower() == b"content-length": n = int(v)
    while len(body) < n:
        got = s.recv(65536)
        if not got: raise SystemExit("closed")
        body += got
    return len(body)
done = 0; size = 0
while done < total:
    for i, s in enumerate(socks):
        s.sendall(reqs[(done + i) % len(reqs)])
    for s in socks:
        size += read_response(s)
    done += len(socks)
print("requests", done, "body bytes each", size // done)
