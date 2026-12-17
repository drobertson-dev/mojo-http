# The gRPC client (mojo_http/grpc/client.mojo) against this server, for
# what the generated client's lane (scripts/grpc-codegen-check.sh) doesn't
# reach: a channel over TLS, agreed by ALPN; answers that aren't gRPC's (a
# page, a 404), and the status each becomes; a call refused with a status
# and a message, as a streamed call sees it; a task cancelled while its
# call waits, the server's handler stopped; a channel closed, and the
# calls made after. Compression: messages sent gzip- and deflate-coded and
# the replies read back coded, a short one left as it is, a call's own
# choice of coding, and replies in a coding this client doesn't read, or
# that don't decode, refused; and what decoding one gzip message costs
# (`_decode`, the server's and the client's), against making an encoder.

from std.pathlib import Path
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.client.outcome import TaskOutcome
from mojo_http.grpc import (
    GRPC_INTERNAL,
    GRPC_UNAVAILABLE,
    GRPC_UNIMPLEMENTED,
    GRPC_UNKNOWN,
    GrpcCall,
    GrpcChannel,
    GrpcChannelConfig,
    GrpcClientCall,
    GrpcReply,
    ProtoWriter,
    grpc_status,
    grpc_timeout_ns,
)
from mojo_http.compress import Gzip
from mojo_http.compress.deflate import deflaters_made
from mojo_http.grpc.call import _GZIP, _decode
from mojo_http.http import HttpServer, Request, Response, Router
from mojo_http.platform.clock import NEVER_NS
from mojo_http.http.buffer import ByteBuf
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
    """t.T/Echo: the message back (coded as it came, as this server's
    replies are), and how the request said it was coded."""
    var call = GrpcCall(req, res)
    if not call.ok():
        return
    res.header("x-enc", String(call.metadata("grpc-encoding")))
    call.reply_bytes(call.message())


@no_inline
def raw_reply(res: Response, coding: StringSpan):
    """A reply written by hand: one message flagged as coded, its three
    bytes not a gzip member (nor anything else)."""
    res.header("Content-Type", "application/grpc")
    res.header("grpc-encoding", coding)
    res.trailer("grpc-status", "0")
    res.write_byte(1)
    res.write_byte(0)
    res.write_byte(0)
    res.write_byte(0)
    res.write_byte(3)
    res.write("abc")


def odd(req: Request, res: Response):
    """t.T/Odd: a coding this client doesn't read."""
    raw_reply(res, "snappy")


def broken(req: Request, res: Response):
    """t.T/Broken: gzip by name, not by its bytes."""
    raw_reply(res, "gzip")


def refuse(req: Request, res: Response):
    """t.T/Refuse: a status and a message, and no reply."""
    var call = GrpcCall(req, res)
    if not call.ok():
        return
    call.fail(GRPC_UNAVAILABLE, "try later: 50% full")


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


def meta(req: Request, res: Response):
    """t.T/Meta: the message back, and some of the fields the request came
    with."""
    var call = GrpcCall(req, res)
    if not call.ok():
        return
    res.header(
        "x-saw",
        String(req.header("x-tag"), "|", req.header("trace-bin"), "|", req.header("te"), "|", req.header("content-type"), "|", req.header("x-late"), "|", req.header("x-injected")),
    )
    call.reply_bytes(call.message())


def routes() -> Router:
    var r = Router()
    r.post("/t.T/Echo", echo)
    r.post("/t.T/Meta", meta)
    r.post("/t.T/Page", page)
    r.post("/t.T/Odd", odd)
    r.post("/t.T/Broken", broken)
    r.post("/t.T/Refuse", refuse)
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
    var call = chan_at(addr)[].call("/t.T/Refuse", in_five())
    var before = call.is_over()
    _ = __await call.send(m)
    call.finish()
    var got = __await call.recv()
    note(dest, String(before, " ", got, " ", call.is_over(), " ", call.status(), " ", call.status_message()))  # 3
    close_chan(addr)
    _ = __await sleep_ms(20)
    var o4 = __await chan_at(addr)[].unary("/t.T/Echo", m, in_five())
    note(dest, said(o4^))  # 4: closed here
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
    assert_equal(len(out), 5)
    assert_equal(out[0], "over the channel")
    assert_equal(out[1], String(GRPC_UNKNOWN))
    assert_equal(out[2], String(GRPC_UNIMPLEMENTED))
    assert_equal(out[3], String("False -1 True ", GRPC_UNAVAILABLE, " try later: 50% full"))
    assert_equal(out[4], String(GRPC_UNAVAILABLE))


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


