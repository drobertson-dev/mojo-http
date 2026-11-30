"""gRPC checks against tests/h2/h2_server.mojo with a real gRPC client
(grpcio, gRPC's C core), messages encoded here: no generated code.

    python3 grpc_check.py PORT [--tls CERT]

GetSum over random pairs, zero (proto3 leaves it out), negative int32s;
an error with a %-encoded message; metadata and a 100 KB echo; an
unrouted method; 200 calls at once on one channel; requests compressed
with gzip and deflate (the server decodes both); a call's deadline as the
server sees it; streaming calls: server (Count), client (Total) and
bidirectional (Chat), a server stream whose first message is larger than
the client's window and is followed by a pause (Burst), and a server
stream a client's deadline cuts short.
Then, through curl (HTTP/2 in cleartext, if curl is there), the replies'
coding as sent: as the request came, as a handler asks, none. And the
server keeping a call's deadline itself (curl sends `grpc-timeout` and
has no deadline of its own): a unary call and a stream that would run
for five seconds are answered DEADLINE_EXCEEDED when their time is up,
and their handlers stopped there.
"""

import gzip
import random
import shutil
import subprocess
import sys
import tempfile
import time
import zlib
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

    # A first message a little larger than the client's window (gRPC's is
    # 4 MiB), nothing for 2.5 s, which is longer than the server's write
    # timeout, then another: the window stopped the first on its way, the
    # client took it all, and the stream is still there for the second.
    # And a reader that leaves a larger one waiting half a second.
    if len(sys.argv) > 3 and sys.argv[2] == "--tls":
        wide = grpc.secure_channel(
            "127.0.0.1:%d" % port,
            creds,
            options=[("grpc.ssl_target_name_override", "example.test"), ("grpc.max_receive_message_length", -1)],
        )
    else:
        wide = grpc.insecure_channel("127.0.0.1:%d" % port, options=[("grpc.max_receive_message_length", -1)])
    burst = wide.unary_stream("/test.Check/Burst", request_serializer=raw, response_deserializer=raw)
    try:
        got = [len(m) for m in burst(num(4_200_000), timeout=15)]
        check("server streaming: a message past the window, then quiet", got == [4_200_005, 2], got)
    except grpc.RpcError as e:
        check("server streaming: a message past the window, then quiet", False, (e.code(), e.details()))
    try:
        replies = burst(num(8_400_000), timeout=15)
        time.sleep(0.5)
        got = [len(m) for m in replies]
        check("server streaming: a slow reader of a message past the window", got == [8_400_005, 2], got)
    except grpc.RpcError as e:
        check("server streaming: a slow reader of a message past the window", False, (e.code(), e.details()))
    wide.close()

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

    sleep = channel.unary_unary("/test.Check/Sleep", request_serializer=raw, response_deserializer=raw)
    try:
        sleep(b"\x08" + varint(5000), timeout=0.3)
        check("Sleep(5 s) with 0.3 s", False, "no error")
    except grpc.RpcError as e:
        check("Sleep(5 s) with 0.3 s: DEADLINE_EXCEEDED", e.code() == grpc.StatusCode.DEADLINE_EXCEEDED, e.code())
    check("Sleep(20 ms) with 5 s: answered", sleep(b"\x08" + varint(20), timeout=5) == b"\x08\x01")

    channel.close()
    if len(sys.argv) <= 2 and shutil.which("curl"):
        raw_replies(port)
        deadlines(port)
    sys.exit(1 if failed else 0)


def curl_call(port, path, body, fields):
    """A gRPC call through curl: the response's fields and body as sent."""
    with tempfile.NamedTemporaryFile(suffix=".bin") as f:
        f.write(body)
        f.flush()
        args = ["curl", "-s", "--http2-prior-knowledge", "-X", "POST", "--data-binary", "@" + f.name,
                "-H", "content-type: application/grpc", "-H", "te: trailers", "-D", "-", "-o", f.name + ".out"]
        for k, v in fields:
            args += ["-H", "%s: %s" % (k, v)]
        head = subprocess.run(args + ["http://127.0.0.1:%d%s" % (port, path)], capture_output=True, timeout=10).stdout
        with open(f.name + ".out", "rb") as o:
            data = o.read()
    got = {}
    for line in head.decode("latin-1").split("\r\n"):
        if ":" in line:
            k, v = line.split(":", 1)
            got[k.strip().lower()] = v.strip()
    return got, data


def frame(flag, data):
    return bytes([flag]) + len(data).to_bytes(4, "big") + data


