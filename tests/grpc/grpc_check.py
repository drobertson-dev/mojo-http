"""gRPC checks against tests/h2/h2_server.mojo with a real gRPC client
(grpcio, gRPC's C core), messages encoded here: no generated code.

    python3 grpc_check.py PORT [--tls CERT]

GetSum over random pairs, zero (proto3 leaves it out), negative int32s;
an error with a %-encoded message; metadata and a 100 KB echo; an
unrouted method; 200 calls at once on one channel; a client asked to
compress, which the server's grpc-accept-encoding turns to identity.
"""

import random
import sys
from concurrent import futures

import grpc


def varint(n):
    n &= (1 << 64) - 1
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        out.append(b | 0x80 if n else b)
        if not n:
            return bytes(out)


def sum_request(a, b):
    out = b""
    if a:
        out += b"\x08" + varint(a)
    if b:
        out += b"\x10" + varint(b)
    return out


def sum_reply(data):
    if not data:
        return 0
    if data[0] != 0x08:
        raise ValueError("tag %r" % data[0])
    val = shift = 0
    for byte in data[1:]:
        val |= (byte & 0x7F) << shift
        shift += 7
        if not byte & 0x80:
            break
    val &= 0xFFFFFFFF
    return val - (1 << 32) if val >= 1 << 31 else val


def raw(x):
    return x


failed = 0


def check(name, cond, detail=""):
    global failed
    if cond:
        print("ok  ", name)
    else:
        failed += 1
        print("FAIL", name, detail)


def main():
    port = int(sys.argv[1])
    if len(sys.argv) > 3 and sys.argv[2] == "--tls":
        with open(sys.argv[3], "rb") as f:
            creds = grpc.ssl_channel_credentials(root_certificates=f.read())
        channel = grpc.secure_channel(
            "127.0.0.1:%d" % port, creds, options=[("grpc.ssl_target_name_override", "example.test")]
        )
    else:
        channel = grpc.insecure_channel("127.0.0.1:%d" % port)
    get_sum = channel.unary_unary(
        "/benchmark.BenchmarkService/GetSum", request_serializer=raw, response_deserializer=raw
    )
    for _ in range(3):
        a, b = random.randint(100, 999), random.randint(100, 999)
        got = sum_reply(get_sum(sum_request(a, b), timeout=5))
        check("GetSum(%d, %d)" % (a, b), got == a + b, got)
    reply = get_sum(sum_request(0, 0), timeout=5)
    check("GetSum(0, 0): an empty reply", reply == b"", reply)
    check("GetSum(-5, 2)", sum_reply(get_sum(sum_request(-5, 2), timeout=5)) == -3)
    check("GetSum(-2147483648, 0)", sum_reply(get_sum(sum_request(-(1 << 31), 0), timeout=5)) == -(1 << 31))

    fail = channel.unary_unary("/test.Check/Fail", request_serializer=raw, response_deserializer=raw)
    try:
        fail(b"", timeout=5)
        check("Fail: an error", False, "no error")
    except grpc.RpcError as e:
        check("Fail: INVALID_ARGUMENT", e.code() == grpc.StatusCode.INVALID_ARGUMENT, e.code())
        check("Fail: its message, %-decoded", e.details() == "bad input: 100% ünïcode", repr(e.details()))

    echo = channel.unary_unary("/test.Check/Echo", request_serializer=raw, response_deserializer=raw)
    payload = bytes(random.getrandbits(8) for _ in range(100_000))
    reply, call = echo.with_call(payload, metadata=[("x-tag", "tagged")], timeout=5)
    check("Echo: 100 KB back", reply == payload, len(reply))
    seen = dict(call.initial_metadata()).get("x-seen")
    check("Echo: metadata seen", seen == "tagged", seen)

    missing = channel.unary_unary("/test.Check/Missing", request_serializer=raw, response_deserializer=raw)
    try:
        missing(b"", timeout=5)
        check("unrouted method", False, "no error")
    except grpc.RpcError as e:
        check("unrouted method: UNIMPLEMENTED", e.code() == grpc.StatusCode.UNIMPLEMENTED, e.code())

    pairs = [(random.randint(1, 10_000), random.randint(1, 10_000)) for _ in range(200)]
    calls = [get_sum.future(sum_request(a, b), timeout=10) for a, b in pairs]
    good = sum(1 for (a, b), f in zip(pairs, calls) if sum_reply(f.result()) == a + b)
    check("200 calls at once", good == 200, "%d good" % good)

    # The server accepts identity only, and says so (grpc-accept-encoding):
    # a client asked to compress sends it uncompressed.
    got = sum_reply(get_sum(sum_request(1, 2), timeout=5, compression=grpc.Compression.Gzip))
    check("gzip asked for: sent as identity", got == 3, got)

    channel.close()
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
