# The PostgreSQL driver (mojo_http/pg/) against a real server, as
# scripts/pg-check.sh starts it: postgres:18 with HttpArena's seed and a
# user per password method. Queries plain and with parameters, types as
# text, a statement prepared then reused, errors that leave the connection
# usable, a deadline that passes, a big result and the result limit, DML
# and a unique violation, 500 queries at once over a small pool, the
# statement cache's overflow, each password method (SCRAM, md5, cleartext,
# trust) and their failures, `close()`; transactions (`Batch`): committed
# together, rolled back together on a failure, empty, and 50 at once beside
# 50 queries on two connections; LISTEN/NOTIFY (in order with the sender's
# pid, a deadline, a name that needs quoting, the listening backend
# terminated and the listener back, the inbox's bound, closing); then an
# HTTP server whose handlers query,
# with two workers, and its graceful shutdown.
#
# Usage: pg_check HOST PORT    (prints "ok NAME" per check; exit 1 on a failure)
# HOST may be a name: it is looked up.

from std.ffi import _Global
from std.os import abort, getenv, setenv
from std.sys import argv, exit

from mojo_http.client.client import Client, ClientTlsConfig
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import Request as OutRequest, Response as OutResponse
from mojo_http.http import HttpServer, Request, Response, Router
from mojo_http.pg import ERR_PG, ERR_PG_CONNECT, ERR_PG_LIMIT, ERR_PG_LOST, Batch, BatchRows, Listener, Params, PgConfig, Postgres, Rows, Transaction, sqlstate
from mojo_http.runtime import Runtime, now_ns, sleep_ms, spawn
from mojo_http.runtime.io import ERR_CLOSED, ERR_TIMED_OUT
from mojo_http.platform.clock import monotonic_ns

comptime _Out = Pointer[List[String], MutUntrackedOrigin]
comptime _Db = Pointer[Postgres, MutUntrackedOrigin]


@no_inline
def rec(dest: Int, var o: TaskOutcome[Rows]):
    """`N|first row's cells, comma-separated|tag`, or `failed CODE SQLSTATE`."""
    var text: String
    if o.is_success():
        var rows = o.take_value()
        var cells = String()
        if len(rows) > 0:
            for c in range(rows.columns):
                if c > 0:
                    cells += ","
                cells += "~" if rows.is_null(0, c) else String(rows.text(0, c))
        text = String(len(rows), "|", cells, "|", rows.tag)
    elif o.kind == TaskOutcome[Rows].CANCELLED:
        text = "cancelled"
    else:
        text = String("failed ", o.error.code, " ", sqlstate(o))
    _Out(unsafe_from_address=dest)[].append(text^)


@no_inline
def rec_items(dest: Int, var o: TaskOutcome[Rows], lo: Int, hi: Int):
    """The async-db query's shape: count, columns' names, prices in range,
    tags as JSON arrays, `active` a boolean."""
    if not o.is_success():
        _Out(unsafe_from_address=dest)[].append(String("failed ", o.error.code, " ", o.error.message))
        return
    var rows = o.take_value()
    var ok = rows.column_count() == 9 and rows.column_name(0) == "id" and rows.column_name(8) == "rating_count"
    ok = ok and rows.column_type(0) == 23 and rows.column_type(6) == 3802 and rows.column_type(5) == 16
    for r in range(len(rows)):
        var price = rows.int(r, 3)
        ok = ok and price >= lo and price <= hi
        ok = ok and rows.text(r, 6).startswith("[") and (rows.text(r, 5) == "t" or rows.text(r, 5) == "f")
    _Out(unsafe_from_address=dest)[].append(String(len(rows), "|", ok))


@no_inline
def rec_big(dest: Int, var o: TaskOutcome[Rows]):
    if not o.is_success():
        _Out(unsafe_from_address=dest)[].append(String("failed ", o.error.code, " ", o.error.message))
        return
    var rows = o.take_value()
    var last = rows.int(len(rows) - 1, 0) if len(rows) > 0 else -1
    _Out(unsafe_from_address=dest)[].append(String(len(rows), "|", last, "|", rows.cell_len(0, 1)))


@no_inline
def rec_affected(dest: Int, var o: TaskOutcome[Rows]):
    if not o.is_success():
        _Out(unsafe_from_address=dest)[].append(String("failed ", o.error.code, " ", sqlstate(o)))
        return
    var rows = o.take_value()
    _Out(unsafe_from_address=dest)[].append(String("affected ", rows.affected()))


@no_inline
def note(dest: Int, var s: String):
    _Out(unsafe_from_address=dest)[].append(s^)


@no_inline
def ints(a: Int, b: Int, c: Int) -> Params:
    var p = Params()
    p.add_int(a)
    p.add_int(b)
    p.add_int(c)
    return p^


@no_inline
def mixed() -> Params:
    var p = Params()
    p.add_int(2)
    p.add_int(3)
    p.add_text("x,y é")
    p.add_null()
    return p^


@no_inline
def one_text(s: StaticString) -> Params:
    var p = Params()
    p.add_text(s)
    return p^


@no_inline
def one_int(v: Int) -> Params:
    var p = Params()
    p.add_int(v)
    return p^


@no_inline
def db_at(addr: Int) -> _Db:
    return _Db(unsafe_from_address=addr)


@no_inline
def conns(addr: Int) -> Int:
    return db_at(addr)[].connections()


@no_inline
def close_db(addr: Int):
    db_at(addr)[].close()


comptime ITEMS = "SELECT id, name, category, price, quantity, active, tags, rating_score, rating_count FROM items WHERE price BETWEEN $1 AND $2 LIMIT $3"


__async def basics(db_addr: Int, dest: Int) -> Int:
    var db = db_at(db_addr)
    var o0 = __await db[].query("SELECT 1")
    rec(dest, o0^)
    var o1 = __await db[].query("SELECT 42::int4, 'héllo'::text, true, NULL::text, 2.5::float8, '{\"a\": [1, 2]}'::jsonb, 9007199254740993::int8")
    rec(dest, o1^)
    var p2 = mixed()
    var o2 = __await db[].query("SELECT $1::int + $2::int, $3::text, $4::int IS NULL", p2)
    rec(dest, o2^)
    var p3 = ints(10, 50, 7)
    var o3 = __await db[].query(ITEMS, p3)
    rec_items(dest, o3^, 10, 50)
    var p4 = ints(9999, 9999, 50)
    var o4 = __await db[].query(ITEMS, p4)
    rec_items(dest, o4^, 0, 0)
    var o5 = __await db[].query("SELECT * FROM no_such_table")
    rec(dest, o5^)
    var o6 = __await db[].query("SELECT 2")
    rec(dest, o6^)
    var o7 = __await db[].query("SELEC 3")
    rec(dest, o7^)
    var o8 = __await db[].query("SELEC 3")
    rec(dest, o8^)
    var p9 = one_text("abc")
    var o9 = __await db[].query("SELECT $1::int", p9)
    rec(dest, o9^)
    var p10 = one_text("5")
    var o10 = __await db[].query("SELECT $1::int", p10)
    rec(dest, o10^)
    var o11 = __await db[].query("SELECT pg_sleep(0.3)", now_ns() + 50_000_000)
    rec(dest, o11^)
    var o12 = __await db[].query("SELECT 3")
    rec(dest, o12^)
    var o13 = __await db[].query("SELECT g, repeat('x', 100) FROM generate_series(1, 50000) g")
    rec_big(dest, o13^)
    var o14 = __await db[].query("DROP TABLE IF EXISTS mojo_pg_check")
    rec(dest, o14^)
    var o15 = __await db[].query("CREATE TABLE mojo_pg_check (id int PRIMARY KEY, v text)")
    rec(dest, o15^)
    var o16 = __await db[].query("INSERT INTO mojo_pg_check VALUES (1, 'a'), (2, 'b')")
    rec_affected(dest, o16^)
    var o17 = __await db[].query("INSERT INTO mojo_pg_check VALUES (1, 'c')")
    rec_affected(dest, o17^)
    var o18 = __await db[].query("UPDATE mojo_pg_check SET v = 'z'")
    rec_affected(dest, o18^)
    var o19 = __await db[].query("DROP TABLE mojo_pg_check")
    rec(dest, o19^)
    var o20 = __await db[].query("")
    rec(dest, o20^)
    close_db(db_addr)
    var o21 = __await db[].query("SELECT 1")
    rec(dest, o21^)
    return 0


