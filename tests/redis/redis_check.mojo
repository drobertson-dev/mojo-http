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
# commands at once over it. Transactions (`multi`): a batch run as one, a
# command that fails while running, one Redis won't queue, WATCH with the
# key unchanged and changed, a transaction dropped and one discarded, its
# connection killed before EXEC, 50 tasks raising one counter by watching
# it, a WATCH waiting its turn past its deadline, and a batch on a shared
# connection with other commands around it.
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
from mojo_http.redis import (
    ERR_REDIS,
    ERR_REDIS_AUTH,
    ERR_REDIS_CHANGED,
    ERR_REDIS_CONNECT,
    ERR_REDIS_LOST,
    Cmd,
    Redis,
    RedisTransaction,
    Reply,
    Subscription,
)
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


# ------------------------------------------------------------- transactions


@no_inline
def rec_tx(dest: Int, var o: TaskOutcome[Reply]):
    """EXEC's outcome: `array:N` and each reply (`!` for one that failed
    while running), or `failed CODE`."""
    var text: String
    if o.is_success():
        var r = o.take_value()
        var s = String("array:", r.len())
        for i in range(r.len()):
            var p = r.item(i)
            if r.is_error(p):
                s += ",!"
            elif r.is_nil(p):
                s += ",nil"
            elif r.kind(p) == 3:
                s += String(",", r.int(p))
            else:
                s += String(",", r.text(p))
        text = s^
    elif o.kind == TaskOutcome[Reply].CANCELLED:
        text = "cancelled"
    else:
        text = String("failed ", o.error.code)
    _Out(unsafe_from_address=dest)[].append(text^)


@no_inline
def rec_why(dest: Int, o: TaskOutcome[Reply]):
    """A failure's code, and whether its text has EXEC's reason and the
    refused command's."""
    var m = o.error.message.copy()
    _Out(unsafe_from_address=dest)[].append(String(o.error.code, " ", "EXECABORT" in m, " ", "unknown command" in m))


@no_inline
def cmd2(a: StringSpan, b: StringSpan) -> Cmd:
    return Cmd(a).arg(b)


@no_inline
def cmd3(a: StringSpan, b: StringSpan, c: StringSpan) -> Cmd:
    return Cmd(a).arg(b).arg(c)


@no_inline
def tx_flush() -> Cmd:
    return Cmd("DEL").arg("mojo:t").arg("mojo:u").arg("mojo:ctr").arg("mojo:pair")


@no_inline
def let_go(var tx: RedisTransaction):
    pass


__async def tx_batches(addr: Int, dest: Int) -> Int:
    var db = db_at(addr)
    var f = tx_flush()
    _ = __await db[].run(f)
    var t1 = db[].multi()
    t1.add(cmd3("SET", "mojo:t", "1"))
    t1.add(cmd2("INCR", "mojo:t"))
    t1.add(cmd2("GET", "mojo:t"))
    note(dest, String(t1.queued()))  # 0
    var e1 = __await t1.exec()
    rec_tx(dest, e1^)  # 1
    var t2 = db[].multi()
    t2.add(cmd3("LPUSH", "mojo:t", "x"))
    t2.add(cmd2("INCR", "mojo:t"))
    var e2 = __await t2.exec()
    rec_tx(dest, e2^)  # 2
    var t3 = db[].multi()
    t3.add(cmd2("INCR", "mojo:t"))
    t3.add(cmd2("NOSUCHCOMMAND", "x"))
    var e3 = __await t3.exec()
    rec_why(dest, e3)  # 3
    var g3 = __await db[].get("mojo:t")
    rec(dest, g3^)  # 4
    var t4 = db[].multi()
    var e4 = __await t4.exec()
    rec_tx(dest, e4^)  # 5: nothing added
    var e5 = __await t4.exec()
    rec_tx(dest, e5^)  # 6: over
    var t6 = db[].multi()
    t6.add(cmd2("INCR", "mojo:t"))
    t6.discard()
    var e6 = __await t6.exec()
    rec_tx(dest, e6^)  # 7
    var g6 = __await db[].get("mojo:t")
    rec(dest, g6^)  # 8
    close_db(addr)
    return 0


