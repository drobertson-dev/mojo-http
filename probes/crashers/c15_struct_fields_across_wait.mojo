# EXPECT: 'pop.store' op failed to verify that pointer element type
# FIXED: c15 built
# (Mojo 1.2.0, found 2026-11-19 in the generated gRPC handler of a
# server-streaming method; this file made 2026-11-21.) Envelope rule 12
# without `raises`: a struct of plain values that a call changes (`parse`)
# is kept in a coroutine's frame, and its fields are read after later
# suspensions, here inside an `@always_inline __async` trait method called
# from generic code, with awaits in a loop. The compiler hands each field
# back as a result of its own and gives those kept across the suspension the
# first one's slot. `tools/proto_to_mojo.py` keeps the message on the heap
# so that its generated handlers build on the release. Fixed on the patched
# toolchain (the request-in-frame handler built there serves the Kitchen
# checks). Needs -I <repo root>. If this builds, expect "c15 built".
from mojo_http.grpc import GRPC_INTERNAL, GRPC_OK, GrpcStream, ProtoReader, ProtoWriter, WIRE_VARINT
from mojo_http.http import Request, Response, Router
from mojo_http.runtime import sleep_ms


struct Range(Copyable, Movable):
    var from_: Int
    var to: Int
    var delay_ms: Int
    var unknown_fields: List[UInt8]

    def __init__(out self):
        self.from_ = 0
        self.to = 0
        self.delay_ms = 0
        self.unknown_fields = List[UInt8]()

    def parse(mut self, data: Span[UInt8, _]) -> Bool:
        var r = ProtoReader(data)
        while r.next():
            if r.field == 1 and r.wire == WIRE_VARINT:
                self.from_ = r.int32()
            elif r.field == 2 and r.wire == WIRE_VARINT:
                self.to = r.int32()
            elif r.field == 3 and r.wire == WIRE_VARINT:
                self.delay_ms = r.int32()
            else:
                self.unknown_fields.extend(r.field_bytes())
        return not r.bad


trait Counting:
    @staticmethod
    __async def count(request: Range, call: GrpcStream) -> Int:
        ...


@no_inline
def num(value: Int) -> ProtoWriter:
    var w = ProtoWriter()
    w.int32(1, value)
    return w^


struct Counter(Counting):
    @staticmethod
    @always_inline
    __async def count(request: Range, call: GrpcStream) -> Int:
        var i = request.from_
        var last = request.to
        var delay = request.delay_ms
        while i <= last:
            if __await call.send(num(i)) != 0:
                i = last
            _ = __await sleep_ms(delay)
            i += 1
        return GRPC_OK


__async def handler[S: Counting](req: Request, res: Response) -> Int:
    var call = GrpcStream(req, res)
    if not call.ok():
        return 0
    var got = __await call.recv()
    var request = Range()
    if got != 1 or not request.parse(call.message()):
        if got >= 0:
            call.fail(GRPC_INTERNAL, "the request isn't a Range")
        return 1 if got < 0 else 0
    var code = __await S.count(request, call)
    if code == GRPC_OK:
        call.finish()
    else:
        call.fail(code)
    return 0


def main():
    var router = Router()
    router.post[handler[Counter]]("/kitchen.v1.Kitchen/Count")
    print("c15 built")
