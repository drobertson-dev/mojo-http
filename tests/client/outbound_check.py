#!/usr/bin/env python3
"""Independent raw HTTP/OpenSSL-backed TLS fixtures for the outbound client.

Copied from mojo-native-http b0ceb8c (scripts/test-outbound.py, Apache
License 2.0), the shared wire harness of handoff 55's outbound contract
(its docs/OUTBOUND-CONTRACT.md). It drives tests/client/client_driver.mojo,
which takes the native driver's command line and prints its output; and
optionally tests/client/borrow_driver.mojo (`--borrow-binary`), this core's
equivalent of theirs. The one change: the source digests name this
repository's files.

    pixi run outbound-check     (scripts/outbound-check.sh builds and runs it)"""

from __future__ import annotations
import argparse, contextlib, datetime, errno, hashlib, ipaddress, json, os, pathlib, signal, socket, ssl, subprocess, http.client, threading, time
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, rsa
from cryptography.x509.oid import NameOID, ExtendedKeyUsageOID

ROOT = pathlib.Path(__file__).resolve().parents[1]


def certificates(out):
    now = datetime.datetime.now(datetime.timezone.utc)

    def issue(
        name, key, issuer, issuer_key, ca=False, san=None, expired=False, client=False
    ):
        subject = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, name)])
        b = (
            x509.CertificateBuilder()
            .subject_name(subject)
            .issuer_name(issuer.subject if issuer else subject)
            .public_key(key.public_key())
            .serial_number(x509.random_serial_number())
            .not_valid_before(now - datetime.timedelta(days=3))
            .not_valid_after(now + datetime.timedelta(days=-1 if expired else 3))
            .add_extension(
                x509.BasicConstraints(ca=ca, path_length=2 if ca else None), True
            )
        )
        b = b.add_extension(
            x509.KeyUsage(
                digital_signature=True,
                content_commitment=False,
                key_encipherment=not ca,
                data_encipherment=False,
                key_agreement=False,
                key_cert_sign=ca,
                crl_sign=ca,
                encipher_only=None,
                decipher_only=None,
            ),
            True,
        )
        if san is not None:
            b = b.add_extension(x509.SubjectAlternativeName(san), False).add_extension(
                x509.ExtendedKeyUsage(
                    [
                        ExtendedKeyUsageOID.CLIENT_AUTH
                        if client
                        else ExtendedKeyUsageOID.SERVER_AUTH
                    ]
                ),
                False,
            )
        return b.sign(issuer_key or key, hashes.SHA256())

    def pem(cert):
        return cert.public_bytes(serialization.Encoding.PEM)

    root_key = ec.generate_private_key(ec.SECP256R1())
    root = issue("Outbound test CA", root_key, None, None, True)
    int_key = ec.generate_private_key(ec.SECP256R1())
    inter = issue("Outbound intermediate", int_key, root, root_key, True)
    (out / "ca.pem").write_bytes(pem(root))
    san = [
        x509.DNSName("localhost"),
        x509.IPAddress(ipaddress.ip_address("127.0.0.1")),
        x509.IPAddress(ipaddress.ip_address("::1")),
    ]
    for name in (
        "valid",
        "wrong-host",
        "expired",
        "untrusted",
        "client-only",
        "missing-intermediate",
        "rsa",
        "p384",
    ):
        key = (
            rsa.generate_private_key(public_exponent=65537, key_size=2048)
            if name == "rsa"
            else ec.generate_private_key(
                ec.SECP384R1() if name == "p384" else ec.SECP256R1()
            )
        )
        cert = issue(
            "localhost",
            key,
            None if name == "untrusted" else inter,
            None if name == "untrusted" else int_key,
            san=[x509.DNSName("wrong.invalid")] if name == "wrong-host" else san,
            expired=name == "expired",
            client=name == "client-only",
        )
        (out / (name + ".pem")).write_bytes(
            pem(cert)
            + (pem(inter) if name not in ("untrusted", "missing-intermediate") else b"")
        )
        (out / (name + ".key")).write_bytes(
            key.private_bytes(
                serialization.Encoding.PEM,
                serialization.PrivateFormat.PKCS8,
                serialization.NoEncryption(),
            )
        )
    # Fixture keys are generated test-only material under the ignored result dir.


