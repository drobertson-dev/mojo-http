#!/usr/bin/env python3
"""Allocation census: heap allocations per request, by protocol.

    pixi run alloc-census                 # every workload, 2000 requests each
    pixi run alloc-census 5000 h2 h2-tls  # REQUESTS [WORKLOAD...]

Builds bench/httparena/server.mojo (one worker) and bench/tools/alloc_census.c,
preloads the second into the first, and for each workload: one connection,
warm-up requests (so pools fill), a snapshot, REQUESTS requests (each answer
checked), a snapshot. The difference over REQUESTS is the cost of a request in
steady state, the connection's setup excluded. Workloads, GET
/baseline2?a=1&b=1 (answered "2"):

    h1          HTTP/1.1, one request at a time
    h1-pipe     HTTP/1.1, 16 pipelined at a time
    h1-async    HTTP/1.1, GET /delay/1 (an async handler that sleeps 1 ms:
                the async profile's shape)
    h2c         HTTP/2 by prior knowledge, one stream at a time
    h2c-32      HTTP/2, 32 streams at a time
    h2-tls      HTTP/2 over TLS, one stream at a time
    h2-tls-32   HTTP/2 over TLS, 32 streams at a time
    grpc        unary gRPC (GetSum) over HTTP/2, one call at a time
    grpc-32     the same, 32 at a time
    h3          HTTP/3, one request at a time (aioquic, the pinned copy
                `pixi run quic-check` installs in build/conformance)
    h3-32       HTTP/3, 32 at a time

and files through `Static` (static-h2's shape: three files in turn, with
`Accept-Encoding: br;q=1, gzip;q=0.8`, two answered from their `.br`
twins), from build/census/static (ARENA_STATIC):

    h1-static, h2-static, h2-static-32, h3-static, h3-static-32

`kgen` counts the Mojo runtime's allocations (every List, String, ByteBuf
and alloc[]), in three sizes: small up to 256 bytes, mid up to 4 KiB, large;
`libc` (macOS only) the malloc family, AWS-LC's and the system's.
ALLOC_CENSUS_TRACE=N prints the stack of every kgen allocation of N bytes or
more after warm-up into the server's log (build/census/server-*.log).
Counters, not timings: the preloaded library slows every allocation.
"""
import json
import os
import platform
import signal
import socket
import ssl
import struct
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "build", "census")
CERT = os.path.join(ROOT, "tests", "tls", "data", "test_ecdsa_cert.pem")
KEY = os.path.join(ROOT, "tests", "tls", "data", "test_ecdsa_key.pem")
PATH = b"/baseline2?a=1&b=1"
WARMUP = 300
STATIC = os.path.join(OUT, "static")
ACCEPT = b"br;q=1, gzip;q=0.8"
GRPC_FIELDS = [(b"content-type", b"application/grpc"), (b"te", b"trailers")]
GRPC_REQUEST = bytes([0, 0, 0, 0, 4, 0x08, 1, 0x10, 2])  # SumRequest{a: 1, b: 2}
GRPC_REPLY = bytes([0, 0, 0, 0, 2, 0x08, 3])  # SumReply{result: 3}


def make_static():
    """Three files (a stylesheet and a script with .br twins, an image
    without), their bytes fixed by a seed. The twins aren't real brotli:
    the server sends them as they are."""
    os.makedirs(STATIC, exist_ok=True)
    x = 7

    def data(n):
        nonlocal x
        out = bytearray(n)
        for i in range(n):
            x = (x * 1103515245 + 12345) & 0x7FFFFFFF
            out[i] = 32 + (x >> 16) % 90
        return bytes(out)

    for name, n in (("style.css", 16384), ("style.css.br", 4100), ("app.js", 50000), ("app.js.br", 12000),
                    ("logo.webp", 30000)):
        path = os.path.join(STATIC, name)
        body = data(n)
        if not os.path.exists(path) or open(path, "rb").read() != body:
            with open(path, "wb") as f:
                f.write(body)


def requests_for(kind):
    """(path, extra fields, the body expected) for each request, in turn."""
    if kind == "baseline":
        return [(PATH, [], b"2")]
    if kind == "delay":
        return [(b"/delay/1", [], b"1")]
    if kind == "grpc":
        return [(b"/benchmark.BenchmarkService/GetSum", GRPC_FIELDS, GRPC_REPLY)]
    out = []
    for name, twin in (("style.css", "style.css.br"), ("logo.webp", "logo.webp"), ("app.js", "app.js.br")):
        with open(os.path.join(STATIC, twin), "rb") as f:
            out.append((b"/static/" + name.encode(), [(b"accept-encoding", ACCEPT)], f.read()))
    return out


