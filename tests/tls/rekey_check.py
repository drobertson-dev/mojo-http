"""Server-side automatic KeyUpdate, checked with tlslite-ng as the client.

The BoGo shim (tests/tls/bogo/shim.mojo) serves one connection with
-rekey-after 3, so its sending key must change every three records; the
client counts the KeyUpdates and checks every echoed reply. Run by
scripts/tlsfuzzer.sh, which provides tlslite-ng:

    python3 tests/tls/rekey_check.py SHIM CERT KEY
"""
import socket
import subprocess
import sys

from tlslite import HandshakeSettings, TLSConnection
from tlslite.tlsrecordlayer import TLSRecordLayer

seen = []
original = TLSRecordLayer._handle_keyupdate_request


def counting(self, request):
    seen.append(request)
    return original(self, request)


TLSRecordLayer._handle_keyupdate_request = counting

shim, cert, key = sys.argv[1:4]
listener = socket.socket()
listener.bind(("127.0.0.1", 0))
listener.listen(1)
port = listener.getsockname()[1]
proc = subprocess.Popen(
    [shim, "-port", str(port), "-shim-id", "1", "-server", "-cert-file", cert, "-key-file", key, "-rekey-after", "3"]
)
sock, _ = listener.accept()
assert sock.recv(8) == (1).to_bytes(8, "little")
conn = TLSConnection(sock)
settings = HandshakeSettings()
settings.minVersion = (3, 4)
settings.maxVersion = (3, 4)
conn.handshakeClientCert(settings=settings)
ok = True
for i in range(12):
    msg = bytes([0x30 + i]) * 100
    conn.write(msg)
    got = b""
    while len(got) < len(msg):
        got += conn.read(max=len(msg) - len(got))
    ok = ok and got == bytes(b ^ 0xFF for b in msg)
conn.close()
code = proc.wait(timeout=10)
# 1 ticket + 12 replies = 13 records after the handshake: rekeyed after the
# 3rd, 6th, 9th and 12th.
print(f"replies {'ok' if ok else 'BAD'}, {len(seen)} KeyUpdates, shim exit {code}")
sys.exit(0 if ok and len(seen) >= 3 and code == 0 else 1)
