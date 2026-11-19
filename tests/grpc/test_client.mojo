# The gRPC client (mojo_http/grpc/client.mojo) against this server, for
# what the generated client's lane (scripts/grpc-codegen-check.sh) doesn't
# reach: a channel over TLS, agreed by ALPN; answers that aren't gRPC's (a
# page, a 404), and the status each becomes; a task cancelled while its
# call waits, the server's handler stopped; a channel closed, and the
# calls made after.

from std.pathlib import Path
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.client.outcome import TaskOutcome
from mojo_http.grpc import (
    GRPC_UNAVAILABLE,
    GRPC_UNIMPLEMENTED,
    GRPC_UNKNOWN,
    GrpcCall,
    GrpcChannel,
    GrpcChannelConfig,
    GrpcReply,
    ProtoWriter,
    grpc_status,
)
from mojo_http.http import HttpServer, Request, Response, Router
from mojo_http.runtime import Runtime, now_ns, sleep_ms, spawn

comptime DATA = "tests/client/data/"
comptime _Out = Pointer[List[String], MutUntrackedOrigin]
comptime _Chan = Pointer[GrpcChannel, MutUntrackedOrigin]


# ------------------------------------------------------------ server side


@no_inline
def bump(at: Int, slot: Int):
    """Count at an address the request named (this process's own)."""
    if at != 0:
        Pointer[Int, MutUntrackedOrigin](unsafe_from_address=at + 8 * slot)[] += 1


def echo(req: Request, res: Response):
    """t.T/Echo: the message back."""
    var call = GrpcCall(req, res)
    if not call.ok():
        return
    call.reply_bytes(call.message())


def page(req: Request, res: Response):
    """t.T/Page: an answer that isn't gRPC's."""
    res.header("Content-Type", "text/html")
    res.text("<p>not here</p>")


@no_inline
def at_of(call: GrpcCall) -> Int:
    """The address the request's message carries (field 1)."""
    var r = call.reader()
    var at = 0
    while r.next():
        if r.field == 1:
            at = r.int64()
    return at


__async def slow(req: Request, res: Response) -> Int:
    """t.T/Slow: three seconds, unless its client goes first (slot 0)."""
    if __await req.read_body() != 0:
        return 1
    var call = GrpcCall(req, res)
    if not call.ok():
        return 0
    var at = at_of(call)
    var st = __await req.context().sleep_ms(3000)
    if st.code != 0:
        bump(at, 0)
        return 1
    call.reply_bytes(call.message())
    return 0


def routes() -> Router:
    var r = Router()
    r.post("/t.T/Echo", echo)
    r.post("/t.T/Page", page)
    r.post[slow]("/t.T/Slow")
    return r^


def start() raises -> HttpServer:
    return HttpServer.start(routes(), "127.0.0.1", 0, workers=1)


def start_tls() raises -> HttpServer:
    var cert = Path(String(DATA, "server_cert.pem")).read_text()
    var key = Path(String(DATA, "server_key.pem")).read_text()
    return HttpServer.start_tls(routes(), "127.0.0.1", 0, cert, key, workers=1)


# ------------------------------------------------------------ client side


@no_inline
def note(dest: Int, var text: String):
    _Out(unsafe_from_address=dest)[].append(text^)


@no_inline
def chan_at(addr: Int) -> _Chan:
    return _Chan(unsafe_from_address=addr)


@no_inline
def close_chan(addr: Int):
    chan_at(addr)[].close()


@no_inline
def in_five() -> Int:
    return now_ns() + 5_000_000_000


@no_inline
def text_message(text: StringSpan) -> ProtoWriter:
    var w = ProtoWriter()
    w.string(1, text)
    return w^


@no_inline
def at_message(at: Int) -> ProtoWriter:
    var w = ProtoWriter()
    w.int64(1, at)
    return w^


@no_inline
def said(var o: TaskOutcome[GrpcReply]) -> String:
    """The reply's text (field 1), or `cancelled`, or the status and why."""
    if o.is_success():
        var reply = o.take_value()
        var r = reply.reader()
        var text = String()
        while r.next():
            if r.field == 1:
                text = String(r.text())
        return text^
    if o.kind == TaskOutcome[GrpcReply].CANCELLED:
        return String("cancelled")
    return String(grpc_status(o.error.code))


__async def answers(addr: Int, dest: Int) -> Int:
    var m = text_message("over the channel")
    var o0 = __await chan_at(addr)[].unary("/t.T/Echo", m, in_five())
    note(dest, said(o0^))  # 0
    var o1 = __await chan_at(addr)[].unary("/t.T/Page", m, in_five())
    note(dest, said(o1^))  # 1
    var o2 = __await chan_at(addr)[].unary("/t.T/Missing", m, in_five())
    note(dest, said(o2^))  # 2
    close_chan(addr)
    _ = __await sleep_ms(20)
    var o3 = __await chan_at(addr)[].unary("/t.T/Echo", m, in_five())
    note(dest, said(o3^))  # 3: closed here
    return 0


def test_answers_and_what_isnt_grpc() raises:
    var server = start()
    var channel = GrpcChannel(String("http://127.0.0.1:", server.port()))
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(answers(Int(Pointer(to=channel)), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    _ = channel^
    assert_equal(len(out), 4)
    assert_equal(out[0], "over the channel")
    assert_equal(out[1], String(GRPC_UNKNOWN))
    assert_equal(out[2], String(GRPC_UNIMPLEMENTED))
    assert_equal(out[3], String(GRPC_UNAVAILABLE))


__async def over_tls(addr: Int, dest: Int) -> Int:
    var m = text_message("over TLS")
    var o = __await chan_at(addr)[].unary("/t.T/Echo", m, in_five())
    note(dest, said(o^))
    close_chan(addr)
    return 0


def test_a_channel_over_tls() raises:
    var server = start_tls()
    var config = GrpcChannelConfig(String("https://localhost:", server.port()))
    config.ca_file = String(DATA, "ca.pem")
    var channel = GrpcChannel(config)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(over_tls(Int(Pointer(to=channel)), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    _ = channel^
    assert_equal(len(out), 1)
    assert_equal(out[0], "over TLS")


__async def waiting(addr: Int, at: Int, dest: Int) -> Int:
    var m = at_message(at)
    var o = __await chan_at(addr)[].unary("/t.T/Slow", m, in_five())
    note(dest, said(o^))
    return 0


@no_inline
def count(at: Int, slot: Int) -> Int:
    return Pointer[Int, MutUntrackedOrigin](unsafe_from_address=at + 8 * slot)[]


__async def cancelled(addr: Int, at: Int, dest: Int) -> Int:
    """A task cancelled while its call waits: its outcome says so, the call
    is reset, and the server's handler is stopped."""
    var h = spawn(waiting(addr, at, dest))
    _ = __await sleep_ms(200)
    h.cancel()
    _ = __await h^.join()
    var waited = 0
    while count(at, 0) == 0 and waited < 150:
        _ = __await sleep_ms(20)
        waited += 1
    note(dest, String(count(at, 0)))
    close_chan(addr)
    return 0


def test_a_task_cancelled_while_its_call_waits() raises:
    var server = start()
    var channel = GrpcChannel(String("http://127.0.0.1:", server.port()))
    var counts = List[Int](length=2, fill=0)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(cancelled(Int(Pointer(to=channel)), Int(counts.unsafe_ptr()), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    _ = channel^
    assert_equal(len(out), 2)
    assert_equal(out[0], "cancelled")
    assert_equal(out[1], "1")
    assert_true(counts[0] == 1)  # (and the list lives until here)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