def raw_replies(port):
    text = b"a compressible message, over and over. " * 200
    for name, code, decode in (("gzip", gzip.compress, gzip.decompress), ("deflate", zlib.compress, zlib.decompress)):
        fields, data = curl_call(port, "/test.Check/Echo", frame(1, code(text)),
                                 [("grpc-encoding", name), ("grpc-accept-encoding", "gzip,deflate")])
        ok = fields.get("grpc-encoding") == name and data[:1] == b"\x01" and decode(data[5:]) == text
        check("a %s-coded request's reply comes %s-coded (flag 1)" % (name, name), ok, (fields.get("grpc-encoding"), data[:6]))
    fields, data = curl_call(port, "/test.Check/Echo", frame(0, text), [("grpc-accept-encoding", "gzip"), ("x-compress", "gzip")])
    check("an uncoded request, the handler asking for gzip: coded",
          fields.get("grpc-encoding") == "gzip" and data[:1] == b"\x01" and gzip.decompress(data[5:]) == text, data[:6])
    fields, data = curl_call(port, "/test.Check/Echo", frame(1, gzip.compress(text)),
                             [("grpc-encoding", "gzip"), ("grpc-accept-encoding", "identity")])
    check("a client that takes no coding back: the reply as it is",
          "grpc-encoding" not in fields and data == frame(0, text), data[:6])
    fields, data = curl_call(port, "/test.Check/Echo", frame(0, b"short"), [("grpc-accept-encoding", "gzip"), ("x-compress", "gzip")])
    check("a reply under 64 bytes: flag 0, though gzip was chosen", data == frame(0, b"short"), data)
    # What the reply's HEADERS carry: a client that mentions compression is told
    # what the server decodes; one that doesn't isn't. Neither gets a
    # content-length: the reply ends with its trailers, as its stream does.
    check("a client that says what it decodes is told what the server does",
          fields.get("grpc-accept-encoding") == "identity,deflate,gzip" and "content-length" not in fields
          and fields.get("grpc-status") == "0", fields)
    fields, data = curl_call(port, "/test.Check/Echo", frame(0, b"short"), [])
    check("one that mentions no coding gets the status, the type and the message",
          "grpc-accept-encoding" not in fields and "content-length" not in fields
          and fields.get("content-type") == "application/grpc" and fields.get("grpc-status") == "0"
          and data == frame(0, b"short"), fields)



def fields_of(data):
    """A message's varint fields, by number."""
    out = {}
    i = 0
    while i < len(data):
        tag = data[i]
        i += 1
        val = shift = 0
        while True:
            b = data[i]
            i += 1
            val |= (b & 0x7F) << shift
            shift += 7
            if not b & 0x80:
                break
        out[tag >> 3] = val
    return out


def stops(port):
    """What became of the server's sleeping calls: slept through, woken
    early, and how long the last one woken had slept (ms)."""
    _, data = curl_call(port, "/test.Check/Stops", frame(0, b""), [])
    got = fields_of(data[5:])
    return got.get(1, 0), got.get(2, 0), got.get(3, 0)


def messages(data):
    out = []
    while len(data) >= 5:
        n = int.from_bytes(data[1:5], "big")
        out.append(data[5 : 5 + n])
        data = data[5 + n :]
    return out


def deadlines(port):
    """The server keeps a call's deadline: curl only sends `grpc-timeout`."""
    before = stops(port)
    start = time.monotonic()
    fields, data = curl_call(port, "/test.Check/Sleep", frame(0, b"\x08" + varint(5000)), [("grpc-timeout", "300m")])
    took = time.monotonic() - start
    check("a unary call past its deadline: DEADLINE_EXCEEDED, and no message",
          fields.get("grpc-status") == "4" and data == b"", (fields, data))
    check("... when its time was up, not when its handler would have ended", 0.25 <= took < 2.5, took)
    after = stops(port)
    check("... and its handler was stopped there", after[1] == before[1] + 1 and 250 <= after[2] < 2500, (before, after))

    fields, data = curl_call(port, "/test.Check/Sleep", frame(0, b"\x08" + varint(50)), [("grpc-timeout", "5S")])
    check("a call within its deadline: answered", fields.get("grpc-status") == "0" and data == frame(0, b"\x08\x01"), (fields, data))
    check("... its handler left to finish", stops(port)[0] == after[0] + 1, stops(port))

    before = stops(port)
    start = time.monotonic()
    fields, data = curl_call(port, "/test.Check/Drip", frame(0, b""), [("grpc-timeout", "350m")])
    took = time.monotonic() - start
    got = messages(data)
    check("a stream past its deadline: what it had sent, then DEADLINE_EXCEEDED in the trailers",
          fields.get("grpc-status") == "4" and 2 <= len(got) <= 5 and got[0] == b"\x08\x01", (fields, got))
    check("... when its time was up", 0.3 <= took < 2.5, took)
    after = stops(port)
    check("... and its handler was stopped there", after[1] == before[1] + 1, (before, after))

    fields, data = curl_call(port, "/test.Check/Sleep", frame(0, b"\x08" + varint(30)), [])
    check("a call with no deadline: answered", fields.get("grpc-status") == "0" and data == frame(0, b"\x08\x01"), (fields, data))


if __name__ == "__main__":
    main()
