"""A Redis client for tasks: worker-local connection pools, pipelining.

    var redis = Redis("redis://127.0.0.1:6379")
    ...                                       # in a task, on any worker
    var r = __await redis.get("user:42")
    if r.is_success():
        var reply = r.take_value()            # reply.is_nil(), reply.text()
    _ = __await redis.set("user:42", json, ttl_ms=30000)
    redis.send(Cmd("INCR").arg("hits"))       # no waiting for the answer

`Redis` is a handle, as `Postgres` is (mojo_http/pg/client.mojo, whose
design this follows): make it once, copy it freely, use it from any
worker. Each worker opens its own connections (a pthread key finds
them) as commands need them, up to `max_conns` (4: Redis answers one
command at a time, so a few pipelined connections carry a worker). A
command goes to the connection with the fewest outstanding; what's
queued on a connection goes out in one write, and the replies come back
in order.

`rediss://` is TLS (TLS 1.3, mojo_http/tls/client.mojo, no ALPN): the
server's certificate is verified against the system's roots, or
`?ca_file=PATH`'s, for the host (`?verify=ca`: the chain only, any name;
`?verify=none`: encrypted, unchecked). `?cert_file=PATH&key_file=PATH` is
the client certificate (PEM) for a server that asks for one (Redis's
`tls-auth-clients`).

A connection begins with AUTH (`redis://user:password@...`) and SELECT
(`/db`) if the URL asks; an error there fails what's queued on it. An
error reply is a failed outcome (ERR_REDIS, its text); nil and the other
replies are `Reply`s. A command's wait has a deadline (30 s by default);
one given up on still runs. A connection lost with commands on it fails
those (ERR_REDIS_LOST: they may have run) and moves the unsent ones. A
graceful stop closes each connection once idle; `close()` closes the
calling worker's.

Pub/sub: `subscribe` (channels) and `psubscribe` (patterns) give a
`Subscription`, with a connection of its own on the calling worker (kept
out of the pool: a subscribed connection takes no other commands), which
begins as any does (AUTH, SELECT) and then subscribes. Messages wait in
its inbox, up to `max_pending` (the oldest dropped past that: `dropped`),
until `__await sub.next()` takes the next: 1 (`channel`, `pattern` for a
`psubscribe`, `payload`, views valid until the next `next`), 0 at the
deadline, ERR_REDIS_LOST once if the connection went (messages published
meanwhile are lost; it subscribes again on a new one, at most once a
second), ERR_CLOSED once closed. `publish` is PUBLISH on the pool. A
subscription is its worker's: `next` from another worker fails.

Transactions: `redis.multi()` gives a `RedisTransaction`. `add` queues a
command in it (nothing is sent), and `__await tx.exec()` sends MULTI, the
commands and EXEC as one piece, so nothing of anyone else's comes between
them even on a shared connection; its reply is the array of the
commands' replies (one that failed while running is an error element:
Redis runs the rest). A command Redis refuses to queue fails the whole
EXEC (ERR_REDIS, with Redis's reason), and nothing runs.

    var tx = redis.multi()
    _ = __await tx.watch("stock:7")                    # optional
    var got = __await tx.run(Cmd("GET").arg("stock:7"))  # read what was watched
    tx.add(Cmd("DECR").arg("stock:7"))
    var done = __await tx.exec()   # ERR_REDIS_CHANGED: stock:7 changed, nothing ran

`watch` is optimistic locking, and from the first one the transaction has
a connection of its own (WATCH is the connection's): `run` reads on it,
and `exec` fails with ERR_REDIS_CHANGED, nothing run, if a watched key
changed since. Such connections are apart from the pool, kept for the
next transaction, at most `max_conns` held at once on a worker (a
`watch` past that waits its turn, within its deadline). A transaction
dropped, or `discard()`ed, before `exec` runs nothing, and its watches
are forgotten (UNWATCH). If its connection is lost before EXEC went out,
nothing ran; after, it may have (ERR_REDIS_LOST). A transaction is its
worker's.

Not done yet: RESP3, cluster and sentinel.
"""

from std.atomic import Atomic, Ordering
from std.ffi import c_int, external_call
from std.memory import dealloc, Layout, ThinAllocation, unsafe_memmove
from std.memory.alloc import unsafe_alloc

from mojo_http.client.dns import lookup_count, lookup_failed, lookup_ip, lookup_notice, lookup_v6, release_lookup, start_lookup
from mojo_http.client.client import _ip_bytes
from mojo_http.client.outcome import TaskOutcome
from mojo_http.tls.client import (
    VERIFY_CA,
    VERIFY_FULL,
    VERIFY_NONE,
    tls_client_free,
    tls_client_new,
    tls_code,
    tls_open,
    tls_out,
    tls_out_len,
    tls_received,
    tls_room,
    tls_room_len,
    tls_seal,
    tls_sent_part,
    tls_why,
)
from mojo_http.tls.client import TlsIdentity
from mojo_http.tls.x509 import TrustStore
from mojo_http.net.tcp import ConnectResult, Connect, IPV6, TcpStream, connect_address
from mojo_http.platform.socket import EAGAIN, EINTR, Ipv6, errno, parse_ipv4, parse_ipv6, sys_recv, sys_send
from mojo_http.platform.tls import pthread_key_t
from mojo_http.runtime._coro import suspend_into
from mojo_http.runtime.executor import RawTask, current_executor, exec_at, raw_cancel, spawn
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT, IO_PENDING, src_at
from mojo_http.runtime.io_wait import io_budget_yield, io_slot, io_wake_check
from mojo_http.runtime.notice import wait_notice_until
from mojo_http.runtime.ops import wait_drain
from mojo_http.runtime.task import WAKE_NOTIFY, WaitToken, rec_at

from .resp import R_ARRAY, R_ERROR, Cmd, Reply, reply_length

comptime ERR_REDIS = 7600
"""The server answered with an error: the message is its text."""
comptime ERR_REDIS_PROTOCOL = 7601
"""A reply the client can't read; the connection is dropped."""
comptime ERR_REDIS_AUTH = 7602
"""AUTH or SELECT failed when the connection began."""
comptime ERR_REDIS_LOST = 7603
"""The connection was lost after the command was sent: it may have run."""
comptime ERR_REDIS_LIMIT = 7604
"""A reply larger than `max_reply`."""
comptime ERR_REDIS_CONNECT = 7605
"""The server couldn't be reached."""
comptime ERR_REDIS_CHANGED = 7606
"""A key the transaction watched changed before its EXEC: nothing ran."""

comptime DEFAULT_DEADLINE_NS = 30_000_000_000
comptime SUB_MAX_PENDING = 10_000
"""Messages a subscription keeps before dropping its oldest."""
comptime _SUB_RETRY_NS = 1_000_000_000


def _hex_value(b: UInt8) -> Int:
    if b >= 48 and b <= 57:
        return Int(b) - 48
    if b >= 65 and b <= 70:
        return Int(b) - 55
    if b >= 97 and b <= 102:
        return Int(b) - 87
    return -1


def _unescape(s: StringSpan) raises -> String:
    var b = s.as_bytes()
    var out = List[UInt8](capacity=len(b))
    var i = 0
    while i < len(b):
        if b[i] == 37:
            if i + 2 >= len(b) or _hex_value(b[i + 1]) < 0 or _hex_value(b[i + 2]) < 0:
                raise Error("redis URL: a bad %-escape")
            out.append(UInt8(_hex_value(b[i + 1]) * 16 + _hex_value(b[i + 2])))
            i += 3
        else:
            out.append(b[i])
            i += 1
    return String(from_utf8=Span(out))


