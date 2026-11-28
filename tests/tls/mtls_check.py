"""Client certificates (mutual TLS) and certificate reload against
independent implementations, driven by scripts/mtls-check.sh:

- the server (tests/tls/mtls_server.mojo) asking for none, optionally and
  always, over HTTP/1.1 (OpenSSL's s_client, Python's ssl, curl), HTTP/2
  (curl) and HTTP/3 (aioquic): good certificates of each key kind, none,
  another CA's, an expired one and one for servers only, each refusal's
  alert; what the handler sees of the certificate (checked against
  OpenSSL's printing and hashlib); resumption carrying it;
- a reload while connections are open: new handshakes see the new
  certificate, open connections keep theirs, a mismatched pair is refused,
  and handshakes racing many reloads all succeed;
- the outbound client (tests/client/client_driver.mojo) presenting a
  certificate to OpenSSL's s_server and to Python's ssl server.

    python mtls_check.py SERVER DRIVER OUT

Needs aioquic. Exits non-zero on a failure.
"""

import asyncio
import hashlib
import os
import socket
import ssl
import subprocess
import sys
import threading
import time

from aioquic.asyncio import connect
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.h3.connection import H3_ALPN, H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import ConnectionTerminated

SERVER, DRIVER, OUT = sys.argv[1:4]
D = "tests/tls/data/"
OPENSSL = os.path.join(os.environ["CONDA_PREFIX"], "bin", "openssl")
SERVER_CA = D + "test_ecdsa_cert.pem"
BOTH_CA = os.path.join(OUT, "both_server_certs.pem")
CRYPTO_ERROR = 0x100
MOJO_ENV = dict(os.environ)
"""The Mojo programs' environment: MTLS_RUN_ENV's VAR=value pairs added
(the ASAN runtime's, for an ASAN build)."""
for pair in os.environ.get("MTLS_RUN_ENV", "").split():
    k, _, v = pair.partition("=")
    MOJO_ENV[k] = v

passed = 0
failed = 0


def check(name, ok, detail=""):
    global passed, failed
    if ok:
        passed += 1
        print("ok  ", name, flush=True)
    else:
        failed += 1
        print("FAIL", name, flush=True)
        for line in str(detail).splitlines()[-12:]:
            print("       " + line, flush=True)


def cert_file(name):
    return D + name + "_cert.pem"


def key_file(name):
    return D + name + "_key.pem"


def fingerprint(path):
    with open(path) as f:
        return hashlib.sha256(ssl.PEM_cert_to_DER_cert(f.read())).hexdigest()


def openssl_name(path, which):
    """The subject or issuer as OpenSSL prints it (RFC 2253)."""
    out = subprocess.run(
        [OPENSSL, "x509", "-in", path, "-noout", "-" + which, "-nameopt", "RFC2253"], capture_output=True, text=True
    ).stdout.strip()
    return out.split("=", 1)[1]


def whoami(text):
    """The /whoami lines in a response, as a dict."""
    seen = {}
    for line in text.splitlines():
        if "=" in line and line.split("=", 1)[0] in ("present", "proto", "subject", "issuer", "dns", "email", "uri", "sha256"):
            k, v = line.split("=", 1)
            seen[k] = v
    return seen


def alice_ok(w, proto):
    """`w` is what the handler sees of alice's certificate, over `proto`."""
    return (
        w.get("present") == "1"
        and w.get("proto") == proto
        and w.get("subject") == openssl_name(cert_file("client"), "subject")
        and w.get("issuer") == openssl_name(cert_file("client"), "issuer")
        and w.get("dns") == "alice.example.test"
        and w.get("email") == "alice@example.test"
        and w.get("uri") == "spiffe://example.test/alice"
        and w.get("sha256") == fingerprint(cert_file("client"))
    )


