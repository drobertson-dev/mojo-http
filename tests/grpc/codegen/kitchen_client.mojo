# The gRPC client (mojo_http/grpc/client.mojo) and the client that
# tools/proto_to_mojo.py generates for kitchen.proto's service, against a
# server of that service: this project's (kitchen_server.mojo, the
# generated bindings' other half) or grpcio's own
# (tests/grpc/proxy/py_kitchen_server.py).
#
#   kitchen_client PORT [py]      (prints "ok NAME"; exit 1 on a failure)
#
# A unary call and its reply; a status with its message; a server stream;
# a client stream; both ways at once, each message answered before the
# next is sent; a deadline, kept here and sent to the server; a method
# the service doesn't have; 600 KB each way (in many DATA frames, past one
# flow-control window), and a megabyte, which this project's test server
# refuses and grpcio's echoes; 200 calls at once on one
# connection; a stream cut by its deadline; a server that isn't there.
# Then over a channel that sends its messages gzip-coded: 600 KB each
# way. (To grpcio's server the lane starts it compressing every reply, so
# all of the above is read back coded there.)
# With `py`, what grpcio's server shows and ours doesn't: metadata there
# and back (initial and trailing), and a call dropped part way, of which
# the server's handler is told.

from std.sys import argv, exit

from kitchen_pb import Everything, Inner, KitchenClient, Num, Range, Total
from mojo_http.client.outcome import TaskOutcome
from mojo_http.grpc import (
    GRPC_DEADLINE_EXCEEDED,
    GRPC_NOT_FOUND,
    GRPC_UNAVAILABLE,
    GRPC_UNIMPLEMENTED,
    GrpcChannel,
    GrpcChannelConfig,
    GrpcClientCall,
    GrpcReply,
    ProtoWriter,
    grpc_status,
)
from mojo_http.runtime import Runtime, now_ns, sleep_ms, spawn

comptime _Out = Pointer[List[String], MutUntrackedOrigin]
comptime _Chan = Pointer[GrpcChannel, MutUntrackedOrigin]
comptime _Ints = Pointer[List[Int], MutUntrackedOrigin]


@no_inline
def note(dest: Int, var text: String):
    _Out(unsafe_from_address=dest)[].append(text^)


@no_inline
def chan_at(addr: Int) -> _Chan:
    return _Chan(unsafe_from_address=addr)


@no_inline
def client_of(addr: Int) -> KitchenClient:
    return KitchenClient(chan_at(addr)[])


@no_inline
def close_chan(addr: Int):
    chan_at(addr)[].close()


@no_inline
def in_five() -> Int:
    return now_ns() + 5_000_000_000


@no_inline
def sample() -> Everything:
    var m = Everything()
    m.i32 = -7
    m.u64 = 1 << 40
    m.flag = True
    m.text = "héllo, gRPC"
    m.blob = List[UInt8](length=300, fill=9)
    m.dbl = 2.5
    m.inner.label = "inside"
    m.inner.weight = -3
    m.has_inner = True
    m.rtext.append("a")
    m.rtext.append("b")
    m.ri32.append(1)
    m.ri32.append(-2)
    return m^


