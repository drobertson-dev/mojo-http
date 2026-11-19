# The Kitchen service of kitchen.proto, served through the bindings
# tools/proto_to_mojo.py generates for it (scripts/grpc-codegen-check.sh
# makes `kitchen_pb.mojo` and puts it on the import path).
#
#   kitchen_server PORT

from std.sys import argv

from kitchen_pb import Empty, Everything, KitchenService, Num, Range, Total, add_kitchen
from mojo_http.grpc import GRPC_OK, GrpcCall, GrpcStream, ProtoWriter
from mojo_http.http import HttpServer, Router, ServerConfig
from mojo_http.runtime import sleep_ms


@no_inline
def num(value: Int) -> ProtoWriter:
    var m = Num()
    m.value = value
    return m.encode()


@no_inline
def value_of(call: GrpcStream) -> Int:
    """The Num the last `recv` gave (-1 if it isn't one)."""
    var m = Num()
    if not m.parse(call.message()):
        return -1
    return m.value


@no_inline
def add_to(mut total: Total, call: GrpcStream):
    total.total += value_of(call)
    total.count += 1


@no_inline
def after(i: Int, last: Int, sent: Int) -> Int:
    """The next number to send: none, once the client has gone. (A
    function for it: Mojo 1.2 doesn't build a loop's counter reassigned
    under an `if` whose condition was awaited.)"""
    return last + 1 if sent != 0 else i + 1


@no_inline
def set_value(mut m: Num, value: Int):
    m.value = value


struct Kitchen(KitchenService):
    @staticmethod
    @always_inline
    __async def echo(request: Everything, mut reply: Everything, mut call: GrpcCall) -> Int:
        reply = request.copy()
        return GRPC_OK

    @staticmethod
    @always_inline
    __async def fail(request: Num, mut reply: Empty, mut call: GrpcCall) -> Int:
        call.fail(request.value, "as asked: 100% ünïcode")
        return request.value

    @staticmethod
    @always_inline
    __async def count(request: Range, call: GrpcStream) -> Int:
        var i = request.from_
        var last = request.to
        var delay = request.delay_ms
        while i <= last:
            var sent = __await call.send(num(i))
            _ = __await sleep_ms(delay)
            i = after(i, last, sent)
        return GRPC_OK

    @staticmethod
    @always_inline
    __async def add(call: GrpcStream, mut reply: Total) -> Int:
        var got = __await call.recv()
        while got == 1:
            add_to(reply, call)
            got = __await call.recv()
        return GRPC_OK

    @staticmethod
    @always_inline
    __async def chat(call: GrpcStream) -> Int:
        var got = __await call.recv()
        while got == 1:
            _ = __await call.send(num(2 * value_of(call)))
            got = __await call.recv()
        return GRPC_OK

    @staticmethod
    @always_inline
    __async def wait(request: Num, mut reply: Num, mut call: GrpcCall) -> Int:
        _ = __await sleep_ms(request.value)
        set_value(reply, 1)
        return GRPC_OK


def main() raises:
    var args = argv()
    var config = ServerConfig.default()
    config.h2 = True
    var r = Router()
    add_kitchen[Kitchen](r)
    var server = HttpServer.start(r^, "127.0.0.1", Int(String(args[1])), 1, config)
    print("kitchen_server listening on port", server.port(), flush=True)
    _ = server.join()