# ------------------------------------------------------------ compression


@no_inline
def long_text(n: Int) -> String:
    """`n` bytes that code well and aren't all one byte."""
    var s = String(capacity_bytes=n + 16)
    var i = 0
    while s.byte_length() < n:
        s += String("line ", i % 97, " of the message; ")
        i += 1
    return s^


@no_inline
def long_message(n: Int) -> ProtoWriter:
    return text_message(long_text(n))


@no_inline
def same_text(call: GrpcClientCall, n: Int) -> Bool:
    """Whether the message `recv` gave is `long_text(n)` in field 1."""
    var r = call.reader()
    while r.next():
        if r.field == 1:
            return String(r.text()) == long_text(n)
    return False


@no_inline
def heard(call: GrpcClientCall, got: Int, n: Int) -> String:
    """`GOT SAME|how the request said it was coded|how the reply did`."""
    return String(got, " ", same_text(call, n) if got == 1 else False, "|", call.header("x-enc"), "|", call.header("grpc-encoding"))


@always_inline
__async def echo_call(addr: Int, n: Int, coding: StaticString, dest: Int) -> Int:
    """One Echo of `n` bytes as a call of its own (`coding`: the call's own
    choice, or "" for the channel's)."""
    var call = chan_at(addr)[].call("/t.T/Echo", in_five())
    if coding.byte_length() > 0:
        call.compress(coding)
    var m = long_message(n)
    _ = __await call.send(m)
    call.finish()
    var got = __await call.recv()
    note(dest, heard(call, got, n))
    return 0


@no_inline
def same_reply(var o: TaskOutcome[GrpcReply], n: Int) -> String:
    if not o.is_success():
        return String("failed ", grpc_status(o.error.code))
    var reply = o.take_value()
    var r = reply.reader()
    while r.next():
        if r.field == 1:
            return String(String(r.text()) == long_text(n))
    return String("no text")


__async def coded(gz: Int, zl: Int, plain: Int, dest: Int) -> Int:
    _ = __await echo_call(gz, 20000, "", dest)  # 0
    _ = __await echo_call(zl, 20000, "", dest)  # 1
    _ = __await echo_call(gz, 20, "", dest)  # 2: too short to code, either way
    _ = __await echo_call(plain, 20000, "gzip", dest)  # 3: the call's own choice
    _ = __await echo_call(gz, 20000, "identity", dest)  # 4: and its choice of none
    _ = __await echo_call(plain, 20000, "", dest)  # 5
    var m = long_message(300000)
    var o6 = __await chan_at(gz)[].unary("/t.T/Echo", m, in_five())
    note(dest, same_reply(o6^, 300000))  # 6
    var small = text_message("x")
    var o7 = __await chan_at(plain)[].unary("/t.T/Odd", small, in_five())
    note(dest, said(o7^))  # 7
    var o8 = __await chan_at(plain)[].unary("/t.T/Broken", small, in_five())
    note(dest, said(o8^))  # 8
    close_chan(gz)
    close_chan(zl)
    close_chan(plain)
    return 0