@no_inline
def big(n: Int) -> Everything:
    var m = Everything()
    m.blob = List[UInt8](length=n, fill=0)
    for i in range(n):
        m.blob[i] = UInt8((i * 7 + i // 251) % 256)
    return m^


@no_inline
def num(v: Int) -> Num:
    var n = Num()
    n.value = v
    return n^


@no_inline
def num_writer(v: Int) -> ProtoWriter:
    return num(v).encode()


@no_inline
def range_writer(first: Int, last: Int, delay_ms: Int) -> ProtoWriter:
    var r = Range()
    r.from_ = first
    r.to = last
    r.delay_ms = delay_ms
    return r.encode()


@no_inline
def echoed(var o: TaskOutcome[Everything]) -> String:
    """The fields `sample` set, or the failure."""
    if not o.is_success():
        return String("failed ", grpc_status(o.error.code), " ", o.error.message)
    var m = o.take_value()
    return String(m.i32, "|", m.u64, "|", m.flag, "|", m.text, "|", len(m.blob), "|", m.dbl, "|", m.inner.label, "|",
                  m.inner.weight, "|", m.has_inner, "|", len(m.rtext), "|", len(m.ri32), "|", m.has_maybe)


@no_inline
def checked(var o: TaskOutcome[Everything], n: Int) -> String:
    """Whether a `big(n)` came back as it went."""
    if not o.is_success():
        return String("failed ", grpc_status(o.error.code), " ", o.error.message)
    var m = o.take_value()
    var bad = 0
    for i in range(len(m.blob)):
        if Int(m.blob[i]) != (i * 7 + i // 251) % 256:
            bad += 1
    return String(len(m.blob), " ", bad)


@no_inline
def status_of[T: Movable & Deinitable](o: TaskOutcome[T]) -> String:
    """`ok`, or the status and its message."""
    if o.is_success():
        return String("ok")
    return String(grpc_status(o.error.code), " ", o.error.message)


@no_inline
def value_of(var o: TaskOutcome[Num]) -> Int:
    if not o.is_success():
        return -1000 - grpc_status(o.error.code)
    return o.take_value().value


@no_inline
def ints_new() -> Int:
    from std.memory.alloc import unsafe_alloc

    var p = unsafe_alloc[List[Int]](1)
    p.unsafe_write(List[Int]())
    return Int(p)


@no_inline
def ints_text(acc: Int) -> String:
    """What was gathered, comma-separated, and the list let go."""
    from std.memory import dealloc, Layout, ThinAllocation

    var p = _Ints(unsafe_from_address=acc)
    var text = String()
    for i in range(len(p[])):
        if i > 0:
            text += ","
        text += String(p[][i])
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[List[Int]].single()))
    return text^


@no_inline
def gather(acc: Int, call: GrpcClientCall) -> Int:
    """The Num `recv` gave, kept: its value."""
    var n = Num()
    if not n.parse(call.message()):
        return -1
    _Ints(unsafe_from_address=acc)[].append(n.value)
    return n.value


@no_inline
def total_of(call: GrpcClientCall) -> String:
    var t = Total()
    if not t.parse(call.message()):
        return String("not a Total")
    return String(t.total, "/", t.count)


@no_inline
def ended(call: GrpcClientCall, got: Int) -> String:
    return String(got, " ", call.status())


@no_inline
def let_go(var call: GrpcClientCall):
    pass


@no_inline
def count_in(text: StringSpan) -> Int:
    var at = text.find(": ").or_else(-1)
    if at < 0:
        return -1
    try:
        return Int(String(text[byte = at + 2 :]))
    except:
        return -1


@always_inline
__async def given_up(addr: Int) -> Int:
    """How many calls the server has seen its client give up
    (py_kitchen_server.py: Fail(-1) says so in its message)."""
    var k = client_of(addr)
    var n = num(-1)
    var o = __await k.fail(n, in_five())
    return count_in(o.error.message)


__async def calls(addr: Int, gone: Int, py: Bool, dest: Int) -> Int:
    var k = client_of(addr)
    var m = sample()
    var o0 = __await k.echo(m, in_five())
    note(dest, echoed(o0^))  # 0
    var n5 = num(5)
    var o1 = __await k.fail(n5, in_five())
    note(dest, status_of(o1))  # 1
    # A server stream.
    var count = k.count(in_five())
    var w2 = range_writer(3, 7, 0)
    var s2 = __await count.send(w2)
    count.finish()
    var acc2 = ints_new()
    var got2 = __await count.recv()
    while got2 == 1:
        _ = gather(acc2, count)
        got2 = __await count.recv()
    note(dest, String(s2, " ", ended(count, got2), " ", ints_text(acc2)))  # 2
    # A client stream.
    var add = k.add(in_five())
    var i = 1
    var sent = 0
    while i <= 100 and sent == 0:
        var w = num_writer(i)
        sent = __await add.send(w)
        i += 1
    add.finish()
    var got3 = __await add.recv()
    var total = total_of(add)
    var end3 = __await add.recv()
    note(dest, String(got3, " ", total, " ", ended(add, end3)))  # 3
    # Both ways at once: the next number goes when the last one's double has come.
    var chat = k.chat(in_five())
    var acc4 = ints_new()
    var v = 1
    var rounds = 0
    while rounds < 10:
        var w = num_writer(v)
        _ = __await chat.send(w)
        var got = __await chat.recv()
        v = gather(acc4, chat) if got == 1 else -1
        rounds += 1
    chat.finish()
    var end4 = __await chat.recv()
    note(dest, String(ended(chat, end4), " ", ints_text(acc4)))  # 4
    # A deadline: kept here, and sent for the server to keep.
    var n5000 = num(5000)
    var before = now_ns()
    var o5 = __await k.wait(n5000, now_ns() + 300_000_000)
    var took = now_ns() - before
    note(dest, String(grpc_status(o5.error.code), " ", took >= 250_000_000 and took < 2_500_000_000))  # 5
    var n10 = num(10)
    var o6 = __await k.wait(n10, in_five())
    note(dest, String(value_of(o6^)))  # 6
    # A method the service doesn't have.
    var empty = num_writer(0)
    var o7 = __await chan_at(addr)[].unary("/kitchen.v1.Kitchen/Missing", empty, in_five())
    note(dest, String(grpc_status(o7.error.code)))  # 7
    # 600 KB each way; then a megabyte, which kitchen_server.mojo's limit on
    # a request refuses (RESOURCE_EXHAUSTED) and grpcio's server echoes.
    var large = big(600000)
    var o8 = __await k.echo(large, in_five())
    var mb = big(1048576)
    var o8b = __await k.echo(mb, in_five())
    note(dest, String(checked(o8^, 600000), "; ", checked(o8b^, 1048576)))  # 8
    # A stream cut by its deadline, what it had sent kept.
    var slow = k.count(now_ns() + 300_000_000)
    var w9 = range_writer(0, 1000, 20)
    _ = __await slow.send(w9)
    slow.finish()
    var acc9 = ints_new()
    var got9 = __await slow.recv()
    while got9 == 1:
        _ = gather(acc9, slow)
        got9 = __await slow.recv()
    note(dest, String(ended(slow, got9), " ", ints_text(acc9).startswith("0,1,2")))  # 9
    # A server that isn't there.
    var nowhere = client_of(gone)
    var o10 = __await nowhere.echo(m, in_five())
    note(dest, String(grpc_status(o10.error.code)))  # 10
    close_chan(gone)
    if py:
        # Metadata there and back.
        var tagged = chan_at(addr)[].call("/kitchen.v1.Kitchen/Echo", in_five())
        _ = tagged.metadata("x-tag", "kept")
        var w11 = num_writer(0)
        _ = __await tagged.send(w11)
        tagged.finish()
        var got11 = __await tagged.recv()
        var end11 = __await tagged.recv()
        note(dest, String(got11, " ", ended(tagged, end11), " ", tagged.header("x-tag-first"), " ", tagged.trailer("x-tag-last"), " ",
                          tagged.header("grpc-encoding")))  # 11
        # A call dropped part way: the server's handler is told.
        var was = __await given_up(addr)
        var dropped = k.count(in_five())
        var w12 = range_writer(0, 1000, 20)
        _ = __await dropped.send(w12)
        dropped.finish()
        var first = __await dropped.recv()
        var second = __await dropped.recv()
        let_go(dropped^)
        _ = __await sleep_ms(300)
        var now = __await given_up(addr)
        note(dest, String(first, " ", second, " ", now - was))  # 12
    close_chan(addr)
    return 0


@no_inline
def one_done(tally: Int, i: Int, var o: TaskOutcome[Everything]):
    var counts = _Ints(unsafe_from_address=tally)
    var ok = False
    if o.is_success():
        var m = o.take_value()
        ok = m.i32 == i and m.text.byte_length() == i % 97
    counts[][0 if ok else 1] += 1


@no_inline
def numbered(i: Int) -> Everything:
    var m = Everything()
    m.i32 = i
    m.text = String("n") * (i % 97)
    return m^


__async def one(addr: Int, i: Int, tally: Int) -> Int:
    var k = client_of(addr)
    var m = numbered(i)
    var o = __await k.echo(m, in_five())
    one_done(tally, i, o^)
    return 0


@no_inline
def spawn_many(addr: Int, n: Int, tally: Int):
    for i in range(n):
        spawn(one(addr, i, tally)).detach()


@no_inline
def finished(tally: Int) -> Int:
    var counts = _Ints(unsafe_from_address=tally)
    return counts[][0] + counts[][1]


__async def many(addr: Int, n: Int, tally: Int) -> Int:
    spawn_many(addr, n, tally)
    while finished(tally) < n:
        _ = __await sleep_ms(1)
    close_chan(addr)
    return 0


__async def coded(addr: Int, dest: Int) -> Int:
    """Over a channel that sends its messages gzip-coded."""
    var k = client_of(addr)
    var large = big(600000)
    var o = __await k.echo(large, in_five())
    note(dest, checked(o^, 600000))
    var m = sample()
    var o2 = __await k.echo(m, in_five())
    note(dest, echoed(o2^))
    close_chan(addr)
    return 0


@no_inline
def gzip_channel(port: Int) raises -> GrpcChannel:
    var config = GrpcChannelConfig(String("http://127.0.0.1:", port))
    config.compress = "gzip"
    return GrpcChannel(config)


@no_inline
def check(name: StringSpan, got: StringSpan, want: StringSpan) -> Int:
    if got == want:
        print("ok  ", name)
        return 0
    print("FAIL", name, ": got [", got, "] want [", want, "]")
    return 1


def main() raises:
    var args = argv()
    var port = Int(String(args[1])) if len(args) > 1 else 18571
    var py = len(args) > 2 and String(args[2]) == "py"
    var bad = 0

    var channel = GrpcChannel(String("http://127.0.0.1:", port))
    var gone = GrpcChannel("http://127.0.0.1:1")
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(calls(Int(Pointer(to=channel)), Int(Pointer(to=gone)), py, Int(Pointer(to=out))))
    _ = rt^
    while len(out) < 13:
        out.append("missing")
    bad += check("a unary call, every field back", out[0], "-7|1099511627776|True|héllo, gRPC|300|2.5|inside|-3|True|2|2|False")
    bad += check("a status with its message", out[1], String(GRPC_NOT_FOUND, " as asked: 100% ünïcode"))
    bad += check("a server stream", out[2], "0 0 0 3,4,5,6,7")
    bad += check("a client stream", out[3], "1 5050/100 0 0")
    bad += check("both ways, each answered before the next is sent", out[4], "0 0 2,4,8,16,32,64,128,256,512,1024")
    bad += check("a deadline: DEADLINE_EXCEEDED, when it passed", out[5], String(GRPC_DEADLINE_EXCEEDED, " True"))
    bad += check("a call within its deadline", out[6], "1")
    bad += check("a method the service doesn't have: UNIMPLEMENTED", out[7], String(GRPC_UNIMPLEMENTED))
    if py:
        bad += check("600 KB each way, and a megabyte", out[8], "600000 0; 1048576 0")
    else:
        bad += check("600 KB each way; a megabyte is past this server's limit", out[8],
                     "600000 0; failed 8 the message is larger than the server takes")
    bad += check("a stream cut by its deadline, what it had sent kept", out[9], String("-1 ", GRPC_DEADLINE_EXCEEDED, " True"))
    bad += check("a server that isn't there: UNAVAILABLE", out[10], String(GRPC_UNAVAILABLE))
    if py:
        bad += check("metadata there and back, initial and trailing; the reply gzip-coded", out[11], "1 0 0 kept kept gzip")
        bad += check("a call dropped part way: the server's handler is told", out[12], "1 1 1")
    _ = channel^
    _ = gone^

    var channel3 = gzip_channel(port)
    var out3 = List[String]()
    var rt3 = Runtime()
    _ = rt3.block_on(coded(Int(Pointer(to=channel3)), Int(Pointer(to=out3))))
    _ = rt3^
    while len(out3) < 2:
        out3.append("missing")
    bad += check("messages sent gzip-coded: 600 KB each way", out3[0], "600000 0")
    bad += check("... and a short one, every field back", out3[1], "-7|1099511627776|True|héllo, gRPC|300|2.5|inside|-3|True|2|2|False")
    _ = channel3^

    var channel2 = GrpcChannel(String("http://127.0.0.1:", port))
    var tally = List[Int](length=2, fill=0)
    var rt2 = Runtime()
    _ = rt2.block_on(many(Int(Pointer(to=channel2)), 200, Int(Pointer(to=tally))))
    _ = rt2^
    bad += check("200 calls at once", String(tally[0], " ok, ", tally[1], " bad"), "200 ok, 0 bad")
    _ = channel2^

    if bad > 0:
        print(bad, "failed")
        exit(1)
    print("all passed")
