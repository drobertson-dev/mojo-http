"""Network fuzzing (scripts/net-fuzz.sh): generated and mutated HTTP/1.1,
HTTP/2 and WebSocket conversations sent to a running server, usually an
AddressSanitizer build of tests/h2/h2_server.mojo or tests/ws/ws_server.mojo.

    python3 net_fuzz.py --target h2 --port 18660 --cases 5000 --seed 1

Each case is one connection: a conversation built from the protocol's parts,
some valid, some not (frames on the wrong stream, lengths that lie, settings
out of range, fields a server must refuse), sometimes with its bytes
mutated afterwards, sent in random pieces. Whatever comes back is read and
dropped: the server may answer, reset or close as it likes. Every few cases
a well-formed request on a fresh connection must be answered, or the run
stops: the server died, hung or stopped accepting. Its log says which
(scripts/net-fuzz.sh checks it for AddressSanitizer reports). The last
cases' bytes are kept in --keep for replay (--replay FILE).

Standard library only.
"""

import argparse
import os
import random
import socket
import ssl
import struct
import sys
import time

H2_PREFACE = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

# ------------------------------------------------------------------ bytes


def mutate(rng, b):
    b = bytearray(b)
    for _ in range(rng.randint(1, 4)):
        if not b:
            b += bytes([rng.randrange(256)])
            continue
        op = rng.randrange(7)
        i = rng.randrange(len(b))
        if op == 0:
            b[i] ^= 1 << rng.randrange(8)
        elif op == 1:
            b[i] = rng.choice([0, 1, 0x7F, 0x80, 0xFF, 0x0D, 0x0A, 0x20, 0x3A])
        elif op == 2:
            del b[i:i + rng.randint(1, 16)]
        elif op == 3:
            b[i:i] = bytes(rng.randrange(256) for _ in range(rng.randint(1, 8)))
        elif op == 4:
            k = rng.randint(1, min(64, len(b) - i))
            b[i:i] = b[i:i + k]
        elif op == 5:
            del b[i:]
        else:
            for j in range(i, min(len(b), i + rng.randint(1, 8))):
                b[j] = rng.randrange(256)
    return bytes(b)


# ------------------------------------------------------------------ HTTP/1.1

H1_PATHS = ["/", "/t/body", "/a/count", "/a/echo", "/a/parts", "/a/later", "/a/fail", "/a/fail-mid",
            "/a/declared", "/missing", "/a/ws", "/echo", "/plain", "/info", "/count"]


def h1_request(rng, fault):
    """One request; each part goes wrong with probability `fault`."""
    def bad():
        return rng.random() < fault
    method = rng.choice(["CONNECT", "G\x00T", "get", "PATCH "]) if bad() else rng.choice(["GET", "GET", "POST", "PUT", "HEAD", "OPTIONS", "DELETE"])
    path = (rng.choice(["*", "http://h/x", "/%zz", "/a b", "/\x7f", "/" + "x" * rng.randint(0, 9000)]) if bad()
            else rng.choice(H1_PATHS) + rng.choice(["", "", "?a=1&b=2", "?x"]))
    version = rng.choice(["HTTP/1.0", "HTTP/2.0", "HTTP/1.10", "HTTP/1.1 ", "http/1.1"]) if bad() else rng.choice(["HTTP/1.1"] * 9 + ["HTTP/1.0"])
    lines = [f"{method} {path} {version}"]
    if not bad():
        lines.append("Host: h")
    if bad():
        lines.append("Host: second")
    body = b""
    style = rng.randrange(6)
    if style == 1:
        body = rng.randbytes(rng.randint(0, 3000))
        n = rng.choice([0, len(body) + 5, -1, 2 ** 64, 99999999999, "1, 2"]) if bad() else len(body)
        lines.append(f"Content-Length: {n}")
    elif style == 2:
        chunks = []
        for _ in range(rng.randint(0, 5)):
            data = rng.randbytes(rng.randint(0, 300))
            size = rng.randint(0, 400) if bad() else len(data)
            ext = rng.choice([";;;", " ; x", "\t", ";a=\"b"]) if bad() else rng.choice(["", "", ";a=b"])
            chunks.append(f"{size:x}{ext}\r\n".encode() + data + b"\r\n")
        trailer = rng.choice(["Content-Length: 5\r\n", " folded\r\n", "x" * 20000 + "\r\n"]) if bad() else rng.choice(["", "X-T: 1\r\n"])
        body = b"".join(chunks) + b"0\r\n" + trailer.encode() + b"\r\n"
        lines.append(rng.choice(["Transfer-Encoding: gzip, chunked", "Transfer-Encoding: chunked, gzip"]) if bad()
                     else rng.choice(["Transfer-Encoding: chunked", "transfer-encoding: CHUNKED"]))
        if bad():
            lines.append("Content-Length: 3")
    elif style == 3:
        lines += ["Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Version: 13",
                  "Sec-WebSocket-Key: " + (rng.choice(["short", ""]) if bad() else "dGhlIHNhbXBsZSBub25jZQ==")]
    elif style == 4:
        lines.append("Expect: " + (rng.choice(["nonsense", ""]) if bad() else "100-continue"))
        lines.append("Content-Length: 4")
        body = b"abcd"
    for _ in range(rng.randint(0, 6)):
        if bad():
            lines.append(rng.choice(["Bad Name: v", "X:Y: z", ": v", "X-A: \x01", "X-Long: " + "x" * 9000, "NoColon"]))
        else:
            lines.append(rng.choice(["X-A: v", "Cookie: a=1; b=2", "Connection: keep-alive", "Accept-Encoding: gzip, br",
                                     "X-Pad:  padded ", "X-Latin: caf\xe9", "Connection: close"]))
    if bad() and rng.random() < 0.3:
        lines += [f"X-{i}: {i}" for i in range(rng.randint(90, 130))]
    head = "\r\n".join(lines).encode("latin-1") + b"\r\n\r\n"
    return head + body


