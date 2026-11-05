# The Redis client (mojo_http/redis/) against a real server, as
# scripts/redis-check.sh starts it: redis:7 twice, one open, one wanting a
# password. PING, SET/GET/DEL, a time to live that passes, nil, an error
# reply that leaves the connection usable, INCR, MGET's array, `send`
# without waiting, a deadline that passes, 500 commands at once over at
# most 4 connections, AUTH and SELECT and a wrong password, a port with
# nothing on it, `close()`; then handlers on two workers. With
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
from mojo_http.redis import ERR_REDIS, ERR_REDIS_AUTH, ERR_REDIS_CONNECT, Cmd, Redis, Reply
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
