"""gRPC checks against tests/h2/h2_server.mojo with a real gRPC client
(grpcio, gRPC's C core), messages encoded here: no generated code.

    python3 grpc_check.py PORT [--tls CERT]

GetSum over random pairs, zero (proto3 leaves it out), negative int32s;
an error with a %-encoded message; metadata and a 100 KB echo; an
unrouted method; 200 calls at once on one channel; requests compressed
with gzip and deflate (the server decodes both); a call's deadline as the
server sees it; streaming calls: server (Count), client (Total) and
bidirectional (Chat), and a server stream a client's deadline cuts short.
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

    # Compressed requests: the server takes gzip and deflate (its
    # grpc-accept-encoding says so), and decodes them.
    for name, algo in (("gzip", grpc.Compression.Gzip), ("deflate", grpc.Compression.Deflate)):
        got = sum_reply(get_sum(sum_request(1, 2), timeout=5, compression=algo))
        check("GetSum compressed with %s" % name, got == 3, got)
        text = b"a compressible message, over and over. " * 2500
        reply = echo(text, timeout=5, compression=algo)
        check("Echo: 100 KB compressed with %s, back" % name, reply == text, len(reply))

    deadline = channel.unary_unary("/test.Check/Deadline", request_serializer=raw, response_deserializer=raw)
    left = sum_reply(deadline(b"", timeout=2))
    # The worker's clock is read once a scheduler tick: a few ms of slack.
    check("a deadline of 2 s: the server sees it", 1500 < left <= 2050, left)
    check("no deadline: none", sum_reply(deadline(b"")) == -1)

    def num(n):
        return b"\x08" + varint(n) if n else b""

    count = channel.unary_stream("/test.Check/Count", request_serializer=raw, response_deserializer=raw)
    got = [sum_reply(m) for m in count(num(5), timeout=5)]
    check("server streaming: Count(5) gives 1..5", got == [1, 2, 3, 4, 5], got)
    check("server streaming: Count(0) gives none", list(count(num(0), timeout=5)) == [])
    got = [sum_reply(m) for m in count(num(2000), timeout=10)]
    check("server streaming: Count(2000)", got == list(range(1, 2001)), len(got))

    total = channel.stream_unary("/test.Check/Total", request_serializer=raw, response_deserializer=raw)
    got = sum_reply(total(iter([num(i) for i in range(1, 101)]), timeout=5))
    check("client streaming: Total(1..100)", got == 5050, got)
    got = sum_reply(total(iter([num(i) for i in range(1, 101)]), timeout=5, compression=grpc.Compression.Gzip))
    check("client streaming, gzip: Total(1..100)", got == 5050, got)
    check("client streaming: Total of none", sum_reply(total(iter([]), timeout=5)) == 0)

    chat = channel.stream_stream("/test.Check/Chat", request_serializer=raw, response_deserializer=raw)
    sent = [bytes(random.getrandbits(8) for _ in range(random.randint(0, 3000))) for _ in range(50)]
    got = list(chat(iter(sent), timeout=10))
    check("bidirectional: 50 messages back, in order", got == sent, "%d back" % len(got))
    many = [chat(iter(sent[:10]), timeout=10) for _ in range(20)]
    good = sum(1 for m in many if list(m) == sent[:10])
    check("bidirectional: 20 calls side by side", good == 20, "%d good" % good)

    slow = channel.unary_stream("/test.Check/Slow", request_serializer=raw, response_deserializer=raw)
    got = []
    try:
        for m in slow(num(1), timeout=0.35):
            got.append(sum_reply(m))
        check("a client's deadline cuts a stream short", False, got)
    except grpc.RpcError as e:
        check("a client's deadline cuts a stream short: DEADLINE_EXCEEDED after some",
              e.code() == grpc.StatusCode.DEADLINE_EXCEEDED and 1 <= len(got) <= 4, (e.code(), got))
    got = sum_reply(get_sum(sum_request(20, 22), timeout=5))
    check("and the server goes on", got == 42, got)

    channel.close()
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
