#!/usr/bin/env python3
"""Bounded interoperability smoke: native server, native clients, slow reader.

Arguments are compiled binary paths; this script never substitutes a Python
server or scheduler for the Mojo runtime. Python drives one independent peer.
"""
import argparse
import asyncio
import json
from pathlib import Path
import re
import socket

p = argparse.ArgumentParser()
p.add_argument('server', type=Path)
p.add_argument('client', type=Path)
p.add_argument('--clients', type=int, default=8)
a = p.parse_args()
if not 1 <= a.clients <= 64:
    p.error('clients must be 1..64')

async def main():
    server = await asyncio.create_subprocess_exec(str(a.server.resolve()), '0', str(a.clients + 1),
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
    children = []
    peer = None
    try:
        line = await asyncio.wait_for(server.stdout.readline(), 10)
        match = re.fullmatch(rb'Echo listening on 127\.0\.0\.1:(\d+)\n', line)
        if not match:
            raise RuntimeError(f'Unexpected server startup: {line!r}')
        port = int(match[1])
        peer = socket.socket()
        peer.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        peer.setblocking(False)
        loop = asyncio.get_running_loop()
        await asyncio.wait_for(loop.sock_connect(peer, ('127.0.0.1', port)), 5)
        payload = bytes(i % 251 for i in range(32768))
        await asyncio.wait_for(loop.sock_sendall(peer, payload), 5)
        # Keep this connection open without reading while the native clients
        # complete. Forced kernel write saturation is covered by Mojo tests.
        for _ in range(a.clients):
            children.append(await asyncio.create_subprocess_exec(str(a.client.resolve()), str(port),
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE))
        results = await asyncio.wait_for(asyncio.gather(*(child.communicate() for child in children)), 10)
        for child, (out, err) in zip(children, results):
            if child.returncode != 0 or b'PASS 4,112 exact bytes' not in out:
                raise RuntimeError(f'Native client failed {child.returncode}: {out!r} {err!r}')
        peer.shutdown(socket.SHUT_WR)
        received = bytearray()
        while len(received) < len(payload):
            chunk = await asyncio.wait_for(loop.sock_recv(peer, 113), 5)
            if not chunk:
                break
            received.extend(chunk)
        assert bytes(received) == payload, 'slow-reader byte mismatch'
        assert await asyncio.wait_for(loop.sock_recv(peer, 1), 5) == b'', 'expected EOF after exact echo'
        rest, err = await asyncio.wait_for(server.communicate(), 10)
        expected = f'Echoed {a.clients * 4112 + len(payload)} bytes across {a.clients + 1} connections'
        if server.returncode != 0 or expected.encode() not in rest:
            raise RuntimeError(f'Native server failed {server.returncode}: {rest!r} {err!r}')
        print(json.dumps({'native_clients':a.clients, 'native_bytes_per_client':4112,
              'slow_peer_bytes':len(payload), 'fast_clients_finished_before_slow_peer_read':True,
              'server_exit':server.returncode, 'verified_total_bytes':a.clients * 4112 + len(payload),
              'server_output':(line+rest).decode()}, indent=2))
    finally:
        if peer is not None:
            peer.close()
        for child in [*children, server]:
            if child.returncode is None:
                child.terminate()
                try:
                    await asyncio.wait_for(child.wait(), 3)
                except asyncio.TimeoutError:
                    child.kill()
                    await child.wait()

asyncio.run(main())