struct RedisConfig(Copyable, Movable):
    var host: String
    var port: Int
    var user: String
    var password: String
    var db: Int
    var connect_timeout_ms: Int
    var max_conns: Int
    """Connections per worker."""
    var max_reply: Int
    """Bytes of one reply."""
    var tls: Bool
    """`rediss://`."""
    var ca_file: String
    """The roots to verify the server against ("": the system's)."""
    var verify: Int
    """VERIFY_FULL (the default), VERIFY_CA or VERIFY_NONE."""
    var cert_file: String
    var key_file: String
    """The client certificate and key files ("": none)."""

    def __init__(out self):
        self.host = String("127.0.0.1")
        self.port = 6379
        self.user = String()
        self.password = String()
        self.db = 0
        self.connect_timeout_ms = 5000
        self.max_conns = 4
        self.max_reply = 64 * 1024 * 1024
        self.tls = False
        self.ca_file = String()
        self.verify = VERIFY_FULL
        self.cert_file = String()
        self.key_file = String()

    @staticmethod
    def parse(url: StringSpan) raises -> RedisConfig:
        """`redis://[user:password@]host[:port][/db]`, or `rediss://` for
        TLS with `?ca_file=PATH`, `?verify=full|ca|none` and a client
        certificate's `?cert_file=PATH&key_file=PATH`; IPv6 hosts in
        brackets."""
        var c = RedisConfig()
        var text = String(url)
        var skip = 8
        if text.startswith("rediss://"):
            c.tls = True
            skip = 9
        elif not text.startswith("redis://"):
            raise Error("redis URL: expected redis:// or rediss://")
        var rest = String(text[byte=skip:])
        var q = rest.find("?")
        if q >= 0:
            var query = String(rest[byte = q + 1 :])
            rest = String(text[byte=skip : skip + q])
            for part in query.split("&"):
                var eq = part.find("=")
                var key = String(part[byte=:eq]) if eq >= 0 else String(part)
                var value = _unescape(part[byte = eq + 1 :]) if eq >= 0 else String()
                if key == "ca_file":
                    c.ca_file = value^
                elif key == "cert_file":
                    c.cert_file = value^
                elif key == "key_file":
                    c.key_file = value^
                elif key == "verify":
                    if value == "full":
                        c.verify = VERIFY_FULL
                    elif value == "ca":
                        c.verify = VERIFY_CA
                    elif value == "none":
                        c.verify = VERIFY_NONE
                    else:
                        raise Error(String("redis URL: verify=", value, " (full, ca or none)"))
                elif key.byte_length() > 0:
                    raise Error(String("redis URL: an unknown parameter, ", key))
            var client_cert = c.cert_file.byte_length() > 0 or c.key_file.byte_length() > 0
            if not c.tls and (c.ca_file.byte_length() > 0 or c.verify != VERIFY_FULL or client_cert):
                raise Error("redis URL: ca_file, verify, cert_file and key_file are for rediss://")
            if client_cert and (c.cert_file.byte_length() == 0 or c.key_file.byte_length() == 0):
                raise Error("redis URL: cert_file and key_file go together")
        var slash = rest.find("/")
        var authority = rest.copy()
        if slash >= 0:
            var db = String(rest[byte = slash + 1 :])
            if db.byte_length() > 0:
                c.db = Int(db)
            authority = String(rest[byte=:slash])
        var at = authority.rfind("@")
        var hostport = authority.copy()
        if at >= 0:
            var userinfo = String(authority[byte=:at])
            hostport = String(authority[byte = at + 1 :])
            var colon = userinfo.find(":")
            if colon >= 0:
                c.user = _unescape(userinfo[byte=:colon])
                c.password = _unescape(userinfo[byte = colon + 1 :])
            else:
                c.password = _unescape(userinfo)
        if hostport.startswith("["):
            var close = hostport.find("]")
            if close < 0:
                raise Error("redis URL: an unclosed [ in the host")
            c.host = String(hostport[byte=1:close])
            var after = String(hostport[byte = close + 1 :])
            if after.startswith(":"):
                c.port = Int(after[byte=1:])
        else:
            var colon = hostport.rfind(":")
            if colon >= 0:
                c.host = String(hostport[byte=:colon])
                c.port = Int(hostport[byte = colon + 1 :])
            elif hostport.byte_length() > 0:
                c.host = hostport.copy()
        if c.host.byte_length() == 0:
            c.host = String("127.0.0.1")
        if c.port < 1 or c.port > 65535:
            raise Error("redis URL: the port is out of range")
        if c.db < 0:
            raise Error("redis URL: the database number is negative")
        return c^


# --------------------------------------------------------------- shared handle


struct _Shared(Movable):
    var refs: Atomic[Int]
    var key: pthread_key_t
    var config: RedisConfig
    var trust: TrustStore
    """The roots TLS connections are verified against (loaded once)."""
    var identity: TlsIdentity
    """The client certificate (`cert_file`, `key_file`), or empty."""

    def __init__(out self, var config: RedisConfig, key: pthread_key_t, trust: TrustStore, identity: TlsIdentity):
        self.refs = Atomic[Int](1)
        self.key = key
        self.config = config^
        self.trust = trust
        self.identity = identity


comptime _SharedPtr = Pointer[_Shared, MutUntrackedOrigin]

comptime _GONE = 1


def _hold(shared: Int):
    _ = _SharedPtr(unsafe_from_address=shared)[].refs.fetch_add[ordering=Ordering.ACQUIRE_RELEASE](1)


def _release_shared(shared: Int):
    var s = _SharedPtr(unsafe_from_address=shared)
    if s[].refs.fetch_sub[ordering=Ordering.ACQUIRE_RELEASE](1) == 1:
        _ = external_call["pthread_key_delete", c_int](s[].key)
        s.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=s).unsafe_with_layout(Layout[_Shared].single()))


def _slot(shared: Int) -> Int:
    return external_call["pthread_getspecific", Int](_SharedPtr(unsafe_from_address=shared)[].key)


def _set_slot(shared: Int, value: Int):
    _ = external_call["pthread_setspecific", c_int](_SharedPtr(unsafe_from_address=shared)[].key, value)


# --------------------------------------------------------------- a worker's pool


struct _Worker(Movable):
    var shared: Int
    var executor: Int
    var config: RedisConfig
    var conns: List[Int]
    var connecting: Int
    var max_conns: Int
    var closed: Bool
    var draining: Bool
    var watcher: RawTask
    var holders: Int
    var spares: List[Int]
    """Connections transactions have had, idle until the next needs one:
    never the pool's."""
    var leased: Int
    """Connections transactions hold now."""
    var tx_waiters: List[Int]
    """Transactions waiting for a connection, the oldest first."""

    def __init__(out self, shared: Int, executor: Int):
        self.shared = shared
        self.executor = executor
        self.config = _SharedPtr(unsafe_from_address=shared)[].config.copy()
        self.conns = List[Int]()
        self.connecting = 0
        self.max_conns = max(self.config.max_conns, 1)
        self.closed = False
        self.draining = False
        self.watcher = RawTask(0, 0)
        self.holders = 0
        self.spares = List[Int]()
        self.leased = 0
        self.tx_waiters = List[Int]()


comptime _WorkerPtr = Pointer[_Worker, MutUntrackedOrigin]


def _worker(addr: Int) -> _WorkerPtr:
    return _WorkerPtr(unsafe_from_address=addr)


def _worker_for(shared: Int) -> Int:
    var ex = current_executor()
    if Int(ex) == 0:
        return 0
    var w = _slot(shared)
    if w == _GONE:
        return 0
    if w != 0 and _worker(w)[].executor == Int(ex):
        return w
    var p = unsafe_alloc[_Worker](1)
    p.unsafe_write(_Worker(shared, Int(ex)))
    var addr = Int(p)
    _hold(shared)
    _set_slot(shared, addr)
    _worker(addr)[].holders += 1
    spawn(_watch(addr)).detach()
    return addr


def _worker_unhold(addr: Int):
    var w = _worker(addr)
    w[].holders -= 1
    if w[].holders > 0:
        return
    var ex = exec_at(w[].executor)
    if not (w[].closed or w[].draining or ex[].stop_handled):
        return
    var shared = w[].shared
    if _slot(shared) == addr:
        _set_slot(shared, _GONE if w[].closed else 0)
    w.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=w).unsafe_with_layout(Layout[_Worker].single()))
    _release_shared(shared)


@no_inline
def _watch_begin(worker: Int):
    var ex = exec_at(_worker(worker)[].executor)
    _worker(worker)[].watcher = RawTask(ex[].current, rec_at(ex[].current)[].gen)


@no_inline
def _watch_end(worker: Int, code: Int):
    var w = _worker(worker)
    w[].watcher = RawTask(0, 0)
    if code == 0:
        w[].draining = True
    for i in range(len(w[].conns)):
        _wake_driver(w[].conns[i])
    for i in range(len(w[].spares)):
        _wake_driver(w[].spares[i])
    _worker_unhold(worker)


__async def _watch(worker: Int) -> Int:
    _watch_begin(worker)
    var st = __await wait_drain()
    _watch_end(worker, st.code)
    return 0


# --------------------------------------------------------------- a command

comptime _Q_DONE = 0
comptime _Q_QUEUED = 1
comptime _Q_ABANDONED = 2


struct _Call(Movable):
    var worker: Int
    var conn: Int
    var msg: List[UInt8]
    var ctl: Bool
    """The connection's own AUTH or SELECT."""
    var deadline: Int
    var waiter: WaitToken
    var state: Int
    var code: Int
    var message: String
    var reply: Reply
    var skip: Int
    """Replies that come before its own: a transaction's MULTI and the
    QUEUED of each of its commands, before its EXEC's."""
    var pinned: Bool
    """A watching transaction's: it runs on the connection it was queued
    on or not at all (never moved to another when that one dies)."""

    def __init__(out self, worker: Int, deadline: Int):
        self.worker = worker
        self.conn = 0
        self.msg = List[UInt8]()
        self.ctl = False
        self.skip = 0
        self.pinned = False
        self.deadline = deadline
        self.waiter = WaitToken(0, 0, 0)
        self.state = _Q_DONE
        self.code = 0
        self.message = String()
        self.reply = Reply()

    def fail(mut self, code: Int, var message: String):
        if self.code == 0:
            self.code = code
            self.message = message^


comptime _CallPtr = Pointer[_Call, MutUntrackedOrigin]


def _call(addr: Int) -> _CallPtr:
    return _CallPtr(unsafe_from_address=addr)


def _call_free(addr: Int):
    var q = _call(addr)
    var worker = q[].worker
    q.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=q).unsafe_with_layout(Layout[_Call].single()))
    if worker != 0:
        _worker_unhold(worker)


def _deliver(addr: Int):
    var q = _call(addr)
    if q[].state == _Q_ABANDONED:
        _call_free(addr)
        return
    q[].state = _Q_DONE
    if q[].waiter.rec != 0:
        _ = exec_at(_worker(q[].worker)[].executor)[].wake(q[].waiter, WAKE_NOTIFY)
        q[].waiter = WaitToken(0, 0, 0)