def h1_case(rng):
    fault = rng.choice([0.0, 0.02, 0.02, 0.1, 0.4])
    out = b"".join(h1_request(rng, fault) for _ in range(rng.randint(1, 4)))
    return mutate(rng, out) if rng.random() < fault else out


def h1_health(port, tls):
    s = connect(port, tls, b"http/1.1")
    try:
        s.sendall(b"GET /plain HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n")
        got = read_all(s, 5.0)
        return got.startswith(b"HTTP/1.1 ")
    finally:
        s.close()


# ------------------------------------------------------------------ HTTP/2

DATA, HEADERS, PRIORITY, RST_STREAM, SETTINGS, PUSH_PROMISE, PING, GOAWAY, WINDOW_UPDATE, CONTINUATION = range(10)


def frame(kind, flags, stream, payload, length=None):
    n = len(payload) if length is None else length
    return struct.pack(">I", n)[1:] + bytes([kind & 0xFF, flags & 0xFF]) + struct.pack(">I", stream & 0xFFFFFFFF) + payload


def hpack_int(value, prefix, flags):
    mask = (1 << prefix) - 1
    if value < mask:
        return bytes([flags | value])
    out = [flags | mask]
    value -= mask
    while value >= 128:
        out.append((value & 127) | 128)
        value >>= 7
    out.append(value)
    return bytes(out)


def hpack_literal(name, value, rng):
    kind = rng.choice([0x00, 0x10, 0x40])  # without indexing, never indexed, incremental
    return (hpack_int(0, 6 if kind == 0x40 else 4, kind) + hpack_int(len(name), 7, 0) + name
            + hpack_int(len(value), 7, 0) + value)


def header_block(rng, path, method, fault):
    def bad():
        return rng.random() < fault
    fields = [(b":method", method), (b":scheme", b"http"), (b":path", path), (b":authority", b"h")]
    if bad():
        rng.shuffle(fields)  # a pseudo-header after a regular one, maybe
    if bad():
        fields.pop(rng.randrange(len(fields)))
    if bad():
        fields.append((b":path", b"/again"))
    for _ in range(rng.randint(0, 5)):
        if bad():
            fields.append(rng.choice([
                (b"te", b"gzip"), (b"connection", b"keep-alive"), (b"Upper", b"x"), (b"content-length", b"-1"),
                (b"", b"empty name"), (b":unknown", b"1"), (b"x-ctl", b"a\r\nb"), (b"x-long", b"v" * rng.randint(0, 20000)),
            ]))
        else:
            fields.append(rng.choice([
                (b"content-type", b"application/grpc"), (b"te", b"trailers"), (b"cookie", b"a=1"), (b"cookie", b"b=2"),
                (b"x-tag", b"t" * rng.randint(0, 20)), (b"accept-encoding", b"gzip, br"), (b"user-agent", b"fuzz"),
            ]))
    static = {(b":method", b"GET"): 2, (b":method", b"POST"): 3, (b":path", b"/"): 4, (b":scheme", b"http"): 6,
              (b"accept-encoding", b"gzip, deflate"): 16}
    out = b""
    for name, value in fields:
        if bad() and rng.random() < 0.3:
            # Another static index (61 the last), or past it into the empty dynamic table.
            out += hpack_int(rng.choice([2, 3, 4, 5, 7, 8, 61, 62, 0, 200]), 7, 0x80)
        elif (name, value) in static and rng.random() < 0.5:
            out += hpack_int(static[(name, value)], 7, 0x80)
        else:
            out += hpack_literal(name, value, rng)
    if bad():
        out = hpack_int(rng.choice([0, 100, 4096, 5000]), 5, 0x20) + out  # a size update
    if bad():
        out = mutate(rng, out)
    return out