class Server:
    def __init__(self, folder, tls=False, cert="valid", ipv6=False, tls12=False, _port_hint=0):
        # localhost can resolve to ::1 first. Keep the IPv6 port reserved for
        # an IPv4 fixture so an unrelated listener cannot receive its traffic.
        # The reservation does not listen; IPv6 is refused and the client falls
        # back to this fixture's IPv4 listener. Explicit IPv6 cases use [::1].
        self.other_family = None
        for attempt in range(128):
            self.sock = socket.socket(
                socket.AF_INET6 if ipv6 else socket.AF_INET, socket.SOCK_STREAM
            )
            self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                self.sock.bind(("::1" if ipv6 else "127.0.0.1", _port_hint if attempt == 0 else 0))
            except OSError as error:
                self.sock.close()
                if error.errno == errno.EADDRINUSE:
                    continue
                raise
            if not ipv6:
                reserve = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
                reserve.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
                try:
                    reserve.bind(("::1", self.sock.getsockname()[1]))
                except OSError as error:
                    reserve.close()
                    self.sock.close()
                    if error.errno == errno.EADDRINUSE:
                        continue
                    raise
                self.other_family = reserve
            break
        else:
            raise RuntimeError("could not reserve a loopback fixture port")
        self.sock.listen()
        self.sock.settimeout(0.1)
        self.port = self.sock.getsockname()[1]
        self.tls = tls
        self.accepted = 0
        self.requests = []
        self.sni = []
        self.connections = []
        self.errors = []
        self.closed = False
        self.threads = []
        self.context = None
        if tls:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.minimum_version = (
                ssl.TLSVersion.TLSv1_2 if tls12 else ssl.TLSVersion.TLSv1_3
            )
            if tls12:
                ctx.maximum_version = ssl.TLSVersion.TLSv1_2
            ctx.load_cert_chain(folder / (cert + ".pem"), folder / (cert + ".key"))
            ctx.set_alpn_protocols(["http/1.1"])
            ctx.set_servername_callback(lambda _, name, __: self.sni.append(name))
            self.context = ctx
        self.thread = threading.Thread(target=self.accept, daemon=True)
        self.thread.start()

    def url(self, path="/", host="localhost"):
        return f"{'https' if self.tls else 'http'}://{host}:{self.port}{path}"

    def accept(self):
        while not self.closed:
            try:
                c, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            self.accepted += 1
            c.settimeout(2)
            self.connections.append(c)
            t = threading.Thread(target=self.handle, args=(c,), daemon=True)
            self.threads.append(t)
            t.start()

    def handle(self, c):
        try:
            if self.context:
                c = self.context.wrap_socket(c, server_side=True)
                self.connections.append(c)
            pending = b""
            while True:
                while b"\r\n\r\n" not in pending:
                    part = c.recv(65536)
                    if not part:
                        return
                    pending += part
                    if len(pending) > 100000:
                        return
                head, pending = pending.split(b"\r\n\r\n", 1)
                first, *fields = head.split(b"\r\n")
                method, target, _ = first.split(b" ")
                headers = {
                    k.lower(): v.strip()
                    for k, v in (row.split(b":", 1) for row in fields)
                }
                length = int(headers.get(b"content-length", b"0"))
                while len(pending) < length:
                    pending += c.recv(65536)
                body = pending[:length]
                pending = pending[length:]
                self.requests.append(
                    {
                        "method": method.decode(),
                        "target": target.decode(),
                        "body_hex": body.hex(),
                        "host": headers[b"host"].decode(),
                    }
                )
                path = target.split(b"?", 1)[0].decode()
                close = False
                fragment = 0
                if path in ("/stall", "/slow-body") and b"recovery=1" not in target:
                    if path == "/slow-body":
                        c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nh")
                    time.sleep(0.18)
                    if path == "/slow-body":
                        c.sendall(b"ello")
                        continue
                wire = b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello"
                if path == "/chunk":
                    wire = b'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2;x="a\\"b"\r\nhe\r\n3\r\nllo\r\n0\r\nX-Final: yes\r\n\r\n'
                    fragment = 3
                elif path == "/binary":
                    wire = (
                        b"HTTP/1.1 200 OK\r\nContent-Length: 256\r\nX-Bytes: \xff\xfe\r\n\r\n"
                        + bytes(range(256))
                    )
                elif path == "/post":
                    wire = (
                        b"HTTP/1.1 200 OK\r\nContent-Length: "
                        + str(len(body)).encode()
                        + b"\r\n\r\n"
                        + body
                    )
                elif path == "/head":
                    wire = b"HTTP/1.1 200 OK\r\nContent-Length: 12345678\r\n\r\n"
                elif path == "/204":
                    wire = b"HTTP/1.1 204 No Content\r\n\r\n"
                elif path == "/304":
                    wire = b"HTTP/1.1 304 Not Modified\r\nContent-Length: 9999\r\n\r\n"
                elif path == "/info":
                    wire = (
                        b"HTTP/1.1 103 Early Hints\r\nLink: </style>\r\n\r\nHTTP/1.1 100 Continue\r\n\r\n"
                        + wire
                    )
                elif path == "/eof":
                    wire = b"HTTP/1.0 200 OK\r\n\r\nhello"
                    close = True
                elif path == "/bare-eof":
                    wire = b"HTTP/1.0 200 OK\r\n\r\nhello"
                    close = True
                elif path == "/close":
                    wire = b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello"
                    close = True
                elif path == "/stale":
                    close = True
                elif path == "/extra":
                    wire += b"not another response"
                    close = True
                elif path == "/partial":
                    wire = b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nx"
                    close = True
                elif path == "/duplicate":
                    wire = b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\nhello"
                    close = True
                elif path == "/conflict":
                    wire = b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
                    close = True
                elif path == "/bad-chunk":
                    wire = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nG\r\n"
                    close = True
                elif path == "/bad-trailer":
                    wire = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nContent-Length: 0\r\n\r\n"
                    close = True
                elif path == "/bad-transfer":
                    wire = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n"
                    close = True
                elif path in ("/fold", "/fold-fragmented"):
                    wire = b"HTTP/1.1 200 OK\r\nX-Test: yes \t\r\n \tfolded\r\nX-Bytes:\r\n \xff\r\nContent-Length: 0\r\n\r\n"
                    fragment = 1 if path.endswith("fragmented") else 0
                elif path == "/fold-length":
                    wire = b"HTTP/1.1 200 OK\r\nContent-Length:\r\n 5\r\n\r\nhello"
                    fragment = 1
                elif path == "/fold-transfer":
                    wire = b"HTTP/1.1 200 OK\r\nTransfer-Encoding:\r\n chunked\r\n\r\n5\r\nhello\r\n0\r\nX-Test: yes\r\n folded\r\n Content-Length: 500\r\n\r\n"
                    fragment = 1
                elif path == "/fold-connection":
                    wire = b"HTTP/1.1 200 OK\r\nConnection:\r\n close\r\nContent-Length: 5\r\n\r\nhello"
                    close = True
                elif path == "/fold-interim":
                    wire = b"HTTP/1.1 100 Continue\r\nX-Test: yes\r\n folded\r\n\r\n" + wire
                    fragment = 1
                elif path == "/fold-orphan":
                    wire = b"HTTP/1.1 200 OK\r\n orphan\r\nContent-Length: 0\r\n\r\n"
                    close = True
                elif path == "/fold-bad-length":
                    wire = b"HTTP/1.1 200 OK\r\nContent-Length: 1\r\n 2\r\n\r\nhello"
                    close = True
                elif path == "/fold-limit":
                    wire = b"HTTP/1.1 200 OK\r\nX-Long: " + b"a" * 8100 + b"\r\n " + b"b" * 100 + b"\r\nContent-Length: 0\r\n\r\n"
                    close = True
                elif path == "/fold-orphan-trailer":
                    wire = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n orphan\r\n\r\n"
                    close = True
                elif path == "/fold-bad-trailer":
                    wire = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nX-Test: yes\r\n bad\x01\r\n\r\n"
                    close = True
                elif path == "/bare-cr":
                    wire = b"HTTP/1.1 200 OK\r\nX-Test: bad\rcr\r\nContent-Length: 0\r\n\r\n"
                    close = True
                elif path == "/lf":
                    wire = b"HTTP/1.1 200 OK\nContent-Length: 0\n\n"
                    close = True
                elif path == "/204-length":
                    wire = b"HTTP/1.1 204 No Content\r\nContent-Length: 1\r\n\r\nx"
                    close = True
                elif path == "/too-large":
                    wire = b"HTTP/1.1 200 OK\r\nContent-Length: 999999999\r\n\r\n"
                    close = True
                elif path == "/overflow":
                    wire = b"HTTP/1.1 200 OK\r\nContent-Length: 99999999999999999999999999\r\n\r\n"
                    close = True
                elif path == "/long-line":
                    wire = b"HTTP/1.1 200 OK\r\nX-Long: " + b"a" * 9000 + b"\r\n\r\n"
                    close = True
                elif path == "/long-head":
                    wire = (
                        b"HTTP/1.1 200 OK\r\n"
                        + (b"X-Long: " + b"a" * 1000 + b"\r\n") * 40
                        + b"\r\n"
                    )
                    close = True
                elif path == "/many-info":
                    wire = b"HTTP/1.1 100 Continue\r\n\r\n" * 17
                    close = True
                elif path == "/upgrade":
                    wire = b"HTTP/1.1 101 Switching Protocols\r\n\r\n"
                    close = True
                if fragment:
                    for i in range(0, len(wire), fragment):
                        c.sendall(wire[i : i + fragment])
                        time.sleep(0.0002)
                else:
                    c.sendall(wire)
                if close:
                    if isinstance(c, ssl.SSLSocket) and path != "/bare-eof":
                        try:
                            c.settimeout(0.25)
                            c.unwrap()
                        except (OSError, ssl.SSLError):
                            pass
                    return
        except (OSError, ssl.SSLError, ValueError) as e:
            self.errors.append(type(e).__name__)
        finally:
            with contextlib.suppress(OSError):
                c.close()

    def close(self):
        self.closed = True
        self.sock.close()
        if self.other_family is not None:
            self.other_family.close()
        self.thread.join(1)
        for c in self.connections:
            with contextlib.suppress(OSError):
                c.close()
        for t in self.threads:
            t.join(0.4)