@no_inline
def _call_new(shared: Int, cmd: Cmd, deadline_ns: Int, waiting: Bool) -> Int:
    """A command, queued on a connection (or done already, failed). One
    nobody waits for (`send`) is given up on from the start."""
    var mem = unsafe_alloc[_Call](1)
    mem.unsafe_write(_Call(0, -1))
    var addr = Int(mem)
    var q = _call(addr)
    var ex = current_executor()
    if Int(ex) == 0:
        q[].fail(ERR_CLOSED, "a Redis command runs in a task, on a worker")
        return addr
    var now = ex[].now()
    q[].deadline = now + DEFAULT_DEADLINE_NS if deadline_ns == -1 else deadline_ns
    if q[].deadline <= now:
        q[].fail(ERR_TIMED_OUT, "the command's deadline passed")
        return addr
    var w_addr = _worker_for(shared)
    if w_addr == 0 or _worker(w_addr)[].closed:
        q[].fail(ERR_CLOSED, "the Redis client is closed")
        return addr
    q[].worker = w_addr
    _worker(w_addr)[].holders += 1
    cmd.encode(q[].msg)
    q[].state = _Q_QUEUED if waiting else _Q_ABANDONED
    _route(w_addr, addr, 0)
    return addr


@no_inline
def _call_get(shared: Int, key: StringSpan, deadline_ns: Int) -> Int:
    return _call_new(shared, Cmd("GET").arg(key), deadline_ns, True)


@no_inline
def _call_set(shared: Int, key: StringSpan, value: Span[UInt8, _], ttl_ms: Int, deadline_ns: Int) -> Int:
    var cmd = Cmd("SET").arg(key).arg_bytes(value)
    if ttl_ms > 0:
        cmd = cmd^.arg("PX").arg_int(ttl_ms)
    return _call_new(shared, cmd, deadline_ns, True)


@no_inline
def _call_del(shared: Int, key: StringSpan, deadline_ns: Int) -> Int:
    return _call_new(shared, Cmd("DEL").arg(key), deadline_ns, True)


@no_inline
def _call_wait_step(addr: Int, resumed: Bool) -> Int:
    var q = _call(addr)
    if q[].state == _Q_DONE:
        return 0
    var ex = current_executor()
    var why = 0
    if resumed:
        q[].waiter = WaitToken(0, 0, 0)
        why = io_wake_check(Int(ex))
        if q[].state == _Q_DONE:
            return 0
    if why == 0 and rec_at(ex[].current)[].cancel_requested:
        why = ERR_CANCELLED
    if why == 0 and q[].deadline <= ex[].now():
        why = ERR_TIMED_OUT
    if why != 0:
        q[].state = _Q_ABANDONED
        return why
    q[].waiter = ex[].begin_wait()
    ex[].arm_timer(q[].deadline, q[].waiter)
    return IO_PENDING


struct _CallWait:
    var addr: Int

    def __init__(out self, addr: Int):
        self.addr = addr

    @always_inline
    def __await__(self) -> Int:
        var code = _call_wait_step(self.addr, False)
        while code == IO_PENDING:
            suspend_into(io_slot(Int(current_executor())))
            code = _call_wait_step(self.addr, True)
        return code


@no_inline
def _call_finish(addr: Int, code: Int) -> TaskOutcome[Reply]:
    if code == ERR_CANCELLED:
        return TaskOutcome[Reply].cancelled()
    if code == ERR_TIMED_OUT:
        return TaskOutcome[Reply].failed(ERR_TIMED_OUT, "the command's deadline passed")
    var q = _call(addr)
    var outcome: TaskOutcome[Reply]
    if q[].code != 0:
        outcome = TaskOutcome[Reply].failed(q[].code, q[].message.copy())
    else:
        var reply = Reply()
        swap(reply, q[].reply)
        outcome = TaskOutcome[Reply].success(reply^)
    _call_free(addr)
    return outcome^


# --------------------------------------------------------------- connections

comptime _C_LOOKUP = 0
comptime _C_CONNECT = 1
comptime _C_READY = 3
comptime _C_DEAD = 4

comptime _MAX_CONNECTING = 4
comptime _ROOM = 65536


struct _Conn(Movable):
    var worker: Int
    var state: Int
    var lookup: Int
    var ips: List[Int]
    var v6s: List[Ipv6]
    var next_addr: Int
    var stream: TcpStream
    var deadline: Int
    var out: List[UInt8]
    var out_sent: Int
    var inbuf: List[UInt8]
    var in_start: Int
    var in_end: Int
    var queue: List[Int]
    """Commands, in order: the first `sent` are on the wire."""
    var sent: Int
    var notify: WaitToken
    var task: RawTask
    var was_ready: Bool
    var counted_connecting: Bool
    var tls: Int
    """The connection's TLS session (`rediss://`), or 0."""
    var sub: Int
    """A subscription's (its `_Sub`), outside the pool; 0 for the pool's."""
    var tx: Int
    """The transaction that holds it now (its `_Tx`), or 0."""

    def __init__(out self, worker: Int, deadline: Int):
        self.worker = worker
        self.state = _C_CONNECT
        self.lookup = 0
        self.ips = List[Int]()
        self.v6s = List[Ipv6]()
        self.next_addr = 0
        self.stream = TcpStream(0, 0)
        self.deadline = deadline
        self.out = List[UInt8]()
        self.out_sent = 0
        self.inbuf = List[UInt8]()
        self.in_start = 0
        self.in_end = 0
        self.queue = List[Int]()
        self.sent = 0
        self.notify = WaitToken(0, 0, 0)
        self.task = RawTask(0, 0)
        self.was_ready = False
        self.counted_connecting = True
        self.tls = 0
        self.sub = 0
        self.tx = 0


comptime _ConnPtr = Pointer[_Conn, MutUntrackedOrigin]


def _conn(addr: Int) -> _ConnPtr:
    return _ConnPtr(unsafe_from_address=addr)


def _wake_driver(addr: Int):
    var c = _conn(addr)
    if c[].notify.rec != 0:
        _ = exec_at(_worker(c[].worker)[].executor)[].wake(c[].notify, WAKE_NOTIFY)
        c[].notify = WaitToken(0, 0, 0)


def _ctl_call(w_addr: Int, cmd: Cmd) -> Int:
    """A connection's own command, first in its queue."""
    var mem = unsafe_alloc[_Call](1)
    mem.unsafe_write(_Call(w_addr, -1))
    var addr = Int(mem)
    _call(addr)[].ctl = True
    _call(addr)[].state = _Q_ABANDONED
    cmd.encode(_call(addr)[].msg)
    _worker(w_addr)[].holders += 1
    return addr


def _conn_new(w_addr: Int, sub: Int = 0, apart: Bool = False) -> Int:
    """A connection for the pool, or for subscription `sub`, or `apart` for
    a transaction (those two not in the pool's list, so commands never go
    to them)."""
    var w = _worker(w_addr)
    var ex = exec_at(w[].executor)
    var mem = unsafe_alloc[_Conn](1)
    mem.unsafe_write(_Conn(w_addr, ex[].now() + w[].config.connect_timeout_ms * 1_000_000))
    var addr = Int(mem)
    var c = _conn(addr)
    var host = w[].config.host.copy()
    var v6 = Ipv6(0, 0)
    if parse_ipv6(host, v6):
        c[].ips.append(IPV6)
        c[].v6s.append(v6)
    elif parse_ipv4(host) >= 0:
        c[].ips.append(parse_ipv4(host))
        c[].v6s.append(v6)
    else:
        c[].lookup = start_lookup(host)
        c[].state = _C_LOOKUP
    ref cfg = w[].config
    if cfg.password.byte_length() > 0:
        var auth = Cmd("AUTH")
        if cfg.user.byte_length() > 0:
            auth = auth^.arg(cfg.user)
        c[].queue.append(_ctl_call(w_addr, auth^.arg(cfg.password)))
    if cfg.db != 0:
        c[].queue.append(_ctl_call(w_addr, Cmd("SELECT").arg_int(cfg.db)))
    if sub != 0:
        c[].sub = sub
        c[].counted_connecting = False
        # Its (P)SUBSCRIBE, a reply nobody waits for: the first channel's
        # confirmation takes it; the rest come as pushes (`_process`).
        var mem = unsafe_alloc[_Call](1)
        mem.unsafe_write(_Call(w_addr, -1))
        _call(Int(mem))[].state = _Q_ABANDONED
        _call(Int(mem))[].msg = _SubPtr(unsafe_from_address=sub)[].cmd.copy()
        w[].holders += 1
        c[].queue.append(Int(mem))
    elif apart:
        c[].counted_connecting = False
    else:
        w[].conns.append(addr)
        w[].connecting += 1
    w[].holders += 1
    spawn(_driver(addr)).detach()
    return addr


def _route(w_addr: Int, q_addr: Int, avoid: Int):
    var w = _worker(w_addr)
    var best = 0
    var best_depth = 0
    var waiting = 0
    var waiting_depth = 0
    for i in range(len(w[].conns)):
        var a = w[].conns[i]
        if a == avoid:
            continue
        var c = _conn(a)
        var depth = len(c[].queue)
        if c[].state == _C_READY:
            if best == 0 or depth < best_depth:
                best = a
                best_depth = depth
        elif c[].state != _C_DEAD:
            if waiting == 0 or depth < waiting_depth:
                waiting = a
                waiting_depth = depth
    var target = best
    if best == 0 or best_depth > 0:
        var room = len(w[].conns) < w[].max_conns and w[].connecting < _MAX_CONNECTING
        if room and not (w[].draining and len(w[].conns) > 0):
            var fresh = _conn_new(w_addr)
            if best == 0 and (waiting == 0 or waiting_depth > 0):
                target = fresh
        if target == 0:
            target = waiting if waiting != 0 else _conn_new(w_addr)
    _call(q_addr)[].conn = target
    _conn(target)[].queue.append(q_addr)
    _wake_driver(target)