def settings_payload(rng, fault):
    out = b""
    for _ in range(rng.randint(0, 6)):
        if rng.random() < fault:
            ident = rng.choice([1, 2, 3, 4, 5, 6, 8, 9, 0, 0xFFFF])
            value = rng.choice([0, 1, 2, 16383, 2 ** 24, 2 ** 31 - 1, 2 ** 31, 2 ** 32 - 1, rng.randrange(2 ** 32)])
        else:
            ident, value = rng.choice([(1, 0), (1, 4096), (1, 100), (2, 0), (3, 1), (3, 100), (4, 0), (4, 65535),
                                       (4, 2 ** 31 - 1), (4, 10), (5, 16384), (5, 2 ** 24 - 1), (6, 100), (6, 0x10000), (8, 1)])
        out += struct.pack(">HI", ident, value)
    if rng.random() < fault * 0.2:
        out += b"\x00"  # not a multiple of 6
    return out


H2_PATHS = [b"/", b"/t/body", b"/a/t/stream", b"/a/count", b"/a/slow-count", b"/a/echo", b"/a/duplex",
            b"/a/parts", b"/a/later", b"/a/fail", b"/a/fail-mid", b"/a/declared", b"/a/declared-edges",
            b"/a/ws", b"/benchmark.BenchmarkService/GetSum", b"/test.Check/Echo", b"/test.Check/Fail", b"/x?q=1"]


