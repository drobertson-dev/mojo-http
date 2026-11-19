# The Redis client (mojo_http/redis/) against a real server, as
# scripts/redis-check.sh starts it: redis:7 twice, one open, one wanting a
# password. PING, SET/GET/DEL, a time to live that passes, nil, an error
# reply that leaves the connection usable, INCR, MGET's array, `send`
# without waiting, a deadline that passes, 500 commands at once over at
# most 4 connections, AUTH and SELECT and a wrong password, a port with
# nothing on it, `close()`; pub/sub (100 messages in order, a deadline, a
# 100 KB payload, a pattern, the connection killed and the subscription
# back, the inbox's bound, closing); then handlers on two workers. With
# REDIS_TLS_PORT, a third server's TLS (`rediss://`): verified for its
# chain, unverified, refused for its name and for an unknown root, and 500
# commands at once over it.
#
# Usage: redis_check PORT AUTH_PORT [HOST]    (prints "ok NAME"; exit 1 on a
# failure). HOST defaults to 127.0.0.1, and the first checks reach it as
# `localhost` then: a lookup.

from std.ffi import _Global
from std.os import abort, getenv, setenv
from std.sys import argv, exit

from mojo_http.client.client import Client, ClientTlsConfig
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import Request as OutRequest, Response as OutResponse
from mojo_http.http import HttpServer, Request, Response, Router
from mojo_http.redis import ERR_REDIS, ERR_REDIS_AUTH, ERR_REDIS_CONNECT, ERR_REDIS_LOST, Cmd, Redis, Reply, Subscription
from mojo_http.runtime import Runtime, now_ns, sleep_ms, spawn
from mojo_http.runtime.io import ERR_CLOSED, ERR_TIMED_OUT

comptime _Out = Pointer[List[String], MutUntrackedOrigin]
comptime _Db = Pointer[Redis, MutUntrackedOrigin]


@no_inline
def rec(dest: Int, var o: TaskOutcome[Reply]):
    """`kind:text` (`int` for integers, `n=...` for arrays), or `failed CODE`."""
    var text: String
    if o.is_success():
        var r = o.take_value()
        if r.kind() == 5:
            var s = String("array:", r.len())
            for i in range(r.len()):
                var p = r.item(i)
                s += String(",", "nil" if r.is_nil(p) else String(r.text(p)))
            text = s^
        elif r.kind() == 3:
            text = String("int:", r.int())
        elif r.is_nil():
            text = "nil"
        else:
            text = String(r.kind(), ":", r.text())
    elif o.kind == TaskOutcome[Reply].CANCELLED:
        text = "cancelled"
    else:
        text = String("failed ", o.error.code)
    _Out(unsafe_from_address=dest)[].append(text^)


@no_inline
def db_at(addr: Int) -> _Db:
    return _Db(unsafe_from_address=addr)


@no_inline
def close_db(addr: Int):
    db_at(addr)[].close()


@no_inline
def send_counter(addr: Int):
    db_at(addr)[].send(Cmd("SET").arg("mojo:sent").arg("fire-and-forget"))


@no_inline
def ping() -> Cmd:
    return Cmd("PING")


@no_inline
def incr() -> Cmd:
    return Cmd("INCR").arg("mojo:n")


@no_inline
def mget() -> Cmd:
    return Cmd("MGET").arg("mojo:a").arg("mojo:missing").arg("mojo:n")


@no_inline
def lpush_wrong() -> Cmd:
    return Cmd("LPUSH").arg("mojo:a").arg("x")


@no_inline
def blpop() -> Cmd:
    return Cmd("BLPOP").arg("mojo:empty-list").arg("1")


@no_inline
def flush() -> Cmd:
    return Cmd("DEL").arg("mojo:a").arg("mojo:n").arg("mojo:sent").arg("mojo:ttl")