class Server:
    """tests/tls/mtls_server.mojo, in a mode."""

    def __init__(self, mode, name="test_ecdsa"):
        self.log = open(os.path.join(OUT, "server-%s.log" % mode), "w")
        self.p = subprocess.Popen(
            [SERVER, mode, cert_file(name), key_file(name), cert_file("client_ca")],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.log,
            text=True,
            env=MOJO_ENV,
        )
        line = self.p.stdout.readline()
        if not line.startswith("ready"):
            raise SystemExit("the server didn't start: " + line)
        self.port = int(line.split()[1])

    def reload(self, name, key=None):
        self.p.stdin.write("reload %s %s\n" % (cert_file(name), key_file(key or name)))
        self.p.stdin.flush()
        return self.p.stdout.readline().strip()

    def stop(self):
        self.p.stdin.close()
        try:
            self.p.wait(10)
        except subprocess.TimeoutExpired:
            self.p.kill()
            self.p.wait()
        self.log.close()
        with open(self.log.name) as f:
            text = f.read()
        check("server (%s): no AddressSanitizer report" % os.path.basename(self.log.name), "AddressSanitizer" not in text, text)


# ------------------------------------------------------------- clients


def s_client(port, *args, request=True, ca=SERVER_CA):
    req = b"GET /whoami HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n" if request else b""
    r = subprocess.run(
        [OPENSSL, "s_client", "-connect", "127.0.0.1:%d" % port, "-servername", "example.test", "-CAfile", ca]
        + ["-verify_return_error", "-verify_hostname", "example.test", "-ign_eof", "-tls1_3"]
        + list(args),
        input=req,
        capture_output=True,
        timeout=20,
    )
    return (r.stdout + r.stderr).decode(errors="replace")


def with_cert(name):
    return ["-cert", cert_file(name), "-key", key_file(name)]


CONTEXTS = {}


def py_context(name=None, ca=SERVER_CA):
    """One context per certificate and roots (a session resumes only in
    the context it came from)."""
    if (name, ca) not in CONTEXTS:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_3
        ctx.load_verify_locations(ca)
        if name:
            ctx.load_cert_chain(cert_file(name), key_file(name))
        CONTEXTS[(name, ca)] = ctx
    return CONTEXTS[(name, ca)]


def py_connect(port, ctx, session=None):
    raw = socket.create_connection(("127.0.0.1", port), timeout=10)
    return ctx.wrap_socket(raw, server_hostname="example.test", session=session)


def py_get(s, close=True):
    """A request on the TLS socket `s`: the response's text."""
    conn = "close" if close else "keep-alive"
    s.sendall(b"GET /whoami HTTP/1.1\r\nHost: example.test\r\nConnection: " + conn.encode() + b"\r\n\r\n")
    data = b""
    while True:
        try:
            chunk = s.recv(65536)
        except ssl.SSLError as e:
            return data.decode(errors="replace") + "\nSSLError " + str(e)
        if not chunk:
            break
        data += chunk
        if not close and b"\r\n\r\n" in data:
            head, _, body = data.partition(b"\r\n\r\n")
            length = [int(h.split(b":")[1]) for h in head.split(b"\r\n") if h.lower().startswith(b"content-length")]
            if length and len(body) >= length[0]:
                break
    return data.decode(errors="replace")


def py_whoami(port, name=None, session=None, ca=SERVER_CA):
    """(the response's text or the error, the socket's session, whether it
    resumed, the server certificate's SHA-256)."""
    try:
        s = py_connect(port, py_context(name, ca), session)
    except (ssl.SSLError, OSError) as e:
        return ("error: %s" % e, None, False, "")
    text = py_get(s)
    try:
        server_cert = hashlib.sha256(s.getpeercert(binary_form=True)).hexdigest()
        out = (text, s.session, s.session_reused, server_cert)
    except ValueError:  # refused after the client's Finished
        out = (text, None, False, "")
    s.close()
    return out


def curl(port, *args):
    r = subprocess.run(
        ["curl", "-sS", "--cacert", SERVER_CA, "--resolve", "example.test:%d:127.0.0.1" % port]
        + list(args)
        + ["https://example.test:%d/whoami" % port],
        capture_output=True,
        timeout=20,
    )
    return r.returncode, (r.stdout + r.stderr).decode(errors="replace")


def curl_cert(name):
    return ["--cert", cert_file(name), "--key", key_file(name)]