def build():
    os.makedirs(OUT, exist_ok=True)
    mac = platform.system() == "Darwin"
    lib = os.path.join(OUT, "alloc_census." + ("dylib" if mac else "so"))
    cmd = ["cc", "-O2", "-std=c11", "-fPIC", os.path.join(ROOT, "bench", "tools", "alloc_census.c"), "-o", lib]
    cmd += ["-dynamiclib", "-undefined", "dynamic_lookup"] if mac else ["-shared", "-ldl"]
    subprocess.run(cmd, check=True)
    prefix = os.environ.get("CONDA_PREFIX")
    if not prefix:
        sys.exit("run through pixi (pixi run alloc-census)")
    server = os.path.join(OUT, "server")
    if not os.environ.get("CENSUS_NO_BUILD"):
        subprocess.run(
            ["mojo", "build", "-I", ROOT, "-Xlinker", "-L" + prefix + "/lib", "-Xlinker", "-lcrypto-awslc",
             "-Xlinker", "-rpath", "-Xlinker", prefix + "/lib",
             os.path.join(ROOT, "bench", "httparena", "server.mojo"), "-o", server],
            check=True)
    return lib, server


class Server:
    def __init__(self, lib, server, mode, port):
        self.report = os.path.join(OUT, f"report-{mode}-{port}.jsonl")
        if os.path.exists(self.report):
            os.unlink(self.report)
        env = dict(os.environ)
        env["DYLD_INSERT_LIBRARIES" if platform.system() == "Darwin" else "LD_PRELOAD"] = lib
        env["ALLOC_CENSUS_REPORT"] = self.report
        env["ARENA_STATIC"] = STATIC
        args = [server, mode, str(port), "1"] + ([CERT, KEY] if mode != "plain" else [])
        self.log = open(os.path.join(OUT, f"server-{mode}-{port}.log"), "w")
        self.p = subprocess.Popen(args, env=env, stdout=self.log, stderr=subprocess.STDOUT)
        self.port = port
        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", port), timeout=0.2).close()
                return
            except OSError:
                time.sleep(0.05)
        raise SystemExit(f"server ({mode}) didn't start; see {self.log.name}")

    def snapshot(self):
        n = self._lines()
        self.p.send_signal(signal.SIGUSR2)
        for _ in range(100):
            time.sleep(0.02)
            if self._lines() > n:
                break
        time.sleep(0.05)
        with open(self.report) as f:
            return json.loads(f.read().splitlines()[-1])

    def _lines(self):
        try:
            with open(self.report) as f:
                return len(f.read().splitlines())
        except FileNotFoundError:
            return 0

    def stop(self):
        self.p.terminate()
        try:
            self.p.wait(5)
        except subprocess.TimeoutExpired:
            self.p.kill()
        self.log.close()


# -- HTTP/1.1 ----------------------------------------------------------------


class H1:
    def __init__(self, port, kind):
        self.s = socket.create_connection(("127.0.0.1", port))
        self.s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.buf = b""
        self.reqs = []
        for path, fields, body in requests_for(kind):
            head = b"GET " + path + b" HTTP/1.1\r\nHost: localhost\r\n"
            head += b"".join(name + b": " + value + b"\r\n" for name, value in fields)
            self.reqs.append((head + b"\r\n", body))
        self.turn = 0

    def run(self, n, depth):
        done = 0
        while done < n:
            k = min(depth, n - done)
            batch = [self.reqs[(self.turn + j) % len(self.reqs)] for j in range(k)]
            self.turn += k
            self.s.sendall(b"".join(r for r, _ in batch))
            for _, body in batch:
                assert self._response() == body
            done += k

    def _response(self):
        while b"\r\n\r\n" not in self.buf:
            self._more()
        head, _, self.buf = self.buf.partition(b"\r\n\r\n")
        lines = head.split(b"\r\n")
        assert lines[0].startswith(b"HTTP/1.1 200"), lines[0]
        length = 0
        for line in lines[1:]:
            name, _, value = line.partition(b":")
            if name.strip().lower() == b"content-length":
                length = int(value)
        while len(self.buf) < length:
            self._more()
        body, self.buf = self.buf[:length], self.buf[length:]
        return body

    def _more(self):
        chunk = self.s.recv(65536)
        if not chunk:
            raise SystemExit("server closed the connection")
        self.buf += chunk


# -- HTTP/2 ------------------------------------------------------------------

DATA, HEADERS, RST, SETTINGS, PING, GOAWAY, WINDOW_UPDATE = 0, 1, 3, 4, 6, 7, 8


def frame(kind, flags, sid, payload=b""):
    return struct.pack(">I", len(payload))[1:] + bytes([kind, flags]) + struct.pack(">I", sid) + payload