def _remove_conn(c: _ConnPtr, addr: Int):
    var w = _worker(c[].worker)
    for i in range(len(w[].conns)):
        if w[].conns[i] == addr:
            w[].conns[i] = w[].conns[len(w[].conns) - 1]
            _ = w[].conns.pop()
            break
    for i in range(len(w[].spares)):
        if w[].spares[i] == addr:
            w[].spares[i] = w[].spares[len(w[].spares) - 1]
            _ = w[].spares.pop()
            break
    if c[].counted_connecting:
        w[].connecting -= 1
        c[].counted_connecting = False


def _die(addr: Int, code: Int, var message: String):
    var c = _conn(addr)
    if c[].state == _C_DEAD:
        return
    c[].state = _C_DEAD
    if c[].stream.is_valid():
        c[].stream.close()
    if c[].tls != 0:
        tls_client_free(c[].tls)
        c[].tls = 0
    if c[].lookup != 0:
        release_lookup(c[].lookup)
        c[].lookup = 0
    _remove_conn(c, addr)
    if c[].sub != 0:
        _sub_lost(c[].sub, addr)
    var w = _worker(c[].worker)
    var queue = List[Int]()
    swap(queue, c[].queue)
    var sent = c[].sent
    c[].sent = 0
    var others = False
    for i in range(len(w[].conns)):
        if _conn(w[].conns[i])[].state == _C_READY:
            others = True
    for i in range(len(queue)):
        var qa = queue[i]
        var q = _call(qa)
        if q[].ctl:
            _call_free(qa)
        elif i < sent:
            q[].fail(code if code != ERR_CLOSED else ERR_REDIS_LOST, message.copy())
            _deliver(qa)
        elif q[].state == _Q_ABANDONED:
            _call_free(qa)
        elif (
            not q[].pinned and (c[].was_ready or others) and not w[].closed and code != ERR_CANCELLED and code != ERR_REDIS_AUTH
        ):
            _route(c[].worker, qa, addr)
        else:
            q[].fail(code, message.copy())
            _deliver(qa)
    if c[].tx != 0:
        var tx = c[].tx
        c[].tx = 0
        _tx_lost(tx, code, message)


# ---------------------------------------------------------------- the driver

comptime _STEP_DONE = 0
comptime _STEP_LOOKUP = 1
comptime _STEP_CONNECT = 2
comptime _STEP_WAIT = 3


@no_inline
def _driver_begin(addr: Int):
    var c = _conn(addr)
    var ex = exec_at(_worker(c[].worker)[].executor)
    c[].task = RawTask(ex[].current, rec_at(ex[].current)[].gen)


@no_inline
def _conn_lookup(addr: Int) -> Int:
    var lk = _conn(addr)[].lookup
    return lookup_notice(lk) if lk != 0 else 0


@no_inline
def _conn_deadline(addr: Int) -> Int:
    return _conn(addr)[].deadline


@no_inline
def _conn_looked(addr: Int, status: Int):
    var c = _conn(addr)
    var lk = c[].lookup
    c[].lookup = 0
    var host = _worker(c[].worker)[].config.host.copy()
    if status == 0 and lookup_failed(lk) == 0:
        for i in range(lookup_count(lk)):
            c[].ips.append(lookup_ip(lk, i))
            c[].v6s.append(lookup_v6(lk, i))
        c[].state = _C_CONNECT
        release_lookup(lk)
        return
    release_lookup(lk)
    if status == 1:
        _die(addr, ERR_CANCELLED, "the worker stopped")
    elif status == 0:
        _die(addr, ERR_REDIS_CONNECT, String("can't resolve ", host))
    else:
        _die(addr, ERR_TIMED_OUT, String("looking up ", host, " took too long"))


@no_inline
def _conn_connect(addr: Int) -> Connect:
    var c = _conn(addr)
    var i = c[].next_addr
    c[].next_addr += 1
    return connect_address(c[].ips[i], c[].v6s[i], _worker(c[].worker)[].config.port, c[].deadline)


@no_inline
def _conn_connected(addr: Int, result: ConnectResult):
    var c = _conn(addr)
    if c[].state == _C_DEAD:
        if result.ok():
            result.stream.close()
        return
    if result.ok():
        c[].stream = result.stream
        c[].state = _C_READY
        c[].deadline = -1
        ref cfg = _worker(c[].worker)[].config
        c[].was_ready = not cfg.tls  # over TLS, once the handshake is done
        if cfg.tls:
            var shared = _SharedPtr(unsafe_from_address=_worker(c[].worker)[].shared)
            c[].tls = tls_client_new(
                shared[].trust.store, cfg.host, _ip_bytes(cfg.host), alpn="", verify=cfg.verify, identity=shared[].identity.addr
            )
            if tls_code(c[].tls) != 0:
                _die(addr, ERR_REDIS_CONNECT, String("TLS to Redis failed: ", tls_why(c[].tls)))
                return
        if c[].counted_connecting:
            _worker(c[].worker)[].connecting -= 1
            c[].counted_connecting = False
    elif result.err == ERR_CANCELLED:
        _die(addr, ERR_CANCELLED, "the worker stopped")
    elif result.err == ERR_TIMED_OUT:
        _die(addr, ERR_TIMED_OUT, "connecting to Redis took too long")
    elif c[].next_addr >= len(c[].ips):
        ref cfg = _worker(c[].worker)[].config
        _die(addr, ERR_REDIS_CONNECT, String("can't connect to ", cfg.host, ":", cfg.port, " (", result.err, ")"))


def _idle_end(c: _ConnPtr) -> Bool:
    var w = _worker(c[].worker)
    if c[].sub != 0 and _SubPtr(unsafe_from_address=c[].sub)[].closed:
        return True  # its subscription was closed: no UNSUBSCRIBE needed, it just goes
    # A transaction between its WATCH and its EXEC keeps its connection
    # through a graceful stop (not through `close()`).
    return c[].state == _C_READY and len(c[].queue) == 0 and (w[].closed or (w[].draining and c[].tx == 0))


def _encode(c: _ConnPtr):
    """The queued commands not yet on the wire, into `out` (every one: a
    `send` is given up on from the start, and still goes)."""
    for i in range(c[].sent, len(c[].queue)):
        var q = _call(c[].queue[i])
        c[].out.extend(Span(q[].msg))
        q[].msg = List[UInt8]()
    c[].sent = len(c[].queue)


def _flush(addr: Int) -> Bool:
    var c = _conn(addr)
    var s = src_at(c[].stream.src)
    if c[].tls != 0:
        return _flush_tls(addr)
    while len(c[].out) - c[].out_sent > 0 and s[].writable:
        var want = len(c[].out) - c[].out_sent
        var n = sys_send(Int32(s[].fd), Int(c[].out.unsafe_ptr()) + c[].out_sent, want)
        if n >= 0:
            if n < want and not s[].hup and not s[].err:
                s[].writable = False
            c[].out_sent += n
        else:
            var e = Int(errno())
            if e == EAGAIN:
                s[].writable = False
            elif e != EINTR:
                _die(addr, ERR_REDIS_LOST if c[].sent > 0 else ERR_REDIS_CONNECT, String("writing to Redis failed (errno ", e, ")"))
                return False
    if len(c[].out) == c[].out_sent:
        c[].out.clear()
        c[].out_sent = 0
    return True


def _flush_tls(addr: Int) -> Bool:
    """Over TLS: the queued commands sealed (once the handshake is done),
    then the session's records written."""
    var c = _conn(addr)
    var s = src_at(c[].stream.src)
    if len(c[].out) > 0 and tls_open(c[].tls):
        if not tls_seal(c[].tls, Int(c[].out.unsafe_ptr()), len(c[].out)):
            _tls_failed(addr, True)
            return False
        c[].out.clear()
        c[].out_sent = 0
    while tls_out_len(c[].tls) > 0 and s[].writable:
        var want = tls_out_len(c[].tls)
        var n = sys_send(Int32(s[].fd), tls_out(c[].tls), want)
        if n >= 0:
            if n < want and not s[].hup and not s[].err:
                s[].writable = False
            tls_sent_part(c[].tls, n)
        else:
            var e = Int(errno())
            if e == EAGAIN:
                s[].writable = False
            elif e != EINTR:
                _die(addr, ERR_REDIS_LOST if c[].sent > 0 else ERR_REDIS_CONNECT, String("writing to Redis failed (errno ", e, ")"))
                return False
    return True


def _fill(addr: Int) -> Int:
    var c = _conn(addr)
    var s = src_at(c[].stream.src)
    if not s[].readable:
        return 0
    if c[].in_start == c[].in_end:
        c[].in_start = 0
        c[].in_end = 0
    var cap = len(c[].inbuf)
    if cap - c[].in_end < _ROOM // 4:
        var live = c[].in_end - c[].in_start
        if c[].in_start > 0 and live > 0:
            unsafe_memmove(
                dest=c[].inbuf.unsafe_ptr(),
                src=c[].inbuf.unsafe_ptr().unsafe_offset(c[].in_start),
                count=live,
            )
        c[].in_start = 0
        c[].in_end = live
        if cap - live < _ROOM // 4:
            c[].inbuf.resize(max(cap * 2, live + _ROOM), 0)
    if c[].tls != 0:
        # Records into the session; what they carry, into `inbuf`.
        # (The room first: making it is what says how much there is. A full
        # buffer read as no room, and a receive of nothing as a close.)
        var tptr = tls_room(c[].tls)
        var troom = tls_room_len(c[].tls)
        var tn = sys_recv(Int32(s[].fd), tptr, troom)
        if tn > 0:
            if tn < troom and not s[].hup and not s[].err:
                s[].readable = False
            var before = c[].in_end
            var was_open = tls_open(c[].tls)
            var code = tls_received(c[].tls, tn, c[].inbuf, c[].in_end)
            if code != 0:
                _tls_failed(addr, was_open)
                return -1
            if not was_open and tls_open(c[].tls):
                c[].was_ready = True  # usable now, not at the TCP connect
            return max(c[].in_end - before, 1)  # a handshake record counts as progress
        return _recv_failed(addr, tn)
    var room = len(c[].inbuf) - c[].in_end
    var n = sys_recv(Int32(s[].fd), Int(c[].inbuf.unsafe_ptr()) + c[].in_end, room)
    if n > 0:
        if n < room and not s[].hup and not s[].err:
            s[].readable = False
        c[].in_end += n
        return n
    return _recv_failed(addr, n)


