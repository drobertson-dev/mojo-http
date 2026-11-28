"""The bindings tools/proto_to_mojo.py generates, against protobuf's own:
kitchen.proto's service served by tests/grpc/codegen/kitchen_server.mojo
(the generated Mojo), called with the Python that grpcio-tools generates
from the same file (scripts/grpc-codegen-check.sh makes both).

    python kitchen_check.py PORT STUBS_DIR

Echo parses each message with the generated Mojo and writes it again:
what comes back must equal what went, for every kind of field at its
edges, presence kept (optional, oneof, messages), maps, a message inside
itself, and 300 messages made at random. Then the wire's other forms: a
packed field sent unpacked and the reverse, a field the schema doesn't
have (kept), bytes that aren't a message, text that isn't UTF-8, and
nesting too deep (refused: INTERNAL). Then each kind of method: a status
with its message, a server stream, a client stream, both at once, and a
call cut by its deadline.
"""

import random
import struct
import sys

import grpc

port = int(sys.argv[1])
sys.path.insert(0, sys.argv[2])
import kitchen_pb2 as pb  # noqa: E402
import kitchen_pb2_grpc as rpc  # noqa: E402

failed = 0
passed = 0


def check(name, ok, got=None):
    global failed, passed
    if ok:
        passed += 1
        print("ok  ", name)
    else:
        failed += 1
        print("FAIL", name, "" if got is None else ": %r" % (got,))


def same(a, b):
    return a.SerializeToString(deterministic=True) == b.SerializeToString(deterministic=True)


def varint(n):
    n &= (1 << 64) - 1
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        out.append(b | 0x80 if n else b)
        if not n:
            return bytes(out)


def tag(field, wire):
    return varint((field << 3) | wire)


def nested(depth):
    """A Nested chain `depth` deep, each with two more beside it."""
    n = pb.Everything.Nested(depth=depth, kind=pb.Everything.Nested.KIND_BRANCH if depth else pb.Everything.Nested.KIND_LEAF)
    if depth:
        n.child.CopyFrom(nested(depth - 1))
        n.more.add(depth=-depth)
        n.more.add()
    return n


def edges():
    e = pb.Everything(
        i32=-(1 << 31), i64=-(1 << 63), u32=(1 << 32) - 1, u64=(1 << 64) - 1, s32=-(1 << 31), s64=-(1 << 63),
        f32=(1 << 32) - 1, f64=(1 << 64) - 1, sf32=-(1 << 31), sf64=-(1 << 63), flag=True,
        text="héllo, wörld \U0001F600", blob=bytes(range(256)), dbl=-0.0, flt=3.5, color=pb.COLOR_BLUE,
        inner=pb.Inner(label="in", weight=-7),
        ri32=[0, -1, 1, (1 << 31) - 1, -(1 << 31)], rs64=[0, -1, (1 << 63) - 1, -(1 << 63)], rf32=[0, 1, (1 << 32) - 1],
        rdbl=[0.0, -0.0, 1.5e300, float("inf"), float("-inf")], rflag=[True, False, True], rtext=["", "a", "ünï"],
        rblob=[b"", b"\x00", b"\xff\xfe"], rinner=[pb.Inner(), pb.Inner(label="x"), pb.Inner(weight=1 << 40)],
        rcolor=[pb.COLOR_RED, pb.COLOR_UNSPECIFIED, pb.COLOR_BLUE], maybe=0, maybe_text="",
        counts={"a": 1, "": 0, "neg": -5}, by_id={-5: pb.Inner(label="five"), 0: pb.Inner()}, labels={"k": "v", "": ""},
        tree=nested(5), rflt=[1.5, -2.25, 0.0], ru64=[0, 1, (1 << 64) - 1], rsf64=[-1, 0, 1 << 62],
        absolute=pb.Inner(), kind=pb.Everything.Nested.KIND_BRANCH, **{"in": 37},
    )
    e.number = 0  # a oneof member at its default is still the one set
    return e