def fnv(data):
    h = 14695981039346656037
    for b in data:
        h = ((h ^ b) * 1099511628211) & ((1 << 64) - 1)
    return h


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=pathlib.Path)
    parser.add_argument("--out", type=pathlib.Path, required=True)
    parser.add_argument("--external", action="store_true")
    parser.add_argument("--app-binary", type=pathlib.Path)
    parser.add_argument("--fetch-binary", type=pathlib.Path)
    parser.add_argument("--borrow-binary", type=pathlib.Path)
    parser.add_argument("--openssl-server", type=pathlib.Path)
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    certificates(args.out)
    binary = args.binary.resolve()
    record = {
        "status": "RUNNING",
        "binary_sha256": hashlib.sha256(binary.read_bytes()).hexdigest(),
        "openssl": ssl.OPENSSL_VERSION,
        "cases": [],
    }
    servers = []

    def server(**kw):
        s = Server(args.out, **kw)
        servers.append(s)
        return s

    def run(
        name,
        urls,
        expected="OK",
        body=b"hello",
        repeats=1,
        capacity=4,
        idle=30000,
        timeout=2000,
        pause=0,
        mode="sequential",
        method="GET",
        max_body=1048576,
        ca=None,
    ):
        cmd = [
            str(binary),
            str(ca or args.out / "ca.pem"),
            str(max_body),
            str(capacity),
            str(idle),
            str(timeout),
            str(repeats),
            str(pause),
            mode,
            method,
            *urls,
        ]
        start = time.monotonic()
        p = subprocess.run(cmd, text=True, capture_output=True, timeout=15)
        lines = [
            line.split() for line in p.stdout.splitlines() if line.startswith("RESULT ")
        ]
        row = {
            "name": name,
            "returncode": p.returncode,
            "elapsed": time.monotonic() - start,
            "results": lines,
            "stdout": p.stdout,
            "stderr": p.stderr,
        }
        record["cases"].append(row)
        assert p.returncode == 0 and "CLEAN\n" in p.stdout, (name, p.stdout, p.stderr)
        if expected:
            assert lines and all(line[3] == expected for line in lines), (name, lines)
        if body is not None and expected == "OK":
            assert all(
                int(line[5]) == len(body) and int(line[7]) == fnv(body)
                for line in lines
            ), (name, lines)
        print("PASS", name, flush=True)
        return lines, p.stdout

    try:
        # Force the first candidate to collide with another IPv6 listener.
        # localhost must still reach the authenticated IPv4 TLS fixture.
        occupied = server(ipv6=True)
        guarded = server(tls=True, _port_hint=occupied.port)
        assert guarded.port != occupied.port
        run("localhost-family-port-collision", [guarded.url("/fixed")], repeats=2)
        assert occupied.accepted == 0 and guarded.accepted == 1
        for tls in (False, True):
            s = server(tls=tls)
            prefix = "tls" if tls else "plain"
            rows, _ = run(prefix + "-reuse", [s.url("/fixed")], repeats=3)
            assert [r[6] for r in rows] == ["0", "1", "1"]
            assert s.accepted == 1
            run(prefix + "-chunk-fragmented", [s.url("/chunk")], repeats=2)
            rows, _ = run(
                prefix + "-binary", [s.url("/binary")], body=bytes(range(256))
            )
            assert rows[0][8] == "255"
            run(
                prefix + "-post",
                [s.url("/post")],
                body=b"payload",
                method="POST",
                repeats=2,
            )
            run(
                prefix + "-head",
                [s.url("/head")],
                body=b"",
                method="HEAD",
                repeats=2,
                max_body=10,
            )
            run(prefix + "-204", [s.url("/204")], body=b"", repeats=2)
            run(prefix + "-304", [s.url("/304")], body=b"", repeats=2)
            run(prefix + "-informational", [s.url("/info")])
            for path in ("fold", "fold-fragmented", "fold-length", "fold-transfer", "fold-interim"):
                body = b"" if path in ("fold", "fold-fragmented") else b"hello"
                rows, _ = run(prefix + "-" + path, [s.url("/" + path)], repeats=2, body=body)
                assert [r[6] for r in rows] == ["0", "1"]
                if not body:
                    assert all(r[8] == "255" for r in rows), rows
            rows, _ = run(prefix + "-fold-connection", [s.url("/fold-connection")], repeats=2, pause=80)
            assert all(r[6] == "0" for r in rows)

            for path in ("eof", "close", "stale", "extra"):
                rows, _ = run(
                    prefix + "-" + path, [s.url("/" + path)], repeats=2, pause=80
                )
                assert all(r[6] == "0" for r in rows)
            for path in (
                "partial",
                "duplicate",
                "conflict",
                "bad-chunk",
                "bad-trailer",
                "bad-transfer",
                "fold-orphan",
                "fold-bad-length",
                "fold-limit",
                "fold-orphan-trailer",
                "fold-bad-trailer",
                "bare-cr",
                "lf",
                "204-length",
                "too-large",
                "overflow",
                "long-line",
                "long-head",
                "many-info",
                "upgrade",
            ):
                run(
                    prefix + "-" + path,
                    [s.url("/" + path)],
                    expected="ERROR",
                    body=None,
                )
            run(
                prefix + "-body-bound",
                [s.url("/fixed")],
                expected="ERROR",
                body=None,
                max_body=4,
            )
            run(
                prefix + "-deadline",
                [s.url("/stall")],
                expected="ERROR",
                body=None,
                timeout=25,
            )
            run(
                prefix + "-body-deadline",
                [s.url("/slow-body")],
                expected="ERROR",
                body=None,
                timeout=50,
            )
            rows, _ = run(
                prefix + "-cancel",
                [s.url("/stall")],
                expected=None,
                body=None,
                mode="cancel",
            )
            assert rows[0][3] == "CANCELLED" and rows[-1][3] == "OK"
            rows, out = run(prefix + "-close-active", [s.url("/stall")], mode="close")
            assert "POOL 0 0" in out
            rows, _ = run(
                prefix + "-capacity",
                [s.url("/stall")] * 4,
                mode="concurrent",
                capacity=2,
                expected=None,
                body=None,
            )
            assert (
                sum(r[3] == "OK" for r in rows) == 2
                and sum(r[3] == "ERROR" and r[4] == "-13" for r in rows) == 2
            )
            rows, _ = run(
                prefix + "-idle-expiry", [s.url("/fixed")], repeats=2, pause=50, idle=10
            )
            assert all(r[6] == "0" for r in rows)
            rows, _ = run(prefix + "-no-pool", [s.url("/fixed")], repeats=2, idle=0)
            assert all(r[6] == "0" for r in rows)
            other = server(tls=tls)
            rows, _ = run(
                prefix + "-origin-isolation",
                [s.url("/fixed"), other.url("/fixed")],
                repeats=2,
                capacity=1,
            )
            assert all(r[6] == "0" for r in rows)
            rows, _ = run(prefix + "-numeric", [s.url("/fixed", host="127.0.0.1")])
            if tls:
                assert "localhost" in s.sni and None in s.sni
                run(
                    "reject-unauthenticated-TLS-EOF",
                    [s.url("/bare-eof")],
                    expected="ERROR",
                    body=None,
                )
        # This core's own: the same wire read as a stream (mode "stream":
        # Client.open, then ResponseStream.next to the end). The reader
        # that gives pieces must agree with the one that gathers: the same
        # bodies, the same connections kept and not, the same refusals.
        # (Not the body bound: a stream gathers nothing, so `max_body`
        # isn't its limit; tests/client/test_stream.mojo has that.)
        for tls in (False, True):
            s = server(tls=tls)
            prefix = ("tls" if tls else "plain") + "-stream"
            rows, _ = run(prefix + "-reuse", [s.url("/fixed")], repeats=3, mode="stream")
            assert [r[6] for r in rows] == ["0", "1", "1"]
            assert s.accepted == 1
            run(prefix + "-chunk-fragmented", [s.url("/chunk")], repeats=2, mode="stream")
            rows, _ = run(
                prefix + "-binary", [s.url("/binary")], body=bytes(range(256)), mode="stream"
            )
            assert rows[0][8] == "255"
            run(
                prefix + "-head",
                [s.url("/head")],
                body=b"",
                method="HEAD",
                repeats=2,
                max_body=10,
                mode="stream",
            )
            run(prefix + "-204", [s.url("/204")], body=b"", repeats=2, mode="stream")
            run(prefix + "-304", [s.url("/304")], body=b"", repeats=2, mode="stream")
            run(prefix + "-informational", [s.url("/info")], mode="stream")
            run(prefix + "-past-max-body", [s.url("/fixed")], max_body=4, mode="stream")
            for path in ("fold-length", "fold-transfer", "fold-interim"):
                rows, _ = run(prefix + "-" + path, [s.url("/" + path)], repeats=2, mode="stream")
                assert [r[6] for r in rows] == ["0", "1"]
            for path in ("eof", "close", "stale", "extra", "fold-connection"):
                rows, _ = run(
                    prefix + "-" + path, [s.url("/" + path)], repeats=2, pause=80, mode="stream"
                )
                assert all(r[6] == "0" for r in rows)
            for path in (
                "partial",
                "duplicate",
                "conflict",
                "bad-chunk",
                "bad-trailer",
                "bad-transfer",
                "fold-orphan",
                "fold-bad-length",
                "fold-limit",
                "fold-orphan-trailer",
                "fold-bad-trailer",
                "bare-cr",
                "lf",
                "204-length",
                "overflow",
                "long-line",
                "long-head",
                "many-info",
                "upgrade",
            ):
                run(
                    prefix + "-" + path,
                    [s.url("/" + path)],
                    expected="ERROR",
                    body=None,
                    mode="stream",
                )
            run(
                prefix + "-deadline",
                [s.url("/stall")],
                expected="ERROR",
                body=None,
                timeout=25,
                mode="stream",
            )
            run(
                prefix + "-body-deadline",
                [s.url("/slow-body")],
                expected="ERROR",
                body=None,
                timeout=50,
                mode="stream",
            )
            if tls:
                run(
                    "reject-unauthenticated-TLS-EOF-stream",
                    [s.url("/bare-eof")],
                    expected="ERROR",
                    body=None,
                    mode="stream",
                )
        v6 = server(ipv6=True, tls=True)
        run("IPv6-HTTPS", [v6.url("/fixed", host="[::1]")], repeats=2)
        v6plain = server(ipv6=True)
        run("IPv6-HTTP", [v6plain.url("/fixed", host="[::1]")], repeats=2)
        for cert in (
            "wrong-host",
            "expired",
            "untrusted",
            "client-only",
            "missing-intermediate",
        ):
            s = server(tls=True, cert=cert)
            run("reject-cert-" + cert, [s.url("/fixed")], expected="ERROR", body=None)
            assert not s.requests
        for cert in ("rsa", "p384"):
            s = server(tls=True, cert=cert)
            run("accept-cert-" + cert, [s.url("/fixed")], repeats=2)
        s = server(tls=True, tls12=True)
        run("reject-TLS12", [s.url("/fixed")], expected="ERROR", body=None)
        assert not s.requests
        if args.openssl_server:
            for mode in ("update", "chacha"):
                with (args.out / ("openssl-" + mode + ".log")).open("w") as log:
                    proc = subprocess.Popen(
                        [
                            str(args.openssl_server.resolve()),
                            str(args.out / "valid.pem"),
                            str(args.out / "valid.key"),
                            mode,
                        ],
                        stdout=subprocess.PIPE,
                        stderr=log,
                        text=True,
                    )
                    try:
                        port = int(proc.stdout.readline())
                        rows, _ = run(
                            "openssl-" + mode,
                            [f"https://localhost:{port}/fixed"],
                            repeats=2,
                        )
                        assert rows[1][6] == "1"
                        assert proc.wait(timeout=4) == 0
                    finally:
                        if proc.poll() is None:
                            proc.terminate()
                            proc.wait(timeout=3)
        # A raw relay corrupts authenticated TLS bytes from an independent server.
        for variant in ("tampered-record", "legacy-version", "early-ccs", "repeated-ccs", "authenticated-header"):
            upstream = server(tls=True)
            relay = socket.socket()
            relay.bind(("127.0.0.1", 0))
            relay.listen(1)
            relay.settimeout(4)
            relay_errors = []

            def tamper():
                try:
                    downstream, _ = relay.accept()
                    with (
                        downstream,
                        socket.create_connection(
                            ("127.0.0.1", upstream.port), timeout=3
                        ) as remote,
                    ):
                        downstream.settimeout(3)

                        def forward():
                            try:
                                while data := downstream.recv(65536):
                                    remote.sendall(data)
                            except OSError:
                                pass

                        thread = threading.Thread(target=forward, daemon=True)
                        thread.start()

                        def exact(n):
                            data = b""
                            while len(data) < n:
                                part = remote.recv(n - len(data))
                                if not part:
                                    raise EOFError()
                                data += part
                            return data

                        changed = False
                        while True:
                            head = bytearray(exact(5))
                            body = bytearray(exact(int.from_bytes(head[3:5], "big")))
                            if not changed:
                                if head[0] == 22 and variant == "legacy-version":
                                    head[1:3] = b"\x7f\x17"
                                    changed = True
                                elif head[0] == 22 and variant == "early-ccs":
                                    downstream.sendall(b"\x14\x03\x03\x00\x01\x01")
                                    changed = True
                                elif head[0] == 23 and variant in ("tampered-record", "authenticated-header"):
                                    if variant == "tampered-record":
                                        body[-1] ^= 1
                                    else:
                                        head[2] ^= 1
                                    changed = True
                            downstream.sendall(head + body)
                            if head[0] == 22 and variant == "repeated-ccs" and not changed:
                                downstream.sendall(b"\x14\x03\x03\x00\x01\x01" * 3)
                                changed = True
                except (OSError, EOFError) as e:
                    relay_errors.append(type(e).__name__)

            relay_thread = threading.Thread(target=tamper, daemon=True)
            relay_thread.start()
            try:
                run(
                    "TLS-relay-" + variant,
                    [f"https://localhost:{relay.getsockname()[1]}/fixed"],
                    expected="ERROR" if variant in ("tampered-record", "authenticated-header") else "OK",
                    body=None if variant in ("tampered-record", "authenticated-header") else b"hello",
                )
                if variant in ("tampered-record", "authenticated-header"):
                    assert not upstream.requests
                else:
                    assert len(upstream.requests) == 1
            finally:
                relay.close()
                relay_thread.join(4)
        if args.borrow_binary:
            record["borrow_binary_sha256"] = hashlib.sha256(args.borrow_binary.read_bytes()).hexdigest()
            for tls in (False, True):
                upstream = server(tls=tls)
                result = subprocess.run([str(args.borrow_binary.resolve()), str((args.out / "ca.pem").resolve()), upstream.url("/post")],
                                        capture_output=True, text=True, timeout=15)
                assert result.returncode == 0, (result.returncode, result.stdout, result.stderr)
                assert upstream.accepted == 1 and len(upstream.requests) == 3, upstream.requests
                assert [request["body_hex"] for request in upstream.requests] == [
                    "owned-雪".encode().hex() + "ff", "owned-雪".encode().hex() + "fffe", ""], upstream.requests
                name = "borrowed-request-deadlines-" + ("HTTPS" if tls else "HTTP")
                record["cases"].append({"name": name, "stdout": result.stdout, "stderr": result.stderr,
                                        "requests": upstream.requests, "upstream_connections": upstream.accepted})
                print("PASS", name, flush=True)
        if args.fetch_binary:
            record["fetch_binary_sha256"] = hashlib.sha256(
                args.fetch_binary.read_bytes()
            ).hexdigest()
            for tls in (False, True):
                upstream = server(tls=tls)
                for path, expected in (
                    ("/fixed", "HTTP 200 bytes: 5\nhello\n"),
                    (
                        "/binary",
                        "HTTP 200 bytes: 256\nBody is not UTF-8; use response.body for bytes.\n",
                    ),
                ):
                    cmd = [
                        str(args.fetch_binary.resolve()),
                        upstream.url(path),
                        str((args.out / "ca.pem").resolve()),
                    ]
                    fetched = subprocess.run(
                        cmd, capture_output=True, text=True, timeout=10
                    )
                    assert fetched.returncode == 0, (
                        fetched.returncode,
                        fetched.stdout,
                        fetched.stderr,
                    )
                    assert fetched.stdout == expected, fetched.stdout
                    name = (
                        "native-fetch-default-deadline-"
                        + ("HTTPS" if tls else "HTTP")
                        + path
                    )
                    record["cases"].append(
                        dict(
                            name=name,
                            returncode=fetched.returncode,
                            stdout=fetched.stdout,
                            stderr=fetched.stderr,
                        )
                    )
                    print("PASS", name, flush=True)
                assert len(upstream.requests) == 2, upstream.requests
        if args.app_binary:
            upstream = server(tls=True)
            with socket.socket() as reservation:
                reservation.bind(("127.0.0.1", 0))
                port = reservation.getsockname()[1]
            app_log = args.out / "native-app.log"
            with app_log.open("w") as log:
                proc = subprocess.Popen(
                    [
                        str(args.app_binary.resolve()),
                        upstream.url("/fixed"),
                        str(port),
                        str((args.out / "ca.pem").resolve()),
                    ],
                    stdout=log,
                    stderr=log,
                )
                try:
                    until = time.monotonic() + 8
                    while True:
                        try:
                            with socket.create_connection(
                                ("127.0.0.1", port), timeout=0.1
                            ):
                                break
                        except OSError:
                            assert proc.poll() is None, app_log.read_text()
                            if time.monotonic() > until:
                                raise TimeoutError("native example listener")
                            time.sleep(0.02)
                    replies = []
                    for _ in range(2):
                        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=4)
                        conn.request("GET", "/upstream")
                        response = conn.getresponse()
                        data = response.read()
                        assert response.status == 200, (response.status, data)
                        replies.append(json.loads(data))
                        conn.close()
                    assert replies == [
                        {"status": 200, "bytes": 5, "reused": False},
                        {"status": 200, "bytes": 5, "reused": True},
                    ], replies
                    assert upstream.accepted == 1
                    proc.send_signal(signal.SIGTERM)
                    assert proc.wait(timeout=5) == 0, app_log.read_text()
                    record["cases"].append(
                        {
                            "name": "native-app-HTTPS-pool",
                            "replies": replies,
                            "upstream_connections": upstream.accepted,
                            "returncode": proc.returncode,
                        }
                    )
                    print("PASS native-app-HTTPS-pool", flush=True)
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()
        if args.external:
            for host in ("www.google.com", "aws.amazon.com"):
                run(
                    "external-" + host,
                    [f"https://{host}/"],
                    body=None,
                    repeats=2,
                    timeout=10000,
                    ca=pathlib.Path("/etc/ssl/cert.pem"),
                )
        record["status"] = "PASS"
    finally:
        for s in servers:
            s.close()
        record["servers"] = [
            {
                "port": s.port,
                "tls": s.tls,
                "accepted": s.accepted,
                "requests": len(s.requests),
                "sni": s.sni,
            }
            for s in servers
        ]
        record["source_sha256"] = {
            str(p.relative_to(ROOT)): hashlib.sha256(p.read_bytes()).hexdigest()
            for folder in ("http_client", "mojo_http/client", "mojo_http/tls", "tests/client")
            for p in (ROOT / folder).rglob("*")
            if p.is_file()
        }
        record["harness_sha256"] = hashlib.sha256(
            pathlib.Path(__file__).read_bytes()
        ).hexdigest()
        (args.out / "results.json").write_text(json.dumps(record, indent=2) + "\n")
    print("PASS outbound wire suite:", len(record["cases"]), "cases")


if __name__ == "__main__":
    main()
