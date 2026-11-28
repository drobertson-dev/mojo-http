"""permessage-deflate (RFC 7692) against an independent client: the
`websockets` library's, which is zlib underneath. Run against
tests/ws/ws_server.mojo started with --deflate; not part of the project's
dependencies, so install it somewhere of its own:

    python3 -m venv build/venv && build/venv/bin/pip install websockets
    build/venv/bin/python tests/ws/ws_interop.py PORT

For each of the client's settings (its defaults; no context takeover
either way; each window size it can ask for), the library must accept the
server's answer (it fails the handshake on one it doesn't agree to), and
messages of every kind come back intact through its decoder: text and
binary, empty to 60 KiB, compressible and not, whole and fragmented, many
in a row (the client's window carried between them).
"""

import os
import random
import sys
import time

from websockets.extensions.permessage_deflate import ClientPerMessageDeflateFactory, PerMessageDeflate
from websockets.sync.client import connect


def messages(seed):
    rnd = random.Random(seed)
    words = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho".split()

    def text(n):
        return " ".join(rnd.choice(words) for _ in range(n // 6 + 1))[:n]

    out = ["", "a", "hello", text(100), text(5000), text(60000), "€ héllo wörld ✓ " * 300]
    out += [b"", os.urandom(10), os.urandom(3000), bytes(range(256)) * 200, b"\x00" * 60000]
    out += [text(rnd.randint(0, 3000)) for _ in range(200)]
    return out


SETTINGS = [
    ("defaults", dict(compress_settings={"memLevel": 5})),
    ("no context takeover either way", dict(server_no_context_takeover=True, client_no_context_takeover=True)),
    ("client_no_context_takeover", dict(client_no_context_takeover=True)),
    ("client_max_window_bits not offered", dict(client_max_window_bits=None)),
] + [
    ("server_max_window_bits=%d" % b, dict(server_max_window_bits=b, client_max_window_bits=b if b > 8 else 9))
    for b in range(8, 16)
]


def run(port, name, kw):
    factory = ClientPerMessageDeflateFactory(**kw)
    with connect("ws://127.0.0.1:%d/echo" % port, compression=None, extensions=[factory], max_size=None) as ws:
        ext = ws.protocol.extensions
        assert len(ext) == 1 and isinstance(ext[0], PerMessageDeflate), ext
        # The server codes each message on its own, and says so.
        assert ext[0].remote_no_context_takeover, ext[0]
        if "server_max_window_bits" in kw:
            assert ext[0].remote_max_window_bits == kw["server_max_window_bits"], ext[0]
        sent = 0
        for m in messages(len(name)):
            ws.send(m)
            got = ws.recv()
            assert got == m, (name, len(m), type(m))
            sent += len(m)
        # Fragmented: the library sets RSV1 on the first frame only.
        for parts in (["frag", "men", "ted"], [b"x" * 3000, b"y" * 3000, b"", b"z"]):
            ws.send(parts)
            joined = "".join(parts) if isinstance(parts[0], str) else b"".join(parts)
            assert ws.recv() == joined, name
        ws.ping(b"heartbeat").wait(5)
        return sent


def main():
    port = int(sys.argv[1])
    failed = 0
    for name, kw in SETTINGS:
        t = time.time()
        try:
            n = run(port, name, kw)
            print("ok   %-40s %7d bytes %.2fs" % (name, n, time.time() - t), flush=True)
        except Exception as e:  # noqa: BLE001
            failed += 1
            print("FAIL %-40s %r" % (name, e), flush=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