def h2_case(rng):
    fault = rng.choice([0.0, 0.02, 0.02, 0.1, 0.4])

    def bad():
        return rng.random() < fault
    out = [mutate(rng, H2_PREFACE) if bad() and rng.random() < 0.1 else H2_PREFACE]
    out.append(frame(SETTINGS, 0, 0, settings_payload(rng, fault)))
    sid = 1
    open_streams = []
    for _ in range(rng.randint(1, 14)):
        roll = rng.random()
        if roll < 0.35:
            path = rng.choice(H2_PATHS)
            method = rng.choice([b"CONNECT", b"get", b""]) if bad() else rng.choice([b"GET", b"GET", b"POST", b"POST", b"HEAD"])
            block = header_block(rng, path, method, fault)
            end_stream = rng.random() < 0.4
            stream = rng.choice([0, sid - 2, sid + 1, 2 ** 31 - 1]) if bad() else sid
            sid += 2
            flags = (0x1 if end_stream else 0)
            payload = block
            if rng.random() < 0.1:
                flags |= 0x20  # PRIORITY
                dep = rng.choice([stream, 3]) if bad() else rng.choice([0, 1])
                payload = struct.pack(">IB", (dep & 0x7FFFFFFF) | (rng.random() < 0.5) << 31, 15) + payload
            if rng.random() < 0.1:
                flags |= 0x8  # PADDED
                pad = rng.randint(0, 30)
                payload = bytes([255 if bad() else pad]) + payload + b"\x00" * pad
            if rng.random() < 0.2 and len(block) > 2:
                cut = rng.randrange(1, len(block))
                out.append(frame(HEADERS, flags, stream, payload[:len(payload) - (len(block) - cut)]))
                if bad():
                    out.append(frame(rng.choice([DATA, PING, HEADERS]), 0, stream, b"\x00" * 8))  # inside the block
                out.append(frame(CONTINUATION, 0 if bad() else 0x4, stream + 2 if bad() else stream, block[cut:]))
            else:
                out.append(frame(HEADERS, flags | 0x4, stream, payload))
            if not end_stream:
                open_streams.append(stream)
        elif roll < 0.6 and open_streams:
            stream = rng.choice(open_streams)
            data = rng.randbytes(rng.choice([0, 1, 5, 100, 1000, 16384] + ([16385, 70000] if bad() else [])))
            flags = 0x1 if rng.random() < 0.5 else 0
            if rng.random() < 0.1:
                flags |= 0x8
                pad = rng.randint(0, 20)
                data = bytes([min(255, pad + len(data) + 5) if bad() else pad]) + data + b"\x00" * pad
            if rng.random() < 0.2:
                data = b"\x00\x00\x00\x00\x04\x08\x01\x10\x02"  # a gRPC message
            out.append(frame(DATA, flags, 0 if bad() else stream, data))
            if flags & 1:
                open_streams.remove(stream)
        elif roll < 0.66:
            out.append(frame(SETTINGS, 0x1 if rng.random() < 0.3 else 0, 1 if bad() else 0,
                             settings_payload(rng, fault) if rng.random() < 0.8 else b""))
        elif roll < 0.73:
            inc = rng.choice([0, 2 ** 31 - 1, 2 ** 31]) if bad() else rng.choice([1, 65535, 1 << 20, rng.randrange(1, 2 ** 20)])
            target = rng.choice([0] + open_streams + [sid + 10])
            out.append(frame(WINDOW_UPDATE, 0, target, struct.pack(">I", inc & 0xFFFFFFFF)[: 3 if bad() else 4]))
        elif roll < 0.78:
            out.append(frame(PING, 0x1 if rng.random() < 0.2 else 0, 1 if bad() else 0,
                             rng.randbytes(rng.choice([0, 7, 9]) if bad() else 8)))
        elif roll < 0.82:
            target = rng.choice(open_streams + [sid, sid + 100]) if not bad() else 0
            dep = target if bad() else rng.choice([0, 1])
            out.append(frame(PRIORITY, 0, target, struct.pack(">IB", dep & 0xFFFFFFFF, 7)[: 4 if bad() else 5]))
        elif roll < 0.87 and open_streams:
            target = rng.choice(open_streams)
            out.append(frame(RST_STREAM, 0, 0 if bad() else target, struct.pack(">I", rng.choice([0, 8, 2 ** 32 - 1]))))
            open_streams.remove(target)
        elif roll < 0.89:
            out.append(frame(GOAWAY, 0, 0, struct.pack(">II", rng.randrange(2 ** 31), rng.choice([0, 1, 2])) + b"debug"))
        elif roll < 0.92:
            out.append(frame(rng.randrange(10, 256), rng.randrange(256), rng.randrange(8), rng.randbytes(rng.randint(0, 40))))
        elif bad():
            choice = rng.randrange(3)
            if choice == 0:
                out.append(frame(PUSH_PROMISE, 0x4, 1, struct.pack(">I", 2) + b"\x82"))
            elif choice == 1:
                out.append(frame(CONTINUATION, 0x4, rng.choice([1, sid, 0]), b"\x82"))
            else:
                # A length that lies, or a frame past the default 16384.
                kind = rng.choice([DATA, HEADERS, SETTINGS, PING, WINDOW_UPDATE])
                out.append(frame(kind, 0, rng.choice([0, 1]), rng.randbytes(rng.randint(0, 20)),
                                 length=rng.choice([0, 1, 16385, 2 ** 24 - 1, rng.randrange(100)])))
    raw = b"".join(out)
    if bad():
        head = len(out[0])
        raw = raw[:head] + mutate(rng, raw[head:])
    return raw


def h2_health(port, tls):
    s = connect(port, tls, b"h2")
    try:
        block = hpack_int(2, 7, 0x80) + hpack_int(6, 7, 0x80) + hpack_int(4, 7, 0x80) + hpack_literal(b":authority", b"h", random.Random(0))
        s.sendall(H2_PREFACE + frame(SETTINGS, 0, 0, b"") + frame(HEADERS, 0x5, 1, block))
        buf = b""
        deadline = time.time() + 5.0
        while time.time() < deadline:
            s.settimeout(max(0.01, deadline - time.time()))
            try:
                chunk = s.recv(65536)
            except socket.timeout:
                break
            if not chunk:
                break
            buf += chunk
            at = 0
            while at + 9 <= len(buf):
                n = int.from_bytes(buf[at:at + 3], "big")
                if buf[at + 3] == HEADERS and int.from_bytes(buf[at + 5:at + 9], "big") & 0x7FFFFFFF == 1:
                    return True
                at += 9 + n
        return False
    finally:
        s.close()


# ------------------------------------------------------------------ WebSocket

WS_PATHS = ["/echo", "/proto", "/pinger", "/big-send", "/goodbye", "/count", "/fail", "/info", "/hold"]