__async def tx_watches(addr: Int, dest: Int) -> Int:
    var db = db_at(addr)
    var s0 = cmd3("SET", "mojo:t", "3")
    _ = __await db[].run(s0)
    var t1 = db[].multi()
    var w1 = __await t1.watch("mojo:t")
    rec(dest, w1^)  # 0
    var c1 = cmd2("GET", "mojo:t")
    var r1 = __await t1.run(c1)
    rec(dest, r1^)  # 1
    t1.add(cmd3("SET", "mojo:t", "10"))
    var e1 = __await t1.exec()
    rec_tx(dest, e1^)  # 2
    # Changed by another before EXEC.
    var t2 = db[].multi()
    _ = __await t2.watch("mojo:t")
    var s2 = cmd3("SET", "mojo:t", "77")
    _ = __await db[].run(s2)
    t2.add(cmd3("SET", "mojo:t", "11"))
    var e2 = __await t2.exec()
    rec_tx(dest, e2^)  # 3
    var g2 = __await db[].get("mojo:t")
    rec(dest, g2^)  # 4
    # Dropped after its WATCH: nothing ran, and the next transaction, on the
    # same connection, isn't spoiled by a key the dropped one watched.
    var t3 = db[].multi()
    _ = __await t3.watch("mojo:t")
    t3.add(cmd3("SET", "mojo:t", "12"))
    let_go(t3^)
    var s3 = cmd3("SET", "mojo:t", "78")
    _ = __await db[].run(s3)
    var t4 = db[].multi()
    _ = __await t4.watch("mojo:u")
    t4.add(cmd3("SET", "mojo:u", "1"))
    var e4 = __await t4.exec()
    rec_tx(dest, e4^)  # 5
    var g4 = __await db[].get("mojo:t")
    rec(dest, g4^)  # 6
    # Several keys, and a discard: its watch is forgotten too.
    var t5 = db[].multi()
    var keys = two_keys()
    var w5 = __await t5.watch(keys)
    rec(dest, w5^)  # 7
    t5.discard()
    var w5b = __await t5.watch("mojo:t")
    rec(dest, w5b^)  # 8: over
    close_db(addr)
    return 0


@no_inline
def two_keys() -> List[String]:
    var keys = List[String]()
    keys.append("mojo:t")
    keys.append("mojo:u")
    return keys^


@no_inline
def kill_normal() -> Cmd:
    return Cmd("CLIENT").arg("KILL").arg("TYPE").arg("normal")


__async def tx_lost(addr: Int, dest: Int) -> Int:
    """The transaction's connection goes between its WATCH and its EXEC."""
    var db = db_at(addr)
    var s0 = cmd3("SET", "mojo:t", "5")
    _ = __await db[].run(s0)
    var t1 = db[].multi()
    _ = __await t1.watch("mojo:t")
    var k = kill_normal()
    var killed = __await db[].run(k)
    note(dest, String(int_of(killed^) >= 1))  # 0
    _ = __await sleep_ms(100)
    t1.add(cmd3("SET", "mojo:t", "13"))
    var e1 = __await t1.exec()
    rec_tx(dest, e1^)  # 1
    var g1 = __await db[].get("mojo:t")
    rec(dest, g1^)  # 2
    var t2 = db[].multi()
    var w2 = __await t2.watch("mojo:t")
    rec(dest, w2^)  # 3
    t2.add(cmd3("SET", "mojo:t", "14"))
    var e2 = __await t2.exec()
    rec_tx(dest, e2^)  # 4
    close_db(addr)
    return 0


__async def tx_turns(addr: Int, dest: Int) -> Int:
    """One connection for transactions (max_conns=1): a second WATCH waits
    its turn, past its deadline, and is served once the first has gone."""
    var db = db_at(addr)
    var t1 = db[].multi()
    var w1 = __await t1.watch("mojo:t")
    rec(dest, w1^)  # 0
    var t2 = db[].multi()
    var w2 = __await t2.watch("mojo:u", now_ns() + 100_000_000)
    rec(dest, w2^)  # 1
    let_go(t2^)
    var t3 = db[].multi()
    t1.add(cmd3("SET", "mojo:t", "20"))
    var e1 = __await t1.exec()
    rec_tx(dest, e1^)  # 2
    var w3 = __await t3.watch("mojo:t")
    rec(dest, w3^)  # 3
    t3.add(cmd3("SET", "mojo:t", "21"))
    var e3 = __await t3.exec()
    rec_tx(dest, e3^)  # 4
    close_db(addr)
    return 0


