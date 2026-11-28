"""The server's records that make no progress, checked from the wire.

Dummy ChangeCipherSpecs are dropped, however many, from the first
ClientHello to the client's Finished (RFC 8446 5); together with empty
application data records and KeyUpdates, 32 in a row are taken and the 33rd
is refused with unexpected_message (mojo_http/tls/session.mojo,
`_MAX_IDLE_RECORDS`). A record carrying data, or a handshake step, starts
the count again.

The CCS records go on the wire around the flights of Python's ssl
(OpenSSL) client, which runs over memory BIOs; KeyUpdates and empty records
come from tlslite-ng (from the same fetch as tlsfuzzer). Run by
scripts/tlsfuzzer.sh against its hello server:

    python3 tests/tls/progress_check.py PORT CERT
"""
import socket
import ssl
import sys

from tlslite import HandshakeSettings, TLSConnection
from tlslite.constants import KeyUpdateMessageType
from tlslite.errors import TLSRemoteAlert
from tlslite.messages import ApplicationData

port, cert = int(sys.argv[1]), sys.argv[2]
CCS = b"\x14\x03\x03\x00\x01\x01"
REQUEST = b"GET / HTTP/1.1\r\nHost: example.test\r\n\r\n"
failures = []


def check(name, ok, detail=""):
    print(("ok   " if ok else "FAIL ") + name + ("" if ok else ": " + detail), flush=True)
    if not ok:
        failures.append(name)


def openssl_client(after_hello, before_finished):
    """A handshake and one request with `after_hello` dummy CCS records
    sent after the ClientHello and `before_finished` before the client's
    second flight: the response's status line, or the error."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.load_verify_locations(cert)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.set_alpn_protocols(["http/1.1"])
    incoming, outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
    tls = ctx.wrap_bio(incoming, outgoing, server_hostname="example.test")
    with socket.create_connection(("127.0.0.1", port), timeout=5) as sock:
        flights = 0
        try:
            while True:
                try:
                    tls.do_handshake()
                    done = True
                except ssl.SSLWantReadError:
                    done = False
                data = outgoing.read()
                if data:
                    flights += 1
                    if flights == 1:
                        data += CCS * after_hello
                    elif flights == 2:
                        data = CCS * before_finished + data
                    sock.sendall(data)
                if done:
                    break
                chunk = sock.recv(65536)
                if not chunk:
                    return "closed during the handshake"
                incoming.write(chunk)
            tls.write(REQUEST)
            sock.sendall(outgoing.read())
            got = b""
            while b"\r\n" not in got:
                try:
                    got += tls.read(65536)
                except ssl.SSLWantReadError:
                    chunk = sock.recv(65536)
                    if not chunk:
                        return "closed before a response"
                    incoming.write(chunk)
            return got.split(b"\r\n", 1)[0].decode()
        except ssl.SSLError as e:
            return "error: " + (e.reason or str(e))


def tlslite_client(steps):
    """A tlslite-ng connection doing `steps` after its handshake: "ku" (a
    KeyUpdate), "empty" (an empty application data record) or "get" (a
    request, its response read). The status lines, then "alert N" if
    the server refused something."""
    sock = socket.create_connection(("127.0.0.1", port), timeout=5)
    conn = TLSConnection(sock)
    settings = HandshakeSettings()
    settings.minVersion = (3, 4)
    settings.maxVersion = (3, 4)
    conn.handshakeClientCert(settings=settings, serverName="example.test", alpn=[bytearray(b"http/1.1")])
    seen = []
    try:
        for step in steps:
            if step == "ku":
                for _ in conn.send_keyupdate_request(KeyUpdateMessageType.update_not_requested):
                    pass
            elif step == "empty":
                for _ in conn._sendMsg(ApplicationData().create(bytearray())):
                    pass
            else:
                conn.write(REQUEST)
                got = b""
                while b"\r\n\r\n" not in got or not got.endswith(b"Hello, World!"):
                    piece = conn.read()
                    if not piece:
                        break
                    got += bytes(piece)
                seen.append(got.split(b"\r\n", 1)[0].decode())
        conn.write(b"")  # flush; then see whether the server objected
        sock.settimeout(1)
        try:
            conn.read(max=1)
        except socket.timeout:
            pass
    except TLSRemoteAlert as e:
        seen.append(f"alert {e.description}")
    except (OSError, ConnectionError) as e:
        seen.append(f"closed ({type(e).__name__})")
    sock.close()
    return seen


OK = "HTTP/1.1 200 OK"
# OpenSSL sends a dummy CCS of its own before its Finished: one more.
check("31 CCS after the ClientHello, and OpenSSL's", openssl_client(31, 0) == OK, openssl_client(31, 0))
r = openssl_client(32, 0)
check("32 CCS after the ClientHello, and OpenSSL's: refused", "UNEXPECTED_MESSAGE" in r.upper() or r.startswith("closed"), r)
check("3 CCS in each flight", openssl_client(3, 3) == OK, openssl_client(3, 3))
check("32 KeyUpdates, then a request", tlslite_client(["ku"] * 32 + ["get"]) == [OK])
check("33 KeyUpdates: refused", tlslite_client(["ku"] * 33)[-1:] == ["alert 10"], str(tlslite_client(["ku"] * 33)))
check("32 empty records, then a request", tlslite_client(["empty"] * 32 + ["get"]) == [OK])
check("16 KeyUpdates and 17 empty records: refused", tlslite_client(["ku"] * 16 + ["empty"] * 17)[-1:] == ["alert 10"])
steps = ["get"] + ["ku"] * 32 + ["get"] + ["empty"] * 32 + ["get"]
check("data starts the count again", tlslite_client(steps) == [OK] * 3, str(tlslite_client(steps)))
print(f"{8 - len(failures)} of 8 passed")
sys.exit(1 if failures else 0)
