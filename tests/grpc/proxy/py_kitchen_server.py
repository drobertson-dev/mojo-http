"""kitchen.proto's service on grpcio's own server (the C core): the
upstream scripts/grpc-proxy-check.sh puts the gateway in front of, so
that what the proxy carries is another implementation's HTTP/2 and gRPC,
not only this project's.

    python py_kitchen_server.py PORT STUBS_DIR [gzip]     (prints "listening")

With `gzip`, every reply is sent gzip-coded to a client that says it
reads gzip (scripts/grpc-codegen-check.sh, for this project's client).

Beyond the service's methods as kitchen_server.mojo has them: Echo sends
back the request's `x-tag` metadata as initial and as trailing metadata;
Count and Wait note a call their client gave up on, which Fail(-1) then
reports (how many, as its message).
"""

import sys
import threading
import time
from concurrent import futures

import grpc

port = int(sys.argv[1])
sys.path.insert(0, sys.argv[2])
import kitchen_pb2 as pb  # noqa: E402
import kitchen_pb2_grpc as rpc  # noqa: E402

given_up = 0
lock = threading.Lock()


def note_given_up():
    global given_up
    with lock:
        given_up += 1


class Kitchen(rpc.KitchenServicer):
    def Echo(self, request, context):
        tags = [v for k, v in context.invocation_metadata() if k == "x-tag"]
        if tags:
            context.send_initial_metadata((("x-tag-first", tags[0]),))
            context.set_trailing_metadata((("x-tag-last", tags[0]), ("x-bin-bin", b"\x00\x01\xff")))
        return request

    def Fail(self, request, context):
        if request.value == -1:
            with lock:
                n = given_up
            context.abort(grpc.StatusCode.ABORTED, "given up: %d" % n)
        context.abort(grpc.StatusCode(next(c.value for c in grpc.StatusCode if c.value[0] == request.value)), "as asked: 100% ünïcode")

    def Count(self, request, context):
        context.add_callback(lambda: note_given_up() if not finished[0] else None)
        finished = [False]
        for i in range(getattr(request, "from"), request.to + 1):
            if not context.is_active():
                return
            yield pb.Num(value=i)
            if request.delay_ms:
                time.sleep(request.delay_ms / 1000)
        finished[0] = True

    def Add(self, request_iterator, context):
        total = 0
        count = 0
        for n in request_iterator:
            total += n.value
            count += 1
        return pb.Total(total=total, count=count)

    def Chat(self, request_iterator, context):
        for n in request_iterator:
            yield pb.Num(value=n.value * 2)

    def Wait(self, request, context):
        finished = [False]
        context.add_callback(lambda: note_given_up() if not finished[0] else None)
        deadline = time.time() + request.value / 1000
        while time.time() < deadline:
            if not context.is_active():
                return pb.Num(value=0)
            time.sleep(0.01)
        finished[0] = True
        return pb.Num(value=1)


def main():
    server = grpc.server(
        futures.ThreadPoolExecutor(max_workers=64),
        options=[("grpc.max_receive_message_length", 16 * 1024 * 1024), ("grpc.max_send_message_length", 16 * 1024 * 1024)],
        compression=grpc.Compression.Gzip if sys.argv[3:] == ["gzip"] else None,
    )
    rpc.add_KitchenServicer_to_server(Kitchen(), server)
    server.add_insecure_port("127.0.0.1:%d" % port)
    server.start()
    print("listening", flush=True)
    server.wait_for_termination()


if __name__ == "__main__":
    main()