def _tls_failed(addr: Int, was_open: Bool):
    """The TLS session failed: in its handshake (a refused certificate, say),
    nothing queued went out, so it all fails as a connection that never
    was; after, as a lost one."""
    var c = _conn(addr)
    var why = String("TLS to Redis failed: ", tls_why(c[].tls))
    if was_open:
        _die(addr, ERR_REDIS_LOST if c[].sent > 0 else ERR_REDIS_CONNECT, why^)
        return
    c[].sent = 0
    _die(addr, ERR_REDIS_CONNECT, why^)


def _recv_failed(addr: Int, n: Int) -> Int:
    """`recv` gave `n` <= 0: the connection's end (-1), or nothing yet (0)."""
    var c = _conn(addr)
    var s = src_at(c[].stream.src)
    if n == 0:
        _die(addr, ERR_REDIS_LOST if c[].sent > 0 else ERR_REDIS_CONNECT, "Redis closed the connection")
        return -1
    var e = Int(errno())
    if e == EAGAIN:
        s[].readable = False
        return 0
    if e == EINTR:
        return 0
    _die(addr, ERR_REDIS_LOST if c[].sent > 0 else ERR_REDIS_CONNECT, String("reading from Redis failed (errno ", e, ")"))
    return -1


def _is_error(p: Int) -> Bool:
    return Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)[] == 45  # '-'


def _process(addr: Int) -> Bool:
    """Each whole reply goes to the command at the head of the queue."""
    var c = _conn(addr)
    var limit = _worker(c[].worker)[].config.max_reply
    while c[].in_end > c[].in_start:
        var p = Int(c[].inbuf.unsafe_ptr()) + c[].in_start
        var n = c[].in_end - c[].in_start
        var k = reply_length(p, n)
        if k < 0:
            _die(addr, ERR_REDIS_PROTOCOL, "a malformed reply from Redis")
            return False
        if k == 0:
            if n > limit:
                _die(addr, ERR_REDIS_LIMIT, "a reply larger than the client's limit")
                return False
            return True
        if c[].sent == 0:
            if c[].sub != 0:
                c[].in_start += k
                _sub_push(c[].sub, p, k)  # a message, or a confirmation
                continue
            _die(addr, ERR_REDIS_PROTOCOL, "a reply nothing asked for")
            return False
        var qa = c[].queue[0]
        var q = _call(qa)
        if q[].skip > 0:
            # A transaction's MULTI, or a command of its queued: what Redis
            # refused to queue is why its EXEC will fail.
            q[].skip -= 1
            c[].in_start += k
            if _is_error(p) and q[].message.byte_length() == 0:
                q[].message = String(Reply.parse(p, k).text())
            continue
        _ = c[].queue.pop(0)
        c[].sent -= 1
        c[].in_start += k
        if q[].ctl:
            var bad = Reply.parse(p, k)
            var failed = bad.kind() == R_ERROR
            var why = String(bad.text())
            _call_free(qa)
            if failed:
                _die(addr, ERR_REDIS_AUTH, why^)
                return False
            continue
        if q[].state == _Q_ABANDONED:
            _call_free(qa)
            continue
        q[].reply = Reply.parse(p, k)
        if q[].reply.kind() == R_ERROR:
            var why = String(q[].reply.text())
            if q[].message.byte_length() > 0:
                why = String(why, " (", q[].message, ")")
            q[].message = String()
            q[].fail(ERR_REDIS, why^)
        else:
            q[].message = String()
        _deliver(qa)
    return True


@no_inline
def _drive(addr: Int) -> Int:
    var c = _conn(addr)
    if c[].state == _C_DEAD:
        return _STEP_DONE
    if c[].state == _C_LOOKUP:
        return _STEP_LOOKUP
    if c[].state == _C_CONNECT:
        if c[].next_addr < len(c[].ips):
            return _STEP_CONNECT
        ref cfg = _worker(c[].worker)[].config
        _die(addr, ERR_REDIS_CONNECT, String("can't connect to ", cfg.host, ":", cfg.port))
        return _STEP_DONE
    if not c[].stream.is_valid():
        _die(addr, ERR_REDIS_LOST, "the connection closed")
        return _STEP_DONE
    for _ in range(4):
        if _idle_end(c):
            _die(addr, ERR_CLOSED, "the Redis client is closed")
            return _STEP_DONE
        if c[].sent < len(c[].queue):
            _encode(c)
        if not _flush(addr):
            return _STEP_DONE
        var got = _fill(addr)
        if got < 0:
            return _STEP_DONE
        if not _process(addr):
            return _STEP_DONE
        if got == 0:
            break
    return _STEP_WAIT


@no_inline
def _wait_step(addr: Int, resumed: Bool) -> Int:
    var c = _conn(addr)
    var ex = exec_at(_worker(c[].worker)[].executor)
    if resumed:
        c[].notify = WaitToken(0, 0, 0)
        return io_wake_check(Int(ex))
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    if c[].state == _C_DEAD or not c[].stream.is_valid():
        return 0
    var s = src_at(c[].stream.src)
    # Over TLS, what waits for the socket is the session's records (what
    # isn't sealed yet waits for the handshake).
    var pending = tls_out_len(c[].tls) > 0 if c[].tls != 0 else len(c[].out) - c[].out_sent > 0
    var more = s[].readable or (pending and s[].writable) or c[].sent < len(c[].queue) or _idle_end(c)
    if more:
        if io_budget_yield(Int(ex)):
            return IO_PENDING
        return 0
    var tok = ex[].begin_wait()
    s[].set_reader(tok)
    if pending:
        s[].set_writer(tok)
    c[].notify = tok
    return IO_PENDING


struct _Wait:
    var addr: Int

    def __init__(out self, addr: Int):
        self.addr = addr

    @always_inline
    def __await__(self) -> Int:
        var code = _wait_step(self.addr, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_worker(_conn(self.addr)[].worker)[].executor))
            code = _wait_step(self.addr, True)
        return code


@no_inline
def _conn_woke(addr: Int, code: Int):
    if code == ERR_CANCELLED:
        _die(addr, ERR_CANCELLED, "the worker stopped")


@no_inline
def _conn_end(addr: Int):
    var c = _conn(addr)
    _die(addr, ERR_CLOSED, "the connection closed")
    var worker = c[].worker
    c.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[_Conn].single()))
    _worker_unhold(worker)


__async def _driver(addr: Int) -> Int:
    _driver_begin(addr)
    while True:
        var step = _drive(addr)
        if step == _STEP_DONE:
            break
        if step == _STEP_LOOKUP:
            var st = __await wait_notice_until(_conn_lookup(addr), _conn_deadline(addr))
            _conn_looked(addr, st.code)
        elif step == _STEP_CONNECT:
            var op = _conn_connect(addr)
            var r = __await op
            _conn_connected(addr, r)
        else:
            var code = __await _Wait(addr)
            _conn_woke(addr, code)
    _conn_end(addr)
    return 0


# --------------------------------------------------------------- the handle