def test_messages_coded_both_ways() raises:
    var server = start()
    var url = String("http://127.0.0.1:", server.port())
    var gz_config = GrpcChannelConfig(url)
    gz_config.compress = "gzip"
    var zl_config = GrpcChannelConfig(url)
    zl_config.compress = "deflate"
    var gz = GrpcChannel(gz_config)
    var zl = GrpcChannel(zl_config)
    var plain = GrpcChannel(url)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(coded(Int(Pointer(to=gz)), Int(Pointer(to=zl)), Int(Pointer(to=plain)), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    _ = gz^
    _ = zl^
    _ = plain^
    while len(out) < 9:
        out.append("missing")
    assert_equal(out[0], "1 True|gzip|gzip")
    assert_equal(out[1], "1 True|deflate|deflate")
    assert_equal(out[2], "1 True|gzip|gzip")  # (named, though a message this short goes as it is)
    assert_equal(out[3], "1 True|gzip|gzip")
    assert_equal(out[4], "1 True||")
    assert_equal(out[5], "1 True||")
    assert_equal(out[6], "True")
    assert_equal(out[7], String(GRPC_INTERNAL))
    assert_equal(out[8], String(GRPC_INTERNAL))


# ------------------------------------------------- fields that aren't the caller's


@no_inline
def taken(call: GrpcClientCall, name: StringSpan, value: StringSpan) -> String:
    return String("1" if call.metadata(name, value) else "0")


@no_inline
def refusals(call: GrpcClientCall) -> String:
    """Which of these the call takes as metadata: a 1 for each."""
    var t = taken(call, "x-tag", "kept")
    t += taken(call, "trace-bin", "AAEC")
    t += taken(call, ":path", "/t.T/Other")
    t += taken(call, "grpc-timeout", "1n")
    t += taken(call, "GRPC-Encoding", "snappy")
    t += taken(call, "te", "gzip")
    t += taken(call, "Content-Type", "text/plain")
    t += taken(call, "x bad", "v")
    t += taken(call, "", "v")
    t += taken(call, "x-split", "a\r\nx-injected: 1")
    return t^


__async def fields(addr: Int, dest: Int) -> Int:
    var call = chan_at(addr)[].call("/t.T/Meta", in_five())
    note(dest, refusals(call))  # 0
    var m = text_message("m")
    _ = __await call.send(m)
    note(dest, taken(call, "x-late", "1"))  # 1: the call has begun
    call.finish()
    var got = __await call.recv()
    note(dest, String(got, " ", call.header("x-saw")))  # 2
    close_chan(addr)
    return 0


def test_metadata_that_isnt_the_callers_to_set_is_refused() raises:
    var server = start()
    var channel = GrpcChannel(String("http://127.0.0.1:", server.port()))
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(fields(Int(Pointer(to=channel)), Int(Pointer(to=out))))
    server.stop()
    _ = server.join()
    _ = channel^
    while len(out) < 3:
        out.append("missing")
    assert_equal(out[0], "1100000000")
    assert_equal(out[1], "0")
    assert_equal(out[2], "1 kept|AAEC|trailers|application/grpc||")


def test_a_coding_the_client_doesnt_have_is_refused_when_made() raises:
    var config = GrpcChannelConfig("http://127.0.0.1:1")
    config.compress = "snappy"
    var refused = False
    try:
        var channel = GrpcChannel(config)
        _ = channel^
    except:
        refused = True
    assert_true(refused)


def test_a_gzip_message_is_decoded_without_an_encoder() raises:
    # A message of five bytes, gzip-coded. Decoding it needs a decoder and
    # no encoder, whose tables are 400 KiB to make: made for every message,
    # they were all of what a small message cost (50 us), and a stream of
    # them took a worker. The measure is how many encoders the process
    # has made: one here to code the message, and none for a hundred
    # messages decoded (it was one each).
    var g = Gzip()
    var coded = ByteBuf(64)
    g.compress(Int("hello".unsafe_ptr()), 5, coded)
    var out = ByteBuf(64)
    var before = deflaters_made()
    assert_true(before >= 1, String("encoders counted: ", before))
    for _ in range(100):
        assert_equal(_decode(_GZIP, coded.read_ptr(), coded.readable(), out), 0)
        assert_equal(out.readable(), 5)
    var made = deflaters_made() - before
    assert_true(made == 0, String("gzip encoders made to decode 100 messages: ", made))
    # The count is of encoders: the next one is counted.
    var another = Gzip()
    assert_equal(deflaters_made() - before, 1)
    _ = another^


def test_a_timeout_longer_than_the_clock_counts_is_no_deadline_passed() raises:
    # `grpc-timeout` has eight digits and a unit: in hours that is past what
    # nanoseconds hold, and the product isn't left to wrap round.
    assert_equal(grpc_timeout_ns("1H"), 3_600_000_000_000)
    assert_equal(grpc_timeout_ns("1281023H"), 1_281_023 * 3_600_000_000_000)  # the most that fits
    assert_equal(grpc_timeout_ns("1281024H"), NEVER_NS)
    assert_equal(grpc_timeout_ns("99999999M"), NEVER_NS)
    assert_equal(grpc_timeout_ns("76861434M"), NEVER_NS)
    assert_equal(grpc_timeout_ns("99999999S"), 99_999_999_000_000_000)
    assert_equal(grpc_timeout_ns("5m"), 5_000_000)
    # (585 years of hours used to come round to 25 minutes, and the most there
    # can be to less than nothing.)
    for hours in ["5124096H", "10248192H", "99999999H"]:
        assert_equal(grpc_timeout_ns(hours), NEVER_NS, hours)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
