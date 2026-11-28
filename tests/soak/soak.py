"""Soak: sustained mixed traffic against tests/soak/soak_server.mojo, with
memory and descriptor sampling, then a graceful shutdown with requests in
flight. Run through scripts/soak.sh.

    python3 soak.py SERVER_BINARY PROFILE SECONDS [--threads N]

Profiles: `http1` (cleartext HTTP/1.1) and `h2tls` (TLS: HTTP/2 through
ALPN, plus HTTP/1.1 over TLS). Every response is checked; behaviours that
break connections on purpose (resets, aborted reads) count their own
failures separately. The run fails on any unexpected error, a server that
doesn't exit cleanly, open connections at the end, descriptors not given
back, or memory still growing in the second half of the run.
"""

import base64
import hashlib
import http.client
import json
import os
import random
import re
import socket
import ssl
import struct
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(ROOT, "tests", "h2"))
import h2_check  # noqa: E402  (its Client: raw HTTP/2 frames)
from hyperframe.frame import DataFrame, RstStreamFrame  # noqa: E402

DATA = os.path.join(ROOT, "tests", "h2", "data", "rfc7541.txt")
CERT = os.path.join(ROOT, "tests", "tls", "data", "test_ecdsa_cert.pem")
KEY = os.path.join(ROOT, "tests", "tls", "data", "test_ecdsa_key.pem")
BIG = 1 << 20
BIG_BODY = bytes(i % 251 for i in range(64 * 1024)) * 16


class Unexpected(Exception):
    pass


def expect(cond, what):
    if not cond:
        raise Unexpected(what)


class Run:
    def __init__(self, port, tls):
        self.port, self.tls = port, tls
        self.stop = threading.Event()
        self.lock = threading.Lock()
        self.ok, self.expected, self.unexpected = {}, {}, {}
        self.samples = []
        with open(DATA, "rb") as f:
            self.file = f.read()

    def count(self, table, name, msg=None):
        with self.lock:
            table[name] = table.get(name, 0) + 1
            if msg is not None and table is self.unexpected and table[name] <= 3:
                print("  unexpected %s: %s" % (name, msg), flush=True)

    # -- connections ------------------------------------------------------

    def ctx(self, alpn):
        c = ssl.create_default_context(cafile=CERT)
        c.check_hostname = False
        c.set_alpn_protocols([alpn])
        return c

    def h1(self):
        if self.tls:
            return http.client.HTTPSConnection("127.0.0.1", self.port, timeout=10, context=self.ctx("http/1.1"))
        return http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)

    def raw(self, alpn="http/1.1"):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=10)
        if self.tls:
            s = self.ctx(alpn).wrap_socket(s, server_hostname="example.test")
        return s


def body_sum(data):
    return "%d %d 0" % (len(data), sum(data) & 0xFFFFFFFF)


# -- HTTP/1.1 behaviours ----------------------------------------------------


def keepalive(run):
    c = run.h1()
    try:
        for _ in range(random.randint(5, 30)):
            k = random.random()
            if k < 0.35:
                c.request("GET", "/hello")
                r = c.getresponse()
                expect(r.status == 200 and r.read() == b"Hello, World!", "hello")
            elif k < 0.5:
                n = random.randint(1, 10**6)
                c.request("GET", "/users/%d" % n)
                r = c.getresponse()
                expect(r.read() == b"user %d" % n, "user")
            elif k < 0.65:
                body = os.urandom(random.randint(0, 20000))
                c.request("POST", "/echo", body=body)
                r = c.getresponse()
                expect(r.status == 200 and r.read() == body, "echo")
            elif k < 0.8:
                c.request("GET", "/s/rfc7541.txt")
                r = c.getresponse()
                expect(r.status == 200 and r.read() == run.file, "static")
            elif k < 0.9:
                a = random.randint(0, len(run.file) - 2)
                b = random.randint(a, len(run.file) - 1)
                c.request("GET", "/s/rfc7541.txt", headers={"Range": "bytes=%d-%d" % (a, b)})
                r = c.getresponse()
                expect(r.status == 206 and r.read() == run.file[a : b + 1], "range")
            elif k < 0.95:
                c.request("GET", "/stream")
                r = c.getresponse()
                expect(r.read() == b"".join(b"piece %d\n" % i for i in range(20)), "stream")
            else:
                c.request("GET", "/fail")
                r = c.getresponse()
                expect(r.status == 500, "fail status %d" % r.status)
                r.read()
                c.close()
                c = run.h1()
    finally:
        c.close()