class H3(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.http = H3Connection(self._quic)
        self.waiter = None
        self.body = bytearray()
        self.terminated = None

    def quic_event_received(self, event):
        if isinstance(event, ConnectionTerminated):
            self.terminated = event
            if self.waiter is not None and not self.waiter.done():
                self.waiter.set_result(None)
        for ev in self.http.handle_event(event):
            if isinstance(ev, DataReceived):
                self.body += ev.data
            if isinstance(ev, (HeadersReceived, DataReceived)) and ev.stream_ended and self.waiter is not None:
                if not self.waiter.done():
                    self.waiter.set_result(bytes(self.body))

    async def get(self, path):
        sid = self._quic.get_next_available_stream_id()
        self.http.send_headers(
            sid,
            [(b":method", b"GET"), (b":scheme", b"https"), (b":authority", b"example.test"), (b":path", path)],
            end_stream=True,
        )
        self.waiter = asyncio.get_running_loop().create_future()
        self.transmit()
        return await asyncio.wait_for(self.waiter, 10)


def h3_whoami(port, name=None, ca=SERVER_CA, ticket=None, tickets=None):
    """(the /whoami text, or None; the close's error code, or None; whether
    it resumed)."""

    async def run():
        config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN, server_name="example.test")
        config.load_verify_locations(ca)
        if name:
            config.load_cert_chain(cert_file(name), key_file(name))
        if ticket is not None:
            config.session_ticket = ticket
        handler = tickets.append if tickets is not None else None
        try:
            async with connect(
                "127.0.0.1", port, configuration=config, create_protocol=H3, session_ticket_handler=handler, wait_connected=True
            ) as c:
                body = await c.get(b"/whoami")
                await asyncio.sleep(0.2)  # the ticket follows the handshake
                code = c.terminated.error_code if c.terminated else None
                resumed = c._quic.tls.session_resumed
                return (body.decode() if body is not None else None, code, resumed)
        except ConnectionError as e:
            return (None, getattr(e, "error_code", -1), False)
        except asyncio.TimeoutError:
            return (None, -2, False)

    return asyncio.run(asyncio.wait_for(run(), 20))


# ------------------------------------------------------------- the server


def required():
    srv = Server("required")
    port = srv.port
    out = s_client(port, *with_cert("client"))
    check("required, openssl, alice (P-256): the handler sees her", alice_ok(whoami(out), "h1"), out)
    for name, cn in (("client_rsa", "CN=bob"), ("client_p384", "CN=carol")):
        out = s_client(port, *with_cert(name))
        w = whoami(out)
        check("required, openssl, %s" % name, w.get("present") == "1" and w.get("subject", "").startswith(cn), out)
    out = s_client(port)
    check("required, openssl, none: certificate_required", "alert certificate required" in out and "present=" not in out, out)
    for name, alert in (("other_client", "unknown ca"), ("client_expired", "certificate expired"), ("client_server_only", "unsupported certificate")):
        out = s_client(port, *with_cert(name))
        check("required, openssl, %s: %s" % (name, alert), ("alert " + alert) in out and "present=" not in out, out)
    # Resumption: the ticket carries alice's certificate.
    sess = os.path.join(OUT, "alice.session")
    s_client(port, *with_cert("client"), "-sess_out", sess)
    out = s_client(port, "-sess_in", sess)
    check("required, openssl, resumed without sending a certificate: still alice", "Reused, TLSv1.3" in out and alice_ok(whoami(out), "h1"), out)
    text, session, _, _ = py_whoami(port, "client")
    check("required, python ssl, alice", alice_ok(whoami(text), "h1"), text)
    text2, _, reused, _ = py_whoami(port, "client", session=session)
    check("required, python ssl, resumed: still alice", reused and alice_ok(whoami(text2), "h1"), text2)
    text, _, _, _ = py_whoami(port)
    check("required, python ssl, none: refused", "CERTIFICATE_REQUIRED" in text.upper() and "present=" not in text, text)
    text, _, _, _ = py_whoami(port, "client_chain")
    w = whoami(text)
    check(
        "required, python ssl, frank's chain through an intermediate",
        w.get("subject") == openssl_name(cert_file("client_chain"), "subject")
        and w.get("issuer") == openssl_name(cert_file("client_chain"), "issuer"),
        text,
    )
    out = s_client(port, "-cert", D + "client_chain_leaf_cert.pem", "-key", key_file("client_chain"))
    check("required, openssl, frank without the intermediate: unknown ca", "alert unknown ca" in out and "present=" not in out, out)
    code, out = curl(port, "--http1.1", *curl_cert("client"))
    check("required, curl HTTP/1.1, alice", code == 0 and alice_ok(whoami(out), "h1"), out)
    code, out = curl(port, "--http2", *curl_cert("client"))
    check("required, curl HTTP/2, alice", code == 0 and alice_ok(whoami(out), "h2"), out)
    code, out = curl(port, "--http2", *curl_cert("client_rsa"))
    check("required, curl HTTP/2, bob (RSA-PSS)", code == 0 and whoami(out).get("subject", "").startswith("CN=bob"), out)
    code, out = curl(port, "--http2")
    check("required, curl, none: refused", code != 0 and "present=" not in out, out)
    tickets = []
    body, code, _ = h3_whoami(port, "client", tickets=tickets)
    check("required, aioquic HTTP/3, alice", body is not None and alice_ok(whoami(body), "h3"), "%r %r" % (body, code))
    if tickets:
        body, code, resumed = h3_whoami(port, ticket=tickets[-1])
        check("required, aioquic HTTP/3, resumed without a certificate: still alice", resumed and body is not None and alice_ok(whoami(body), "h3"), "%r %r %r" % (body, code, resumed))
    else:
        check("required, aioquic HTTP/3: a ticket", False, "no ticket")
    body, code, _ = h3_whoami(port)
    check("required, aioquic HTTP/3, none: CRYPTO_ERROR certificate_required", body is None and code == CRYPTO_ERROR + 116, "%r %r" % (body, code))
    body, code, _ = h3_whoami(port, "other_client")
    check("required, aioquic HTTP/3, another CA's: CRYPTO_ERROR unknown_ca", body is None and code == CRYPTO_ERROR + 48, "%r %r" % (body, code))
    srv.stop()