struct Redis(ImplicitlyCopyable):
    """A Redis server's handle: each worker that uses it gets its own
    connections."""

    var _shared: Int

    def __init__(out self, var config: RedisConfig) raises:
        var identity = TlsIdentity()
        if config.tls and config.cert_file.byte_length() > 0:
            identity = TlsIdentity.from_files(config.cert_file, config.key_file)
        var key: pthread_key_t = 0
        if external_call["pthread_key_create", c_int](Pointer(to=key), 0) != 0:
            raise Error("redis: no thread-specific key left")
        var trust = TrustStore(config.ca_file) if config.tls else TrustStore(unloaded=True)
        var p = unsafe_alloc[_Shared](1)
        p.unsafe_write(_Shared(config^, key, trust, identity))
        self._shared = Int(p)

    def __init__(out self, url: StringSpan, max_conns: Int = 4) raises:
        var config = RedisConfig.parse(url)
        if max_conns < 1 or max_conns > 1024:
            raise Error("redis: max_conns must be 1-1024")
        config.max_conns = max_conns
        self = Redis(config^)

    def __init__(out self, *, copy: Self):
        self._shared = copy._shared
        _hold(self._shared)

    def __deinit__(deinit self):
        _release_shared(self._shared)

    def close(self):
        """Close this worker's connections, once each has answered what it
        has; later commands here fail with ERR_CLOSED."""
        var ex = current_executor()
        if Int(ex) == 0:
            return
        var w_addr = _slot(self._shared)
        if w_addr == 0:
            _set_slot(self._shared, _GONE)
            return
        if w_addr == _GONE or _worker(w_addr)[].executor != Int(ex):
            return
        var w = _worker(w_addr)
        w[].closed = True
        if w[].watcher.rec != 0:
            raw_cancel(w[].watcher)
        for i in range(len(w[].conns)):
            _wake_driver(w[].conns[i])
        for i in range(len(w[].spares)):
            _wake_driver(w[].spares[i])
        _tx_refuse_waiting(w_addr)

    def connections(self) -> Int:
        var w_addr = _slot(self._shared)
        if w_addr == 0 or w_addr == _GONE:
            return 0
        return len(_worker(w_addr)[].conns)

    def send(self, cmd: Cmd):
        """Run `cmd` without waiting for its reply (which is dropped, an
        error's too)."""
        _ = _call_new(self._shared, cmd, -1, False)

    @always_inline
    __async def run(self, cmd: Cmd, deadline_ns: Int = -1) -> TaskOutcome[Reply]:
        """Run `cmd`, by `deadline_ns` (absolute, the executor's clock; -1
        for 30 s from now)."""
        var q = _call_new(self._shared, cmd, deadline_ns, True)
        var code = __await _CallWait(q)
        return _call_finish(q, code)

    @always_inline
    __async def get(self, key: StringSpan, deadline_ns: Int = -1) -> TaskOutcome[Reply]:
        """GET: a bulk string, or nil."""
        var q = _call_get(self._shared, key, deadline_ns)
        var code = __await _CallWait(q)
        return _call_finish(q, code)

    @always_inline
    __async def set(self, key: StringSpan, value: Span[UInt8, _], ttl_ms: Int = 0, deadline_ns: Int = -1) -> TaskOutcome[Reply]:
        """SET, with a time to live (PX) when `ttl_ms` > 0."""
        var q = _call_set(self._shared, key, value, ttl_ms, deadline_ns)
        var code = __await _CallWait(q)
        return _call_finish(q, code)

    def multi(self) -> RedisTransaction:
        """A transaction (module docs): `add` its commands, `exec` runs them
        as one; `watch` first for optimistic locking."""
        return RedisTransaction(_tx_new(self._shared))

    def subscribe(self, channels: List[String], max_pending: Int = SUB_MAX_PENDING) -> Subscription:
        """SUBSCRIBE to `channels`, on a connection of the subscription's
        own (module docs); `ok()` is False outside a task or once closed."""
        return Subscription(_sub_new(self._shared, channels, False, max_pending))

    def subscribe(self, channel: StringSpan, max_pending: Int = SUB_MAX_PENDING) -> Subscription:
        var one = List[String]()
        one.append(String(channel))
        return Subscription(_sub_new(self._shared, one, False, max_pending))

    def psubscribe(self, patterns: List[String], max_pending: Int = SUB_MAX_PENDING) -> Subscription:
        """PSUBSCRIBE to glob-style `patterns` (`news.*`)."""
        return Subscription(_sub_new(self._shared, patterns, True, max_pending))

    @always_inline
    __async def publish(self, channel: StringSpan, message: Span[UInt8, _], deadline_ns: Int = -1) -> TaskOutcome[Reply]:
        """PUBLISH: how many subscribers got it (an integer reply)."""
        var q = _call_new(self._shared, Cmd("PUBLISH").arg(channel).arg_bytes(message), deadline_ns, True)
        var code = __await _CallWait(q)
        return _call_finish(q, code)

    @always_inline
    __async def delete(self, key: StringSpan, deadline_ns: Int = -1) -> TaskOutcome[Reply]:
        """DEL: how many keys went (0 or 1)."""
        var q = _call_del(self._shared, key, deadline_ns)
        var code = __await _CallWait(q)
        return _call_finish(q, code)


# ------------------------------------------------------------- transactions


struct _Tx(Movable):
    """A transaction: its commands until EXEC, and, once it watches, its
    hold on a connection of its own."""

    var worker: Int
    var conn: Int
    """Its connection: 0 until one is set aside, and again once that has
    gone back to the spares or been lost."""
    var pending: List[Int]
    """Its commands, until there is a connection to queue them on."""
    var asked: Bool
    """A connection has been asked for (it has one, or waits its turn)."""
    var block: List[UInt8]
    """The commands `add`ed, encoded."""
    var count: Int
    var over: Bool
    """EXEC has been queued, or it was discarded: no more commands."""
    var lost: Bool
    var code: Int
    var message: String
    """Why it can't go on: its connection lost, or the client closed."""

    def __init__(out self, worker: Int):
        self.worker = worker
        self.conn = 0
        self.pending = List[Int]()
        self.asked = False
        self.block = List[UInt8]()
        self.count = 0
        self.over = False
        self.lost = False
        self.code = 0
        self.message = String()


comptime _TxPtr = Pointer[_Tx, MutUntrackedOrigin]


def _tx(addr: Int) -> _TxPtr:
    return _TxPtr(unsafe_from_address=addr)


@no_inline
def _tx_new(shared: Int) -> Int:
    """A transaction's record (never 0)."""
    var mem = unsafe_alloc[_Tx](1)
    mem.unsafe_write(_Tx(0))
    var addr = Int(mem)
    var w_addr = _worker_for(shared)
    if w_addr == 0 or _worker(w_addr)[].closed:
        _tx(addr)[].lost = True
        _tx(addr)[].code = ERR_CLOSED
        _tx(addr)[].message = String("the Redis client is closed")
        return addr
    _tx(addr)[].worker = w_addr
    _worker(w_addr)[].holders += 1
    return addr


def _tx_grant(tx: Int):
    """Set a connection aside for the transaction: a spare, else a new one.
    Past the worker's cap it waits for another transaction's end."""
    var t = _tx(tx)
    var w_addr = t[].worker
    var w = _worker(w_addr)
    t[].asked = True
    if w[].leased >= w[].max_conns:
        w[].tx_waiters.append(tx)
        return
    var target: Int
    if len(w[].spares) > 0:
        target = w[].spares.pop()
    else:
        target = _conn_new(w_addr, 0, True)
    var c = _conn(target)
    c[].tx = tx
    w[].leased += 1
    t[].conn = target
    for i in range(len(t[].pending)):
        var qa = t[].pending[i]
        _call(qa)[].conn = target
        c[].queue.append(qa)
    t[].pending.clear()
    _wake_driver(target)
    if t[].over:
        _tx_return(tx)  # its EXEC is queued: what comes next there comes after it


def _tx_serve(w_addr: Int):
    """A transaction let go of its connection: the next ones waiting."""
    var w = _worker(w_addr)
    while len(w[].tx_waiters) > 0 and w[].leased < w[].max_conns:
        var tx = w[].tx_waiters.pop(0)
        _tx_grant(tx)


def _tx_return(tx: Int):
    """The transaction's connection, to the spares: its EXEC or UNWATCH is
    queued there, and Redis answers in order, so the next transaction's
    commands come after it."""
    var t = _tx(tx)
    var a = t[].conn
    var w_addr = t[].worker
    var w = _worker(w_addr)
    t[].conn = 0
    _conn(a)[].tx = 0
    w[].leased -= 1
    w[].spares.append(a)
    _wake_driver(a)  # a closed or draining client's idle connection ends
    _tx_serve(w_addr)


def _tx_lost(tx: Int, code: Int, message: String):
    """The transaction's connection died (`_die`, which has failed what it
    had there): Redis has forgotten its watches."""
    var t = _tx(tx)
    var w_addr = t[].worker
    t[].conn = 0
    t[].lost = True
    if t[].code == 0:
        t[].code = code
        t[].message = message.copy()
    _worker(w_addr)[].leased -= 1
    _tx_serve(w_addr)


def _tx_refuse_waiting(w_addr: Int):
    """The client closed: the transactions still waiting for a connection
    fail."""
    var w = _worker(w_addr)
    if len(w[].tx_waiters) == 0:
        return
    w[].holders += 1  # the last command freed mustn't take the worker with it
    var waiting = List[Int]()
    swap(waiting, w[].tx_waiters)
    for i in range(len(waiting)):
        var t = _tx(waiting[i])
        t[].lost = True
        t[].asked = False
        t[].code = ERR_CLOSED
        t[].message = String("the Redis client is closed")
        var pending = List[Int]()
        swap(pending, t[].pending)
        for k in range(len(pending)):
            var qa = pending[k]
            if _call(qa)[].state == _Q_ABANDONED:
                _call_free(qa)
            else:
                _call(qa)[].fail(ERR_CLOSED, "the Redis client is closed")
                _deliver(qa)
    _worker_unhold(w_addr)


def _tx_release(tx: Int):
    """Let go of whatever the transaction holds, short of its EXEC: its
    watches forgotten (an UNWATCH nobody waits for) and the connection to
    the spares, or its place in the line given up."""
    var t = _tx(tx)
    var w_addr = t[].worker
    if w_addr == 0:
        return
    var w = _worker(w_addr)
    if t[].conn != 0:
        var mem = unsafe_alloc[_Call](1)
        mem.unsafe_write(_Call(w_addr, -1))
        var qa = Int(mem)
        w[].holders += 1
        _call(qa)[].state = _Q_ABANDONED
        _call(qa)[].pinned = True
        _call(qa)[].conn = t[].conn
        Cmd("UNWATCH").encode(_call(qa)[].msg)
        _conn(t[].conn)[].queue.append(qa)
        _tx_return(tx)
        return
    if t[].asked and not t[].lost:
        for i in range(len(w[].tx_waiters)):
            if w[].tx_waiters[i] == tx:
                _ = w[].tx_waiters.pop(i)
                break
        t[].asked = False
    # Nobody waits for what it had queued: its owner is the one letting go.
    for i in range(len(t[].pending)):
        _call_free(t[].pending[i])
    t[].pending.clear()