def ws_frame(rng, opcode, payload, fin=True, masked=True, rsv=0, length=None):
    first = (0x80 if fin else 0) | (rsv << 4) | (opcode & 0x0F)
    n = len(payload) if length is None else length
    mask_bit = 0x80 if masked else 0
    if n < 126 and rng.random() < 0.95:
        head = bytes([first, mask_bit | n])
    elif n < 65536 and rng.random() < 0.9:
        head = bytes([first, mask_bit | 126]) + struct.pack(">H", n)
    else:
        head = bytes([first, mask_bit | 127]) + struct.pack(">Q", n)
    if masked:
        key = rng.randbytes(4)
        body = bytes(c ^ key[i & 3] for i, c in enumerate(payload))
        return head + key + body
    return head + payload


def ws_case(rng):
    path = rng.choice(WS_PATHS)
    head = (f"GET {path} HTTP/1.1\r\nHost: h\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n"
            + ("Sec-WebSocket-Protocol: chat, superchat\r\n" if rng.random() < 0.3 else "") + "\r\n").encode()
    frames = []
    for _ in range(rng.randint(1, 12)):
        roll = rng.random()
        masked = rng.random() < 0.95
        if roll < 0.3:
            text = rng.choice(["hello", "ünïcode", "x" * rng.randint(0, 70000), ""]).encode()
            if rng.random() < 0.1:
                text += b"\xc3"  # cut UTF-8
            frames.append(ws_frame(rng, 1, text, masked=masked))
        elif roll < 0.45:
            frames.append(ws_frame(rng, 2, rng.randbytes(rng.choice([0, 1, 125, 126, 65535, 65536])), masked=masked))
        elif roll < 0.6:
            # A fragmented message: text split mid-character, a control frame between.
            msg = "αβγ".encode() * rng.randint(1, 50)
            cut = rng.randrange(len(msg) + 1)
            frames.append(ws_frame(rng, 1, msg[:cut], fin=False, masked=masked))
            if rng.random() < 0.4:
                frames.append(ws_frame(rng, 9, b"mid"))
            frames.append(ws_frame(rng, 0 if rng.random() < 0.9 else 1, msg[cut:], fin=rng.random() < 0.9))
        elif roll < 0.7:
            frames.append(ws_frame(rng, rng.choice([9, 10]), rng.randbytes(rng.choice([0, 4, 125, 126])), fin=rng.random() < 0.9))
        elif roll < 0.8:
            code = rng.choice([1000, 1001, 1002, 1005, 1006, 1015, 999, 3000, 4999, 5000, 65535])
            reason = rng.choice([b"", b"bye", b"\xff\xfe", b"r" * 124])
            payload = struct.pack(">H", code) + reason if rng.random() < 0.9 else b"\x03"
            frames.append(ws_frame(rng, 8, payload))
        elif roll < 0.88:
            frames.append(ws_frame(rng, rng.choice([3, 4, 5, 6, 7, 11, 12, 15]), b"?", masked=masked))
        elif roll < 0.94:
            frames.append(ws_frame(rng, 1, b"rsv", rsv=rng.randint(1, 7)))
        else:
            frames.append(ws_frame(rng, rng.choice([1, 2]), b"short", length=rng.choice([2 ** 63 - 1, 2 ** 63, 2 ** 32, 1000])))
    raw = b"".join(frames)
    if rng.random() < 0.2:
        raw = mutate(rng, raw)
    return head + raw


def ws_health(port, tls):
    s = connect(port, tls, b"http/1.1")
    try:
        s.sendall(b"GET /plain HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n")
        return read_all(s, 5.0).startswith(b"HTTP/1.1 ")
    finally:
        s.close()


# ------------------------------------------------------------------ driver


def connect(port, tls, alpn):
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    if tls:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        ctx.set_alpn_protocols([alpn.decode()])
        s = ctx.wrap_socket(s, server_hostname="localhost")
    return s


def read_all(s, timeout):
    buf = b""
    deadline = time.time() + timeout
    while time.time() < deadline:
        s.settimeout(max(0.01, deadline - time.time()))
        try:
            chunk = s.recv(65536)
        except (socket.timeout, ssl.SSLError, OSError):
            break
        if not chunk:
            break
        buf += chunk
    return buf