def optional():
    srv = Server("optional")
    port = srv.port
    out = s_client(port)
    w = whoami(out)
    check("optional, openssl, none: served, nobody", w.get("present") == "0" and w.get("proto") == "h1", out)
    names = "Acceptable client certificate CA names\nO=mojo-http tests, CN=client_ca test root"
    check("optional, openssl: the CertificateRequest names the client CA", names in out, out)
    check("optional, openssl: and lists ECDSA and RSA-PSS", "Requested Signature Algorithms: ECDSA+SHA256:ECDSA+SHA384:RSA-PSS+SHA256:RSA-PSS+SHA384:RSA-PSS+SHA512" in out, out)
    out = s_client(port, *with_cert("client"))
    check("optional, openssl, alice", alice_ok(whoami(out), "h1"), out)
    out = s_client(port, *with_cert("other_client"))
    check("optional, openssl, another CA's: unknown_ca", "alert unknown ca" in out and "present=" not in out, out)
    sess = os.path.join(OUT, "nobody.session")
    s_client(port, "-sess_out", sess)
    out = s_client(port, *with_cert("client"), "-sess_in", sess)
    check("optional, openssl, a ticket from nobody resumes as nobody", "Reused, TLSv1.3" in out and whoami(out).get("present") == "0", out)
    text, _, _, _ = py_whoami(port)
    check("optional, python ssl, none", whoami(text).get("present") == "0", text)
    text, _, _, _ = py_whoami(port, "client")
    check("optional, python ssl, alice", alice_ok(whoami(text), "h1"), text)
    code, out = curl(port, "--http2")
    check("optional, curl HTTP/2, none", code == 0 and whoami(out).get("present") == "0" and whoami(out).get("proto") == "h2", out)
    body, code, _ = h3_whoami(port)
    check("optional, aioquic HTTP/3, none", body is not None and whoami(body).get("present") == "0" and whoami(body).get("proto") == "h3", "%r %r" % (body, code))
    body, code, _ = h3_whoami(port, "client_p384")
    check("optional, aioquic HTTP/3, carol (P-384)", body is not None and whoami(body).get("subject", "").startswith("CN=carol"), "%r %r" % (body, code))
    srv.stop()


def not_asked():
    srv = Server("none")
    out = s_client(srv.port, *with_cert("client"))
    w = whoami(out)
    check("none, openssl with a certificate: not asked, nobody", w.get("present") == "0" and "Acceptable client certificate CA names" not in out, out)
    srv.stop()


