"""Measure split writes on the Arena plaintext listener with Nagle enabled.

Run in the server's network namespace. Allow the server to accept before the
first write and to read its prefix before the second. A client holding the
tail until an ACK arrives shows up as tens of milliseconds on loopback.
"""

import argparse
import socket
import statistics
import time

GET = b"GET /baseline11?a=1&b=2 HTTP/1.1\r\nHost: localhost\r\n\r\n"
POST = b"POST /baseline11?a=1&b=2 HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\n12"
UPGRADE = (
    b"GET /ws HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n"
    b"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
)
FRAME = bytes.fromhex("81 81 01 02 03 04 40")  # masked text A


def check(reader, request):
    if request == FRAME:
        assert reader.read(3) == b"\x81\x01A"
        return
    status = reader.readline().split()[1]
    headers = {}
    while (line := reader.readline()) != b"\r\n":
        name, value = line.split(b":", 1)
        headers[name.lower()] = value.strip()
    if request == UPGRADE:
        assert status == b"101"
        assert headers[b"sec-websocket-accept"] == b"s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
    else:
        assert status == b"200"
        assert reader.read(int(headers[b"content-length"])) == (b"15" if request == POST else b"3")


def trial(port, first, request, split):
    with socket.create_connection(("127.0.0.1", port), timeout=2) as sock, sock.makefile("rb") as reader:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 0)
        time.sleep(0.003)
        if first:
            sock.sendall(first)
            check(reader, first)
        sock.sendall(request[:split])
        time.sleep(0.001)
        start = time.perf_counter()
        sock.sendall(request[split:])
        check(reader, request)
        return 1000 * (time.perf_counter() - start)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=8080)
    parser.add_argument("--runs", type=int, default=10)
    args = parser.parse_args()
    for label, first, request, offset in [
        ("GET header", None, GET, 16),
        ("POST body", None, POST, -2),
        ("upgrade", None, UPGRADE, 40),
        ("keep-alive", GET, GET, 19),
        ("frame header", UPGRADE, FRAME, 1),
        ("frame mask", UPGRADE, FRAME, 4),
    ]:
        times = [trial(args.port, first, request, offset) for _ in range(args.runs)]
        print(f"{label:<14} median {statistics.median(times):7.3f} ms   max {max(times):7.3f} ms")


if __name__ == "__main__":
    main()