@no_inline
def next_of(var o: TaskOutcome[Reply]) -> Cmd:
    """SET mojo:ctr to one more than the GET read."""
    var n = 0
    if o.is_success():
        var r = o.take_value()
        n = r.int()
    return Cmd("SET").arg("mojo:ctr").arg_int(n + 1)


@no_inline
def bumped(dest: Int, var o: TaskOutcome[Reply]) -> Int:
    """1 done, 0 to try again (the counter changed), -1 failed."""
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    if o.is_success():
        counts[][0] += 1
        return 1
    if o.error.code == ERR_REDIS_CHANGED:
        counts[][2] += 1
        return 0
    counts[][1] += 1
    return -1


__async def bump(addr: Int, dest: Int) -> Int:
    """Raise mojo:ctr by one, by watching it: again whenever it changed."""
    while True:
        var tx = db_at(addr)[].multi()
        _ = __await tx.watch("mojo:ctr")
        var g = cmd2("GET", "mojo:ctr")
        var r = __await tx.run(g)
        tx.add(next_of(r^))
        var e = __await tx.exec()
        if bumped(dest, e^) != 0:
            return 0


@no_inline
def spawn_bumps(addr: Int, n: Int, dest: Int):
    for _ in range(n):
        spawn(bump(addr, dest)).detach()


__async def tx_counter(addr: Int, n: Int, dest: Int, said: Int) -> Int:
    var f = cmd2("DEL", "mojo:ctr")
    _ = __await db_at(addr)[].run(f)
    spawn_bumps(addr, n, dest)
    while finished(dest) < n:
        _ = __await sleep_ms(1)
    var g = __await db_at(addr)[].get("mojo:ctr")
    rec(said, g^)
    close_db(addr)
    return 0


@no_inline
def paired(dest: Int, var o: TaskOutcome[Reply]):
    """Two INCRs in one EXEC: the second's value follows the first's."""
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    if o.is_success():
        var r = o.take_value()
        if r.len() == 2 and r.int(r.item(1)) == r.int(r.item(0)) + 1:
            counts[][0] += 1
            return
    counts[][1] += 1


__async def incr_pair(addr: Int, dest: Int) -> Int:
    var tx = db_at(addr)[].multi()
    tx.add(cmd2("INCR", "mojo:pair"))
    tx.add(cmd2("INCR", "mojo:pair"))
    var e = __await tx.exec()
    paired(dest, e^)
    return 0


__async def incr_alone(addr: Int, dest: Int) -> Int:
    var c = cmd2("INCR", "mojo:pair")
    var o = __await db_at(addr)[].run(c)
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    counts[][0 if int_of(o^) > 0 else 1] += 1
    return 0


@no_inline
def spawn_pairs(addr: Int, n: Int, dest: Int):
    for i in range(n):
        if i % 2 == 0:
            spawn(incr_pair(addr, dest)).detach()
        else:
            spawn(incr_alone(addr, dest)).detach()