def reload():
    with open(BOTH_CA, "w") as f:
        for name in ("test_ecdsa", "test_rsa"):
            with open(cert_file(name)) as g:
                f.write(g.read())
    ecdsa = fingerprint(cert_file("test_ecdsa"))
    rsa = fingerprint(cert_file("test_rsa"))
    srv = Server("required")
    port = srv.port
    ctx = py_context("client", BOTH_CA)
    a = py_connect(port, ctx)
    first = py_get(a, close=False)
    a_cert = hashlib.sha256(a.getpeercert(binary_form=True)).hexdigest()
    check("reload: a connection opened before, ECDSA", alice_ok(whoami(first), "h1") and a_cert == ecdsa, first)
    line = srv.reload("test_rsa")
    check("reload: to RSA", line == "reloaded", line)
    text, _, _, server_cert = py_whoami(port, "client", ca=BOTH_CA)
    check("reload: a new connection (python ssl) gets the RSA certificate", server_cert == rsa and alice_ok(whoami(text), "h1"), text)
    second = py_get(a, close=True)
    a_after = hashlib.sha256(a.getpeercert(binary_form=True)).hexdigest()
    check("reload: the connection opened before still works, still ECDSA", alice_ok(whoami(second), "h1") and a_after == ecdsa, second)
    a.close()
    out = s_client(port, *with_cert("client"), ca=cert_file("test_rsa"))
    check("reload: openssl verifies the RSA certificate", "Peer signature type: rsa_pss_rsae_sha256" in out and alice_ok(whoami(out), "h1"), out)
    out = s_client(port, *with_cert("client"))
    check("reload: openssl trusting only the ECDSA one is refused", "present=" not in out and "verify error" in out, out)
    body, code, _ = h3_whoami(port, "client", ca=cert_file("test_rsa"))
    check("reload: HTTP/3 (aioquic) gets the RSA certificate too", body is not None and alice_ok(whoami(body), "h3"), "%r %r" % (body, code))
    code, out = curl(port, "--http2", "--cacert", cert_file("test_rsa"), *curl_cert("client"))
    check("reload: curl HTTP/2 gets the RSA certificate", code == 0 and alice_ok(whoami(out), "h2"), out)
    line = srv.reload("test_ecdsa", "test_rsa")
    check("reload: a mismatched pair is refused", line.startswith("refused:") and "doesn't match" in line, line)
    text, _, _, server_cert = py_whoami(port, "client", ca=BOTH_CA)
    check("reload: after the refusal, still RSA", server_cert == rsa and alice_ok(whoami(text), "h1"), text)
    line = srv.reload("client_ca", "test_rsa")
    check("reload: a key for another certificate is refused", line.startswith("refused:"), line)
    # Handshakes racing reloads: each gets one certificate or the other,
    # whole, and none fails.
    results = []
    stop = threading.Event()

    def hammer():
        ctx = py_context("client", BOTH_CA)
        while not stop.is_set():
            try:
                s = py_connect(port, ctx)
                text = py_get(s)
                results.append((hashlib.sha256(s.getpeercert(binary_form=True)).hexdigest(), whoami(text).get("present")))
                s.close()
            except (ssl.SSLError, OSError) as e:
                results.append(("error", str(e)))

    threads = [threading.Thread(target=hammer) for _ in range(4)]
    for t in threads:
        t.start()
    reloads = []
    for i in range(40):
        reloads.append(srv.reload("test_ecdsa" if i % 2 == 0 else "test_rsa"))
        time.sleep(0.02)
    stop.set()
    for t in threads:
        t.join()
    bad = [r for r in results if r[0] not in (ecdsa, rsa) or r[1] != "1"]
    check(
        "reload: %d handshakes racing 40 reloads all succeed" % len(results),
        len(results) > 40 and not bad and all(r == "reloaded" for r in reloads) and {r[0] for r in results} == {ecdsa, rsa},
        "%r %r" % (bad[:5], set(reloads)),
    )
    srv.stop()


# ------------------------------------------------------------- outbound


DRIVER_REPORTS = []
"""AddressSanitizer reports from client_driver runs."""


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def driver(port, name=None):
    """client_driver's output for one GET of https://localhost:PORT/,
    with `name`'s certificate."""
    env = dict(MOJO_ENV)
    env.pop("CLIENT_CERT", None)
    env.pop("CLIENT_KEY", None)
    if name:
        env["CLIENT_CERT"] = cert_file(name)
        env["CLIENT_KEY"] = key_file(name)
    r = subprocess.run(
        [DRIVER, cert_file("localhost"), "1048576", "1", "0", "5000", "1", "0", "sequential", "GET", "https://localhost:%d/" % port],
        capture_output=True,
        text=True,
        env=env,
        timeout=30,
    )
    if "AddressSanitizer" in r.stderr:
        DRIVER_REPORTS.append(r.stderr)
    return r.stdout + r.stderr