def churn(run):
    c = run.h1()
    c.request("GET", "/hello", headers={"Connection": "close"})
    r = c.getresponse()
    expect(r.status == 200 and r.read() == b"Hello, World!", "churn")
    c.close()


def uploads(run):
    c = run.h1()
    try:
        body = os.urandom(random.randint(100_000, 2_000_000))
        if random.random() < 0.5:
            c.request("POST", "/upload", body=body)
        else:
            def pieces():
                for i in range(0, len(body), 50_000):
                    yield body[i : i + 50_000]

            c.request("POST", "/upload", body=pieces(), encode_chunked=True)
        r = c.getresponse()
        expect(r.status == 200 and r.read().decode() == body_sum(body), "upload")
    finally:
        c.close()


def pipelined(run):
    s = run.raw()
    try:
        n = random.randint(2, 12)
        s.sendall(b"GET /hello HTTP/1.1\r\nHost: t\r\n\r\n" * (n - 1) + b"GET /hello HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
        data = b""
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            data += chunk
        expect(data.count(b"HTTP/1.1 200 OK") == n and data.count(b"Hello, World!") == n, "pipelined")
    finally:
        s.close()


def slow_reader(run):
    """Reads the 1 MiB download slowly; sometimes leaves halfway."""
    s = run.raw()
    leave = random.random() < 0.4
    try:
        s.sendall(b"GET /big HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
        got, t0 = 0, time.time()
        while time.time() - t0 < 8:
            chunk = s.recv(16384)
            if not chunk:
                break
            got += len(chunk)
            if leave and got > BIG // 2:
                run.count(run.expected, "slow_reader_left")
                return
            time.sleep(0.002)
        expect(got > BIG, "slow read got %d" % got)
    finally:
        if leave and not run.tls:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        s.close()


def slow_writer(run):
    s = run.raw()
    try:
        body = os.urandom(30_000)
        s.sendall(b"POST /upload HTTP/1.1\r\nHost: t\r\nConnection: close\r\nContent-Length: %d\r\n\r\n" % len(body))
        for i in range(0, len(body), 3000):
            s.sendall(body[i : i + 3000])
            time.sleep(0.02)
        data = b""
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            data += chunk
        expect(data.endswith(body_sum(body).encode()), "slow writer")
    finally:
        s.close()


def reset(run):
    """Breaks a connection at a random point: mid-head, mid-body, or while
    the response is coming."""
    s = run.raw()
    k = random.random()
    try:
        if k < 0.3:
            s.sendall(b"GET /hel")
        elif k < 0.6:
            s.sendall(b"POST /upload HTTP/1.1\r\nHost: t\r\nContent-Length: 100000\r\n\r\n" + os.urandom(5000))
        else:
            s.sendall(b"GET /big HTTP/1.1\r\nHost: t\r\n\r\n")
            s.recv(4096)
        if not run.tls:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        run.count(run.expected, "reset")
    finally:
        s.close()


def malformed(run):
    s = run.raw()
    try:
        s.sendall(random.choice([b"BLAH\r\n\r\n", b"GET / HTTP/9.9\r\n\r\n", b"GET /\x01 HTTP/1.1\r\nHost: t\r\n\r\n"]))
        data = s.recv(4096)
        expect(data.startswith(b"HTTP/1.1 4") or data.startswith(b"HTTP/1.1 5"), "malformed got %r" % data[:30])
    finally:
        s.close()


# -- WebSockets (both profiles) ---------------------------------------------


class WsClient:
    """A minimal RFC 6455 client over `run.raw()` (TLS in the h2tls profile)."""

    def __init__(self, run):
        self.s = run.raw()
        key = base64.b64encode(os.urandom(16)).decode()
        self.s.sendall(
            (
                "GET /ws HTTP/1.1\r\nHost: t\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n" % key
            ).encode()
        )
        self.buf = b""
        while b"\r\n\r\n" not in self.buf:
            d = self.s.recv(65536)
            if not d:
                raise Unexpected("websocket handshake: closed")
            self.buf += d
        head, self.buf = self.buf.split(b"\r\n\r\n", 1)
        want = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest())
        expect(head.startswith(b"HTTP/1.1 101 ") and want in head, "websocket handshake: %r" % head[:60])

    def send(self, op, payload=b"", fin=True):
        m = os.urandom(4)
        n = len(payload)
        if n < 126:
            h = bytes([(0x80 if fin else 0) | op, 0x80 | n])
        elif n < 65536:
            h = bytes([(0x80 if fin else 0) | op, 0x80 | 126]) + struct.pack("!H", n)
        else:
            h = bytes([(0x80 if fin else 0) | op, 0x80 | 127]) + struct.pack("!Q", n)
        mask = (m * (n // 4 + 1))[:n]
        self.s.sendall(h + m + bytes(a ^ b for a, b in zip(payload, mask)))

    def frame(self):
        def need(n):
            while len(self.buf) < n:
                d = self.s.recv(65536)
                if not d:
                    raise Unexpected("websocket: closed early")
                self.buf += d

        need(2)
        op, n, h = self.buf[0] & 15, self.buf[1] & 127, 2
        if n == 126:
            need(4)
            n, h = struct.unpack("!H", self.buf[2:4])[0], 4
        elif n == 127:
            need(10)
            n, h = struct.unpack("!Q", self.buf[2:10])[0], 10
        need(h + n)
        p, self.buf = self.buf[h : h + n], self.buf[h + n :]
        return op, p

    def close(self, code=1000):
        self.send(8, struct.pack("!H", code))
        while True:
            op, p = self.frame()
            if op == 8:
                expect(p[:2] == struct.pack("!H", code), "websocket close echo %r" % p)
                break
        self.s.settimeout(5)
        expect(self.s.recv(10) == b"", "websocket: the server kept the connection")
        self.s.close()


def websocket(run):
    """An echo session: messages of random kinds and sizes (some
    fragmented), pings between them, then a clean close; sometimes the
    client just goes away instead."""
    ws = WsClient(run)
    try:
        for _ in range(random.randint(1, 30)):
            size = random.choice([0, 1, 125, 126, 4000, 70000])
            text = random.random() < 0.5
            payload = (b"t" * size) if text else os.urandom(size)
            op = 1 if text else 2
            if size > 1000 and random.random() < 0.3:
                ws.send(op, payload[: size // 2], fin=False)
                ws.send(9, b"mid")
                ws.send(0, payload[size // 2 :])
                expect(ws.frame() == (10, b"mid"), "websocket pong")
            else:
                ws.send(op, payload)
            got = ws.frame()
            expect(got == (op, payload), "websocket echo of %d bytes: op %d, %d bytes" % (size, got[0], len(got[1])))
        if random.random() < 0.15:
            run.count(run.expected, "websocket_abandoned")
            return  # no close frame: the server sees the connection end
        ws.close()
    finally:
        ws.s.close()


# -- HTTP/2 behaviours (TLS profile) ----------------------------------------


def h2_mix(run):
    c = h2_check.Client(run.port, True)
    try:
        sid = 1
        for _ in range(random.randint(3, 15)):
            k = random.random()
            if k < 0.4:
                ids = [sid + 2 * i for i in range(10)]
                sid += 20
                c.send(*[c.headers(i, "/hello") for i in ids])
                got = c.responses(ids, timeout=10)
                expect(len(got) == 10 and all(v == 200 for v in got.values()), "h2 multiplexed %r" % got)
            elif k < 0.55:
                r = h2_check.get(c, sid, "/s/rfc7541.txt")
                sid += 2
                expect(r["status"] == 200 and r["body"] == run.file, "h2 static")
            elif k < 0.75:
                body = os.urandom(random.randint(10_000, 400_000))
                c.send(c.headers(sid, "/upload", "POST", end=False))
                h2_check.upload(c, sid, body)
                r = c.response(sid, timeout=10)
                sid += 2
                expect(r["status"] == 200 and r["body"].decode() == body_sum(body), "h2 upload")
            elif k < 0.85:
                r = h2_check.get(c, sid, "/stream")
                sid += 2
                expect(r["body"] == b"".join(b"piece %d\n" % i for i in range(20)), "h2 stream")
            elif k < 0.93:
                # Reset a download partway.
                c.send(c.headers(sid, "/big"))
                c.until(lambda f: isinstance(f, DataFrame) and f.stream_id == sid)
                c.send(RstStreamFrame(sid, 8))
                sid += 2
                run.count(run.expected, "h2_reset")
            else:
                r = h2_check.get(c, sid, "/slow?ms=20")
                sid += 2
                expect(r["body"] == b"slept", "h2 slow")
        expect(c.goaway is None, "h2 goaway %r" % c.goaway)
    finally:
        c.close()


HTTP1 = [(keepalive, 30), (churn, 12), (uploads, 8), (pipelined, 8), (slow_reader, 5), (slow_writer, 4), (reset, 6), (malformed, 3), (websocket, 8)]
H2TLS = [(h2_mix, 40), (keepalive, 20), (churn, 8), (uploads, 5), (slow_reader, 4), (reset, 4), (websocket, 6)]


def client(run, behaviours):
    names = [b for b, _ in behaviours]
    weights = [w for _, w in behaviours]
    while not run.stop.is_set():
        b = random.choices(names, weights)[0]
        try:
            b(run)
            run.count(run.ok, b.__name__)
        except Unexpected as e:
            run.count(run.unexpected, b.__name__, str(e))
        except (OSError, http.client.HTTPException, h2_check.Closed, AssertionError) as e:
            if b in (reset, slow_reader):
                run.count(run.expected, b.__name__ + "_error")
            else:
                run.count(run.unexpected, b.__name__, repr(e))


# -- sampling ---------------------------------------------------------------


def rss_kb(pid):
    out = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return int(out) if out else 0


def fds(pid):
    if os.path.isdir("/proc/%d/fd" % pid):
        return len(os.listdir("/proc/%d/fd" % pid))
    out = subprocess.run(["lsof", "-n", "-P", "-p", str(pid)], capture_output=True, text=True).stdout
    return max(0, len(out.splitlines()) - 1)


def main():
    binary, profile, seconds = sys.argv[1], sys.argv[2], int(sys.argv[3])
    threads = int(sys.argv[sys.argv.index("--threads") + 1]) if "--threads" in sys.argv else 20
    tls = profile == "h2tls"
    out = os.path.join(ROOT, "build", "soak")
    os.makedirs(out, exist_ok=True)
    drain_file = os.path.join(out, profile + ".drain")  # the server drains when it appears
    if os.path.exists(drain_file):
        os.remove(drain_file)
    args = [binary, "0", "2", drain_file, str(seconds + 120)] + ([CERT, KEY] if tls else [])
    server = subprocess.Popen(args, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=os.environ.copy())
    line = server.stdout.readline()
    m = re.match(r"READY (\d+)", line)
    if not m:
        print("server did not start:", line, server.stdout.read())
        return 1
    run = Run(int(m.group(1)), tls)
    lines = []
    reader = threading.Thread(target=lambda: lines.extend(server.stdout), daemon=True)
    reader.start()
    time.sleep(0.3)
    base_fds = fds(server.pid)
    workers = [threading.Thread(target=client, args=(run, H2TLS if tls else HTTP1), daemon=True) for _ in range(threads)]
    t0 = time.time()
    for w in workers:
        w.start()
    while time.time() - t0 < seconds:
        time.sleep(0.5)
        run.samples.append((time.time() - t0, rss_kb(server.pid), fds(server.pid)))
    run.stop.set()
    for w in workers:
        w.join(timeout=30)
    time.sleep(1.5)  # lingering closes end within LINGER_NS (1 s)
    idle_fds = fds(server.pid)
    # Work still in progress when the server drains must finish.
    finals = []
    sent = [threading.Event() for _ in range(4)]

    def in_flight(k):
        try:
            c = run.h1()
            c.request("GET", "/slow?ms=1500")
            sent[k].set()
            r = c.getresponse()
            finals.append((r.status, r.read(), r.getheader("Connection")))
        except Exception as e:  # noqa: BLE001
            finals.append(("error", repr(e), None))

    drained = [threading.Thread(target=in_flight, args=(k,)) for k in range(4)]
    for d in drained:
        d.start()
    # And an open WebSocket: the drain closes it with 1001.
    ws_final = []
    try:
        open_ws = WsClient(run)
        open_ws.send(1, b"before")
        expect(open_ws.frame() == (1, b"before"), "websocket before the drain")
    except Exception as e:  # noqa: BLE001
        open_ws = None
        ws_final.append(repr(e))
    # Drain once the four requests are sent and inside their 1.5 s sleeps:
    # they finish during the drain. (A request whose bytes reached the
    # socket is served even if its handler hadn't started.)
    for e in sent:
        e.wait(timeout=10)
    time.sleep(0.3)
    open(drain_file, "w").close()
    if open_ws is not None:
        try:
            while True:
                op, p = open_ws.frame()
                if op == 8:
                    ws_final.append(struct.unpack("!H", p[:2])[0])
                    open_ws.send(8, p[:2])
                    break
        except Exception as e:  # noqa: BLE001
            ws_final.append(repr(e))
        open_ws.s.close()
    for d in drained:
        d.join(timeout=15)
    try:
        code = server.wait(timeout=20)
    except subprocess.TimeoutExpired:
        server.kill()
        code = "timeout"
    reader.join(timeout=5)
    final = next((l for l in lines if l.startswith("FINAL")), "")
    stats = dict(re.findall(r"(\w+)=(-?\d+)", final))

    third = max(1, len(run.samples) // 3)
    mid = max(s[1] for s in run.samples[third : 2 * third]) if run.samples else 0
    end = max(s[1] for s in run.samples[2 * third :]) if run.samples else 0
    peak = max(s[1] for s in run.samples) if run.samples else 0
    problems = []
    if run.unexpected:
        problems.append("unexpected errors: %r" % run.unexpected)
    if code != 0:
        problems.append("server exit %r" % code)
    if stats.get("connections") != "0":
        problems.append("connections at the end: %r" % stats.get("connections"))
    if end > mid * 1.25 + 16 * 1024:
        problems.append("RSS still growing: %d kB mid-run, %d kB at the end" % (mid, end))
    if idle_fds > base_fds + 4:
        problems.append("descriptors: %d before, %d idle after the load" % (base_fds, idle_fds))
    if len(finals) != 4 or any(f[0] != 200 or f[1] != b"slept" or (f[2] or "").lower() != "close" for f in finals):
        problems.append("requests in flight at shutdown: %r" % finals)
    if ws_final != [1001]:
        problems.append("websocket open at shutdown: %r" % ws_final)
    summary = {
        "profile": profile,
        "seconds": seconds,
        "threads": threads,
        "ok": run.ok,
        "expected_failures": run.expected,
        "unexpected": run.unexpected,
        "server_final": stats,
        "rss_kb": {"peak": peak, "middle_third_max": mid, "last_third_max": end},
        "fds": {"before": base_fds, "after_load": idle_fds},
        "in_flight_at_shutdown": [str(f[0]) for f in finals],
        "problems": problems,
    }
    os.remove(drain_file)
    with open(os.path.join(out, profile + ".json"), "w") as f:
        json.dump(summary, f, indent=2)
    total = sum(run.ok.values())
    print(
        "%-6s %s: %d behaviours ok (%s), %d expected failures, requests=%s 2xx=%s aborted=%s, RSS peak %d kB (mid %d, end %d), fds %d -> %d"
        % (
            "ok" if not problems else "FAIL",
            profile,
            total,
            ", ".join("%s %d" % kv for kv in sorted(run.ok.items())),
            sum(run.expected.values()),
            stats.get("requests"),
            stats.get("2xx"),
            stats.get("aborted"),
            peak,
            mid,
            end,
            base_fds,
            idle_fds,
        ),
        flush=True,
    )
    for p in problems:
        print("       " + p, flush=True)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