__async def tx_shared(addr: Int, n: Int, dest: Int, said: Int) -> Int:
    """Batches and single commands at once on one shared connection."""
    var f = cmd2("DEL", "mojo:pair")
    _ = __await db_at(addr)[].run(f)
    spawn_pairs(addr, n, dest)
    while finished(dest) < n:
        _ = __await sleep_ms(1)
    var g = __await db_at(addr)[].get("mojo:pair")
    rec(said, g^)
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

    var dtx = Redis(String("redis://", host, ":", port), max_conns=2)
    var tb = List[String]()
    var rtb = Runtime()
    _ = rtb.block_on(tx_batches(Int(Pointer(to=dtx)), Int(Pointer(to=tb))))
    _ = rtb^
    while len(tb) < 9:
        tb.append("missing")
    bad += check("multi: three queued", tb[0], "3")
    bad += check("multi: run as one", tb[1], "array:3,OK,2,2")
    bad += check("multi: one fails while running, the rest run", tb[2], "array:2,!,3")
    bad += check("multi: one Redis won't queue fails the EXEC, with both reasons", tb[3], String(ERR_REDIS, " True True"))
    bad += check("multi: and nothing ran", tb[4], "4:3")
    bad += check("multi: nothing added", tb[5], "array:0")
    bad += check("multi: over after its EXEC", tb[6], String("failed ", ERR_CLOSED))
    bad += check("multi: discarded", tb[7], String("failed ", ERR_CLOSED))
    bad += check("multi: and nothing ran", tb[8], "4:3")
    _ = dtx^

    var dtw = Redis(String("redis://", host, ":", port), max_conns=2)
    var tw = List[String]()
    var rtw = Runtime()
    _ = rtw.block_on(tx_watches(Int(Pointer(to=dtw)), Int(Pointer(to=tw))))
    _ = rtw^
    while len(tw) < 9:
        tw.append("missing")
    bad += check("watch", tw[0], "1:OK")
    bad += check("watch: read on its connection", tw[1], "4:3")
    bad += check("watch: unchanged, it runs", tw[2], "array:1,OK")
    bad += check("watch: changed by another, nothing runs", tw[3], String("failed ", ERR_REDIS_CHANGED))
    bad += check("watch: the other's value stands", tw[4], "4:77")
    bad += check("watch: a dropped transaction's watch is forgotten", tw[5], "array:1,OK")
    bad += check("watch: and what it queued never ran", tw[6], "4:78")
    bad += check("watch: several keys", tw[7], "1:OK")
    bad += check("watch: over once discarded", tw[8], String("failed ", ERR_CLOSED))
    _ = dtw^

    var dtl = Redis(String("redis://", host, ":", port), max_conns=2)
    var tl = List[String]()
    var rtl = Runtime()
    _ = rtl.block_on(tx_lost(Int(Pointer(to=dtl)), Int(Pointer(to=tl))))
    _ = rtl^
    while len(tl) < 5:
        tl.append("missing")
    bad += check("watch: its connection killed", tl[0], "True")
    bad += check("watch: EXEC says it was lost", tl[1], String("failed ", ERR_REDIS_LOST))
    bad += check("watch: and nothing ran", tl[2], "4:5")
    bad += check("watch: the next has a new connection", tl[3], "1:OK")
    bad += check("watch: and runs", tl[4], "array:1,OK")
    _ = dtl^

    var dtt = Redis(String("redis://", host, ":", port), max_conns=1)
    var tt = List[String]()
    var rtt = Runtime()
    _ = rtt.block_on(tx_turns(Int(Pointer(to=dtt)), Int(Pointer(to=tt))))
    _ = rtt^
    while len(tt) < 5:
        tt.append("missing")
    bad += check("turns: the first watches", tt[0], "1:OK")
    bad += check("turns: the second's deadline passes waiting", tt[1], String("failed ", ERR_TIMED_OUT))
    bad += check("turns: the first runs", tt[2], "array:1,OK")
    bad += check("turns: the third is served", tt[3], "1:OK")
    bad += check("turns: and runs", tt[4], "array:1,OK")
    _ = dtt^

    var dtc = Redis(String("redis://", host, ":", port), max_conns=3)
    var cc = List[Int](length=3, fill=0)
    var co = List[String]()
    var rtc = Runtime()
    _ = rtc.block_on(tx_counter(Int(Pointer(to=dtc)), 50, Int(Pointer(to=cc)), Int(Pointer(to=co))))
    _ = rtc^
    bad += check("50 tasks raise a watched counter", String(cc[0], " ok, ", cc[1], " bad"), "50 ok, 0 bad")
    bad += check("and it reads 50", co[0] if len(co) > 0 else String("nothing"), "4:50")
    print("     (", cc[2], "tries lost to another's change )")
    _ = dtc^

    var dts = Redis(String("redis://", host, ":", port), max_conns=1)
    var sc = List[Int](length=3, fill=0)
    var so = List[String]()
    var rts = Runtime()
    _ = rts.block_on(tx_shared(Int(Pointer(to=dts)), 400, Int(Pointer(to=sc)), Int(Pointer(to=so))))
    _ = rts^
    bad += check("200 batches among 200 commands on one connection: none split", String(sc[0], " ok, ", sc[1], " bad"), "400 ok, 0 bad")
    bad += check("and the count is theirs", so[0] if len(so) > 0 else String("nothing"), "4:600")
    _ = dts^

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
