"""gRPC through the reverse proxy to an upstream that isn't this project's:
grpcio's client, the gateway (tests/grpc/proxy/gateway.mojo, an HTTP/2
upstream), grpcio's server (py_kitchen_server.py).

    python proxy_check.py GATEWAY_PORT STUBS_DIR DEAD_GATEWAY_PORT

Each kind of call; metadata there and back, initial and trailing, text
and binary; a status with its message; 4 MiB each way; a server stream
whose messages arrive as they are sent, not at its end; both ways at
once, a message answered before the next is sent; a deadline, and a call
cancelled part way, each of which the upstream's handler is told of; 200
calls at once; and a gateway whose upstream isn't there (UNAVAILABLE).
"""

import queue
import sys
import threading
import time

import grpc

port = int(sys.argv[1])
sys.path.insert(0, sys.argv[2])
dead_port = int(sys.argv[3])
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


def given_up(stub):
    """How many calls the upstream has seen its client give up."""
    try:
        stub.Fail(pb.Num(value=-1), timeout=5)
    except grpc.RpcError as err:
        return int(err.details().split(": ")[1])
    return -1


def main():
    big = 16 * 1024 * 1024
    options = [("grpc.max_receive_message_length", big), ("grpc.max_send_message_length", big)]
    channel = grpc.insecure_channel("127.0.0.1:%d" % port, options=options)
    stub = rpc.KitchenStub(channel)

    m = pb.Everything(i32=7, text="through the proxy", blob=b"\x00\xff", rtext=["a", "b"])
    reply, call = stub.Echo.with_call(m, timeout=5, metadata=(("x-tag", "kept"),))
    check("Echo", reply == m, reply)
    check("... initial metadata back", dict(call.initial_metadata()).get("x-tag-first") == "kept", call.initial_metadata())
    trailing = dict(call.trailing_metadata())
    check("... trailing metadata, text and binary", trailing.get("x-tag-last") == "kept" and trailing.get("x-bin-bin") == b"\x00\x01\xff", trailing)

    huge = pb.Everything(blob=bytes(range(256)) * (4 * 4096))
    check("Echo: 4 MiB each way", stub.Echo(huge, timeout=20) == huge)

    try:
        stub.Fail(pb.Num(value=5), timeout=5)
        check("Fail(5)", False, "no error")
    except grpc.RpcError as err:
        check("Fail(5): NOT_FOUND, with its message", err.code() == grpc.StatusCode.NOT_FOUND and err.details() == "as asked: 100% ünïcode",
              (err.code(), err.details()))

    began = time.time()
    arrivals = []
    for n in stub.Count(pb.Range(to=5, delay_ms=100, **{"from": 1}), timeout=10):
        arrivals.append(time.time() - began)
    spread = arrivals[-1] - arrivals[0] if len(arrivals) == 5 else -1
    check("Count: five messages", len(arrivals) == 5, arrivals)
    check("... each as it was sent, not at the end", spread > 0.3 and arrivals[0] < 0.25, arrivals)

    total = stub.Add((pb.Num(value=i) for i in range(1, 1001)), timeout=10)
    check("Add(1..1000): a client stream", total.total == 500500 and total.count == 1000, total)

    # Both ways at once: the next number is sent only when the last one's
    # answer has come.
    sent = queue.Queue()
    sent.put(pb.Num(value=1))
    got = []

    def numbers():
        while True:
            n = sent.get()
            if n is None:
                return
            yield n

    for answer in stub.Chat(numbers(), timeout=10):
        got.append(answer.value)
        sent.put(pb.Num(value=answer.value) if len(got) < 10 else None)
    check("Chat: ten rounds, each answered before the next is sent", got == [2 ** k for k in range(1, 11)], got)

    before = given_up(stub)
    try:
        stub.Wait(pb.Num(value=5000), timeout=0.3)
        check("Wait(5 s) with 0.3 s", False, "answered")
    except grpc.RpcError as err:
        check("Wait(5 s) with 0.3 s: DEADLINE_EXCEEDED", err.code() == grpc.StatusCode.DEADLINE_EXCEEDED, err.code())
    time.sleep(0.3)
    check("... and the upstream's handler was told", given_up(stub) == before + 1, (before, given_up(stub)))

    before = given_up(stub)
    stream = stub.Count(pb.Range(to=1000, delay_ms=20), timeout=30)
    first = [next(stream).value, next(stream).value]
    stream.cancel()
    try:
        list(stream)
        check("Count, cancelled part way", False, "ran to its end")
    except grpc.RpcError as err:
        check("Count, cancelled part way: CANCELLED", err.code() == grpc.StatusCode.CANCELLED and first == [0, 1], (err.code(), first))
    time.sleep(0.3)
    check("... and the upstream's handler was told", given_up(stub) == before + 1, (before, given_up(stub)))

    calls = [stub.Echo.future(pb.Everything(i32=i, text="n" * (i % 97)), timeout=20) for i in range(200)]
    check("200 calls at once", all(c.result().i32 == i for i, c in enumerate(calls)))

    missing = channel.unary_unary("/kitchen.v1.Kitchen/Missing", request_serializer=lambda b: b, response_deserializer=lambda b: b)
    try:
        missing(b"", timeout=5)
        check("a method the service doesn't have", False, "answered")
    except grpc.RpcError as err:
        check("a method the service doesn't have: UNIMPLEMENTED", err.code() == grpc.StatusCode.UNIMPLEMENTED, err.code())
    channel.close()

    dead = grpc.insecure_channel("127.0.0.1:%d" % dead_port)
    try:
        rpc.KitchenStub(dead).Echo(m, timeout=5)
        check("an upstream that isn't there", False, "answered")
    except grpc.RpcError as err:
        check("an upstream that isn't there: UNAVAILABLE", err.code() == grpc.StatusCode.UNAVAILABLE, (err.code(), err.details()))
    dead.close()

    print("%d checks, %d failed" % (passed + failed, failed))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
