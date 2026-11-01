#!/usr/bin/env python3
"""An HTTP/2 stream reset reaches the ASGI application as http.disconnect,
for that request only (tests/asgi/asgi_app.py's /hold and /seen).

    python3 tests/asgi/reset_check.py http://127.0.0.1:8000

Needs the hyperframe and hpack packages (scripts/h2-check.sh's venv).
"""

import json
import socket
import sys
import time
import urllib.parse
import urllib.request

from hpack import Encoder
from hyperframe.frame import HeadersFrame, RstStreamFrame, SettingsFrame


def main():
    base = sys.argv[1]
    u = urllib.parse.urlsplit(base)
    s = socket.create_connection((u.hostname, u.port), timeout=10)
    s.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + SettingsFrame(0).serialize())
    encoder = Encoder()
    for stream, name in ((1, "reset"), (3, "kept")):
        h = HeadersFrame(stream, encoder.encode([(":method", "GET"), (":scheme", "http"), (":path", "/hold/" + name), (":authority", "x")]))
        h.flags.add("END_HEADERS")
        h.flags.add("END_STREAM")
        s.sendall(h.serialize())
    time.sleep(0.3)
    s.sendall(RstStreamFrame(1, error_code=8).serialize())  # CANCEL, stream 1 only
    seen = {}
    for _ in range(100):
        for name in ("reset", "kept"):
            seen[name] = json.loads(urllib.request.urlopen(f"{base}/seen/{name}", timeout=10).read())["seen"]
        if seen["reset"]:
            break
        time.sleep(0.02)
    s.close()
    ok = seen["reset"] == "http.disconnect" and seen["kept"] is None
    print(("ok   " if ok else "FAIL ") + "HTTP/2 reset: http.disconnect for that stream only  " + str(seen))
    print("== all passed" if ok else "== 1 failed")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