@no_inline
def tally(dest: Int, i: Int, var o: TaskOutcome[Rows]):
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    if o.is_success():
        var rows = o.take_value()
        if len(rows) == 1 and rows.int(0, 0) == 2 * i:
            counts[][0] += 1
        else:
            counts[][1] += 1
    else:
        counts[][1] += 1


@no_inline
def finished(dest: Int) -> Int:
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    return counts[][0] + counts[][1]


@no_inline
def high_water(dest: Int, n: Int):
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    counts[][2] = max(counts[][2], n)


@no_inline
def rec_tx(dest: Int, var o: TaskOutcome[BatchRows]):
    """`N|each statement's tag, ;-separated|the last's first cell`, or
    `failed CODE SQLSTATE` and whether the message names the statement
    after the SQLSTATE (`23505 statement 2 of 3: `)."""
    var text: String
    if o.is_success():
        var b = o.take_value()
        var tags = String()
        for i in range(len(b)):
            if i > 0:
                tags += ";"
            tags += b.tag(i)
        var last = String()
        if len(b) > 0:
            var r = b.take(len(b) - 1)
            if len(r) > 0 and r.columns > 0:
                last = String(r.text(0, 0))
        text = String(len(b), "|", tags, "|", last)
    else:
        text = String("failed ", o.error.code, " ", sqlstate(o), " ", String(o.error.message).find(" statement ").or_else(-1) == 5)
    _Out(unsafe_from_address=dest)[].append(text^)


@no_inline
def row_params(id: Int, v: StaticString) -> Params:
    var p = Params()
    p.add_int(id)
    p.add_text(v)
    return p^


@no_inline
def tx_two() -> Batch:
    var b = Batch()
    b.add("INSERT INTO mojo_pg_tx VALUES ($1, $2)", row_params(1, "a"))
    b.add("INSERT INTO mojo_pg_tx VALUES ($1, $2)", row_params(2, "b"))
    b.add("SELECT count(*) FROM mojo_pg_tx")
    return b^


@no_inline
def tx_dup() -> Batch:
    """The second insert repeats a key: the first (id 3) must roll back."""
    var b = Batch()
    b.add("INSERT INTO mojo_pg_tx VALUES ($1, $2)", row_params(3, "c"))
    b.add("INSERT INTO mojo_pg_tx VALUES ($1, $2)", row_params(1, "dup"))
    b.add("SELECT 1")
    return b^


@no_inline
def tx_syntax() -> Batch:
    var b = Batch()
    b.add("UPDATE mojo_pg_tx SET v = 'changed'")
    b.add("SELEC 2")
    return b^


@no_inline
def tx_bump() -> Batch:
    var b = Batch()
    b.add("UPDATE mojo_pg_count SET n = n + 1")
    b.add("SELECT n FROM mojo_pg_count")
    return b^


__async def transactions(db_addr: Int, dest: Int) -> Int:
    var db = db_at(db_addr)
    var o0 = __await db[].query("DROP TABLE IF EXISTS mojo_pg_tx")
    rec(dest, o0^)
    var o1 = __await db[].query("CREATE TABLE mojo_pg_tx (id int PRIMARY KEY, v text)")
    rec(dest, o1^)
    var b1 = tx_two()
    var t1 = __await db[].transaction(b1)
    rec_tx(dest, t1^)
    var b2 = tx_dup()
    var t2 = __await db[].transaction(b2)
    rec_tx(dest, t2^)
    var o2 = __await db[].query("SELECT count(*), max(id) FROM mojo_pg_tx")
    rec(dest, o2^)
    var b3 = Batch()
    var t3 = __await db[].transaction(b3)
    rec_tx(dest, t3^)
    var b4 = tx_syntax()
    var t4 = __await db[].transaction(b4)
    rec_tx(dest, t4^)
    var o3 = __await db[].query("SELECT count(*) FROM mojo_pg_tx WHERE v = 'changed'")
    rec(dest, o3^)
    var o4 = __await db[].query("DROP TABLE mojo_pg_tx")
    rec(dest, o4^)
    close_db(db_addr)
    return 0


@no_inline
def tally_tx(dest: Int, var o: TaskOutcome[BatchRows]):
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    if o.is_success():
        var b = o.take_value()
        if len(b) == 2 and b.tag(0) == "UPDATE 1" and len(b.results[1]) == 1:
            counts[][0] += 1
        else:
            counts[][1] += 1
    else:
        counts[][1] += 1


__async def bump(db_addr: Int, dest: Int) -> Int:
    var b = tx_bump()
    var o = __await db_at(db_addr)[].transaction(b)
    tally_tx(dest, o^)
    return 0


@no_inline
def spawn_mixed(db_addr: Int, n: Int, tx_dest: Int, q_dest: Int):
    for i in range(n):
        spawn(bump(db_addr, tx_dest)).detach()
        spawn(one(db_addr, i, q_dest)).detach()


__async def tx_many(db_addr: Int, n: Int, tx_dest: Int, q_dest: Int, dest: Int) -> Int:
    var db = db_at(db_addr)
    var o0 = __await db[].query("DROP TABLE IF EXISTS mojo_pg_count")
    _ = o0^
    var o1 = __await db[].query("CREATE TABLE mojo_pg_count AS SELECT 0 AS n")
    _ = o1^
    spawn_mixed(db_addr, n, tx_dest, q_dest)
    while finished(tx_dest) < n or finished(q_dest) < n:
        _ = __await sleep_ms(1)
    var o2 = __await db[].query("SELECT n FROM mojo_pg_count")
    rec(dest, o2^)
    var o3 = __await db[].query("DROP TABLE mojo_pg_count")
    _ = o3^
    close_db(db_addr)
    return 0


# -------------------------------------------------- interactive transactions


@no_inline
def rec_begin(dest: Int, o: TaskOutcome[Transaction]):
    """`began`, `cancelled`, or `failed CODE`."""
    var text: String
    if o.is_success():
        text = "began"
    elif o.kind == TaskOutcome[Transaction].CANCELLED:
        text = "cancelled"
    else:
        text = String("failed ", o.error.code)
    _Out(unsafe_from_address=dest)[].append(text^)


@no_inline
def decided(var o: TaskOutcome[Rows]) -> Params:
    """What the program decides from the row it read: `a` becomes `a2`."""
    var p = Params()
    if o.is_success():
        var rows = o.take_value()
        if len(rows) == 1 and rows.text(0, 0) == "a":
            p.add_text("a2")
            return p^
    p.add_text("?")
    return p^


@no_inline
def first_int(var o: TaskOutcome[Rows]) -> Params:
    """The result's one integer, as the next statement's parameter (-1 if
    there is none)."""
    var p = Params()
    if o.is_success():
        var rows = o.take_value()
        if len(rows) == 1:
            p.add_int(rows.int(0, 0))
            return p^
    p.add_int(-1)
    return p^


@no_inline
def one_more(var o: TaskOutcome[Rows]) -> Params:
    """The counter read, plus one."""
    var p = Params()
    if o.is_success():
        var rows = o.take_value()
        if len(rows) == 1:
            p.add_int(rows.int(0, 0) + 1)
            return p^
    p.add_int(-1000)
    return p^


@no_inline
def tally_done(dest: Int, var o: TaskOutcome[Rows]):
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    if o.is_success():
        counts[][0] += 1
    else:
        counts[][1] += 1


@no_inline
def ok_count(dest: Int) -> Int:
    return Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)[][0]


@no_inline
def tally_bad(dest: Int):
    Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)[][1] += 1