class H2:
    def __init__(self, port, tls, kind):
        s = socket.create_connection(("127.0.0.1", port))
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        if tls:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            ctx.load_verify_locations(CERT)
            ctx.set_alpn_protocols(["h2"])
            s = ctx.wrap_socket(s, server_hostname="example.test")
            assert s.selected_alpn_protocol() == "h2", s.selected_alpn_protocol()
        self.s = s
        self.buf = b""
        self.sid = 1
        self.grpc = kind == "grpc"
        # Each request's block, as a client that indexes nothing sends it:
        # :method GET, :scheme, then :path, :authority and the rest as
        # literals (accept-encoding by its static index, 16).
        authority = b"example.test"
        self.reqs = []
        for path, fields, body in requests_for(kind):
            block = bytes([0x83 if self.grpc else 0x82, 0x87 if tls else 0x86, 0x04, len(path)]) + path
            block += bytes([0x01, len(authority)]) + authority
            for name, value in fields:
                if name == b"accept-encoding":
                    block += bytes([0x0F, 0x01, len(value)]) + value
                else:
                    block += bytes([0x00, len(name)]) + name + bytes([len(value)]) + value
            self.reqs.append((block, body))
        self.turn = 0
        s.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + frame(SETTINGS, 0, 0)
                  + frame(WINDOW_UPDATE, 0, 0, struct.pack(">I", (1 << 30))))

    def run(self, n, depth):
        done = 0
        while done < n:
            k = min(depth, n - done)
            want = {}
            out = b""
            for _ in range(k):
                block, expect = self.reqs[self.turn % len(self.reqs)]
                self.turn += 1
                if self.grpc:
                    out += frame(HEADERS, 0x4, self.sid, block)  # END_HEADERS
                    out += frame(DATA, 0x1, self.sid, GRPC_REQUEST)  # END_STREAM
                else:
                    out += frame(HEADERS, 0x5, self.sid, block)  # END_STREAM | END_HEADERS
                want[self.sid] = expect
                self.sid += 2
            self.s.sendall(out)
            body = {}
            while want:
                kind, flags, sid, payload = self._frame()
                if kind == SETTINGS and not flags & 1:
                    self.s.sendall(frame(SETTINGS, 1, 0))
                elif kind == PING and not flags & 1:
                    self.s.sendall(frame(PING, 1, 0, payload))
                elif kind in (GOAWAY, RST):
                    raise SystemExit(f"server sent frame type {kind}: {payload.hex()}")
                elif kind == DATA:
                    body[sid] = body.get(sid, b"") + payload
                if kind in (DATA, HEADERS) and flags & 1:
                    assert body.get(sid) == want.pop(sid), sid
            done += k

    def _frame(self):
        while len(self.buf) < 9:
            self._more()
        n = int.from_bytes(self.buf[:3], "big")
        while len(self.buf) < 9 + n:
            self._more()
        kind, flags = self.buf[3], self.buf[4]
        sid = int.from_bytes(self.buf[5:9], "big") & 0x7FFFFFFF
        payload = self.buf[9:9 + n]
        self.buf = self.buf[9 + n:]
        return kind, flags, sid, payload

    def _more(self):
        chunk = self.s.recv(65536)
        if not chunk:
            raise SystemExit("server closed the connection")
        self.buf += chunk


# -- HTTP/3 ------------------------------------------------------------------

QUIC_PY = os.path.join(ROOT, "build", "conformance", "quicvenv", "bin", "python3")