def at_random(rng):
    e = pb.Everything()
    pick = lambda: rng.random() < 0.4  # noqa: E731
    if pick():
        e.i32 = rng.randint(-(1 << 31), (1 << 31) - 1)
    if pick():
        e.i64 = rng.randint(-(1 << 63), (1 << 63) - 1)
    if pick():
        e.u32 = rng.getrandbits(32)
    if pick():
        e.u64 = rng.getrandbits(64)
    if pick():
        e.s32 = rng.randint(-(1 << 31), (1 << 31) - 1)
    if pick():
        e.s64 = rng.randint(-(1 << 63), (1 << 63) - 1)
    if pick():
        e.f32 = rng.getrandbits(32)
    if pick():
        e.f64 = rng.getrandbits(64)
    if pick():
        e.sf32 = rng.randint(-(1 << 31), (1 << 31) - 1)
    if pick():
        e.sf64 = rng.randint(-(1 << 63), (1 << 63) - 1)
    if pick():
        e.flag = True
    if pick():
        e.text = "".join(chr(rng.choice([rng.randint(32, 126), rng.randint(0xA0, 0x2FF), 0x1F600])) for _ in range(rng.randint(0, 40)))
    if pick():
        e.blob = rng.randbytes(rng.randint(0, 300))
    if pick():
        e.dbl = struct.unpack("<d", rng.randbytes(8))[0]
    if pick():
        e.flt = struct.unpack("<f", rng.randbytes(4))[0]
    if pick():
        e.color = rng.choice([0, 1, 2, 77])  # (an open enum takes a number it doesn't name)
    if pick():
        e.inner.label = "i" * rng.randint(0, 5)
        e.inner.weight = rng.randint(-(1 << 40), 1 << 40)
    e.ri32.extend(rng.randint(-(1 << 31), (1 << 31) - 1) for _ in range(rng.randint(0, 6)))
    e.rs64.extend(rng.randint(-(1 << 63), (1 << 63) - 1) for _ in range(rng.randint(0, 6)))
    e.rf32.extend(rng.getrandbits(32) for _ in range(rng.randint(0, 6)))
    e.rdbl.extend(rng.uniform(-1e9, 1e9) for _ in range(rng.randint(0, 6)))
    e.rflag.extend(rng.random() < 0.5 for _ in range(rng.randint(0, 6)))
    e.rtext.extend("t%d" % rng.randint(0, 99) for _ in range(rng.randint(0, 4)))
    e.rblob.extend(rng.randbytes(rng.randint(0, 9)) for _ in range(rng.randint(0, 4)))
    for _ in range(rng.randint(0, 3)):
        e.rinner.add(label="r", weight=rng.randint(-9, 9))
    e.rcolor.extend(rng.choice([0, 1, 2]) for _ in range(rng.randint(0, 5)))
    if pick():
        e.maybe = rng.choice([0, 1, -1])
    if pick():
        e.maybe_text = rng.choice(["", "set"])
    which = rng.randint(0, 3)
    if which == 1:
        e.name = rng.choice(["", "named"])
    elif which == 2:
        e.number = rng.choice([0, 9])
    elif which == 3:
        e.boxed.label = "boxed"
    for _ in range(rng.randint(0, 4)):
        e.counts["k%d" % rng.randint(0, 9)] = rng.randint(-99, 99)
    for _ in range(rng.randint(0, 3)):
        e.by_id[rng.randint(-9, 9)].label = "id"
    for _ in range(rng.randint(0, 3)):
        e.labels["l%d" % rng.randint(0, 9)] = "v" * rng.randint(0, 3)
    if pick():
        e.tree.CopyFrom(nested(rng.randint(0, 4)))
    e.rflt.extend(float(rng.randint(-100, 100)) / 4 for _ in range(rng.randint(0, 5)))
    if pick():
        setattr(e, "in", rng.getrandbits(32))
    e.ru64.extend(rng.getrandbits(64) for _ in range(rng.randint(0, 5)))
    e.rsf64.extend(rng.randint(-(1 << 63), (1 << 63) - 1) for _ in range(rng.randint(0, 5)))
    if pick():
        e.kind = rng.choice([0, 1])
    return e