__async def itx_commit(db_addr: Int, dest: Int) -> Int:
    """A transaction's own statements see what it wrote, the pool's don't
    until it commits; afterwards it takes no more."""
    var db = db_at(db_addr)
    var d0 = __await db[].query("DROP TABLE IF EXISTS mojo_pg_itx")
    _ = d0^
    var d1 = __await db[].query("CREATE TABLE mojo_pg_itx (id int PRIMARY KEY, v text)")
    _ = d1^
    var b = __await db[].begin()
    rec_begin(dest, b)  # 0
    if not b.is_success():
        return 0
    var tx = b.take_value()
    var p1 = row_params(1, "a")
    var i1 = __await tx.query("INSERT INTO mojo_pg_itx VALUES ($1, $2)", p1)
    rec_affected(dest, i1^)  # 1
    var s1 = __await tx.query("SELECT count(*) FROM mojo_pg_itx")
    rec(dest, s1^)  # 2
    var s2 = __await db[].query("SELECT count(*) FROM mojo_pg_itx")
    rec(dest, s2^)  # 3
    note(dest, String(tx.is_open(), " ", conns(db_addr)))  # 4
    var c1 = __await tx.commit()
    rec(dest, c1^)  # 5
    var s3 = __await db[].query("SELECT count(*) FROM mojo_pg_itx")
    rec(dest, s3^)  # 6
    var s4 = __await tx.query("SELECT 1")
    rec(dest, s4^)  # 7
    note(dest, String(tx.is_open(), " ", conns(db_addr)))  # 8
    close_db(db_addr)
    return 0


__async def itx_decide(db_addr: Int, dest: Int) -> Int:
    """Rolled back; a mode for BEGIN; and a statement that depends on what
    an earlier one read."""
    var db = db_at(db_addr)
    var b = __await db[].begin()
    if not b.is_success():
        return 0
    var tx = b.take_value()
    var p2 = row_params(2, "b")
    var i2 = __await tx.query("INSERT INTO mojo_pg_itx VALUES ($1, $2)", p2)
    rec_affected(dest, i2^)  # 0
    var r1 = __await tx.rollback()
    rec(dest, r1^)  # 1
    var s1 = __await db[].query("SELECT count(*), max(id) FROM mojo_pg_itx")
    rec(dest, s1^)  # 2
    var b2 = __await db[].begin("ISOLATION LEVEL SERIALIZABLE")
    if not b2.is_success():
        return 0
    var tx2 = b2.take_value()
    var s2 = __await tx2.query("SHOW transaction_isolation")
    rec(dest, s2^)  # 3
    var read = __await tx2.query("SELECT v FROM mojo_pg_itx WHERE id = 1 FOR UPDATE")
    var next = decided(read^)
    var u = __await tx2.query("UPDATE mojo_pg_itx SET v = $1 WHERE id = 1", next)
    rec_affected(dest, u^)  # 4
    var c2 = __await tx2.commit()
    rec(dest, c2^)  # 5
    var s3 = __await db[].query("SELECT v FROM mojo_pg_itx WHERE id = 1")
    rec(dest, s3^)  # 6
    close_db(db_addr)
    return 0


__async def itx_failed(db_addr: Int, dest: Int) -> Int:
    """A statement the server refuses fails the transaction: the next is
    refused, COMMIT rolls back and says so, nothing of it stays, and the
    connection serves the next transaction."""
    var db = db_at(db_addr)
    var b = __await db[].begin()
    if not b.is_success():
        return 0
    var tx = b.take_value()
    var p3 = row_params(3, "c")
    var i3 = __await tx.query("INSERT INTO mojo_pg_itx VALUES ($1, $2)", p3)
    rec_affected(dest, i3^)  # 0
    var pd = row_params(1, "dup")
    var dup = __await tx.query("INSERT INTO mojo_pg_itx VALUES ($1, $2)", pd)
    rec(dest, dup^)  # 1
    var after = __await tx.query("SELECT 1")
    rec(dest, after^)  # 2
    var c = __await tx.commit()
    rec(dest, c^)  # 3
    var s = __await db[].query("SELECT count(*) FROM mojo_pg_itx WHERE id = 3")
    rec(dest, s^)  # 4
    var b2 = __await db[].begin()
    rec_begin(dest, b2)  # 5
    if not b2.is_success():
        return 0
    var tx2 = b2.take_value()
    var ok = __await tx2.query("SELECT 2")
    rec(dest, ok^)  # 6
    var r = __await tx2.rollback()
    rec(dest, r^)  # 7
    close_db(db_addr)
    return 0


__async def itx_dropped(db_addr: Int, dest: Int) -> Int:
    """Dropped with neither COMMIT nor ROLLBACK: rolled back, and its
    connection is the next transaction's (two connections: one at a time
    for transactions, so the second `begin` needs the first's back)."""
    var db = db_at(db_addr)
    var b = __await db[].begin()
    if not b.is_success():
        return 0
    var tx = b.take_value()
    var p4 = row_params(4, "d")
    var i4 = __await tx.query("INSERT INTO mojo_pg_itx VALUES ($1, $2)", p4)
    rec_affected(dest, i4^)  # 0
    _ = tx^
    var b2 = __await db[].begin()
    rec_begin(dest, b2)  # 1
    if not b2.is_success():
        return 0
    var tx2 = b2.take_value()
    var s = __await tx2.query("SELECT count(*) FROM mojo_pg_itx WHERE id = 4")
    rec(dest, s^)  # 2
    var c = __await tx2.commit()
    rec(dest, c^)  # 3
    note(dest, String(conns(db_addr)))  # 4
    close_db(db_addr)
    return 0


__async def itx_sleeper(db_addr: Int, dest: Int) -> Int:
    var db = db_at(db_addr)
    var b = __await db[].begin()
    if not b.is_success():
        return 0
    var tx = b.take_value()
    var p5 = row_params(5, "e")
    var i5 = __await tx.query("INSERT INTO mojo_pg_itx VALUES ($1, $2)", p5)
    _ = i5^
    var s = __await tx.query("SELECT pg_sleep(2)")
    rec(dest, s^)  # 0: cancelled
    var c = __await tx.commit()
    rec(dest, c^)  # 1: cancelled, and never sent
    return 0


__async def itx_cancelled(db_addr: Int, dest: Int) -> Int:
    """A task cancelled inside a statement: its transaction is rolled back
    once the statement ends, and the connection comes back (the next
    `begin` waits for exactly that)."""
    var db = db_at(db_addr)
    var h = spawn(itx_sleeper(db_addr, dest))
    _ = __await sleep_ms(300)
    h.cancel()
    _ = __await h^.join()
    var t0 = now_ns()
    var b = __await db[].begin()
    rec_begin(dest, b)  # 2
    note(dest, String(now_ns() - t0 > 1_000_000_000))  # 3
    if not b.is_success():
        return 0
    var tx = b.take_value()
    var s = __await tx.query("SELECT count(*) FROM mojo_pg_itx WHERE id = 5")
    rec(dest, s^)  # 4
    var c = __await tx.commit()
    rec(dest, c^)  # 5
    close_db(db_addr)
    return 0


__async def itx_lost(db_addr: Int, dest: Int) -> Int:
    """Its backend terminated mid-transaction: the statements after fail
    with ERR_PG_LOST, COMMIT too, nothing of it stays, and the pool gives
    the next transaction a new connection."""
    var db = db_at(db_addr)
    var b = __await db[].begin()
    if not b.is_success():
        return 0
    var tx = b.take_value()
    var p6 = row_params(6, "f")
    var i6 = __await tx.query("INSERT INTO mojo_pg_itx VALUES ($1, $2)", p6)
    rec_affected(dest, i6^)  # 0
    var pid = __await tx.query("SELECT pg_backend_pid()")
    var kp = first_int(pid^)
    var k = __await db[].query("SELECT pg_terminate_backend($1::int)", kp)
    rec(dest, k^)  # 1
    _ = __await sleep_ms(200)
    var s = __await tx.query("SELECT 1")
    rec(dest, s^)  # 2
    var c = __await tx.commit()
    rec(dest, c^)  # 3
    note(dest, String(tx.is_open()))  # 4
    _ = tx^
    var gone = __await db[].query("SELECT count(*) FROM mojo_pg_itx WHERE id = 6")
    rec(dest, gone^)  # 5
    var b2 = __await db[].begin()
    rec_begin(dest, b2)  # 6
    if not b2.is_success():
        return 0
    var tx2 = b2.take_value()
    var c2 = __await tx2.commit()
    rec(dest, c2^)  # 7
    close_db(db_addr)
    return 0