__async def basics(addr: Int, dest: Int) -> Int:
    var db = db_at(addr)
    var c0 = ping()
    var o0 = __await db[].run(c0)
    rec(dest, o0^)
    var c1 = flush()
    var o1 = __await db[].run(c1)
    rec(dest, o1^)
    var o2 = __await db[].set("mojo:a", "héllo".as_bytes())
    rec(dest, o2^)
    var o3 = __await db[].get("mojo:a")
    rec(dest, o3^)
    var o4 = __await db[].get("mojo:missing")
    rec(dest, o4^)
    var c5 = lpush_wrong()
    var o5 = __await db[].run(c5)
    rec(dest, o5^)
    var c6 = incr()
    var o6 = __await db[].run(c6)
    rec(dest, o6^)
    var c7 = mget()
    var o7 = __await db[].run(c7)
    rec(dest, o7^)
    var o8 = __await db[].set("mojo:ttl", "short".as_bytes(), ttl_ms=100)
    rec(dest, o8^)
    _ = __await sleep_ms(250)
    var o9 = __await db[].get("mojo:ttl")
    rec(dest, o9^)
    send_counter(addr)
    var o10 = __await db[].get("mojo:sent")
    rec(dest, o10^)
    var c11 = blpop()
    var o11 = __await db[].run(c11, now_ns() + 100_000_000)
    rec(dest, o11^)
    var o12 = __await db[].delete("mojo:a")
    rec(dest, o12^)
    var o13 = __await db[].delete("mojo:a")
    rec(dest, o13^)
    close_db(addr)
    var o14 = __await db[].get("mojo:a")
    rec(dest, o14^)
    return 0


@no_inline
def tally(dest: Int, i: Int, var o: TaskOutcome[Reply]):
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    if o.is_success():
        var r = o.take_value()
        if r.text() == String("v", i):
            counts[][0] += 1
            return
    counts[][1] += 1


@no_inline
def key(i: Int) -> String:
    return String("mojo:k", i)


@no_inline
def value(i: Int) -> String:
    return String("v", i)


__async def one(addr: Int, i: Int, dest: Int) -> Int:
    var k = key(i)
    var v = value(i)
    _ = __await db_at(addr)[].set(k, v.as_bytes(), ttl_ms=60000)
    var o = __await db_at(addr)[].get(k)
    tally(dest, i, o^)
    return 0


@no_inline
def spawn_many(addr: Int, n: Int, dest: Int):
    for i in range(n):
        spawn(one(addr, i, dest)).detach()


@no_inline
def finished(dest: Int) -> Int:
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    return counts[][0] + counts[][1]


@no_inline
def high_water(addr: Int, dest: Int):
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    counts[][2] = max(counts[][2], db_at(addr)[].connections())


__async def many(addr: Int, n: Int, dest: Int) -> Int:
    spawn_many(addr, n, dest)
    while finished(dest) < n:
        high_water(addr, dest)
        _ = __await sleep_ms(1)
    close_db(addr)
    return 0


# ------------------------------------------------------------- pub/sub


@no_inline
def note(dest: Int, var s: String):
    _Out(unsafe_from_address=dest)[].append(s^)


@no_inline
def int_of(var o: TaskOutcome[Reply]) -> Int:
    if not o.is_success():
        return -1
    var r = o.take_value()
    return r.int() if r.kind() == 3 else -1


@no_inline
def described(sub: Subscription) -> String:
    """`channel|pattern|payload` (a long payload as its length)."""
    var p = sub.payload()
    var body = String(sub.text()) if len(p) <= 64 else String("len=", len(p))
    return String(sub.channel(), "|", sub.pattern(), "|", body)


@no_inline
def msg_bytes(prefix: StaticString, i: Int) -> List[UInt8]:
    var s = String(prefix, i)
    return List[UInt8](s.as_bytes())


@no_inline
def big_payload() -> List[UInt8]:
    var b = List[UInt8](capacity=100_000)
    for i in range(100_000):
        b.append(UInt8(97 + i % 26))
    return b^