def main():
    channel = grpc.insecure_channel("127.0.0.1:%d" % port)
    stub = rpc.KitchenStub(channel)

    reply = stub.Echo(pb.Everything(), timeout=5)
    check("Echo: an empty message", same(reply, pb.Everything()) and reply.ByteSize() == 0, reply)
    e = edges()
    reply = stub.Echo(e, timeout=5)
    check("Echo: every kind of field, at its edges", same(reply, e), reply)
    check("... an optional field set to its default is still set", reply.HasField("maybe") and reply.HasField("maybe_text"))
    check("... a oneof's member set to its default is the one set", reply.WhichOneof("choice") == "number")
    check("... a message field set, though empty", reply.HasField("absolute") and not pb.Everything().HasField("absolute"))
    check("... minus zero", struct.pack("<d", reply.dbl) == struct.pack("<d", -0.0))
    check("... a message inside itself, five deep", reply.tree.child.child.child.child.child.depth == 0 and len(reply.tree.more) == 2)
    check("... a field named for a Mojo keyword", getattr(reply, "in") == 37)
    nan = pb.Everything(dbl=float("nan"), flt=float("nan"), rdbl=[float("nan")])
    check("Echo: NaN", same(stub.Echo(nan, timeout=5), nan))
    for member, value in (("name", ""), ("name", "n"), ("number", 5)):
        m = pb.Everything(**{member: value})
        got = stub.Echo(m, timeout=5)
        check("Echo: oneof %s=%r" % (member, value), got.WhichOneof("choice") == member and same(got, m), got)
    m = pb.Everything(boxed=pb.Inner())
    got = stub.Echo(m, timeout=5)
    check("Echo: oneof boxed, an empty message", got.WhichOneof("choice") == "boxed" and same(got, m), got)

    rng = random.Random(20261119)
    bad = None
    for i in range(300):
        m = at_random(rng)
        got = stub.Echo(m, timeout=5)
        if not same(got, m):
            bad = (i, m, got)
            break
    check("Echo: 300 messages made at random", bad is None, bad)
    big = pb.Everything(blob=rng.randbytes(1 << 19), ri32=range(50000), rtext=["s%d" % i for i in range(10000)])
    check("Echo: half a megabyte of bytes, 50,000 numbers, 10,000 strings", same(stub.Echo(big, timeout=20), big))
    try:
        stub.Echo(pb.Everything(blob=bytes(3 << 20)), timeout=20)
        check("a message past what the server reads whole", False, "answered")
    except grpc.RpcError as err:
        check("a message past what the server reads whole: RESOURCE_EXHAUSTED",
              err.code() == grpc.StatusCode.RESOURCE_EXHAUSTED, (err.code(), err.details()))

    raw = channel.unary_unary("/kitchen.v1.Kitchen/Echo", request_serializer=lambda b: b, response_deserializer=lambda b: b)
    got = pb.Everything.FromString(raw(b"".join(tag(18, 0) + varint(v) for v in (7, -3, 0)), timeout=5))
    check("a packed field sent unpacked: read", list(got.ri32) == [7, -3, 0], got)
    got = pb.Everything.FromString(raw(tag(36, 2) + varint(8) + struct.pack("<ff", 1.5, -2.5), timeout=5))
    check("an unpacked field sent packed: read", list(got.rflt) == [1.5, -2.5], got)
    sent = tag(1, 0) + varint(5) + tag(1000, 0) + varint(77) + tag(1001, 2) + varint(3) + b"abc" + tag(1, 2) + varint(1) + b"x"
    back = raw(sent, timeout=5)
    check("fields the schema doesn't have, and one of the wrong kind: kept",
          tag(1000, 0) + varint(77) in back and tag(1001, 2) + varint(3) + b"abc" in back and tag(1, 2) + varint(1) + b"x" in back
          and pb.Everything.FromString(back).i32 == 5, back)
    twice = tag(17, 2) + varint(3) + tag(1, 2) + varint(1) + b"a" + tag(17, 2) + varint(2) + tag(2, 0) + varint(8)
    got = pb.Everything.FromString(raw(twice, timeout=5))
    check("a message field met twice: merged", got.inner.label == "a" and got.inner.weight == 4, got)
    first = tag(31, 2) + varint(3) + tag(1, 2) + varint(1) + b"a"
    again = tag(31, 2) + varint(2) + tag(2, 0) + varint(8)
    got = pb.Everything.FromString(raw(first + again, timeout=5))
    check("a oneof's message member met twice: merged", got.boxed.label == "a" and got.boxed.weight == 4, got)
    switched = first + tag(29, 2) + varint(1) + b"n" + again
    got = pb.Everything.FromString(raw(switched, timeout=5))
    check("a oneof's message member, another member, then the first again: it starts anew",
          same(got, pb.Everything.FromString(switched)) and got.boxed.label == "" and got.boxed.weight == 4, got)
    for name, data in (
        ("a varint cut short", tag(1, 0) + b"\xff"),
        ("a length past the end", tag(12, 2) + varint(50) + b"short"),
        ("text that isn't UTF-8", tag(12, 2) + varint(2) + b"\xff\xfe"),
        ("a map's key that isn't UTF-8", tag(34, 2) + varint(4) + tag(1, 2) + varint(2) + b"\xc0\x80"),
        ("a nested message cut short", tag(17, 2) + varint(2) + tag(1, 2) + varint(9)),
        ("field number 0", b"\x00\x00"),
    ):
        try:
            raw(data, timeout=5)
            check("%s: refused" % name, False, "answered")
        except grpc.RpcError as err:
            check("%s: INTERNAL" % name, err.code() == grpc.StatusCode.INTERNAL, err.code())
    deep = b""
    for _ in range(80):
        deep = tag(2, 2) + varint(len(deep)) + deep  # Nested.child, eighty deep
    try:
        raw(tag(35, 2) + varint(len(deep)) + deep, timeout=5)
        check("eighty messages deep: refused", False, "answered")
    except grpc.RpcError as err:
        check("eighty messages deep: INTERNAL", err.code() == grpc.StatusCode.INTERNAL, err.code())

    try:
        stub.Fail(pb.Num(value=5), timeout=5)
        check("Fail(5)", False, "no error")
    except grpc.RpcError as err:
        check("Fail(5): NOT_FOUND, with its message", err.code() == grpc.StatusCode.NOT_FOUND and err.details() == "as asked: 100% ünïcode",
              (err.code(), err.details()))
    got = [n.value for n in stub.Count(pb.Range(to=7, **{"from": 3}), timeout=5)]
    check("Count(3..7): a server stream", got == [3, 4, 5, 6, 7], got)
    got = [n.value for n in stub.Count(pb.Range(to=-1), timeout=5)]
    check("Count(0..-1): an empty stream", got == [], got)
    total = stub.Add((pb.Num(value=i) for i in range(1, 101)), timeout=5)
    check("Add(1..100): a client stream", total.total == 5050 and total.count == 100, total)
    total = stub.Add(iter(()), timeout=5)
    check("Add(): nothing sent", total.total == 0 and total.count == 0, total)
    got = [n.value for n in stub.Chat((pb.Num(value=i) for i in (1, 2, 3, -4)), timeout=5)]
    check("Chat: both ways", got == [2, 4, 6, -8], got)
    try:
        stub.Wait(pb.Num(value=5000), timeout=0.3)
        check("Wait(5 s) with 0.3 s", False, "answered")
    except grpc.RpcError as err:
        check("Wait(5 s) with 0.3 s: DEADLINE_EXCEEDED", err.code() == grpc.StatusCode.DEADLINE_EXCEEDED, err.code())
    check("Wait(10 ms): answered", stub.Wait(pb.Num(value=10), timeout=5).value == 1)
    try:
        list(stub.Count(pb.Range(to=1000, delay_ms=20), timeout=0.3))
        check("Count, slowly, with 0.3 s", False, "ran to its end")
    except grpc.RpcError as err:
        check("Count, slowly, with 0.3 s: DEADLINE_EXCEEDED", err.code() == grpc.StatusCode.DEADLINE_EXCEEDED, err.code())
    missing = channel.unary_unary("/kitchen.v1.Kitchen/Missing", request_serializer=lambda b: b, response_deserializer=lambda b: b)
    try:
        missing(b"", timeout=5)
        check("a method the service doesn't have", False, "answered")
    except grpc.RpcError as err:
        check("a method the service doesn't have: UNIMPLEMENTED", err.code() == grpc.StatusCode.UNIMPLEMENTED, err.code())
    calls = [stub.Echo.future(at_random(rng), timeout=10) for _ in range(200)]
    check("200 calls at once", all(c.result() is not None for c in calls))
    channel.close()
    print("%d checks, %d failed" % (passed + failed, failed))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