__async def itx_bump(db_addr: Int, dest: Int) -> Int:
    """Read the counter under a row lock, add one in the program, write it
    back."""
    var b = __await db_at(db_addr)[].begin()
    if not b.is_success():
        tally_bad(dest)
        return 0
    var tx = b.take_value()
    var read = __await tx.query("SELECT n FROM mojo_pg_acct WHERE id = 1 FOR UPDATE")
    var next = one_more(read^)
    var u = __await tx.query("UPDATE mojo_pg_acct SET n = $1 WHERE id = 1", next)
    _ = u^
    var c = __await tx.commit()
    tally_done(dest, c^)
    return 0


@no_inline
def spawn_bumps(db_addr: Int, n: Int, tx_dest: Int, q_dest: Int):
    for i in range(n):
        spawn(itx_bump(db_addr, tx_dest)).detach()
        spawn(one(db_addr, i, q_dest)).detach()


__async def itx_many(db_addr: Int, n: Int, tx_dest: Int, q_dest: Int, dest: Int) -> Int:
    var db = db_at(db_addr)
    var d0 = __await db[].query("DROP TABLE IF EXISTS mojo_pg_acct")
    _ = d0^
    var d1 = __await db[].query("CREATE TABLE mojo_pg_acct AS SELECT 1 AS id, 0 AS n")
    _ = d1^
    spawn_bumps(db_addr, n, tx_dest, q_dest)
    while finished(tx_dest) < n or finished(q_dest) < n:
        high_water(tx_dest, conns(db_addr))
        _ = __await sleep_ms(1)
    var s = __await db[].query("SELECT n FROM mojo_pg_acct WHERE id = 1")
    rec(dest, s^)
    var d2 = __await db[].query("DROP TABLE mojo_pg_acct")
    _ = d2^
    close_db(db_addr)
    return 0


__async def itx_one_conn(db_addr: Int, q_dest: Int, dest: Int) -> Int:
    """One connection, and a transaction has it: the pool's queries wait
    for it to come back."""
    var db = db_at(db_addr)
    var b = __await db[].begin()
    if not b.is_success():
        return 0
    var tx = b.take_value()
    spawn_many(db_addr, 3, q_dest)
    _ = __await sleep_ms(150)
    note(dest, String(finished(q_dest), " ", conns(db_addr)))  # 0
    var s = __await tx.query("SELECT 7")
    rec(dest, s^)  # 1
    var c = __await tx.commit()
    rec(dest, c^)  # 2
    while finished(q_dest) < 3:
        _ = __await sleep_ms(1)
    note(dest, String(finished(q_dest), " ", conns(db_addr)))  # 3
    close_db(db_addr)
    return 0


__async def itx_late(db_addr: Int, dest: Int) -> Int:
    var b = __await db_at(db_addr)[].begin()
    if not b.is_success():
        tally_bad(dest)
        return 0
    var tx = b.take_value()
    var c = __await tx.commit()
    tally_done(dest, c^)
    return 0


__async def itx_wait(db_addr: Int, late_dest: Int, dest: Int) -> Int:
    """Two connections, so one transaction at a time: a second `begin`
    waits its turn, to its deadline or to the first one's end."""
    var db = db_at(db_addr)
    var b = __await db[].begin()
    if not b.is_success():
        return 0
    var tx = b.take_value()
    var b2 = __await db[].begin(now_ns() + 100_000_000)
    rec_begin(dest, b2)  # 0
    _ = b2^
    spawn(itx_late(db_addr, late_dest)).detach()
    _ = __await sleep_ms(150)
    note(dest, String(finished(late_dest)))  # 1
    var c = __await tx.commit()
    rec(dest, c^)  # 2
    while finished(late_dest) < 1:
        _ = __await sleep_ms(1)
    note(dest, String(ok_count(late_dest)))  # 3
    var d = __await db[].query("DROP TABLE mojo_pg_itx")
    _ = d^
    close_db(db_addr)
    return 0


# ------------------------------------------------------------- LISTEN/NOTIFY


@no_inline
def heard(l: Listener) -> String:
    return String(l.channel(), "|", l.payload())


@no_inline
def names(a: StaticString, b: StaticString) -> List[String]:
    var l = List[String]()
    l.append(String(a))
    l.append(String(b))
    return l^


@no_inline
def numbered(prefix: StaticString, i: Int) -> String:
    return String(prefix, i)


@no_inline
def count_in_order(count: Int, l: Listener, i: Int, pid_seen: Int):
    """`count` is two Ints (a List's data): in order so far, a pid seen."""
    if String(l.channel()) == "mh_chan" and String(l.payload()) == String("n", i):
        Pointer[Int, MutUntrackedOrigin](unsafe_from_address=count)[] += 1
    if l.pid() > 0:
        Pointer[Int, MutUntrackedOrigin](unsafe_from_address=count + 8)[] = l.pid()


@always_inline
__async def until_listening(db_addr: Int, l_addr: Int, channel: StaticString) -> Int:
    """NOTIFY `warmup` on `channel` until the listener hears it: 0 once it
    has (and the warmups are drained), -1 after five seconds."""
    var db = db_at(db_addr)
    var l = Pointer[Listener, MutUntrackedOrigin](unsafe_from_address=l_addr)
    var start = now_ns()
    while True:
        var o = __await db[].notify(channel, "warmup")
        _ = o^
        var got = __await l[].next(now_ns() + 20_000_000)
        if got == 1:
            while True:
                var more = __await l[].next(now_ns() + 30_000_000)
                if more != 1:
                    return 0
        if now_ns() - start > 5_000_000_000:
            return -1


@always_inline
__async def listening_backends(db_addr: Int, want: Int) -> Int:
    """Poll pg_stat_activity until `want` backends' last query was a LISTEN:
    0 once so, -1 after three seconds."""
    var db = db_at(db_addr)
    var start = now_ns()
    while True:
        var o = __await db[].query("SELECT count(*) FROM pg_stat_activity WHERE query LIKE 'LISTEN %'")
        var n = -1
        if o.is_success():
            var rows = o.take_value()
            n = rows.int(0, 0)
        if n == want:
            return 0
        if now_ns() - start > 3_000_000_000:
            return -1
        _ = __await sleep_ms(20)


__async def listen_notify(db_addr: Int, dest: Int, count: Int) -> Int:
    var db = db_at(db_addr)
    var l = db[].listen(names("mh_chan", "we\"ird"))
    note(dest, String(l.ok()))  # 0
    note(dest, String(__await until_listening(db_addr, Int(Pointer(to=l)), "mh_chan")))  # 1
    var i = 0
    while i < 50:
        var o = __await db[].notify("mh_chan", numbered("n", i))
        _ = o^
        i += 1
    var k = 0
    while k < 50:
        var got = __await l.next(now_ns() + 2_000_000_000)
        if got == 1:
            count_in_order(count, l, k, 0)
        k += 1
    var empty = __await l.next(now_ns() + 50_000_000)
    note(dest, String(empty))  # 2
    var oq = __await db[].notify("we\"ird", "quoted")
    _ = oq^
    var got_q = __await l.next(now_ns() + 2_000_000_000)
    note(dest, String(got_q, " ", heard(l)))  # 3
    # The listening backend terminated: said once, then listening again.
    var kill = __await db[].query("SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE query LIKE 'LISTEN %' AND pid <> pg_backend_pid()")
    rec(dest, kill^)  # 4
    var lost = __await l.next(now_ns() + 3_000_000_000)
    note(dest, String(lost == ERR_PG_LOST))  # 5
    note(dest, String(__await until_listening(db_addr, Int(Pointer(to=l)), "mh_chan")))  # 6
    var oa = __await db[].notify("mh_chan", "again")
    _ = oa^
    var got_a = __await l.next(now_ns() + 2_000_000_000)
    note(dest, String(got_a, " ", heard(l)))  # 7
    # Closed: its backend goes.
    _ = l^
    note(dest, String(__await listening_backends(db_addr, 0)))  # 8
    # The inbox's bound.
    var small = db[].listen("mh_small", max_pending=5)
    note(dest, String(__await until_listening(db_addr, Int(Pointer(to=small)), "mh_small")))  # 9
    var j = 0
    while j < 10:
        var o = __await db[].notify("mh_small", numbered("d", j))
        _ = o^
        j += 1
    _ = __await sleep_ms(100)
    var first = __await small.next(now_ns() + 1_000_000_000)
    note(dest, String(first, " ", heard(small), " dropped ", small.dropped(), " pending ", small.pending()))  # 10
    _ = small^
    close_db(db_addr)
    return 0