@no_inline
def channels(a: StaticString) -> List[String]:
    var l = List[String]()
    l.append(String(a))
    return l^


@no_inline
def kill_pubsub() -> Cmd:
    return Cmd("CLIENT").arg("KILL").arg("TYPE").arg("pubsub")


@no_inline
def in_order(count: Int, sub: Subscription, i: Int):
    """One more in `count` if the message is the one expected (`m<i>`)."""
    if String(sub.text()) == String("m", i) and String(sub.channel()) == "mh:chan":
        Pointer[Int, MutUntrackedOrigin](unsafe_from_address=count)[] += 1


@no_inline
def note_count(dest: Int, count: Int):
    note(dest, String(Pointer[Int, MutUntrackedOrigin](unsafe_from_address=count)[]))


@always_inline
__async def until_heard(addr: Int, channel: StaticString, want: Int) -> Int:
    """Publish `warmup` to `channel` until `want` subscribers get it (0:
    until none do): 0 once so, -1 after two seconds."""
    var db = db_at(addr)
    var start = now_ns()
    while True:
        var w = msg_bytes("warmup", 0)
        var o = __await db[].publish(channel, w)
        var n = int_of(o^)
        if (want > 0 and n >= want) or (want == 0 and n == 0):
            return 0
        if now_ns() - start > 2_000_000_000:
            return -1
        _ = __await sleep_ms(5)


@always_inline
__async def drain_warmups(sub_addr: Int) -> Int:
    """Take the warmup messages a subscription got; 0 once it's quiet."""
    var sub = Pointer[Subscription, MutUntrackedOrigin](unsafe_from_address=sub_addr)
    while True:
        var got = __await sub[].next(now_ns() + 30_000_000)
        if got != 1:
            return 0


__async def pubsub(addr: Int, dest: Int, count: Int) -> Int:
    var db = db_at(addr)
    var sub = db[].subscribe("mh:chan")
    note(dest, String(sub.ok()))  # 0
    note(dest, String(__await until_heard(addr, "mh:chan", 1)))  # 1
    _ = __await drain_warmups(Int(Pointer(to=sub)))
    var i = 0
    while i < 100:
        var m = msg_bytes("m", i)
        _ = __await db[].publish("mh:chan", m)
        i += 1
    var k = 0
    while k < 100:
        var got = __await sub.next(now_ns() + 2_000_000_000)
        if got == 1:
            in_order(count, sub, k)
        k += 1
    note_count(dest, count)  # 2: how many came in order
    var empty = __await sub.next(now_ns() + 50_000_000)
    note(dest, String(empty))  # 3: the deadline, nothing waiting
    var big = big_payload()
    var n_big = __await db[].publish("mh:chan", big)
    _ = n_big^
    var got_big = __await sub.next(now_ns() + 2_000_000_000)
    note(dest, String(got_big, " ", described(sub)))  # 4
    # A pattern.
    var psub = db[].psubscribe(channels("mh:p.*"))
    note(dest, String(__await until_heard(addr, "mh:p.warm", 1)))  # 5
    _ = __await drain_warmups(Int(Pointer(to=psub)))
    var one = msg_bytes("x", 1)
    _ = __await db[].publish("mh:p.one", one)
    var got_p = __await psub.next(now_ns() + 2_000_000_000)
    note(dest, String(got_p, " ", described(psub)))  # 6
    # Both connections killed: each says so once, then is back.
    var killed = __await db[].run(kill_pubsub())
    note(dest, String(int_of(killed^)))  # 7: two clients killed
    var lost = __await sub.next(now_ns() + 2_000_000_000)
    var lost_p = __await psub.next(now_ns() + 2_000_000_000)
    note(dest, String(lost == ERR_REDIS_LOST, " ", lost_p == ERR_REDIS_LOST))  # 8
    # The next `next` reconnects (at most once a second after the last).
    var nothing = __await sub.next(now_ns() + 1_500_000_000)
    _ = nothing
    note(dest, String(__await until_heard(addr, "mh:chan", 1)))  # 9
    _ = __await drain_warmups(Int(Pointer(to=sub)))
    var again = msg_bytes("again", 1)
    _ = __await db[].publish("mh:chan", again)
    var got_again = __await sub.next(now_ns() + 2_000_000_000)
    note(dest, String(got_again, " ", described(sub)))  # 10
    # Closing: dropped, and no one hears the channel after.
    _ = sub^
    _ = psub^
    note(dest, String(__await until_heard(addr, "mh:chan", 0)))  # 11
    # The inbox's bound: 5 kept of 10, the oldest dropped.
    var small = db[].subscribe("mh:small", max_pending=5)
    note(dest, String(__await until_heard(addr, "mh:small", 1)))  # 12
    _ = __await drain_warmups(Int(Pointer(to=small)))
    var j = 0
    while j < 10:
        var d = msg_bytes("d", j)
        _ = __await db[].publish("mh:small", d)
        j += 1
    _ = __await sleep_ms(50)
    var first = __await small.next(now_ns() + 1_000_000_000)
    note(dest, String(first, " ", described(small), " dropped ", small.dropped(), " pending ", small.pending()))  # 13
    _ = small^
    close_db(addr)
    return 0