@no_inline
def _tx_discard(tx: Int):
    var t = _tx(tx)
    t[].block = List[UInt8]()
    t[].count = 0
    if t[].over:
        return
    t[].over = True
    _tx_release(tx)


@no_inline
def _tx_drop(tx: Int):
    """The transaction's owner let go of it."""
    if tx == 0:
        return
    var t = _tx(tx)
    if not t[].over:
        _tx_release(tx)
    else:
        # Its EXEC may still wait for a connection (given up on, then).
        var w_addr = t[].worker
        if w_addr != 0 and t[].asked and t[].conn == 0 and not t[].lost:
            var w = _worker(w_addr)
            for i in range(len(w[].tx_waiters)):
                if w[].tx_waiters[i] == tx:
                    _ = w[].tx_waiters.pop(i)
                    break
            for i in range(len(t[].pending)):
                _call_free(t[].pending[i])
            t[].pending.clear()
    var worker = t[].worker
    t.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=t).unsafe_with_layout(Layout[_Tx].single()))
    if worker != 0:
        _worker_unhold(worker)


@no_inline
def _tx_add(tx: Int, cmd: Cmd):
    var t = _tx(tx)
    if t[].over:
        return
    cmd.encode(t[].block)
    t[].count += 1


def _tx_admit(tx: Int, deadline_ns: Int) -> Int:
    """A command of the transaction's (never 0): failed already if the
    transaction can't take it."""
    var mem = unsafe_alloc[_Call](1)
    mem.unsafe_write(_Call(0, -1))
    var addr = Int(mem)
    var q = _call(addr)
    var t = _tx(tx)
    var ex = current_executor()
    if Int(ex) == 0:
        q[].fail(ERR_CLOSED, "a Redis command runs in a task, on a worker")
        return addr
    var now = ex[].now()
    q[].deadline = now + DEFAULT_DEADLINE_NS if deadline_ns == -1 else deadline_ns
    if q[].deadline <= now:
        q[].fail(ERR_TIMED_OUT, "the command's deadline passed")
        return addr
    if t[].lost:
        if t[].code == ERR_CLOSED:
            q[].fail(ERR_CLOSED, t[].message.copy())
        else:
            q[].fail(ERR_REDIS_LOST, String("the transaction's connection was lost; nothing it queued ran (", t[].message, ")"))
        return addr
    if t[].worker == 0 or _worker(t[].worker)[].closed:
        q[].fail(ERR_CLOSED, "the Redis client is closed")
        return addr
    if _worker(t[].worker)[].executor != Int(ex):
        q[].fail(ERR_CLOSED, "a transaction is used on the worker that began it")
        return addr
    if t[].over:
        q[].fail(ERR_CLOSED, "the transaction is over")
        return addr
    q[].worker = t[].worker
    _worker(t[].worker)[].holders += 1
    return addr


def _tx_queue(tx: Int, q_addr: Int):
    """The command onto the transaction's connection (or held until it has
    one)."""
    var t = _tx(tx)
    var q = _call(q_addr)
    q[].state = _Q_QUEUED
    q[].pinned = True
    if t[].conn != 0:
        q[].conn = t[].conn
        _conn(t[].conn)[].queue.append(q_addr)
        _wake_driver(t[].conn)
        return
    t[].pending.append(q_addr)
    if not t[].asked:
        _tx_grant(tx)


@no_inline
def _tx_call(tx: Int, cmd: Cmd, deadline_ns: Int, watch: Bool) -> Int:
    """A command run now: on the transaction's connection if it has one (a
    WATCH gets it one), else on the pool."""
    var qa = _tx_admit(tx, deadline_ns)
    var q = _call(qa)
    if q[].code != 0:
        return qa
    var t = _tx(tx)
    cmd.encode(q[].msg)
    if watch or t[].asked:
        _tx_queue(tx, qa)
    else:
        q[].state = _Q_QUEUED
        _route(t[].worker, qa, 0)
    return qa


@no_inline
def _tx_watch(tx: Int, key: StringSpan, deadline_ns: Int) -> Int:
    return _tx_call(tx, Cmd("WATCH").arg(key), deadline_ns, True)


@no_inline
def _tx_watch_all(tx: Int, keys: List[String], deadline_ns: Int) -> Int:
    var cmd = Cmd("WATCH")
    for i in range(len(keys)):
        cmd = cmd^.arg(keys[i])
    return _tx_call(tx, cmd, deadline_ns, True)


@no_inline
def _tx_exec(tx: Int, deadline_ns: Int) -> Int:
    """MULTI, the commands and EXEC as one command of many replies: one
    piece on the wire, and one piece if its connection dies unsent."""
    var qa = _tx_admit(tx, deadline_ns)
    var q = _call(qa)
    if q[].code != 0:
        return qa
    var t = _tx(tx)
    Cmd("MULTI").encode(q[].msg)
    q[].msg.extend(Span(t[].block))
    Cmd("EXEC").encode(q[].msg)
    q[].skip = t[].count + 1
    t[].block = List[UInt8]()
    t[].over = True
    if t[].asked:
        _tx_queue(tx, qa)
        if t[].conn != 0:
            _tx_return(tx)
    else:
        q[].state = _Q_QUEUED
        _route(t[].worker, qa, 0)
    return qa


@no_inline
def _exec_finish(addr: Int, code: Int) -> TaskOutcome[Reply]:
    """EXEC's outcome: nil is a watched key that changed."""
    if code == 0 and _call(addr)[].code == 0 and _call(addr)[].reply.is_nil():
        _call_free(addr)
        return TaskOutcome[Reply].failed(ERR_REDIS_CHANGED, "a watched key changed: nothing ran")
    return _call_finish(addr, code)


struct RedisTransaction(Movable):
    """A transaction (`Redis.multi`, module docs), on the worker that made
    it. Dropped before `exec`, it runs nothing."""

    var _tx: Int

    def __init__(out self, tx: Int):
        self._tx = tx

    def __deinit__(deinit self):
        _tx_drop(self._tx)

    def add(self, cmd: Cmd):
        """Queue `cmd` for `exec`: nothing is sent, and its reply is an
        element of EXEC's. Ignored once the transaction is over."""
        _tx_add(self._tx, cmd)

    def queued(self) -> Int:
        """Commands `add`ed and not yet run."""
        return _tx(self._tx)[].count if not _tx(self._tx)[].over else 0

    @always_inline
    __async def watch(self, key: StringSpan, deadline_ns: Int = -1) -> TaskOutcome[Reply]:
        """WATCH `key`: `exec` runs nothing (ERR_REDIS_CHANGED) if it has
        changed by then. From here the transaction has a connection of its
        own; the wait for one is within the deadline."""
        var q = _tx_watch(self._tx, key, deadline_ns)
        var code = __await _CallWait(q)
        return _call_finish(q, code)

    @always_inline
    __async def watch(self, keys: List[String], deadline_ns: Int = -1) -> TaskOutcome[Reply]:
        var q = _tx_watch_all(self._tx, keys, deadline_ns)
        var code = __await _CallWait(q)
        return _call_finish(q, code)

    @always_inline
    __async def run(self, cmd: Cmd, deadline_ns: Int = -1) -> TaskOutcome[Reply]:
        """Run `cmd` now, outside the transaction: on its connection once
        it watches (so what was watched can be read there), else on the
        pool."""
        var q = _tx_call(self._tx, cmd, deadline_ns, False)
        var code = __await _CallWait(q)
        return _call_finish(q, code)

    @always_inline
    __async def exec(self, deadline_ns: Int = -1) -> TaskOutcome[Reply]:
        """Run what was `add`ed, as one: the array of the commands'
        replies, in order. Failed with ERR_REDIS_CHANGED if a watched key
        changed, with ERR_REDIS if Redis refused to queue a command;
        nothing ran in either case. The transaction is over afterwards."""
        var q = _tx_exec(self._tx, deadline_ns)
        var code = __await _CallWait(q)
        return _exec_finish(q, code)

    def discard(self):
        """Run nothing: what was `add`ed is dropped, the watches forgotten,
        the connection let go."""
        _tx_discard(self._tx)


# ---------------------------------------------------------------- pub/sub


struct _Sub(Movable):
    """A subscription: its worker, its connection (0 between connections),
    the (P)SUBSCRIBE it makes on each, and the messages waiting."""

    var worker: Int
    var conn: Int
    var cmd: List[UInt8]
    var inbox: List[UInt8]
    """Messages, oldest first from `in_start`: pattern, channel and payload,
    each a 4-byte length and its bytes."""
    var in_start: Int
    var count: Int
    var dropped: Int
    var max_pending: Int
    var lost: Bool
    """The connection went since `next` last said so."""
    var closed: Bool
    var last_connect: Int
    var refs: Int
    """The handle, and the connection while it has one."""
    var waiter: WaitToken
    var channel: List[UInt8]
    var pattern: List[UInt8]
    var payload: List[UInt8]
    """The message `next` took last."""

    def __init__(out self, worker: Int, var cmd: List[UInt8], max_pending: Int):
        self.worker = worker
        self.conn = 0
        self.cmd = cmd^
        self.inbox = List[UInt8]()
        self.in_start = 0
        self.count = 0
        self.dropped = 0
        self.max_pending = max(max_pending, 1)
        self.lost = False
        self.closed = False
        self.last_connect = 0
        self.refs = 1
        self.waiter = WaitToken(0, 0, 0)
        self.channel = List[UInt8]()
        self.pattern = List[UInt8]()
        self.payload = List[UInt8]()