__async def one(db_addr: Int, i: Int, dest: Int) -> Int:
    var p = one_int(i)
    var o = __await db_at(db_addr)[].query("SELECT $1::int * 2", p)
    tally(dest, i, o^)
    return 0


@no_inline
def spawn_many(db_addr: Int, n: Int, dest: Int):
    for i in range(n):
        spawn(one(db_addr, i, dest)).detach()


__async def many(db_addr: Int, n: Int, dest: Int) -> Int:
    spawn_many(db_addr, n, dest)
    while finished(dest) < n:
        high_water(dest, conns(db_addr))
        _ = __await sleep_ms(1)
    close_db(db_addr)
    return 0


__async def cache_overflow(db_addr: Int, dest: Int) -> Int:
    var db = db_at(db_addr)
    var o0 = __await db[].query("SELECT 'a'")
    rec(dest, o0^)
    var o1 = __await db[].query("SELECT 'b'")
    rec(dest, o1^)
    var o2 = __await db[].query("SELECT 'c'")
    rec(dest, o2^)
    var o3 = __await db[].query("SELECT 'c'")
    rec(dest, o3^)
    var o4 = __await db[].query("SELECT repeat('y', 5000)")
    rec(dest, o4^)
    close_db(db_addr)
    return 0


__async def who(db_addr: Int, dest: Int) -> Int:
    var o = __await db_at(db_addr)[].query("SELECT current_user")
    rec(dest, o^)
    close_db(db_addr)
    return 0


@no_inline
def check(name: StringSpan, got: StringSpan, want: StringSpan) -> Int:
    if got == want:
        print("ok  ", name)
        return 0
    print("FAIL", name, ": got [", got, "] want [", want, "]")
    return 1


@no_inline
def check_prefix(name: StringSpan, got: StringSpan, want: StringSpan) -> Int:
    if got.startswith(want):
        print("ok  ", name)
        return 0
    print("FAIL", name, ": got [", got, "] want [", want, "...]")
    return 1


__async def tls_in_use(db_addr: Int, dest: Int) -> Int:
    var o = __await db_at(db_addr)[].query("SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()")
    rec(dest, o^)
    close_db(db_addr)
    return 0


__async def tls_big(db_addr: Int, dest: Int) -> Int:
    """Six megabytes of rows over TLS: more than the session's record
    buffer holds, so it fills, again and again."""
    var o = __await db_at(db_addr)[].query("SELECT g, repeat('x', 100) FROM generate_series(1, 50000) g")
    rec_big(dest, o^)
    close_db(db_addr)
    return 0


def run_who(url: String, want: String) raises -> Int:
    var db = Postgres(url, max_conns=2)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(who(Int(Pointer(to=db)), Int(Pointer(to=out))))
    var got = out[0] if len(out) > 0 else String("nothing")
    _ = db^
    return check(String("auth ", url), got, want)


# ------------------------------------------------------------ in a server

comptime _ServerDb = Pointer[Postgres, MutUntrackedOrigin]


@fieldwise_init
struct _Holder(Movable):
    var db: Postgres


@no_inline
def _server_db() -> Int:
    """The handlers' handle: one process-wide, set before the server starts."""
    try:
        return Int(_Global["pg_check.db", _make_holder].get_or_create_ptr())
    except:
        abort("no db")


def _make_holder() -> _Holder:
    try:
        return _Holder(Postgres(getenv("PG_CHECK_URL"), max_conns=4))
    except e:
        abort(String(e))


@no_inline
def answer(res: Response, var o: TaskOutcome[Rows]):
    if o.is_success():
        var rows = o.take_value()
        res.text(String(rows.text(0, 0)))
    else:
        res.status(500)
        res.text(String("failed ", o.error.code, " ", o.error.message))


@no_inline
def param_of(req: Request) -> Params:
    var p = Params()
    p.add_text(req.param("n"))
    return p^


__async def double(req: Request, res: Response) -> Int:
    var p = param_of(req)
    var db = Pointer[_Holder, MutUntrackedOrigin](unsafe_from_address=_server_db())
    var o = __await db[].db.query("SELECT $1::int * 2", p)
    answer(res, o^)
    return 0


@no_inline
def answer_tag(res: Response, var o: TaskOutcome[Rows]):
    if o.is_success():
        var rows = o.take_value()
        res.text(rows.tag.copy())
    else:
        res.status(500)
        res.text(String("failed ", o.error.code, " ", o.error.message))


@no_inline
def refuse(res: Response):
    res.status(500)
    res.text("no transaction")


__async def slow_tx(req: Request, res: Response) -> Int:
    """A row inserted, a second's statement, then COMMIT: a client that
    leaves during the statement must leave nothing behind."""
    var db = Pointer[_Holder, MutUntrackedOrigin](unsafe_from_address=_server_db())
    var b = __await db[].db.begin()
    if not b.is_success():
        refuse(res)
        return 0
    var tx = b.take_value()
    var p = param_of(req)
    var i = __await tx.query("INSERT INTO mojo_pg_srv VALUES ($1::int)", p)
    _ = i^
    var s = __await tx.query("SELECT pg_sleep(1)")
    _ = s^
    var c = __await tx.commit()
    answer_tag(res, c^)
    return 0


__async def count_srv(req: Request, res: Response) -> Int:
    var db = Pointer[_Holder, MutUntrackedOrigin](unsafe_from_address=_server_db())
    var o = __await db[].db.query("SELECT coalesce(string_agg(id::text, ',' ORDER BY id), '') FROM mojo_pg_srv")
    answer(res, o^)
    return 0


__async def srv_table(db_addr: Int, create: Bool) -> Int:
    var db = db_at(db_addr)
    var d = __await db[].query("DROP TABLE IF EXISTS mojo_pg_srv")
    _ = d^
    if create:
        var c = __await db[].query("CREATE TABLE mojo_pg_srv (id int PRIMARY KEY)")
        _ = c^
    close_db(db_addr)
    return 0


@no_inline
def make_get(port: Int, path: StaticString) -> OutRequest:
    try:
        return OutRequest(String("http://127.0.0.1:", port, path))
    except e:
        abort(String(e))


@no_inline
def rec_reply(dest: Int, var o: TaskOutcome[OutResponse]):
    """`STATUS body`, `cancelled`, or `failed CODE`."""
    var text: String
    if o.is_success():
        var r = o.take_value()
        text = String(r.status, " ", String(StringSpan(unsafe_from_utf8=Span(r.body))))
    elif o.kind == TaskOutcome[OutResponse].CANCELLED:
        text = "cancelled"
    else:
        text = String("failed ", o.error.code)
    _Out(unsafe_from_address=dest)[].append(text^)


__async def http_leaves(port: Int, dest: Int) -> Int:
    """A client gone 300 ms into a handler's one-second statement, then
    one that stays."""
    var client = make_client()
    var slow = make_get(port, "/slow/7")
    var o = __await client.request(slow, now_ns() + 300_000_000)
    rec_reply(dest, o^)  # 0
    _ = __await sleep_ms(1500)
    var count = make_get(port, "/count")
    var o2 = __await client.request(count)
    rec_reply(dest, o2^)  # 1
    var stays = make_get(port, "/slow/8")
    var o3 = __await client.request(stays)
    rec_reply(dest, o3^)  # 2
    var o4 = __await client.request(count)
    rec_reply(dest, o4^)  # 3
    return 0