__async def ping_once(addr: Int, dest: Int) -> Int:
    var c = ping()
    var o = __await db_at(addr)[].run(c)
    rec(dest, o^)
    close_db(addr)
    return 0


@no_inline
def check(name: StringSpan, got: StringSpan, want: StringSpan) -> Int:
    if got == want:
        print("ok  ", name)
        return 0
    print("FAIL", name, ": got [", got, "] want [", want, "]")
    return 1


@no_inline
def set_big() -> Cmd:
    return Cmd("SET").arg("mojo:big").arg(String("0123456789abcdef") * 131072)


@no_inline
def get_big() -> Cmd:
    return Cmd("GET").arg("mojo:big")


@no_inline
def rec_len(dest: Int, var o: TaskOutcome[Reply]):
    """The reply's kind and length, or `failed CODE`."""
    var out = Pointer[List[String], MutUntrackedOrigin](unsafe_from_address=dest)
    if o.is_success():
        var r = o.take_value()
        out[].append(String(r.kind(), ":", r.text().byte_length()))
    else:
        out[].append(String("failed ", o.error.code))


__async def big_once(addr: Int, dest: Int) -> Int:
    """Two megabytes there and back: more than a TLS session's record
    buffer holds, so it fills, again and again."""
    var s = set_big()
    var o1 = __await db_at(addr)[].run(s)
    rec_len(dest, o1^)
    var g = get_big()
    var o2 = __await db_at(addr)[].run(g)
    rec_len(dest, o2^)
    close_db(addr)
    return 0


def run_ping(url: String, want: String, name: String) raises -> Int:
    var db = Redis(url)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(ping_once(Int(Pointer(to=db)), Int(Pointer(to=out))))
    var got = out[0] if len(out) > 0 else String("nothing")
    _ = db^
    return check(name, got, want)


# ------------------------------------------------------------ in a server


@fieldwise_init
struct _Holder(Movable):
    var db: Redis


def _make_holder() -> _Holder:
    try:
        return _Holder(Redis(getenv("REDIS_CHECK_URL")))
    except e:
        abort(String(e))


@no_inline
def _server_db() -> Int:
    try:
        return Int(Pointer(to=_Global["redis_check.db", _make_holder].get_or_create_ptr()[].db))
    except:
        abort("no db")


@no_inline
def answer(res: Response, var o: TaskOutcome[Reply]):
    if o.is_success():
        var r = o.take_value()
        res.text(String(r.int()))
    else:
        res.status(500)
        res.text(String("failed ", o.error.code, " ", o.error.message))