comptime _SubPtr = Pointer[_Sub, MutUntrackedOrigin]


def _sub_unref(addr: Int):
    var s = _SubPtr(unsafe_from_address=addr)
    s[].refs -= 1
    if s[].refs > 0:
        return
    var worker = s[].worker
    s.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=s).unsafe_with_layout(Layout[_Sub].single()))
    _worker_unhold(worker)


def _sub_connect(addr: Int):
    var s = _SubPtr(unsafe_from_address=addr)
    s[].last_connect = exec_at(_worker(s[].worker)[].executor)[].now()
    s[].refs += 1
    s[].conn = _conn_new(s[].worker, addr)


def _sub_wake(s: _SubPtr):
    if s[].waiter.rec != 0:
        _ = exec_at(_worker(s[].worker)[].executor)[].wake(s[].waiter, WAKE_NOTIFY)
        s[].waiter = WaitToken(0, 0, 0)


def _sub_lost(addr: Int, conn: Int):
    """Its connection is gone (`_die`)."""
    var s = _SubPtr(unsafe_from_address=addr)
    if s[].conn == conn:
        s[].conn = 0
        if not s[].closed:
            s[].lost = True
        _sub_wake(s)
    _conn(conn)[].sub = 0
    _sub_unref(addr)


def _put_part(mut out: List[UInt8], b: Span[UInt8, _]):
    var n = len(b)
    out.append(UInt8((n >> 24) & 0xFF))
    out.append(UInt8((n >> 16) & 0xFF))
    out.append(UInt8((n >> 8) & 0xFF))
    out.append(UInt8(n & 0xFF))
    out.extend(b)


def _take_part(s: _SubPtr, mut into: List[UInt8]):
    var at = s[].in_start
    var n = (Int(s[].inbox[at]) << 24) | (Int(s[].inbox[at + 1]) << 16) | (Int(s[].inbox[at + 2]) << 8) | Int(s[].inbox[at + 3])
    into.clear()
    for i in range(n):
        into.append(s[].inbox[at + 4 + i])
    s[].in_start = at + 4 + n


def _sub_pop(s: _SubPtr):
    """The oldest message into `pattern`, `channel`, `payload`."""
    _take_part(s, s[].pattern)
    _take_part(s, s[].channel)
    _take_part(s, s[].payload)
    s[].count -= 1
    if s[].count == 0:
        s[].inbox.clear()
        s[].in_start = 0
    elif s[].in_start > 65536 and 2 * s[].in_start > len(s[].inbox):
        var rest = len(s[].inbox) - s[].in_start
        for i in range(rest):
            s[].inbox[i] = s[].inbox[s[].in_start + i]
        s[].inbox.resize(rest, 0)
        s[].in_start = 0


def _sub_push(addr: Int, p: Int, k: Int):
    """A pushed reply on the subscription's connection: a message (kept)
    or a confirmation (dropped)."""
    var s = _SubPtr(unsafe_from_address=addr)
    var r = Reply.parse(p, k)
    if r.kind() != R_ARRAY or r.len() < 3:
        return
    var kind = r.text(r.item(0))
    var pattern = -1
    var channel: Int
    var payload: Int
    if kind == "message":
        channel = r.item(1)
        payload = r.item(2)
    elif kind == "pmessage" and r.len() >= 4:
        pattern = r.item(1)
        channel = r.item(2)
        payload = r.item(3)
    else:
        return  # subscribe, psubscribe, unsubscribe: what was asked
    if s[].count >= s[].max_pending:
        var drop = List[UInt8]()
        _take_part(s, drop)
        _take_part(s, drop)
        _take_part(s, drop)
        s[].count -= 1
        s[].dropped += 1
    if pattern >= 0:
        _put_part(s[].inbox, r.bytes(pattern))
    else:
        _put_part(s[].inbox, Span[UInt8, ImmUntrackedOrigin]())
    _put_part(s[].inbox, r.bytes(channel))
    _put_part(s[].inbox, r.bytes(payload))
    s[].count += 1
    _sub_wake(s)


@no_inline
def _sub_new(shared: Int, names: List[String], patterns: Bool, max_pending: Int) -> Int:
    """A subscription, connecting; 0 outside a worker, or closed."""
    var w_addr = _worker_for(shared)
    if w_addr == 0 or _worker(w_addr)[].closed or len(names) == 0:
        return 0
    var cmd = Cmd("PSUBSCRIBE" if patterns else "SUBSCRIBE")
    for i in range(len(names)):
        cmd = cmd^.arg(names[i])
    var bytes = List[UInt8]()
    cmd.encode(bytes)
    var mem = unsafe_alloc[_Sub](1)
    mem.unsafe_write(_Sub(w_addr, bytes^, max_pending))
    _worker(w_addr)[].holders += 1
    var addr = Int(mem)
    _sub_connect(addr)
    return addr


@no_inline
def _sub_step(addr: Int, deadline: Int, resumed: Bool) -> Int:
    """1 with a message taken; 0 at the deadline; ERR_REDIS_LOST once after
    the connection went; ERR_CLOSED; ERR_CANCELLED; else IO_PENDING."""
    if addr == 0:
        return ERR_CLOSED
    var s = _SubPtr(unsafe_from_address=addr)
    var ex = current_executor()
    if Int(ex) == 0 or Int(ex) != _worker(s[].worker)[].executor:
        return ERR_CLOSED  # another worker's subscription
    if resumed:
        s[].waiter = WaitToken(0, 0, 0)
        if io_wake_check(Int(ex)) == ERR_CANCELLED:
            return ERR_CANCELLED
    if s[].closed:
        return ERR_CLOSED
    if s[].count > 0:
        _sub_pop(s)
        return 1
    if s[].lost:
        s[].lost = False
        return ERR_REDIS_LOST
    var now = ex[].now()
    var retry = 0
    if s[].conn == 0:
        retry = s[].last_connect + _SUB_RETRY_NS
        if now >= retry and not _worker(s[].worker)[].closed:
            _sub_connect(addr)
            retry = 0
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    if deadline >= 0 and deadline <= now:
        return 0
    s[].waiter = ex[].begin_wait()
    var wake = deadline if deadline >= 0 else 0
    if retry != 0 and (wake == 0 or retry < wake):
        wake = retry
    if wake != 0:
        ex[].arm_timer(wake, s[].waiter)
    return IO_PENDING


struct _SubWait:
    var addr: Int
    var deadline: Int

    def __init__(out self, addr: Int, deadline: Int):
        self.addr = addr
        self.deadline = deadline

    @always_inline
    def __await__(self) -> Int:
        var code = _sub_step(self.addr, self.deadline, False)
        while code == IO_PENDING:
            suspend_into(io_slot(Int(current_executor())))
            code = _sub_step(self.addr, self.deadline, True)
        return code


@no_inline
def _sub_close(addr: Int):
    if addr == 0:
        return
    var s = _SubPtr(unsafe_from_address=addr)
    s[].closed = True
    if s[].conn != 0:
        _wake_driver(s[].conn)
    _sub_unref(addr)


struct Subscription(Movable):
    """Channels or patterns subscribed to (`Redis.subscribe`,
    `psubscribe`), on the worker that made it; closed when dropped."""

    var _sub: Int

    def __init__(out self, sub: Int):
        self._sub = sub

    def __deinit__(deinit self):
        _sub_close(self._sub)

    def ok(self) -> Bool:
        """It was made (inside a task, on an open client)."""
        return self._sub != 0

    def next(self, deadline_ns: Int = -1) -> _SubWait:
        """Awaitable: the next message (1), or 0 at `deadline_ns` (absolute,
        the executor's clock; -1 for none), ERR_REDIS_LOST once after the
        connection went (it subscribes again), ERR_CLOSED, ERR_CANCELLED."""
        return _SubWait(self._sub, deadline_ns)

    def channel(self) -> StringSpan[ImmUntrackedOrigin]:
        """The message's channel (until the next `next`)."""
        if self._sub == 0:
            return StringSpan[ImmUntrackedOrigin]()
        ref b = _SubPtr(unsafe_from_address=self._sub)[].channel
        return StringSpan[ImmUntrackedOrigin](unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(b.unsafe_ptr())), length=len(b)))

    def pattern(self) -> StringSpan[ImmUntrackedOrigin]:
        """The pattern it matched (a `psubscribe`'s), else empty."""
        if self._sub == 0:
            return StringSpan[ImmUntrackedOrigin]()
        ref b = _SubPtr(unsafe_from_address=self._sub)[].pattern
        return StringSpan[ImmUntrackedOrigin](unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(b.unsafe_ptr())), length=len(b)))

    def payload(self) -> Span[UInt8, ImmUntrackedOrigin]:
        """The message's bytes (until the next `next`)."""
        if self._sub == 0:
            return Span[UInt8, ImmUntrackedOrigin]()
        ref b = _SubPtr(unsafe_from_address=self._sub)[].payload
        return Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(b.unsafe_ptr())), length=len(b))

    def text(self) -> StringSpan[ImmUntrackedOrigin]:
        """The payload as text (empty unless UTF-8)."""
        var p = self.payload()
        try:
            return StringSpan[ImmUntrackedOrigin](from_utf8=p)
        except:
            return StringSpan[ImmUntrackedOrigin]()

    def dropped(self) -> Int:
        """Messages dropped (oldest first) past `max_pending`."""
        return _SubPtr(unsafe_from_address=self._sub)[].dropped if self._sub != 0 else 0

    def pending(self) -> Int:
        return _SubPtr(unsafe_from_address=self._sub)[].count if self._sub != 0 else 0