@no_inline
def make_req(port: Int, i: Int) -> OutRequest:
    try:
        return OutRequest(String("http://127.0.0.1:", port, "/double/", i))
    except e:
        abort(String(e))


@no_inline
def make_client() -> Client:
    try:
        return Client(ClientTlsConfig(), capacity=8, per_origin=8)
    except e:
        abort(String(e))


@no_inline
def rec_http(dest: Int, i: Int, var o: TaskOutcome[OutResponse]):
    var counts = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=dest)
    if o.is_success():
        var r = o.take_value()
        if r.status == 200 and String(StringSpan(unsafe_from_utf8=Span(r.body))) == String(2 * i):
            counts[][0] += 1
            return
    counts[][1] += 1


__async def http_calls(port: Int, n: Int, dest: Int) -> Int:
    var client = make_client()
    var i = 0
    while i < n:
        var req = make_req(port, i)
        var o = __await client.request(req)
        rec_http(dest, i, o^)
        i += 1
    return 0


def main() raises:
    var args = argv()
    var host = String(args[1]) if len(args) > 1 else String("127.0.0.1")
    var port = Int(args[2]) if len(args) > 2 else 5432
    var hp = String(host, ":", port)
    var bad = 0

    # Basics, on the bench user (SCRAM); scripts/pg-check.sh names the
    # host `localhost`: a lookup, ::1 refused, then 127.0.0.1.
    var db = Postgres(String("postgres://bench:bench@", hp, "/benchmark"), max_conns=2)
    var out = List[String]()
    var rt = Runtime()
    _ = rt.block_on(basics(Int(Pointer(to=db)), Int(Pointer(to=out))))
    _ = rt^
    while len(out) < 22:
        out.append("missing")
    bad += check("SELECT 1", out[0], "1|1|SELECT 1")
    bad += check("types as text", out[1], "1|42,héllo,t,~,2.5,{\"a\": [1, 2]},9007199254740993|SELECT 1")
    bad += check("parameters", out[2], "1|5,x,y é,t|SELECT 1")
    bad += check("async-db query", out[3], "7|True")
    bad += check("async-db empty range (prepared)", out[4], "0|True")
    bad += check("missing table", out[5], String("failed ", ERR_PG, " 42P01"))
    bad += check("usable after an error", out[6], "1|2|SELECT 1")
    bad += check("syntax error", out[7], String("failed ", ERR_PG, " 42601"))
    bad += check("syntax error again", out[8], String("failed ", ERR_PG, " 42601"))
    bad += check("bad parameter", out[9], String("failed ", ERR_PG, " 22P02"))
    bad += check("same statement, good parameter", out[10], "1|5|SELECT 1")
    bad += check("deadline", out[11], String("failed ", ERR_TIMED_OUT, " "))
    bad += check("usable after a deadline", out[12], "1|3|SELECT 1")
    bad += check("50,000 rows", out[13], "50000|50000|100")
    bad += check("drop if exists", out[14], "0||DROP TABLE")
    bad += check("create", out[15], "0||CREATE TABLE")
    bad += check("insert", out[16], "affected 2")
    bad += check("unique violation", out[17], String("failed ", ERR_PG, " 23505"))
    bad += check("update", out[18], "affected 2")
    bad += check("drop", out[19], "0||DROP TABLE")
    bad += check("empty query", out[20], "0||")
    bad += check("closed", out[21], String("failed ", ERR_CLOSED, " "))
    _ = db^

    # 500 at once over at most 4 connections.
    var db2 = Postgres(String("postgres://bench:bench@", hp, "/benchmark"), max_conns=4)
    var counts = List[Int](length=3, fill=0)
    var rt2 = Runtime()
    _ = rt2.block_on(many(Int(Pointer(to=db2)), 500, Int(Pointer(to=counts))))
    _ = rt2^
    bad += check("500 queries at once", String(counts[0], " ok, ", counts[1], " bad"), "500 ok, 0 bad")
    bad += check("pool grew, within its cap", String(counts[2] > 1 and counts[2] <= 4), "True")
    _ = db2^

    # Two statements cached; the rest run unnamed.
    var cfg = PgConfig.parse(String("postgres://bench:bench@", hp, "/benchmark"))
    cfg.statement_cache = 2
    var db3 = Postgres(cfg^)
    var out3 = List[String]()
    var rt3 = Runtime()
    _ = rt3.block_on(cache_overflow(Int(Pointer(to=db3)), Int(Pointer(to=out3))))
    _ = rt3^
    while len(out3) < 5:
        out3.append("missing")
    bad += check("cached a", out3[0], "1|a|SELECT 1")
    bad += check("cached b", out3[1], "1|b|SELECT 1")
    bad += check("unnamed c", out3[2], "1|c|SELECT 1")
    bad += check("unnamed c again", out3[3], "1|c|SELECT 1")
    bad += check_prefix("unnamed, 5000 bytes", out3[4], "1|yyyyy")
    _ = db3^

    # A result past the limit.
    var cfg4 = PgConfig.parse(String("postgres://bench:bench@", hp, "/benchmark"))
    cfg4.max_result = 10000
    var db4 = Postgres(cfg4^)
    var out4 = List[String]()
    var rt4 = Runtime()
    _ = rt4.block_on(cache_overflow(Int(Pointer(to=db4)), Int(Pointer(to=out4))))
    _ = rt4^
    while len(out4) < 5:
        out4.append("missing")
    bad += check("under the limit", out4[0], "1|a|SELECT 1")
    _ = db4^

    # Transactions: a Batch under one Sync.
    var dbx = Postgres(String("postgres://bench:bench@", hp, "/benchmark"), max_conns=2)
    var outx = List[String]()
    var rtx = Runtime()
    _ = rtx.block_on(transactions(Int(Pointer(to=dbx)), Int(Pointer(to=outx))))
    _ = rtx^
    while len(outx) < 9:
        outx.append("missing")
    bad += check("transaction: two inserts and a count, together", outx[2], "3|INSERT 0 1;INSERT 0 1;SELECT 1|2")
    bad += check("transaction: a unique violation, which statement said", outx[3], String("failed ", ERR_PG, " 23505 True"))
    bad += check("transaction: the insert before it rolled back", outx[4], "1|2,2|SELECT 1")
    bad += check("transaction: none", outx[5], "0||")
    bad += check("transaction: a syntax error", outx[6], String("failed ", ERR_PG, " 42601 True"))
    bad += check("transaction: the update before it rolled back", outx[7], "1|0|SELECT 1")
    _ = dbx^
    var dby = Postgres(String("postgres://bench:bench@", hp, "/benchmark"), max_conns=2)
    var txc = List[Int](length=3, fill=0)
    var qc = List[Int](length=3, fill=0)
    var outm = List[String]()
    var rtm2 = Runtime()
    _ = rtm2.block_on(tx_many(Int(Pointer(to=dby)), 50, Int(Pointer(to=txc)), Int(Pointer(to=qc)), Int(Pointer(to=outm))))
    _ = rtm2^
    bad += check("50 transactions beside 50 queries", String(txc[0], " ok, ", txc[1], " bad; ", qc[0], " ok, ", qc[1], " bad"), "50 ok, 0 bad; 50 ok, 0 bad")
    bad += check("each counted once", outm[0] if len(outm) > 0 else String("nothing"), "1|50|SELECT 1")
    _ = dby^

    # Interactive transactions: a connection set aside from BEGIN to COMMIT.
    var url = String("postgres://bench:bench@", hp, "/benchmark")
    var dbi = Postgres(url, max_conns=2)
    var outi = List[String]()
    var rti = Runtime()
    _ = rti.block_on(itx_commit(Int(Pointer(to=dbi)), Int(Pointer(to=outi))))
    _ = rti^
    while len(outi) < 9:
        outi.append("missing")
    bad += check("begin", outi[0], "began")
    bad += check("begin: an insert inside", outi[1], "affected 1")
    bad += check("begin: seen by its own statements", outi[2], "1|1|SELECT 1")
    bad += check("begin: not by the pool's, yet", outi[3], "1|0|SELECT 1")
    bad += check("begin: open, on a connection of its own", outi[4], "True 2")
    bad += check("commit", outi[5], "0||COMMIT")
    bad += check("commit: seen by the pool's", outi[6], "1|1|SELECT 1")
    bad += check("commit: no more statements", outi[7], String("failed ", ERR_CLOSED, " "))
    bad += check("commit: over, its connection the pool's again", outi[8], "False 2")
    _ = dbi^
    var dbd = Postgres(url, max_conns=2)
    var outd = List[String]()
    var rtd = Runtime()
    _ = rtd.block_on(itx_decide(Int(Pointer(to=dbd)), Int(Pointer(to=outd))))
    _ = rtd^
    while len(outd) < 7:
        outd.append("missing")
    bad += check("rollback: an insert inside", outd[0], "affected 1")
    bad += check("rollback", outd[1], "0||ROLLBACK")
    bad += check("rollback: nothing of it stays", outd[2], "1|1,1|SELECT 1")
    bad += check("begin with a mode", outd[3], "1|serializable|SHOW")
    bad += check("a statement decided from what an earlier one read", outd[4], "affected 1")
    bad += check("... committed", outd[5], "0||COMMIT")
    bad += check("... and there", outd[6], "1|a2|SELECT 1")
    _ = dbd^
    var dbf = Postgres(url, max_conns=2)
    var outf = List[String]()
    var rtf = Runtime()
    _ = rtf.block_on(itx_failed(Int(Pointer(to=dbf)), Int(Pointer(to=outf))))
    _ = rtf^
    while len(outf) < 8:
        outf.append("missing")
    bad += check("failed: an insert before the failure", outf[0], "affected 1")
    bad += check("failed: a unique violation inside", outf[1], String("failed ", ERR_PG, " 23505"))
    bad += check("failed: the next statement refused", outf[2], String("failed ", ERR_PG, " 25P02"))
    bad += check("failed: COMMIT rolls back, and says so", outf[3], String("failed ", ERR_PG, " 25P02"))
    bad += check("failed: the insert before it is gone", outf[4], "1|0|SELECT 1")
    bad += check("failed: the next transaction begins", outf[5], "began")
    bad += check("failed: ... on a usable connection", outf[6], "1|2|SELECT 1")
    bad += check("failed: ... and rolls back", outf[7], "0||ROLLBACK")
    _ = dbf^
    var dbp = Postgres(url, max_conns=2)
    var outp = List[String]()
    var rtp = Runtime()
    _ = rtp.block_on(itx_dropped(Int(Pointer(to=dbp)), Int(Pointer(to=outp))))
    _ = rtp^
    while len(outp) < 5:
        outp.append("missing")
    bad += check("dropped: an insert inside", outp[0], "affected 1")
    bad += check("dropped: its connection comes back for the next", outp[1], "began")
    bad += check("dropped: rolled back", outp[2], "1|0|SELECT 1")
    bad += check("dropped: the next commits", outp[3], "0||COMMIT")
    bad += check("dropped: no connection lost or added", outp[4], "1")
    _ = dbp^
    var dbc = Postgres(url, max_conns=2)
    var outc = List[String]()
    var rtc = Runtime()
    _ = rtc.block_on(itx_cancelled(Int(Pointer(to=dbc)), Int(Pointer(to=outc))))
    _ = rtc^
    while len(outc) < 6:
        outc.append("missing")
    bad += check("cancelled: inside a statement", outc[0], "cancelled")
    bad += check("cancelled: its COMMIT isn't sent", outc[1], "cancelled")
    bad += check("cancelled: the next transaction begins", outc[2], "began")
    bad += check("cancelled: ... once the statement has ended", outc[3], "True")
    bad += check("cancelled: rolled back", outc[4], "1|0|SELECT 1")
    bad += check("cancelled: the next commits", outc[5], "0||COMMIT")
    _ = dbc^
    var dbk = Postgres(url, max_conns=2)
    var outk = List[String]()
    var rtk = Runtime()
    _ = rtk.block_on(itx_lost(Int(Pointer(to=dbk)), Int(Pointer(to=outk))))
    _ = rtk^
    while len(outk) < 8:
        outk.append("missing")
    bad += check("lost: an insert inside", outk[0], "affected 1")
    bad += check("lost: its backend terminated", outk[1], "1|t|SELECT 1")
    bad += check("lost: the next statement", outk[2], String("failed ", ERR_PG_LOST, " "))
    bad += check("lost: COMMIT", outk[3], String("failed ", ERR_PG_LOST, " "))
    bad += check("lost: not open", outk[4], "False")
    bad += check("lost: nothing of it stays", outk[5], "1|0|SELECT 1")
    bad += check("lost: the next transaction begins", outk[6], "began")
    bad += check("lost: ... and commits", outk[7], "0||COMMIT")
    _ = dbk^
    var dbn = Postgres(url, max_conns=4)
    var nc = List[Int](length=3, fill=0)
    var nq = List[Int](length=3, fill=0)
    var outn = List[String]()
    var rtn = Runtime()
    _ = rtn.block_on(itx_many(Int(Pointer(to=dbn)), 40, Int(Pointer(to=nc)), Int(Pointer(to=nq)), Int(Pointer(to=outn))))
    _ = rtn^
    bad += check("40 read-then-write transactions beside 40 queries", String(nc[0], " ok, ", nc[1], " bad; ", nq[0], " ok, ", nq[1], " bad"), "40 ok, 0 bad; 40 ok, 0 bad")
    bad += check("... each counted once", outn[0] if len(outn) > 0 else String("nothing"), "1|40|SELECT 1")
    bad += check("... within the pool's cap", String(nc[2] >= 2 and nc[2] <= 4), "True")
    _ = dbn^
    var dbo = Postgres(url, max_conns=1)
    var oq = List[Int](length=3, fill=0)
    var outo = List[String]()
    var rto = Runtime()
    _ = rto.block_on(itx_one_conn(Int(Pointer(to=dbo)), Int(Pointer(to=oq)), Int(Pointer(to=outo))))
    _ = rto^
    while len(outo) < 4:
        outo.append("missing")
    bad += check("one connection: the pool's queries wait for the transaction", outo[0], "0 1")
    bad += check("one connection: its statement", outo[1], "1|7|SELECT 1")
    bad += check("one connection: commit", outo[2], "0||COMMIT")
    bad += check("one connection: then they run, on that one", String(outo[3], "; ", oq[0], " ok, ", oq[1], " bad"), "3 1; 3 ok, 0 bad")
    _ = dbo^
    var dbw = Postgres(url, max_conns=2)
    var wl = List[Int](length=3, fill=0)
    var outw = List[String]()
    var rtw = Runtime()
    _ = rtw.block_on(itx_wait(Int(Pointer(to=dbw)), Int(Pointer(to=wl)), Int(Pointer(to=outw))))
    _ = rtw^
    while len(outw) < 4:
        outw.append("missing")
    bad += check("a second begin, to its deadline", outw[0], String("failed ", ERR_TIMED_OUT))
    bad += check("a third waits", outw[1], "0")
    bad += check("the first commits", outw[2], "0||COMMIT")
    bad += check("... and the third has its turn", String(outw[3], " ", wl[0], " ", wl[1]), "1 1 0")
    _ = dbw^

    # LISTEN/NOTIFY.
    var dbl = Postgres(String("postgres://bench:bench@", hp, "/benchmark"), max_conns=2)
    var outl = List[String]()
    var lc = List[Int](length=2, fill=0)
    var rtl = Runtime()
    _ = rtl.block_on(listen_notify(Int(Pointer(to=dbl)), Int(Pointer(to=outl)), Int(lc.unsafe_ptr())))
    _ = rtl^
    while len(outl) < 11:
        outl.append("missing")
    bad += check("listen", outl[0], "True")
    bad += check("listening: a NOTIFY reaches it", outl[1], "0")
    bad += check("50 notifications, in order, with the sender's pid", String(lc[0], " ", lc[1] > 0), "50 True")
    bad += check("a deadline with nothing waiting", outl[2], "0")
    bad += check("a channel name that needs quoting", outl[3], "1 we\"ird|quoted")
    bad += check("its backend terminated", outl[4], "1|1|SELECT 1")
    bad += check("said once", outl[5], "True")
    bad += check("listening again", outl[6], "0")
    bad += check("and hears it", outl[7], "1 mh_chan|again")
    bad += check("closed: its backend goes", outl[8], "0")
    bad += check("max_pending: listening", outl[9], "0")
    bad += check("max_pending: the oldest dropped", outl[10], "1 mh_small|d5 dropped 5 pending 4")
    _ = lc^
    _ = dbl^

    # Each password method, and failures.
    bad += run_who(String("postgres://bench:bench@", hp, "/benchmark"), "1|bench|SELECT 1")
    bad += run_who(String("postgres://md5user:md5pass@", hp, "/benchmark"), "1|md5user|SELECT 1")
    bad += run_who(String("postgres://plainuser:plainpass@", hp, "/benchmark"), "1|plainuser|SELECT 1")
    bad += run_who(String("postgres://trustuser@", hp, "/benchmark"), "1|trustuser|SELECT 1")
    bad += run_who(String("postgres://%C3%BCn%C3%AF:p%C3%A4%20ss%2C%3Dword@", hp, "/benchmark"), "1|ünï|SELECT 1")
    bad += run_who(String("postgres://bench:wrong@", hp, "/benchmark"), String("failed ", ERR_PG, " 28P01"))
    bad += run_who(String("postgres://md5user:wrong@", hp, "/benchmark"), String("failed ", ERR_PG, " 28P01"))
    bad += run_who(String("postgres://bench:bench@", hp, "/no_such_db"), String("failed ", ERR_PG, " 3D000"))
    bad += run_who(String("postgres://bench:bench@127.0.0.1:1/benchmark"), String("failed ", ERR_PG_CONNECT, " "))

    # TLS (PG_TLS_PORT: a second server with ssl=on, tests/tls/data's
    # certificate for example.test): sslmode as libpq's.
    var tls_port = getenv("PG_TLS_PORT")
    if tls_port.byte_length() > 0:
        var th = String("postgres://bench:bench@127.0.0.1:", tls_port, "/benchmark")
        var ca = String("tests/tls/data/test_ecdsa_cert.pem")
        bad += run_who(String(th, "?sslmode=require"), "1|bench|SELECT 1")
        bad += run_who(th.copy(), "1|bench|SELECT 1")  # prefer, the default: TLS here
        bad += run_who(String(th, "?sslmode=verify-ca&sslrootcert=", ca), "1|bench|SELECT 1")
        bad += run_who(String(th, "?sslmode=verify-full&sslrootcert=", ca), String("failed ", ERR_PG_CONNECT, " "))
        bad += run_who(String(th, "?sslmode=verify-ca"), String("failed ", ERR_PG_CONNECT, " "))
        bad += run_who(String("postgres://bench:bench@", hp, "/benchmark?sslmode=require"), String("failed ", ERR_PG_CONNECT, " "))
        var dbt = Postgres(String(th, "?sslmode=require"), max_conns=2)
        var outt = List[String]()
        var rtt = Runtime()
        _ = rtt.block_on(tls_in_use(Int(Pointer(to=dbt)), Int(Pointer(to=outt))))
        _ = rtt^
        bad += check("TLS: the server sees it", outt[0] if len(outt) > 0 else String("nothing"), "1|t|SELECT 1")
        _ = dbt^
        var dbm = Postgres(String(th, "?sslmode=verify-ca&sslrootcert=", ca), max_conns=4)
        var tc = List[Int](length=3, fill=0)
        var rtm = Runtime()
        _ = rtm.block_on(many(Int(Pointer(to=dbm)), 500, Int(Pointer(to=tc))))
        _ = rtm^
        bad += check("TLS: 500 queries at once", String(tc[0], " ok, ", tc[1], " bad"), "500 ok, 0 bad")
        _ = dbm^
        var dbb = Postgres(String(th, "?sslmode=require"), max_conns=2)
        var outb = List[String]()
        var rtb = Runtime()
        _ = rtb.block_on(tls_big(Int(Pointer(to=dbb)), Int(Pointer(to=outb))))
        _ = rtb^
        bad += check("TLS: 50,000 rows", outb[0] if len(outb) > 0 else String("nothing"), "50000|50000|100")
        _ = dbb^

    # A database on another machine (PG_REMOTE and PG_TLS_REMOTE: the two
    # servers by their containers' own addresses, which are not this
    # machine's loopback). With no sslmode given its certificate is checked
    # before anything is sent to it: a server that doesn't do TLS, or shows
    # one this machine doesn't trust for its name, never gets as far as
    # asking for the password. Going without is for the URL to say.
    var remote = getenv("PG_REMOTE")
    var tls_remote = getenv("PG_TLS_REMOTE")
    if remote.byte_length() > 0 and tls_remote.byte_length() > 0:
        var plain = String("postgres://bench:bench@", remote, "/benchmark")
        var over_tls = String("postgres://bench:bench@", tls_remote, "/benchmark")
        var roots = String("tests/tls/data/test_ecdsa_cert.pem")
        bad += run_who(plain.copy(), String("failed ", ERR_PG_CONNECT, " "))
        bad += run_who(String(plain, "?sslmode=prefer"), "1|bench|SELECT 1")
        bad += run_who(String(plain, "?sslmode=disable"), "1|bench|SELECT 1")
        bad += run_who(String("postgres://plainuser:plainpass@", remote, "/benchmark"), String("failed ", ERR_PG_CONNECT, " "))
        bad += run_who(over_tls.copy(), String("failed ", ERR_PG_CONNECT, " "))
        # Its roots trusted, the certificate is still example.test's, not this address's.
        bad += run_who(String(over_tls, "?sslrootcert=", roots), String("failed ", ERR_PG_CONNECT, " "))
        bad += run_who(String(over_tls, "?sslmode=verify-ca&sslrootcert=", roots), "1|bench|SELECT 1")
        bad += run_who(String(over_tls, "?sslmode=require"), "1|bench|SELECT 1")

    # Handlers that query, on two workers; then a graceful shutdown that
    # doesn't wait out its grace period for the pools.
    _ = setenv("PG_CHECK_URL", String("postgres://bench:bench@", hp, "/benchmark"))
    var dbs = Postgres(url, max_conns=2)
    var rts = Runtime()
    _ = rts.block_on(srv_table(Int(Pointer(to=dbs)), True))
    _ = rts^
    _ = dbs^
    var r = Router()
    r.get[double]("/double/:n")
    r.get[slow_tx]("/slow/:n")
    r.get[count_srv]("/count")
    var server = HttpServer.start(r^, "127.0.0.1", 0, workers=2)
    var hc = List[Int](length=2, fill=0)
    var rt5 = Runtime()
    _ = rt5.block_on(http_calls(server.port(), 50, Int(Pointer(to=hc))))
    _ = rt5^
    bad += check("queries from handlers", String(hc[0], " ok, ", hc[1], " bad"), "50 ok, 0 bad")
    # A handler's transaction, and its client leaving mid-statement: the
    # handler is cancelled (the application contract's client departure),
    # so its COMMIT never goes and the transaction is rolled back.
    var outh = List[String]()
    var rt6 = Runtime()
    _ = rt6.block_on(http_leaves(server.port(), Int(Pointer(to=outh))))
    _ = rt6^
    while len(outh) < 4:
        outh.append("missing")
    bad += check("a handler's transaction: its client leaves mid-statement", outh[0], String("failed ", ERR_TIMED_OUT))
    bad += check("... and nothing was committed", outh[1], "200 ")
    bad += check("... a client that stays", outh[2], "200 COMMIT")
    bad += check("... and its row is there", outh[3], "200 8")
    var t0 = monotonic_ns()
    server.shutdown(5000)
    _ = server.join()
    var took = (monotonic_ns() - t0) // 1_000_000
    bad += check("graceful shutdown with open pools", String(took < 2000), "True")
    var dbe = Postgres(url, max_conns=2)
    var rte = Runtime()
    _ = rte.block_on(srv_table(Int(Pointer(to=dbe)), False))
    _ = rte^
    _ = dbe^

    if bad > 0:
        print(bad, "failed")
        exit(1)
    print("all passed")