def fnv(data):
    h = 14695981039346656037
    for b in data:
        h = ((h ^ b) * 1099511628211) & 0xFFFFFFFFFFFFFFFF
    return h


class PyServer:
    """An HTTPS server on Python's ssl asking for client certificates; its
    body names the certificate's subject CN."""

    def __init__(self, reqs):
        self.ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.ctx.minimum_version = ssl.TLSVersion.TLSv1_3
        self.ctx.load_cert_chain(cert_file("localhost"), key_file("localhost"))
        self.ctx.load_verify_locations(cert_file("client_ca"))
        self.ctx.verify_mode = reqs
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(8)
        self.port = self.sock.getsockname()[1]
        self.errors = []
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            try:
                raw, _ = self.sock.accept()
            except OSError:
                return
            try:
                s = self.ctx.wrap_socket(raw, server_side=True)
                data = b""
                while b"\r\n\r\n" not in data:
                    chunk = s.recv(4096)
                    if not chunk:
                        break
                    data += chunk
                peer = s.getpeercert()
                cn = dict(x[0] for x in peer["subject"]).get("commonName", "") if peer else "none"
                body = ("cn=" + cn).encode()
                s.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" % (len(body), body))
                s.close()
            except (ssl.SSLError, OSError) as e:
                self.errors.append(str(e))
                raw.close()

    def close(self):
        self.sock.close()


def result_ok(out, body):
    """client_driver's RESULT for a 200 with `body`."""
    for line in out.splitlines():
        if line.startswith("RESULT"):
            f = line.split()
            return f[3] == "OK" and f[4] == "200" and int(f[5]) == len(body) and int(f[7]) == fnv(body)
    return False


def outbound():
    port = free_port()
    log = open(os.path.join(OUT, "s_server.log"), "w")
    s = subprocess.Popen(
        [OPENSSL, "s_server", "-accept", "127.0.0.1:%d" % port, "-cert", cert_file("localhost"), "-key", key_file("localhost")]
        + ["-Verify", "1", "-verify_return_error", "-CAfile", cert_file("client_ca"), "-www", "-tls1_3"],
        stdout=log,
        stderr=subprocess.STDOUT,
    )
    time.sleep(1)
    for name in ("client", "client_rsa", "client_p384"):
        out = driver(port, name)
        check("outbound: openssl s_server -Verify, %s" % name, "RESULT 0 0 OK 200" in out, out)
    out = driver(port)
    check("outbound: openssl s_server -Verify, none: refused", "RESULT 0 0 ERROR" in out, out)
    s.terminate()
    s.wait()
    log.close()
    srv = PyServer(ssl.CERT_REQUIRED)
    out = driver(srv.port, "client")
    check("outbound: python ssl CERT_REQUIRED sees alice", result_ok(out, b"cn=alice"), out)
    out = driver(srv.port, "client_rsa")
    check("outbound: python ssl CERT_REQUIRED sees bob (RSA-PSS)", result_ok(out, b"cn=bob"), out)
    out = driver(srv.port)
    check("outbound: python ssl CERT_REQUIRED, none: refused", "RESULT 0 0 ERROR" in out and any("CERTIFICATE" in e.upper() for e in srv.errors), "%s %r" % (out, srv.errors))
    out = driver(srv.port, "other_client")
    check("outbound: python ssl CERT_REQUIRED, another CA's: refused", "RESULT 0 0 ERROR" in out, out)
    srv.close()
    srv = PyServer(ssl.CERT_OPTIONAL)
    out = driver(srv.port)
    check("outbound: python ssl CERT_OPTIONAL, none: an empty Certificate", result_ok(out, b"cn=none"), out)
    srv.close()
    check("outbound: no AddressSanitizer report", not DRIVER_REPORTS, "\n".join(DRIVER_REPORTS))


def main():
    os.makedirs(OUT, exist_ok=True)
    required()
    optional()
    not_asked()
    reload()
    outbound()
    print("== %d passed, %d failed" % (passed, failed))
    sys.exit(1 if failed else 0)


main()