@no_inline
def hits() -> Cmd:
    return Cmd("INCR").arg("mojo:hits")


__async def counter(req: Request, res: Response) -> Int:
    var c = hits()
    var o = __await db_at(_server_db())[].run(c)
    answer(res, o^)
    return 0


@no_inline
def make_req(port: Int) -> OutRequest:
    try:
        return OutRequest(String("http://127.0.0.1:", port, "/count"))
    except e:
        abort(String(e))


@no_inline
def make_client() -> Client:
    try:
        return Client(ClientTlsConfig(), capacity=8, per_origin=8)
    except e:
        abort(String(e))


@no_inline
def rec_http(dest: Int, var o: TaskOutcome[OutResponse]):
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    if o.is_success() and o.take_value().status == 200:
        counts[][0] += 1
    else:
        counts[][1] += 1


__async def http_calls(port: Int, n: Int, dest: Int) -> Int:
    var client = make_client()
    var i = 0
    while i < n:
        var req = make_req(port)
        var o = __await client.request(req)
        rec_http(dest, o^)
        i += 1
    return 0


def main() raises:
    var args = argv()
    var port = Int(args[1]) if len(args) > 1 else 56379
    var auth_port = Int(args[2]) if len(args) > 2 else 56380
    var host = String(args[3]) if len(args) > 3 else String("127.0.0.1")
    var named = host.copy() if len(args) > 3 else String("localhost")
    var bad = 0

    var db = Redis(String("redis://", named, ":", port), max_conns=2)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(basics(Int(Pointer(to=db)), Int(Pointer(to=out))))
    _ = rt^
    while len(out) < 15:
        out.append("missing")
    bad += check("PING", out[0], "1:PONG")
    bad += check("DEL several", String("int") if out[1].startswith("int:") else out[1].copy(), "int")
    bad += check("SET", out[2], "1:OK")
    bad += check("GET", out[3], "4:héllo")
    bad += check("GET a missing key", out[4], "nil")
    bad += check("an error reply", out[5], String("failed ", ERR_REDIS))
    bad += check("usable after it: INCR", out[6], "int:1")
    bad += check("MGET's array", out[7], "array:3,héllo,nil,1")
    bad += check("SET with PX", out[8], "1:OK")
    bad += check("expired", out[9], "nil")
    bad += check("send, then GET", out[10], "4:fire-and-forget")
    bad += check("a deadline", out[11], String("failed ", ERR_TIMED_OUT))
    bad += check("DEL", out[12], "int:1")
    bad += check("DEL again", out[13], "int:0")
    bad += check("closed", out[14], String("failed ", ERR_CLOSED))
    _ = db^

    var dps = Redis(String("redis://", host, ":", port), max_conns=2)
    var ps = List[String]()
    var in_order_count = List[Int](length=1, fill=0)  # on the heap: an Int local's address doesn't keep it (rule 8)
    var rtp = Runtime()
    _ = rtp.block_on(pubsub(Int(Pointer(to=dps)), Int(Pointer(to=ps)), Int(in_order_count.unsafe_ptr())))
    _ = rtp^
    _ = in_order_count^
    while len(ps) < 14:
        ps.append("missing")
    bad += check("subscribe", ps[0], "True")
    bad += check("subscribed: a publish reaches it", ps[1], "0")
    bad += check("100 messages, in order", ps[2], "100")
    bad += check("a deadline with nothing waiting", ps[3], "0")
    bad += check("100 KB", ps[4], "1 mh:chan||len=100000")
    bad += check("psubscribe: heard", ps[5], "0")
    bad += check("psubscribe: the pattern and the channel", ps[6], "1 mh:p.one|mh:p.*|x1")
    bad += check("CLIENT KILL TYPE pubsub", ps[7], "2")
    bad += check("each says its connection went, once", ps[8], "True True")
    bad += check("subscribed again", ps[9], "0")
    bad += check("and hears it", ps[10], "1 mh:chan||again1")
    bad += check("closed: no one hears the channel", ps[11], "0")
    bad += check("max_pending: subscribed", ps[12], "0")
    bad += check("max_pending: the oldest dropped", ps[13], "1 mh:small||d5 dropped 5 pending 4")
    _ = dps^

    var db2 = Redis(String("redis://", host, ":", port), max_conns=4)
    var counts = List[Int](length=3, fill=0)
    var rt2 = Runtime()
    _ = rt2.block_on(many(Int(Pointer(to=db2)), 500, Int(Pointer(to=counts))))
    _ = rt2^
    bad += check("500 SET+GET at once", String(counts[0], " ok, ", counts[1], " bad"), "500 ok, 0 bad")
    bad += check("pool within its cap", String(counts[2] >= 1 and counts[2] <= 4), "True")
    _ = db2^

    bad += run_ping(String("redis://:sesame@", host, ":", auth_port, "/2"), "1:PONG", "AUTH and SELECT")
    bad += run_ping(String("redis://default:sesame@", host, ":", auth_port), "1:PONG", "AUTH with a user")
    bad += run_ping(String("redis://:wrong@", host, ":", auth_port), String("failed ", ERR_REDIS_AUTH), "a wrong password")
    bad += run_ping(String("redis://", host, ":", auth_port), String("failed ", ERR_REDIS), "no password where one is wanted")
    bad += run_ping(String("redis://127.0.0.1:1"), String("failed ", ERR_REDIS_CONNECT), "nothing listening")

    var tls_port = getenv("REDIS_TLS_PORT")
    if tls_port.byte_length() > 0:
        var ca = String("tests/tls/data/test_ecdsa_cert.pem")
        var base = String("rediss://127.0.0.1:", tls_port)
        bad += run_ping(String(base, "?ca_file=", ca, "&verify=ca"), "1:PONG", "TLS: the chain verified")
        bad += run_ping(String(base, "?verify=none"), "1:PONG", "TLS: unverified")
        bad += run_ping(String(base, "?ca_file=", ca), String("failed ", ERR_REDIS_CONNECT), "TLS: refused, the certificate is for another name")
        bad += run_ping(base.copy(), String("failed ", ERR_REDIS_CONNECT), "TLS: refused, an unknown root")
        var db3 = Redis(String(base, "?ca_file=", ca, "&verify=ca"), max_conns=4)
        var tc = List[Int](length=3, fill=0)
        var rt4 = Runtime()
        _ = rt4.block_on(many(Int(Pointer(to=db3)), 500, Int(Pointer(to=tc))))
        _ = rt4^
        bad += check("TLS: 500 SET+GET at once", String(tc[0], " ok, ", tc[1], " bad"), "500 ok, 0 bad")
        _ = db3^
        var db4 = Redis(String(base, "?ca_file=", ca, "&verify=ca"))
        var outb = List[String]()
        var rt5 = Runtime()
        _ = rt5.block_on(big_once(Int(Pointer(to=db4)), Int(Pointer(to=outb))))
        _ = rt5^
        bad += check("TLS: 2 MiB set", outb[0] if len(outb) > 0 else String("nothing"), "1:2")
        bad += check("TLS: 2 MiB got", outb[1] if len(outb) > 1 else String("nothing"), "4:2097152")
        _ = db4^

    _ = setenv("REDIS_CHECK_URL", String("redis://", host, ":", port))
    var r = Router()
    r.get[counter]("/count")
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=2)
    var hc = List[Int](length=2, fill=0)
    var rt3 = Runtime()
    _ = rt3.block_on(http_calls(server.port(), 50, Int(Pointer(to=hc))))
    _ = rt3^
    bad += check("commands from handlers", String(hc[0], " ok, ", hc[1], " bad"), "50 ok, 0 bad")
    server.shutdown(5000)
    _ = server.join()

    if bad > 0:
        print(bad, "failed")
        exit(1)
    print("all passed")
