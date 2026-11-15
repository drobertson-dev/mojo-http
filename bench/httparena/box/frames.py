#!/usr/bin/env python3
"""N requests on one prior-knowledge HTTP/2 connection; print every frame the server sends.
  frames.py PORT N grpc|get PATH"""
import socket, struct, sys
port = int(sys.argv[1]); n = int(sys.argv[2]); mode = sys.argv[3]; path = sys.argv[4]
NAMES = {0: "DATA", 1: "HEADERS", 3: "RST", 4: "SETTINGS", 6: "PING", 7: "GOAWAY", 8: "WINDOW_UPDATE"}
def frame(t, flags, sid, payload=b""):
    return struct.pack(">I", len(payload))[1:] + bytes([t, flags]) + struct.pack(">I", sid) + payload
def lit(name, value):
    return b"\x00" + bytes([len(name)]) + name + bytes([len(value)]) + value
body = bytes.fromhex("000000000408011002")
if mode == "grpc":
    hdr = b"\x83\x86" + lit(b":path", path.encode()) + lit(b":authority", b"localhost") + lit(b"content-type", b"application/grpc") + lit(b"te", b"trailers")
else:
    hdr = b"\x82\x86" + lit(b":path", path.encode()) + lit(b":authority", b"localhost")
s = socket.create_connection(("127.0.0.1", port)); s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
out = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + frame(4, 0, 0)
for i in range(n):
    sid = 1 + 2 * i
    out += (frame(1, 4, sid, hdr) + frame(0, 1, sid, body)) if mode == "grpc" else frame(1, 5, sid, hdr)
s.sendall(out)
s.settimeout(1.0); buf = b""; reads = []
try:
    while True:
        d = s.recv(1 << 20)
        if not d: break
        reads.append(len(d)); buf += d
except socket.timeout:
    pass
print("reads:", reads[:20], "total", len(buf))
i = 0; kinds = {}
while i + 9 <= len(buf):
    ln = int.from_bytes(buf[i:i+3], "big"); t = buf[i+3]; fl = buf[i+4]; sid = int.from_bytes(buf[i+5:i+9], "big") & 0x7fffffff
    p = buf[i+9:i+9+ln]
    kinds[NAMES.get(t, t)] = kinds.get(NAMES.get(t, t), 0) + 1
    print(f"{NAMES.get(t, t):14} len={ln:6} flags={fl:#04x} stream={sid:3}  {p.hex() if ln <= 90 else p[:24].hex() + '...'}")
    i += 9 + ln
print("frames:", kinds)