class H3:
    """aioquic in its own interpreter (`--h3-client` below), driven a line at
    a time: a count and depth in, "ok" back once every answer is checked."""

    def __init__(self, port, kind):
        if not os.path.exists(QUIC_PY):
            raise SystemExit("aioquic isn't installed: run `pixi run quic-check` once")
        self.p = subprocess.Popen([QUIC_PY, "-I", os.path.abspath(__file__), "--h3-client", str(port), kind],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

    def run(self, n, depth):
        self.p.stdin.write(f"{n} {depth}\n")
        self.p.stdin.flush()
        line = self.p.stdout.readline().strip()
        if line != "ok":
            raise SystemExit(f"HTTP/3 client: {line or 'exited'}")


def h3_client(port, kind):
    import asyncio

    from aioquic.asyncio import connect
    from aioquic.asyncio.protocol import QuicConnectionProtocol
    from aioquic.h3.connection import H3_ALPN, H3Connection
    from aioquic.h3.events import DataReceived, HeadersReceived
    from aioquic.quic.configuration import QuicConfiguration

    class Client(QuicConnectionProtocol):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, **kwargs)
            self.http = H3Connection(self._quic)
            self.waiters = {}
            self.bodies = {}

        def quic_event_received(self, event):
            for ev in self.http.handle_event(event):
                if isinstance(ev, DataReceived):
                    self.bodies[ev.stream_id] = self.bodies.get(ev.stream_id, b"") + ev.data
                if isinstance(ev, (HeadersReceived, DataReceived)) and ev.stream_ended:
                    w = self.waiters.pop(ev.stream_id, None)
                    if w is not None:
                        w.set_result(self.bodies.pop(ev.stream_id, b""))

        def send(self, path, fields):
            sid = self._quic.get_next_available_stream_id()
            self.http.send_headers(sid, [(b":method", b"GET"), (b":scheme", b"https"),
                                         (b":authority", b"example.test"), (b":path", path)] + fields, end_stream=True)
            w = asyncio.get_running_loop().create_future()
            self.waiters[sid] = w
            return w

    reqs = requests_for(kind)

    async def main():
        config = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN, server_name="example.test")
        config.load_verify_locations(CERT)
        async with connect("127.0.0.1", port, configuration=config, create_protocol=Client) as c:
            loop = asyncio.get_running_loop()
            while True:
                line = await loop.run_in_executor(None, sys.stdin.readline)
                if not line:
                    return
                n, depth = map(int, line.split())
                done = 0
                while done < n:
                    k = min(depth, n - done)
                    batch = [reqs[(done + j) % len(reqs)] for j in range(k)]
                    waits = [c.send(path, fields) for path, fields, _ in batch]
                    c.transmit()
                    got = await asyncio.wait_for(asyncio.gather(*waits), 10)
                    for (_, _, expect), body in zip(batch, got):
                        assert body == expect, len(body)
                    done += k
                print("ok", flush=True)

    asyncio.run(main())


WORKLOADS = {  # name: server mode, client, requests in flight, request set
    "h1": ("plain", lambda port, kind: H1(port, kind), 1, "baseline"),
    "h1-pipe": ("plain", lambda port, kind: H1(port, kind), 16, "baseline"),
    "h1-async": ("plain", lambda port, kind: H1(port, kind), 1, "delay"),
    "h2c": ("plain", lambda port, kind: H2(port, False, kind), 1, "baseline"),
    "h2c-32": ("plain", lambda port, kind: H2(port, False, kind), 32, "baseline"),
    "grpc": ("plain", lambda port, kind: H2(port, False, kind), 1, "grpc"),
    "grpc-32": ("plain", lambda port, kind: H2(port, False, kind), 32, "grpc"),
    "h2-tls": ("h2", lambda port, kind: H2(port, True, kind), 1, "baseline"),
    "h2-tls-32": ("h2", lambda port, kind: H2(port, True, kind), 32, "baseline"),
    "h3": ("h2", lambda port, kind: H3(port, kind), 1, "baseline"),
    "h3-32": ("h2", lambda port, kind: H3(port, kind), 32, "baseline"),
    "h1-static": ("plain", lambda port, kind: H1(port, kind), 1, "static"),
    "h2-static": ("h2", lambda port, kind: H2(port, True, kind), 1, "static"),
    "h2-static-32": ("h2", lambda port, kind: H2(port, True, kind), 32, "static"),
    "h3-static": ("h2", lambda port, kind: H3(port, kind), 1, "static"),
    "h3-static-32": ("h2", lambda port, kind: H3(port, kind), 32, "static"),
}


def main():
    if len(sys.argv) > 3 and sys.argv[1] == "--h3-client":
        h3_client(int(sys.argv[2]), sys.argv[3])
        return
    n = int(sys.argv[1]) if len(sys.argv) > 1 else 2000
    names = sys.argv[2:] or list(WORKLOADS)
    lib, server = build()
    make_static()
    keys = ["kgen_calls", "kgen_bytes", "kgen_frees", "kgen_small", "kgen_mid", "kgen_large"]
    if platform.system() == "Darwin":
        keys += ["libc_calls", "libc_bytes", "libc_frees"]
    print(f"== allocation census: {n} requests a workload, after {WARMUP} warm-up; per request:")
    print(f"{'workload':<11}" + "".join(f"{k:>12}" for k in keys))
    port = 18700
    results = {}
    for name in names:
        mode, client, depth, kind = WORKLOADS[name]
        port += 1
        srv = Server(lib, server, mode, port)
        try:
            c = client(port, kind)
            c.run(WARMUP, depth)
            a = srv.snapshot()
            c.run(n, depth)
            b = srv.snapshot()
        finally:
            srv.stop()
        per = {k: (b[k] - a[k]) / n for k in keys}
        results[name] = per
        print(f"{name:<11}" + "".join(f"{per[k]:>12.2f}" for k in keys))
    with open(os.path.join(OUT, "census.json"), "w") as f:
        json.dump({"requests": n, "warmup": WARMUP, "per_request": results}, f, indent=1)


if __name__ == "__main__":
    main()