def send_case(port, tls, alpn, raw, rng):
    try:
        s = connect(port, tls, alpn)
    except (OSError, ssl.SSLError):
        return False
    try:
        at = 0
        while at < len(raw):
            k = len(raw) - at if rng.random() < 0.5 else rng.randint(1, 600)
            s.sendall(raw[at:at + k])
            at += k
            if rng.random() < 0.05:
                time.sleep(0.002)
        got = read_all(s, rng.choice([0.02, 0.05, 0.2]))
    except (OSError, ssl.SSLError):
        got = b""  # the server closed or reset first: fine
    finally:
        if rng.random() < 0.3:
            try:  # end with a reset rather than a FIN
                s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            except OSError:
                pass
        s.close()
    return got


def tally(target, got, counts):
    """What came back, by kind: how deep the cases reach."""
    if target in ("h1", "ws"):
        at = 0
        while True:
            k = got.find(b"HTTP/1.1 ", at)
            if k < 0:
                break
            key = got[k + 9:k + 12].decode("latin-1")
            counts[key] = counts.get(key, 0) + 1
            at = k + 12
        if target == "ws" and b"HTTP/1.1 101" in got:
            body = got[got.find(b"\r\n\r\n") + 4:]
            i = 0
            while i + 2 <= len(body):
                op = body[i] & 0x0F
                n = body[i + 1] & 0x7F
                i += 2
                if n == 126:
                    n = int.from_bytes(body[i:i + 2], "big"); i += 2
                elif n == 127:
                    n = int.from_bytes(body[i:i + 8], "big"); i += 8
                key = {1: "text", 2: "binary", 8: "close", 9: "ping", 10: "pong"}.get(op, f"op{op}")
                if op == 8 and n >= 2:
                    key = f"close {int.from_bytes(body[i:i + 2], 'big')}"
                counts[key] = counts.get(key, 0) + 1
                i += n
    else:
        at = 0
        while at + 9 <= len(got):
            n = int.from_bytes(got[at:at + 3], "big")
            kind = got[at + 3]
            key = {0: "DATA", 1: "HEADERS", 3: "RST_STREAM", 4: "SETTINGS", 6: "PING", 7: "GOAWAY", 8: "WINDOW_UPDATE"}.get(kind, f"type{kind}")
            if kind in (3, 7) and at + 9 + 4 <= len(got):
                off = at + 9 + (4 if kind == 7 else 0)
                key += f" {int.from_bytes(got[off:off + 4], 'big')}"
            counts[key] = counts.get(key, 0) + 1
            at += 9 + n


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--target", choices=["h1", "h2", "ws"], required=True)
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--cases", type=int, default=2000)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--tls", action="store_true")
    ap.add_argument("--keep", default="")
    ap.add_argument("--replay", default="")
    ap.add_argument("--stats", action="store_true", help="count what came back, by kind")
    args = ap.parse_args()
    make, health, alpn = {"h1": (h1_case, h1_health, b"http/1.1"), "h2": (h2_case, h2_health, b"h2"),
                          "ws": (ws_case, ws_health, b"http/1.1")}[args.target]
    rng = random.Random(args.seed)
    if args.replay:
        raw = open(args.replay, "rb").read()
        send_case(args.port, args.tls, alpn, raw, rng)
        print("replayed; healthy:", health(args.port, args.tls))
        return
    if not health(args.port, args.tls):
        print("FAIL: the server doesn't answer before the first case")
        sys.exit(1)
    recent = []
    counts = {}
    start = time.time()
    for i in range(args.cases):
        raw = make(rng)
        recent.append(raw)
        recent = recent[-25:]
        tally(args.target, send_case(args.port, args.tls, alpn, raw, rng), counts)
        if i % 25 == 24 or i == args.cases - 1:
            if not health(args.port, args.tls):
                print(f"FAIL {args.target}{' over TLS' if args.tls else ''}: no answer after case {i} (seed {args.seed})")
                if args.keep:
                    os.makedirs(args.keep, exist_ok=True)
                    for k, r in enumerate(recent):
                        with open(os.path.join(args.keep, f"{args.target}-{i - len(recent) + 1 + k}.bin"), "wb") as f:
                            f.write(r)
                    print(f"the last {len(recent)} cases are in {args.keep}")
                sys.exit(1)
    print(f"ok   {args.target}{' over TLS' if args.tls else ''}: {args.cases} cases, seed {args.seed}, {time.time() - start:.0f} s")
    if args.stats:
        print("     answers: " + ", ".join(f"{k} {v}" for k, v in sorted(counts.items(), key=lambda kv: -kv[1])[:24]))


if __name__ == "__main__":
    main()
