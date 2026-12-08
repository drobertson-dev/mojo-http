"""A PostgreSQL client for tasks: worker-local connection pools, prepared
statements, pipelining.

    var db = Postgres("postgres://bench:bench@localhost:5432/benchmark")
    ...                                       # in a task, on any worker
    var params = Params()
    params.add_int(10)
    var result = __await db.query("SELECT name FROM items WHERE id = $1", params)
    if result.is_success():
        var rows = result.take_value()        # rows.text(0, 0)

`Postgres` is a handle: make it once, copy it freely, use it from any
worker. Each worker has its own connections (a pthread key finds them),
opened when queries need them, up to `max_conns`. A query goes to the
connection with the fewest queries outstanding; when every one is busy the
pool grows in the background while the query waits its turn on the
least-loaded one. A connection is pipelined: the queries queued on it go
out in one write, and their results come back in order.

Each statement is prepared once per connection, the first time that
connection runs it (Parse and Describe ride ahead of its Bind), and the
name is kept for the worker's later uses: the SQL text is the cache key,
up to `statement_cache` statements per worker; past that a statement
runs unnamed. Parameters and results are text (mojo_http/pg/rows.mojo).
Each query is its own Sync: one failing doesn't touch the others, and
each runs in its own implicit transaction. So a statement that changes
the session (`BEGIN`, `SET`, `LISTEN`) is out: the connection is shared.

Several statements as one transaction: a `Batch` (rows.mojo), run by
`transaction`, goes as one pipeline under a single Sync, which PostgreSQL
runs as one implicit transaction: all of them commit, or the first that
fails rolls back the rest (its error says which: "23505 statement 2 of
3: duplicate key ..."). No
connection is set aside for it, so it pipelines with the other queries.
What a statement sends can't depend on an earlier one's result (for
that, `begin`, below); a batch mustn't hold BEGIN, COMMIT, or
statements that can't run in a transaction block (VACUUM, CREATE INDEX
CONCURRENTLY). Its statements are parsed unnamed, not cached.

A connection is driven by a task of its own, which writes what's queued,
reads what arrives and wakes each query's task when its ReadyForQuery is
in. A query's wait has a deadline (30 s by default); a query given up on
(the deadline, or its task cancelled) still runs, and its result is
dropped. A connection lost mid-query fails what was sent (ERR_PG_LOST: it
may or may not have run) and moves what wasn't to another. A server that
refuses another connection (too many clients, 53300) lowers that worker's
cap to what it has open, for 15 s: then `max_conns` is the cap again, and
a server still full refuses the next connection and lowers it again. The
refusal comes before the server has shown who it is, so it is believed
for a while and not for good.

A connection that fails (the lookup, the connect, TLS, the startup, the
login) or is lost once it was up is replaced at once, the first time: a
server that restarts, or closes an idle connection, costs nothing more.
When the one after fails too, with no query answered in between, the
next is begun 100 ms later, then 200 ms, doubling up to 5 s, and one at
a time; the queries that need it wait for it, each until its own
deadline. A query answered by a connection made since the last failure
ends the waiting.

On a graceful stop (`HttpServer.shutdown`) each connection closes once it
has nothing outstanding; `stop` closes them at once. `close()` closes the
calling worker's connections, as when a test is done with the handle.

Authentication: trust, cleartext, md5 and SCRAM-SHA-256 (auth.mojo). Each
request is answered once and in order; a server that repeats one, or asks
for the password in the clear after SCRAM or md5 began, loses the
connection (ERR_PG_PROTOCOL).

A message's size goes by the connection's state. Before ReadyForQuery,
libpq's bounds: an authentication request or a protocol negotiation is at
most 2000 bytes, anything else 30000 (its length's four bytes counted);
once AuthenticationOk has come, a notice or an error may be what a
message may be after. After, `max_result` and 1 MiB. One that announces more is refused when
its length is read (ERR_PG_PROTOCOL), as is a transaction answered with
more results than it has statements, or with fewer and no error.

TLS as libpq's `sslmode` says: `prefer` asks for it (SSLRequest) and goes
on in plain text if the server says no; `require` insists, unverified (or
the chain checked, given `sslrootcert`); `verify-ca` checks the chain,
`verify-full` the chain and the host; `disable` and `allow` don't ask.

With no `sslmode` given, it depends on where the database is, which is
where this driver leaves libpq's default (`prefer` everywhere). To a
database on this machine (a loopback address) it is `prefer`: nobody on a
network is between the two. To one anywhere else it is `verify-full`. A
server that declines TLS, or whose certificate this machine doesn't trust
for its name, is then refused before the startup message, so before any
password: `prefer` would have gone on in plain text, or under TLS with
whoever answered, and given the password to a server that asked for it
in the clear. Going without TLS or without the check is for the URL to
say (`sslmode=disable`, `prefer` or `require`).

TLS 1.3 with ALPN "postgresql" (as
PostgreSQL 17's direct negotiation wants), by the outbound client's
sessions (mojo_http/tls/client.mojo); roots from `sslrootcert`, else the
system's; a client certificate from `sslcert` and `sslkey` (PEM files) for
a server that asks for one, as libpq's (none given: none sent). Bytes after
the server's 'S' are refused (they'd be plain text pretending to be inside
TLS).

LISTEN/NOTIFY: `listen(channels)` gives a `Listener` with a connection of
its own on the calling worker, outside the pool (LISTEN is the session's,
and pool connections are shared), which runs `LISTEN "channel"` for each
once it's up. Notifications wait in its inbox, up to `max_pending` (the
oldest dropped past that), until `__await l.next()` takes the next: 1
(`channel`, `payload`, the sending backend's `pid`, until the next
`next`), 0 at the deadline, ERR_PG_LOST once if the connection went (it
listens again on a new one, at most once a second; notifications sent
meanwhile are lost), ERR_PG once if a LISTEN failed, ERR_CLOSED once
closed. `notify` is `SELECT pg_notify($1, $2)` on the pool. A listener is
its worker's.

Interactive transactions: `begin()` sets one of the worker's connections
aside and runs BEGIN there; the `Transaction` it gives runs its statements
on that connection, one Sync each, so what one sends can depend on what
an earlier one returned:

    var b = __await db.begin()
    if b.is_success():
        var tx = b.take_value()
        var r = __await tx.query("SELECT n FROM stock WHERE id = $1 FOR UPDATE", params)
        ...                                   # decide, in the program
        var u = __await tx.query("UPDATE stock SET n = n - 1 WHERE id = $1", params)
        var c = __await tx.commit()           # or tx.rollback()

A statement the server refuses fails the transaction, as PostgreSQL has
it: the ones after are refused (25P02) and `commit` rolls back (and says
so, failing with 25P02). A `Transaction` dropped before `commit` or
`rollback` (an early return, an error, its task cancelled) is rolled back:
a ROLLBACK nobody waits for goes behind whatever it has outstanding, and
the connection is the pool's again once that is answered with the session
idle, within 30 s, or it is closed. A connection lost mid-transaction
fails its statements with ERR_PG_LOST, the COMMIT too if it was on its way
(it may or may not have committed); the server rolls back what wasn't
committed. Transactions hold at most all but one of a worker's
connections (`max_conns` 1: that one), the next `begin` waiting its turn
until its deadline; with every connection held, the pool's queries wait
for one to come back. A connection taken from the pool finishes what it
had outstanding first. A transaction is its worker's, like a listener.
Session state a statement sets (`SET`, not `SET LOCAL`) stays on the
connection when it returns to the pool.

Not done yet: Unix sockets, COPY, binary formats, cancel requests, direct
TLS (`sslnegotiation=direct`).

The frames of the awaiting functions hold Ints only (the async envelope,
docs/ASYNC-ENVELOPE.md); the work is in `@no_inline` helpers over heap
records.
"""

from std.atomic import Atomic, Ordering
from std.collections import Dict
from std.ffi import c_int, external_call
from std.memory import dealloc, Layout, ThinAllocation, unsafe_memmove
from std.memory.alloc import unsafe_alloc

from mojo_http.client.client import _ip_bytes
from mojo_http.client.link import (
    LINK_CANCELLED,
    LINK_EOF,
    LINK_LATE,
    LINK_NO_NAME,
    LINK_OK,
    LINK_REFUSED,
    LINK_TLS,
    Link,
    LinkPtr,
    link_begin,
    link_close,
    link_connect,
    link_connected,
    link_has_address,
    link_is_local,
    link_looked,
    link_lookup_notice,
    link_readable,
    link_records_pending,
    link_recv,
    link_room,
    link_seal,
    link_send,
    link_send_records,
    link_wait,
    link_writable,
)
from mojo_http.client.dns import lookup_count, lookup_failed, lookup_ip, lookup_notice, lookup_v6, release_lookup, start_lookup
from mojo_http.client.outcome import TaskOutcome
from mojo_http.net.tcp import ConnectResult, Connect, IPV6, TcpStream, connect_address
from mojo_http.platform.socket import EAGAIN, EINTR, Ipv6, errno, parse_ipv4, parse_ipv6, sys_recv, sys_send
from mojo_http.platform.tls import pthread_key_t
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
from mojo_http.runtime._coro import suspend_into
from mojo_http.runtime.executor import RawTask, current_executor, exec_at, raw_cancel, spawn
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT, IO_PENDING, src_at
from mojo_http.runtime.io_wait import io_budget_yield, io_slot, io_wake_check
from mojo_http.runtime.notice import wait_notice_until
from mojo_http.runtime.ops import wait_drain
from mojo_http.runtime.task import WAKE_NOTIFY, WaitToken, rec_at

from .auth import SCRAM_SHA_256, Scram, md5_password, new_nonce
from .rows import Batch, BatchRows, Params, Rows, rows_add
from mojo_http.platform.clock import deadline_after, ms_to_ns, scaled
from .wire import (
    AUTH_CLEARTEXT,
    AUTH_MD5,
    AUTH_OK,
    AUTH_SASL,
    AUTH_SASL_CONTINUE,
    AUTH_SASL_FINAL,
    HEADER,
    MSG_AUTH,
    MSG_BIND_COMPLETE,
    MSG_CLOSE_COMPLETE,
    MSG_COMMAND_COMPLETE,
    MSG_COPY_BOTH,
    MSG_COPY_IN,
    MSG_COPY_OUT,
    MSG_DATA_ROW,
    MSG_EMPTY_QUERY,
    MSG_ERROR,
    MSG_KEY_DATA,
    MSG_NEGOTIATE_VERSION,
    MSG_NO_DATA,
    MSG_NOTICE,
    MSG_NOTIFICATION,
    MSG_PARAMETER_DESCRIPTION,
    MSG_PARAMETER_STATUS,
    MSG_PARSE_COMPLETE,
    MSG_PORTAL_SUSPENDED,
    MSG_READY,
    MSG_ROW_DESCRIPTION,
    PgError,
    cstring_end,
    get_i16,
    get_i32,
    get_u8,
    message_header,
    parse_error,
    put_bind,
    put_close_statement,
    put_describe,
    put_execute,
    put_parse,
    put_password,
    put_sasl_initial,
    put_sasl_response,
    put_startup,
    put_sync,
    put_terminate,
    text_at,
)

comptime ERR_PG = 7400
"""The server refused the statement: the message is `SQLSTATE message`
(`sqlstate` takes the code back out)."""
comptime ERR_PG_PROTOCOL = 7401
"""The server said something the driver can't follow; the connection is
dropped."""
comptime ERR_PG_AUTH = 7402
"""Authentication failed on this side: a method the driver doesn't do, or
a SCRAM exchange that didn't hold up."""
comptime ERR_PG_LOST = 7403
"""The connection was lost after the query was sent: it may have run."""
comptime ERR_PG_LIMIT = 7404
"""The result was larger than `max_result`."""
comptime ERR_PG_CONNECT = 7405
"""The server couldn't be reached (a lookup, a connect)."""

comptime DEFAULT_DEADLINE_NS = 30_000_000_000
comptime LISTEN_MAX_PENDING = 10_000
"""Notifications a listener keeps before dropping its oldest."""
comptime _LISTEN_RETRY_NS = 1_000_000_000
comptime RETRY_NS = 100_000_000
"""The wait before a connection is begun when two in a row have failed;
doubled for each failure after."""
comptime RETRY_MAX_NS = 5_000_000_000
"""The most that wait grows to."""
comptime _EXPECT_MAX = 256 * 1024
"""The most room a statement's next result is given ahead of its rows, by
what its last one took (`Rows.expect`): a result larger than this grows
into the rest as any does."""
comptime LIMIT_HOLD_NS = 15_000_000_000
"""How long a worker keeps to the lower cap a server's refusal (53300)
gave it, before `max_conns` is the cap again."""


def sqlstate[T: Movable & Deinitable](outcome: TaskOutcome[T]) -> String:
    """A server-refused query's SQLSTATE (`23505` for a unique violation),
    or "": also for an error whose code isn't one (five digits or
    upper-case letters)."""
    if outcome.kind != TaskOutcome[T].FAILED or outcome.error.code != ERR_PG:
        return String()
    # By bytes: the message is `CODE text`, the code the server's, and a
    # text slice at five ends the process where a shorter code has put a
    # character of the text across it.
    var b = outcome.error.message.as_bytes()
    if len(b) < 5 or (len(b) > 5 and b[5] != 0x20):
        return String()
    for i in range(5):
        if not ((b[i] >= 0x30 and b[i] <= 0x39) or (b[i] >= 0x41 and b[i] <= 0x5A)):
            return String()
    return String(StringSlice(unsafe_from_utf8=b[0:5]))


# --------------------------------------------------------------- configuration


def _hex_value(b: UInt8) -> Int:
    if b >= 48 and b <= 57:
        return Int(b) - 48
    if b >= 65 and b <= 70:
        return Int(b) - 55
    if b >= 97 and b <= 102:
        return Int(b) - 87
    return -1


def _unescape(s: StringSpan) raises -> String:
    """A URL part's percent-escapes decoded."""
    var b = s.as_bytes()
    var out = List[UInt8](capacity=len(b))
    var i = 0
    while i < len(b):
        if b[i] == 37:  # '%'
            if i + 2 >= len(b) or _hex_value(b[i + 1]) < 0 or _hex_value(b[i + 2]) < 0:
                raise Error("postgres URL: a bad %-escape")
            out.append(UInt8(_hex_value(b[i + 1]) * 16 + _hex_value(b[i + 2])))
            i += 3
        else:
            out.append(b[i])
            i += 1
    return String(from_utf8=Span(out))


comptime SSL_DEFAULT = -1
"""No `sslmode` was given: SSL_VERIFY_FULL to a database on another
machine, SSL_PREFER to one on this machine (`effective_sslmode`)."""
comptime SSL_DISABLE = 0
comptime SSL_ALLOW = 1
comptime SSL_PREFER = 2
comptime SSL_REQUIRE = 3
comptime SSL_VERIFY_CA = 4
comptime SSL_VERIFY_FULL = 5


struct PgConfig(Copyable, Movable):
    var host: String
    var port: Int
    var user: String
    var password: String
    var database: String
    var application: String
    var connect_timeout_ms: Int
    """Connecting and the startup exchange, together."""
    var max_conns: Int
    """Connections per worker."""
    var max_result: Int
    """Bytes of rows one query may return."""
    var statement_cache: Int
    """Prepared statements per worker (names kept on each connection)."""
    var sslmode: Int
    """SSL_DEFAULT until one is given: verified TLS to a database on
    another machine, libpq's `prefer` to one on this machine."""
    var sslrootcert: String
    """The roots to verify the server against ("": the system's)."""
    var sslcert: String
    var sslkey: String
    """The client certificate and key files, for a server that asks ("":
    none)."""

    def __init__(out self):
        self.host = String("localhost")
        self.port = 5432
        self.user = String()
        self.password = String()
        self.database = String()
        self.application = String("mojo-http")
        self.connect_timeout_ms = 10000
        self.max_conns = 16
        self.max_result = 64 * 1024 * 1024
        self.statement_cache = 256
        self.sslmode = SSL_DEFAULT
        self.sslrootcert = String()
        self.sslcert = String()
        self.sslkey = String()

    @staticmethod
    def parse(url: StringSpan) raises -> PgConfig:
        """`postgres://user:password@host:port/database?params`, or
        `postgresql://`: user, password and database percent-decoded; IPv6
        hosts in brackets; `application_name` and `connect_timeout`
        (seconds) among the params; `sslmode` (disable, allow, prefer,
        require, verify-ca, verify-full), `sslrootcert`, `sslcert` and
        `sslkey` as libpq's. A decoded NUL (`%00`) in the user, the
        database or the application name is refused when the handle is
        made (`Postgres(config)` raises): it would end the value in the
        startup message and begin a parameter nobody set."""
        var c = PgConfig()
        var text = String(url)
        var start: Int
        if text.startswith("postgres://"):
            start = 11
        elif text.startswith("postgresql://"):
            start = 13
        else:
            raise Error("postgres URL: expected postgres:// or postgresql://")
        var end = text.byte_length()
        var query = String()
        var q = text.find("?", start)
        if q >= 0:
            query = String(text[byte = q + 1 :])
            end = q
        var rest = String(text[byte=start:end])
        var slash = rest.find("/")
        var authority = rest.copy()
        if slash >= 0:
            c.database = _unescape(rest[byte = slash + 1 :])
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
                c.user = _unescape(userinfo)
        if hostport.startswith("["):
            var close = hostport.find("]")
            if close < 0:
                raise Error("postgres URL: an unclosed [ in the host")
            c.host = String(hostport[byte=1:close])
            var after = String(hostport[byte = close + 1 :])
            if after.startswith(":"):
                c.port = Int(after[byte=1:])
            elif after.byte_length() > 0:
                raise Error("postgres URL: junk after the host")
        else:
            var colon = hostport.rfind(":")
            if colon >= 0:
                c.host = String(hostport[byte=:colon])
                c.port = Int(hostport[byte = colon + 1 :])
            elif hostport.byte_length() > 0:
                c.host = hostport.copy()
        if c.host.byte_length() == 0:
            c.host = String("localhost")
        if c.host.startswith("/"):
            raise Error("postgres URL: Unix sockets aren't supported yet")
        if c.port < 1 or c.port > 65535:
            raise Error("postgres URL: the port is out of range")
        if query.byte_length() > 0:
            for part in query.split("&"):
                var eq = part.find("=")
                if eq < 0:
                    continue
                var key = String(part[byte=:eq])
                var value = _unescape(part[byte = eq + 1 :])
                if key == "application_name":
                    c.application = value
                elif key == "connect_timeout":
                    c.connect_timeout_ms = scaled(max(Int(value), 1), 1000)
                elif key == "sslmode":
                    if value == "disable":
                        c.sslmode = SSL_DISABLE
                    elif value == "allow":
                        c.sslmode = SSL_ALLOW
                    elif value == "prefer":
                        c.sslmode = SSL_PREFER
                    elif value == "require":
                        c.sslmode = SSL_REQUIRE
                    elif value == "verify-ca":
                        c.sslmode = SSL_VERIFY_CA
                    elif value == "verify-full":
                        c.sslmode = SSL_VERIFY_FULL
                    else:
                        raise Error(String("postgres URL: sslmode=", value, " (disable, allow, prefer, require, verify-ca or verify-full)"))
                elif key == "sslrootcert":
                    c.sslrootcert = value
                elif key == "sslcert":
                    c.sslcert = value
                elif key == "sslkey":
                    c.sslkey = value
                elif key == "user":
                    c.user = value
                elif key == "password":
                    c.password = value
                elif key == "dbname":
                    c.database = value
        if c.user.byte_length() == 0:
            raise Error("postgres URL: no user")
        if c.database.byte_length() == 0:
            c.database = c.user.copy()
        return c^


# --------------------------------------------------------------- shared handle


struct _Shared(Movable):
    var refs: Atomic[Int]
    var key: pthread_key_t
    var config: PgConfig
    var trust: TrustStore
    """The roots TLS connections are verified against (loaded once, for
    the modes that verify)."""
    var identity: TlsIdentity
    """`sslcert` and `sslkey`, loaded once (empty without them)."""

    def __init__(out self, var config: PgConfig, key: pthread_key_t, trust: TrustStore, identity: TlsIdentity):
        self.refs = Atomic[Int](1)
        self.key = key
        self.config = config^
        self.trust = trust
        self.identity = identity


comptime _SharedPtr = Pointer[_Shared, MutUntrackedOrigin]

comptime _GONE = 1
"""A worker's key value once `close()` has run there: queries fail."""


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
    var config: PgConfig
    var conns: List[Int]
    var connecting: Int
    var max_conns: Int
    """The cap now: the configuration's, or what was open when the server
    last refused a connection for want of slots, until `limit_until`."""
    var limit_until: Int
    """When the server's lower cap gives way to the configuration's again
    (0: none in force)."""
    var fails: Int
    """Connections that failed one after another, none since having
    answered a query (`_conn_failed`)."""
    var epoch: Int
    """Goes up with each failure counted: a connection knows which it was
    made in, so several lost together are one failure, and only one made
    since the last failure can say the server is well again."""
    var retry_at: Int
    """No connection is begun before then (0: no wait)."""
    var closed: Bool
    """`close()`: no new queries; connections end when idle."""
    var draining: Bool
    """A graceful stop: connections end when idle; queries still run."""
    var watcher: RawTask
    var holders: Int
    """Connections, queries and the watcher that point here."""
    var stmts: Dict[String, Int]
    var stmt_sql: List[String]
    var stmt_desc: List[List[UInt8]]
    var stmt_rows: List[Int]
    """Two for each statement: the bytes and the cells its last result held
    (`Rows.expect`)."""
    var stmt_names: List[String]
    var leased: Int
    """Connections set aside for transactions (`begin`): not in `conns`,
    counted against `max_conns`."""
    var lease_waiters: List[Int]
    """Transactions waiting for a connection, the oldest first."""
    var parked: List[Int]
    """Queries with nowhere to go while every connection is leased."""

    def __init__(out self, shared: Int, executor: Int):
        self.shared = shared
        self.executor = executor
        self.config = _SharedPtr(unsafe_from_address=shared)[].config.copy()
        self.conns = List[Int]()
        self.connecting = 0
        self.max_conns = max(self.config.max_conns, 1)
        self.limit_until = 0
        self.fails = 0
        self.epoch = 0
        self.retry_at = 0
        self.closed = False
        self.draining = False
        self.watcher = RawTask(0, 0)
        self.holders = 0
        self.stmts = Dict[String, Int]()
        self.stmt_sql = List[String]()
        self.stmt_desc = List[List[UInt8]]()
        self.stmt_rows = List[Int]()
        self.stmt_names = List[String]()
        self.leased = 0
        self.lease_waiters = List[Int]()
        self.parked = List[Int]()


comptime _WorkerPtr = Pointer[_Worker, MutUntrackedOrigin]


def _worker(addr: Int) -> _WorkerPtr:
    return _WorkerPtr(unsafe_from_address=addr)


def _worker_for(shared: Int) -> Int:
    """This worker's pool for the handle, made (with its watcher) on first
    use; 0 once `close()` has run here, or outside a task."""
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
    """One holder let go: the pool goes once nothing points to it and it
    won't serve again here (closed, draining, or the worker stopping)."""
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
    """The worker is stopping gracefully (code 0), or the watcher was
    cancelled (`stop`, `close()`): idle connections end now."""
    var w = _worker(worker)
    w[].watcher = RawTask(0, 0)
    if code == 0:
        w[].draining = True
    for i in range(len(w[].conns)):
        _wake_driver(w[].conns[i])
    _worker_unhold(worker)


__async def _watch(worker: Int) -> Int:
    _watch_begin(worker)
    var st = __await wait_drain()
    _watch_end(worker, st.code)
    return 0


def _limit_over(w_addr: Int):
    """A cap the server gave has had its time (LIMIT_HOLD_NS): the
    configuration's is back, and what waited under the lower one goes on.
    Looked at when a query or a transaction's statement arrives: nothing
    else would use the room."""
    var w = _worker(w_addr)
    if w[].limit_until == 0 or exec_at(w[].executor)[].now() < w[].limit_until:
        return
    w[].limit_until = 0
    w[].max_conns = max(w[].config.max_conns, 1)
    _lease_serve(w_addr)
    _unpark(w_addr)


def _stmt_index(w: _WorkerPtr, sql: StringSpan) -> Int:
    """The worker's statement for `sql`, registered if there's room; -1 to
    run it unnamed."""
    var key = String(sql)
    var found = w[].stmts.get(key)
    if found:
        return found.value()
    if len(w[].stmt_sql) >= w[].config.statement_cache:
        return -1
    var k = len(w[].stmt_sql)
    w[].stmt_names.append(String("mojo_s", k))
    w[].stmt_sql.append(key.copy())
    w[].stmt_desc.append(List[UInt8]())
    w[].stmt_rows.append(0)
    w[].stmt_rows.append(0)
    w[].stmts[key^] = k
    return k


# --------------------------------------------------------------- a query

comptime _Q_DONE = 0
comptime _Q_QUEUED = 1
comptime _Q_ABANDONED = 2


struct _Query(Movable):
    var worker: Int
    var conn: Int
    var stmt: Int
    """The worker's statement, or -1: `msg` parses it unnamed."""
    var msg: List[UInt8]
    """Bind, Execute, Sync (after Parse and Describe if unnamed)."""
    var parsed: Bool
    """Its send carried its statement's Parse."""
    var parse_ok: Bool
    var deadline: Int
    var waiter: WaitToken
    var state: Int
    var code: Int
    var message: String
    var rows: Rows
    var max_result: Int
    var batch_n: Int
    """A transaction's statement count (0: one query)."""
    var batch: List[Rows]
    """A transaction's results so far, one per statement completed."""
    var listen: Int
    """A listener's own LISTEN (its `_Listen`): nobody waits for it."""
    var lease: Int
    """The transaction it belongs to (its `_Lease`): it runs on that one's
    connection, or not at all."""
    var reset: Bool
    """The ROLLBACK that gives a dropped transaction's connection back:
    nobody waits for it."""

    def __init__(out self, worker: Int, deadline: Int):
        self.worker = worker
        self.conn = 0
        self.stmt = -1
        self.msg = List[UInt8]()
        self.parsed = False
        self.parse_ok = False
        self.deadline = deadline
        self.waiter = WaitToken(0, 0, 0)
        self.state = _Q_DONE
        self.code = 0
        self.message = String()
        self.rows = Rows()
        self.max_result = 0
        self.batch_n = 0
        self.batch = List[Rows]()
        self.listen = 0
        self.lease = 0
        self.reset = False

    def fail(mut self, code: Int, var message: String):
        if self.code == 0:
            self.code = code
            self.message = message^


comptime _QueryPtr = Pointer[_Query, MutUntrackedOrigin]


def _query(addr: Int) -> _QueryPtr:
    return _QueryPtr(unsafe_from_address=addr)


def _query_free(addr: Int):
    var q = _query(addr)
    var worker = q[].worker
    q.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=q).unsafe_with_layout(Layout[_Query].single()))
    if worker != 0:
        _worker_unhold(worker)


def _deliver(addr: Int):
    """A query's result is in (or it failed): its task is woken, or, if it
    was given up on, it's freed."""
    var q = _query(addr)
    if q[].listen != 0:
        if q[].code != 0:
            _listen_failed(q[].listen, q[].message)
        _query_free(addr)
        return
    if q[].reset:
        var lease = q[].lease
        var clean = q[].code == 0
        _query_free(addr)
        _lease_reset_done(lease, clean)
        return
    if q[].state == _Q_ABANDONED:
        _query_free(addr)
        return
    q[].state = _Q_DONE
    if q[].waiter.rec != 0:
        _ = exec_at(_worker(q[].worker)[].executor)[].wake(q[].waiter, WAKE_NOTIFY)
        q[].waiter = WaitToken(0, 0, 0)


@no_inline
def _query_new(shared: Int, sql: StringSpan, params: Params, has_params: Bool, deadline_ns: Int) -> Int:
    """A query record, queued on a connection (or done already, failed)."""
    var mem = unsafe_alloc[_Query](1)
    mem.unsafe_write(_Query(0, -1))
    var addr = Int(mem)
    var q = _query(addr)
    var ex = current_executor()
    if Int(ex) == 0:
        q[].fail(ERR_CLOSED, "a query runs in a task, on a worker")
        return addr
    var now = ex[].now()
    q[].deadline = now + DEFAULT_DEADLINE_NS if deadline_ns == -1 else deadline_ns
    if q[].deadline <= now:
        q[].fail(ERR_TIMED_OUT, "the query's deadline passed")
        return addr
    var w_addr = _worker_for(shared)
    if w_addr == 0:
        q[].fail(ERR_CLOSED, "the database client is closed")
        return addr
    var w = _worker(w_addr)
    if w[].closed:
        q[].fail(ERR_CLOSED, "the database client is closed")
        return addr
    q[].worker = w_addr
    w[].holders += 1
    q[].max_result = w[].config.max_result
    var k = _stmt_index(w, sql)
    q[].stmt = k
    if k < 0:
        put_parse(q[].msg, "", sql)
        if has_params:
            put_bind(q[].msg, "", params.data, params.lens)
        else:
            put_bind(q[].msg, "", List[UInt8](), List[Int]())
        put_describe(q[].msg, 80, "")  # 'P'
    elif has_params:
        put_bind(q[].msg, w[].stmt_names[k], params.data, params.lens)
    else:
        put_bind(q[].msg, w[].stmt_names[k], List[UInt8](), List[Int]())
    put_execute(q[].msg)
    put_sync(q[].msg)
    q[].state = _Q_QUEUED
    _limit_over(w_addr)
    _route(w_addr, addr, 0)
    return addr


@no_inline
def _batch_new(shared: Int, batch: Batch, deadline_ns: Int) -> Int:
    """A transaction's record: each statement parsed unnamed, bound,
    described and executed, then one Sync (PostgreSQL runs what comes
    before a Sync as one implicit transaction)."""
    var mem = unsafe_alloc[_Query](1)
    mem.unsafe_write(_Query(0, -1))
    var addr = Int(mem)
    var q = _query(addr)
    var ex = current_executor()
    if Int(ex) == 0:
        q[].fail(ERR_CLOSED, "a query runs in a task, on a worker")
        return addr
    var now = ex[].now()
    q[].deadline = now + DEFAULT_DEADLINE_NS if deadline_ns == -1 else deadline_ns
    if q[].deadline <= now:
        q[].fail(ERR_TIMED_OUT, "the query's deadline passed")
        return addr
    if len(batch) == 0:
        return addr  # nothing to run: done, with no results
    var w_addr = _worker_for(shared)
    if w_addr == 0 or _worker(w_addr)[].closed:
        q[].fail(ERR_CLOSED, "the database client is closed")
        return addr
    var w = _worker(w_addr)
    q[].worker = w_addr
    w[].holders += 1
    q[].max_result = w[].config.max_result
    q[].batch_n = len(batch)
    for i in range(len(batch)):
        put_parse(q[].msg, "", batch.sql[i])
        put_bind(q[].msg, "", batch.params[i].data, batch.params[i].lens)
        put_describe(q[].msg, 80, "")  # 'P'
        put_execute(q[].msg)
    put_sync(q[].msg)
    q[].state = _Q_QUEUED
    _limit_over(w_addr)
    _route(w_addr, addr, 0)
    return addr


@no_inline
def _notify_new(shared: Int, channel: StringSpan, payload: StringSpan, deadline_ns: Int) -> Int:
    var p = Params()
    p.add_text(channel)
    p.add_text(payload)
    return _query_new(shared, "SELECT pg_notify($1, $2)", p, True, deadline_ns)


@no_inline
def _batch_finish(addr: Int, code: Int) -> TaskOutcome[BatchRows]:
    if code == ERR_CANCELLED:
        return TaskOutcome[BatchRows].cancelled()
    if code == ERR_TIMED_OUT:
        return TaskOutcome[BatchRows].failed(ERR_TIMED_OUT, "the query's deadline passed")
    var q = _query(addr)
    var outcome: TaskOutcome[BatchRows]
    if q[].code != 0:
        outcome = TaskOutcome[BatchRows].failed(q[].code, q[].message.copy())
    else:
        var out = BatchRows()
        swap(out.results, q[].batch)
        outcome = TaskOutcome[BatchRows].success(out^)
    _query_free(addr)
    return outcome^


@no_inline
def _query_wait_step(addr: Int, resumed: Bool) -> Int:
    """0 once the result is in; ERR_CANCELLED or ERR_TIMED_OUT (the query
    is given up on); else IO_PENDING."""
    var q = _query(addr)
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


struct _QueryWait:
    var addr: Int

    def __init__(out self, addr: Int):
        self.addr = addr

    @always_inline
    def __await__(self) -> Int:
        var code = _query_wait_step(self.addr, False)
        while code == IO_PENDING:
            suspend_into(io_slot(Int(current_executor())))
            code = _query_wait_step(self.addr, True)
        return code


@no_inline
def _query_finish(addr: Int, code: Int) -> TaskOutcome[Rows]:
    """The outcome; the record is freed, unless it was given up on (its
    connection frees it when the result comes)."""
    if code == ERR_CANCELLED:
        return TaskOutcome[Rows].cancelled()
    if code == ERR_TIMED_OUT:
        return TaskOutcome[Rows].failed(ERR_TIMED_OUT, "the query's deadline passed")
    var q = _query(addr)
    var outcome: TaskOutcome[Rows]
    if q[].code != 0:
        outcome = TaskOutcome[Rows].failed(q[].code, q[].message.copy())
    else:
        var rows = Rows()
        swap(rows, q[].rows)
        outcome = TaskOutcome[Rows].success(rows^)
    _query_free(addr)
    return outcome^


# --------------------------------------------------------------- connections

comptime _C_LOOKUP = 0
comptime _C_CONNECT = 1
comptime _C_STARTUP = 2
comptime _C_READY = 3
comptime _C_DEAD = 4
comptime _C_SSL = 5
"""SSLRequest sent: the server's one-byte answer is due."""
comptime _C_HOLD = 6
"""Not begun yet: it waits for the worker's `retry_at` (`hold_until`),
with the queries that wait for it queued."""

comptime _MAX_CONNECTING = 4
"""Connections a worker opens at once."""
comptime _ROOM = 65536
comptime _MAX_MESSAGE = 1 << 30
comptime _MAX_AUTH_MESSAGE = 2000 - 4
"""An authentication request or a protocol negotiation, before
ReadyForQuery: libpq's bound (2000 with the length's own four bytes)."""
comptime _MAX_STARTUP_MESSAGE = 30000 - 4
"""Anything else before ReadyForQuery (an error, a parameter, a notice):
libpq's bound on an error before authentication is over, and on a short
message anywhere. Once AuthenticationOk has come, a notice or an error
goes by the session's own limit, as libpq takes them: a server's warning
about a role's setting, or a pooler's error, may be long."""
comptime _MESSAGE_SLACK = 1 << 20
"""What a message may be past `max_result` (a row's framing, a
description, an error's text)."""


struct _Conn(Movable):
    var worker: Int
    var state: Int
    var link: Link
    """The connection below the protocol: lookup, stream, TLS, bytes in
    (`mojo_http/client/link.mojo`)."""
    var deadline: Int
    """Connecting and the startup exchange end by then."""
    var hold_until: Int
    """When it may begin to connect (`_C_HOLD`)."""
    var epoch: Int
    """The worker's `epoch` when it was made."""
    var ctl: List[UInt8]
    """Startup and authentication messages to send."""
    var out: List[UInt8]
    var out_sent: Int
    var queue: List[Int]
    """Queries, in order: the first `sent` are on the wire."""
    var sent: Int
    var prepared: List[UInt8]
    """Per worker statement: 0 not here, 1 prepared, 2 to close first."""
    var notify: WaitToken
    var task: RawTask
    var scram: Optional[Scram]
    var scram_done: Bool
    var auth_ok: Bool
    """AuthenticationOk has come."""
    var auth_step: Int
    """How far authentication has gone: 0 nothing asked yet, 1 a password
    sent (cleartext or md5), 2 SCRAM's first message sent, 3 its final
    message sent, 4 the server's signature verified. Each request is
    answered once, in order: a server can't have PBKDF2 run again and
    again, or ask for the password in the clear once SCRAM has begun."""
    var pid: Int
    var secret: Int
    var code: Int
    var message: String
    """Why it died."""
    var was_ready: Bool
    var counted_connecting: Bool
    var listen: Int
    """A listener's (its `_Listen`), outside the pool; 0 for the pool's."""
    var lease: Int
    """The transaction it is set aside for (its `_Lease`), or 0."""
    var txn: Int
    """The last ReadyForQuery's status: 73 'I' idle, 84 'T' in a
    transaction, 69 'E' in a failed one."""
    var release_by: Int
    """A dropped transaction's connection: when its ROLLBACK must be back
    (-1: none)."""
    var doomed: Bool
    """To be closed at the driver's next turn."""

    def __init__(out self, worker: Int, deadline: Int):
        self.worker = worker
        self.state = _C_CONNECT
        self.link = Link()
        self.deadline = deadline
        self.hold_until = 0
        self.epoch = 0
        self.ctl = List[UInt8]()
        self.out = List[UInt8]()
        self.out_sent = 0
        self.queue = List[Int]()
        self.sent = 0
        self.prepared = List[UInt8]()
        self.notify = WaitToken(0, 0, 0)
        self.task = RawTask(0, 0)
        self.scram = None
        self.scram_done = False
        self.auth_ok = False
        self.auth_step = 0
        self.pid = 0
        self.secret = 0
        self.code = 0
        self.message = String()
        self.was_ready = False
        self.counted_connecting = True
        self.listen = 0
        self.lease = 0
        self.txn = 73
        self.release_by = -1
        self.doomed = False


comptime _ConnPtr = Pointer[_Conn, MutUntrackedOrigin]


def _conn(addr: Int) -> _ConnPtr:
    return _ConnPtr(unsafe_from_address=addr)


@always_inline
def _link(c: _ConnPtr) -> LinkPtr:
    return LinkPtr(to=c[].link)


def _wake_driver(addr: Int):
    var c = _conn(addr)
    if c[].notify.rec != 0:
        _ = exec_at(_worker(c[].worker)[].executor)[].wake(c[].notify, WAKE_NOTIFY)
        c[].notify = WaitToken(0, 0, 0)


def _conn_new(w_addr: Int, listen: Int = 0, lease: Int = 0) -> Int:
    """A connection for the worker (or for listener `listen`, outside the
    pool, its LISTENs queued; or for transaction `lease`, outside it too),
    its driver spawned."""
    var w = _worker(w_addr)
    var ex = exec_at(w[].executor)
    var mem = unsafe_alloc[_Conn](1)
    mem.unsafe_write(_Conn(w_addr, deadline_after(ex[].now(), ms_to_ns(w[].config.connect_timeout_ms))))
    var addr = Int(mem)
    var c = _conn(addr)
    c[].epoch = w[].epoch
    if listen == 0 and w[].retry_at > ex[].now():
        # Connections have been failing: this one begins when the wait is
        # over (`_conn_held`). What is queued on it waits with it, each
        # query until its own deadline. (A listener keeps its own time:
        # once a second.)
        c[].state = _C_HOLD
        c[].hold_until = w[].retry_at
    elif link_begin(_link(c), w[].config.host):
        c[].state = _C_LOOKUP
    if listen != 0:
        c[].listen = listen
        c[].counted_connecting = False
        ref names = _ListenPtr(unsafe_from_address=listen)[].channels
        for i in range(len(names)):
            var mem = unsafe_alloc[_Query](1)
            mem.unsafe_write(_Query(w_addr, -1))
            var qa = Int(mem)
            _query(qa)[].listen = listen
            _query(qa)[].state = _Q_QUEUED
            _query(qa)[].max_result = w[].config.max_result
            put_parse(_query(qa)[].msg, "", _listen_sql(names[i]))
            put_bind(_query(qa)[].msg, "", List[UInt8](), List[Int]())
            put_describe(_query(qa)[].msg, 80, "")
            put_execute(_query(qa)[].msg)
            put_sync(_query(qa)[].msg)
            _query(qa)[].conn = addr
            w[].holders += 1
            c[].queue.append(qa)
    elif lease != 0:
        c[].lease = lease
        c[].counted_connecting = False
    else:
        w[].conns.append(addr)
        w[].connecting += 1
    w[].holders += 1
    spawn(_driver(addr)).detach()
    return addr


def _route(w_addr: Int, q_addr: Int, avoid: Int):
    """Queue the query on the best connection (not `avoid`), growing the
    pool when every one is busy."""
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
        # After a failure, one at a time until one has answered a query.
        var room = len(w[].conns) + w[].leased < w[].max_conns and w[].connecting < (1 if w[].fails > 0 else _MAX_CONNECTING)
        if room and not (w[].draining and len(w[].conns) > 0):
            var fresh = _conn_new(w_addr)
            if best == 0 and (waiting == 0 or waiting_depth > 0):
                target = fresh
        if target == 0:
            target = waiting
        if target == 0 and len(w[].conns) == 0 and w[].leased >= w[].max_conns:
            # Every connection is a transaction's: it waits for one back.
            w[].parked.append(q_addr)
            return
        if target == 0 and len(w[].conns) > 0:
            # Every connection is dying, `avoid` among them: a new one.
            target = _conn_new(w_addr)
        if target == 0:
            target = _conn_new(w_addr)
    var q = _query(q_addr)
    q[].conn = target
    _conn(target)[].queue.append(q_addr)
    _wake_driver(target)


def _remove_conn(c: _ConnPtr, addr: Int):
    var w = _worker(c[].worker)
    for i in range(len(w[].conns)):
        if w[].conns[i] == addr:
            w[].conns[i] = w[].conns[len(w[].conns) - 1]
            _ = w[].conns.pop()
            break
    if c[].counted_connecting:
        w[].connecting -= 1
        c[].counted_connecting = False


def _conn_failed(w: _WorkerPtr, c: _ConnPtr):
    """A connection failed or was lost: the next is begun at once after one
    failure, and after each failure that follows with nothing answered in
    between, RETRY_NS later, twice that, and so on up to RETRY_MAX_NS.
    Connections made before the last failure counted are part of it (a
    server that restarts takes them all): they don't count again."""
    if c[].epoch != w[].epoch:
        return
    w[].epoch += 1
    w[].fails += 1
    if w[].fails > 1:
        var wait = min(RETRY_NS << min(w[].fails - 2, 16), RETRY_MAX_NS)
        w[].retry_at = exec_at(w[].executor)[].now() + wait


def _die(addr: Int, code: Int, var message: String):
    """The connection is done: what was sent fails, what wasn't goes to
    another connection (or fails, if this one never got going and no other
    is up)."""
    var c = _conn(addr)
    if c[].state == _C_DEAD:
        return
    c[].state = _C_DEAD
    c[].code = code
    c[].message = message.copy()
    link_close(_link(c))
    _remove_conn(c, addr)
    var w = _worker(c[].worker)
    if c[].listen == 0 and code != ERR_CLOSED and code != ERR_CANCELLED:
        # Not one this side closed. Counted before what it had queued is
        # moved, so that the connection made for that waits its turn.
        _conn_failed(w, c)
    var queue = List[Int]()
    swap(queue, c[].queue)
    var sent = c[].sent
    c[].sent = 0
    if c[].listen != 0:
        # A listener's: its LISTENs go with it (never to the pool's).
        for i in range(len(queue)):
            _query_free(queue[i])
        _listen_lost(c[].listen, addr)
        return
    var lease = c[].lease
    if lease != 0:
        # A transaction's: its own statements fail here, sent or not (they
        # run on this connection or not at all).
        c[].lease = 0
        var rest = List[Int]()
        var rest_sent = 0
        for i in range(len(queue)):
            var qa = queue[i]
            var q = _query(qa)
            if q[].lease == 0:
                # Left from before the connection was set aside.
                if i < sent:
                    rest_sent += 1
                rest.append(qa)
            elif q[].reset or q[].state == _Q_ABANDONED:
                _query_free(qa)
            else:
                q[].fail(ERR_PG_LOST if c[].was_ready or code == ERR_CLOSED else code, message.copy())
                _deliver(qa)
        swap(queue, rest)
        sent = rest_sent
        _lease_lost(lease, code, message)
    var others = False
    for i in range(len(w[].conns)):
        if _conn(w[].conns[i])[].state == _C_READY:
            others = True
    for i in range(len(queue)):
        var qa = queue[i]
        var q = _query(qa)
        if i < sent:
            q[].fail(code if code != ERR_CLOSED else ERR_PG_LOST, message.copy())
            _deliver(qa)
        elif q[].state == _Q_ABANDONED:
            _query_free(qa)
        elif (c[].was_ready or others) and not w[].closed and code != ERR_CANCELLED:
            _route(c[].worker, qa, addr)
        else:
            q[].fail(code, message.copy())
            _deliver(qa)


def _too_many(e: PgError) -> Bool:
    """The server is out of connection slots (53300, or the reserved-slots
    refusal)."""
    return e.code == "53300"


# ---------------------------------------------------------------- the driver

comptime _STEP_DONE = 0
comptime _STEP_LOOKUP = 1
comptime _STEP_CONNECT = 2
comptime _STEP_WAIT = 3
comptime _STEP_HOLD = 4


@no_inline
def _driver_begin(addr: Int):
    var c = _conn(addr)
    var ex = exec_at(_worker(c[].worker)[].executor)
    c[].task = RawTask(ex[].current, rec_at(ex[].current)[].gen)


@no_inline
def _conn_lookup(addr: Int) -> Int:
    return link_lookup_notice(_link(_conn(addr)))


@no_inline
def _conn_deadline(addr: Int) -> Int:
    return _conn(addr)[].deadline


@no_inline
def _conn_looked(addr: Int, status: Int):
    var c = _conn(addr)
    var r = link_looked(_link(c), status)
    ref host = _worker(c[].worker)[].config.host
    if r == LINK_OK:
        c[].state = _C_CONNECT
    elif r == LINK_NO_NAME:
        _die(addr, ERR_PG_CONNECT, String("can't resolve ", host))
    elif r == LINK_CANCELLED:
        _die(addr, ERR_CANCELLED, "the worker stopped")
    else:
        _die(addr, ERR_TIMED_OUT, String("looking up ", host, " took too long"))


@no_inline
def effective_sslmode(configured: Int, local: Bool) -> Int:
    """The mode a connection is made in: the one configured, or with none
    (SSL_DEFAULT) `prefer` to a database on this machine and `verify-full`
    to one on another. A password crosses a network only to a server whose
    certificate has been checked, unless the configuration says
    otherwise."""
    if configured != SSL_DEFAULT:
        return configured
    return SSL_PREFER if local else SSL_VERIFY_FULL


def _tls_failure(addr: Int) -> String:
    """Why TLS to the database failed; and, for one on another machine with
    no sslmode given, what that asked of it."""
    var c = _conn(addr)
    var why = String("TLS to the database failed: ", tls_why(c[].link.tls))
    if _worker(c[].worker)[].config.sslmode == SSL_DEFAULT and not link_is_local(_link(c)):
        why += ". With no sslmode given, a database on another machine must show a certificate this machine trusts for its name (sslrootcert names the roots to trust; sslmode=require goes without the check)"
    return why


def _sslmode(addr: Int) -> Int:
    """`effective_sslmode` for a connection that has connected."""
    var c = _conn(addr)
    return effective_sslmode(_worker(c[].worker)[].config.sslmode, link_is_local(_link(c)))


def _conn_connect(addr: Int) -> Connect:
    var c = _conn(addr)
    return link_connect(_link(c), _worker(c[].worker)[].config.port, c[].deadline)


@no_inline
def _conn_connected(addr: Int, result: ConnectResult):
    var c = _conn(addr)
    if c[].state == _C_DEAD:
        if result.ok():
            result.stream.close()
        return
    var r = link_connected(_link(c), result)
    if r == LINK_OK:
        ref cfg = _worker(c[].worker)[].config
        if _sslmode(addr) >= SSL_PREFER:
            # SSLRequest: length 8, code 80877103 (1234.5679).
            for b in [0, 0, 0, 8, 4, 210, 22, 47]:
                c[].ctl.append(UInt8(b))
            c[].state = _C_SSL
            return
        c[].state = _C_STARTUP
        put_startup(c[].ctl, cfg.user, cfg.database, cfg.application)
    elif r == LINK_CANCELLED:
        _die(addr, ERR_CANCELLED, "the worker stopped")
    elif r == LINK_LATE:
        _die(addr, ERR_TIMED_OUT, "connecting to the database took too long")
    elif r == LINK_REFUSED:
        ref cfg = _worker(c[].worker)[].config
        _die(addr, ERR_PG_CONNECT, String("can't connect to ", cfg.host, ":", cfg.port, " (", c[].link.errno, ")"))


def _idle_end(c: _ConnPtr) -> Bool:
    """Whether a ready connection should end now: nothing outstanding, and
    the pool closed or the worker draining; or its listener closed."""
    var w = _worker(c[].worker)
    if c[].listen != 0 and _ListenPtr(unsafe_from_address=c[].listen)[].closed:
        return c[].state == _C_READY
    return c[].state == _C_READY and len(c[].queue) == 0 and c[].lease == 0 and (w[].closed or w[].draining)


def _encode(c: _ConnPtr):
    """The queued queries not yet on the wire, into `out` (a statement's
    Parse and Describe ahead of its first use here)."""
    var w = _worker(c[].worker)
    var i = c[].sent
    while i < len(c[].queue):
        var qa = c[].queue[i]
        var q = _query(qa)
        if q[].state == _Q_ABANDONED:
            # Never sent: it can just go.
            _ = c[].queue.pop(i)
            _query_free(qa)
            continue
        var k = q[].stmt
        if k >= 0:
            while len(c[].prepared) <= k:
                c[].prepared.append(0)
            if c[].prepared[k] != 1:
                if c[].prepared[k] == 2:
                    put_close_statement(c[].out, w[].stmt_names[k])
                put_parse(c[].out, w[].stmt_names[k], w[].stmt_sql[k])
                put_describe(c[].out, 83, w[].stmt_names[k])  # 'S'
                c[].prepared[k] = 1
                q[].parsed = True
        c[].out.extend(Span(q[].msg))
        q[].msg = List[UInt8]()
        i += 1
    c[].sent = len(c[].queue)


def _pending(c: _ConnPtr) -> Int:
    """Bytes waiting to be written (over TLS, the session's records: what
    isn't sealed yet waits for the handshake, not for the socket)."""
    if c[].link.tls != 0:
        return 1 if link_records_pending(_link(c)) else 0
    if c[].state == _C_READY:
        return len(c[].out) - c[].out_sent
    return len(c[].ctl) - c[].out_sent


def _lost(c: _ConnPtr) -> Int:
    """A failure's code: the connection lost with queries on the wire, or
    one that never got that far."""
    return ERR_PG_LOST if c[].sent > 0 else ERR_PG_CONNECT


def _sent_all(c: _ConnPtr):
    """What was to be written has gone (or been sealed): the buffer it was
    in (the startup's before the connection is ready) starts again."""
    if c[].state == _C_READY:
        c[].out.clear()
    else:
        c[].ctl.clear()
    c[].out_sent = 0


def _flush(addr: Int) -> Bool:
    """Write what can be written now (over TLS: sealed, once the handshake
    is done, then the records); False if the connection died."""
    var c = _conn(addr)
    var l = _link(c)
    var ready = c[].state == _C_READY
    var base = Int(c[].out.unsafe_ptr()) if ready else Int(c[].ctl.unsafe_ptr())
    var size = len(c[].out) if ready else len(c[].ctl)
    if c[].link.tls != 0:
        var took = link_seal(l, base, size)
        if took == LINK_TLS:
            _die(addr, _lost(c), _tls_failure(addr))
            return False
        if took > 0:
            _sent_all(c)
        if link_send_records(l) != LINK_OK:
            _die(addr, _lost(c), String("writing to the database failed (errno ", c[].link.errno, ")"))
            return False
        return True
    var n = link_send(l, base + c[].out_sent, size - c[].out_sent)
    if n < 0:
        _die(addr, _lost(c), String("writing to the database failed (errno ", c[].link.errno, ")"))
        return False
    c[].out_sent += n
    if c[].out_sent == size:
        _sent_all(c)
    return True


def _fill(addr: Int) -> Int:
    """Read what's there: bytes read, 0 for nothing now, -1 if the
    connection died (EOF or an error)."""
    var c = _conn(addr)
    var l = _link(c)
    _ = link_room(l)
    var n = link_recv(l)
    c[].link.opened = False
    if n >= 0:
        return n
    if n == LINK_TLS:
        _die(addr, _lost(c), _tls_failure(addr))
    elif n == LINK_EOF:
        _die(addr, _lost(c), "the database closed the connection")
    else:
        _die(addr, _lost(c), String("reading from the database failed (errno ", c[].link.errno, ")"))
    return -1


def _ssl_answer(addr: Int) -> Bool:
    """The server's answer to SSLRequest: 'S' starts TLS, 'N' goes on in
    plain text (`prefer` only); then the StartupMessage. False if the
    connection died."""
    var c = _conn(addr)
    ref cfg = _worker(c[].worker)[].config
    var sslmode = _sslmode(addr)
    var unset = cfg.sslmode == SSL_DEFAULT
    var b = Int(c[].link.inbuf[c[].link.in_start])
    c[].link.in_start += 1
    if b == 83:  # 'S'
        if c[].link.in_end > c[].link.in_start:
            _die(addr, ERR_PG_PROTOCOL, "the database sent bytes after accepting TLS, before it")
            return False
        var mode = VERIFY_NONE
        if sslmode == SSL_VERIFY_FULL:
            mode = VERIFY_FULL
        elif sslmode == SSL_VERIFY_CA or (sslmode == SSL_REQUIRE and cfg.sslrootcert.byte_length() > 0):
            mode = VERIFY_CA
        var shared = _SharedPtr(unsafe_from_address=_worker(c[].worker)[].shared)
        c[].link.tls = tls_client_new(
            shared[].trust.store, cfg.host, _ip_bytes(cfg.host), alpn="postgresql", verify=mode, identity=shared[].identity.addr
        )
        if tls_code(c[].link.tls) != 0:
            _die(addr, ERR_PG_CONNECT, _tls_failure(addr))
            return False
    elif b == 78:  # 'N'
        if sslmode > SSL_PREFER:
            if unset:
                _die(
                    addr,
                    ERR_PG_CONNECT,
                    "the database is on another machine and doesn't do TLS: nothing was sent. With no sslmode given, its certificate is checked (verify-full); sslmode=disable or prefer goes without TLS",
                )
            else:
                _die(addr, ERR_PG_CONNECT, "the database doesn't do TLS, which sslmode requires")
            return False
    else:
        _die(addr, ERR_PG_PROTOCOL, "an unexpected answer to SSLRequest")
        return False
    c[].state = _C_STARTUP
    put_startup(c[].ctl, cfg.user, cfg.database, cfg.application)
    return True


def _process(addr: Int) -> Bool:
    """Handle every whole message read; False if the connection died."""
    var c = _conn(addr)
    if c[].state == _C_SSL:
        if c[].link.in_end == c[].link.in_start:
            return True
        if not _ssl_answer(addr):
            return False
    while c[].link.in_end - c[].link.in_start >= HEADER:
        var p = Int(c[].link.inbuf.unsafe_ptr()) + c[].link.in_start
        var t = 0
        var n = 0
        _ = message_header(p, c[].link.in_end - c[].link.in_start, t, n)
        var most = _MAX_STARTUP_MESSAGE
        if c[].state == _C_READY or (c[].auth_ok and (t == MSG_NOTICE or t == MSG_ERROR)):
            most = min(_MAX_MESSAGE, _worker(c[].worker)[].config.max_result + _MESSAGE_SLACK)
        elif t == MSG_AUTH or t == MSG_NEGOTIATE_VERSION:
            most = _MAX_AUTH_MESSAGE
        if n < 0 or n > most:
            _die(addr, ERR_PG_PROTOCOL, "a malformed message from the database" if n < 0 else "a message from the database larger than the client's limit")
            return False
        if c[].link.in_end - c[].link.in_start < HEADER + n:
            if len(c[].link.inbuf) < HEADER + n:
                # A big message: room for all of it.
                var live = c[].link.in_end - c[].link.in_start
                unsafe_memmove(
                    dest=c[].link.inbuf.unsafe_ptr(),
                    src=c[].link.inbuf.unsafe_ptr().unsafe_offset(c[].link.in_start),
                    count=live,
                )
                c[].link.in_start = 0
                c[].link.in_end = live
                c[].link.inbuf.resize(HEADER + n + _ROOM, 0)
            return True
        c[].link.in_start += HEADER + n
        var ok = _on_startup(addr, t, p + HEADER, n) if c[].state == _C_STARTUP else _on_message(addr, t, p + HEADER, n)
        if not ok:
            return False
    return True


def _on_startup(addr: Int, t: Int, p: Int, n: Int) -> Bool:
    var c = _conn(addr)
    ref cfg = _worker(c[].worker)[].config
    if not c[].auth_ok and t != MSG_AUTH and t != MSG_ERROR and t != MSG_NEGOTIATE_VERSION:
        # Until AuthenticationOk a server has three things to say, and
        # libpq takes no other: an authentication request, an error, the
        # protocol it speaks. ReadyForQuery here ended startup all the
        # same, with a SCRAM exchange unfinished: the session was used
        # though the server never showed that it knows the password.
        _die(addr, ERR_PG_PROTOCOL, String("a message from the database (", t, ") before authentication was over"))
        return False
    if t == MSG_AUTH:
        if n < 4:
            _die(addr, ERR_PG_PROTOCOL, "a malformed authentication request")
            return False
        if c[].auth_ok:
            _die(addr, ERR_PG_PROTOCOL, "an authentication request after authentication was over")
            return False
        var kind = get_i32(p)
        if kind == AUTH_OK:
            if c[].scram and not c[].scram_done:
                _die(addr, ERR_PG_AUTH, "the server skipped the end of the SCRAM exchange")
                return False
            c[].auth_ok = True
            return True
        if kind == AUTH_CLEARTEXT or kind == AUTH_MD5 or kind == AUTH_SASL:
            if c[].auth_step != 0:
                _die(addr, ERR_PG_PROTOCOL, "the server asks for authentication a second time")
                return False
            if cfg.password.byte_length() == 0:
                _die(addr, ERR_PG_AUTH, "the server wants a password and none was given")
                return False
        if kind == AUTH_CLEARTEXT:
            put_password(c[].ctl, cfg.password)
            c[].auth_step = 1
            return True
        if kind == AUTH_MD5:
            if n < 8:
                _die(addr, ERR_PG_PROTOCOL, "a malformed md5 request")
                return False
            put_password(c[].ctl, md5_password(cfg.user, cfg.password, p + 4))
            c[].auth_step = 1
            return True
        if kind == AUTH_SASL:
            var at = 4
            var offered = False
            while at < n:
                var end = cstring_end(p + at, n - at)
                if end <= 0:
                    break
                if text_at(p + at, end) == SCRAM_SHA_256:
                    offered = True
                at += end + 1
            if not offered:
                _die(addr, ERR_PG_AUTH, "the server offers no SASL mechanism this driver does (SCRAM-SHA-256)")
                return False
            var nonce = new_nonce()
            if nonce.byte_length() == 0:
                _die(addr, ERR_PG_AUTH, "no randomness for the SCRAM nonce")
                return False
            var s = Scram(cfg.password, nonce)
            put_sasl_initial(c[].ctl, SCRAM_SHA_256, s.first())
            c[].scram = s^
            c[].auth_step = 2
            return True
        if kind == AUTH_SASL_CONTINUE:
            if not c[].scram or c[].auth_step != 2:
                _die(addr, ERR_PG_PROTOCOL, "a SCRAM continuation out of turn")
                return False
            var answer = String()
            if not c[].scram.value().final(text_at(p + 4, n - 4), answer):
                _die(addr, ERR_PG_AUTH, c[].scram.value().why.copy())
                return False
            put_sasl_response(c[].ctl, answer)
            c[].auth_step = 3
            return True
        if kind == AUTH_SASL_FINAL:
            if not c[].scram or c[].auth_step != 3:
                _die(addr, ERR_PG_PROTOCOL, "a SCRAM result out of turn")
                return False
            if not c[].scram.value().verify(text_at(p + 4, n - 4)):
                _die(addr, ERR_PG_AUTH, c[].scram.value().why.copy())
                return False
            c[].scram_done = True
            c[].auth_step = 4
            return True
        _die(addr, ERR_PG_AUTH, String("the server asks for an authentication method this driver doesn't do (", kind, ")"))
        return False
    if t == MSG_KEY_DATA:
        if n >= 8:
            c[].pid = get_i32(p)
            c[].secret = get_i32(p + 4)
        return True
    if t == MSG_PARAMETER_STATUS or t == MSG_NOTICE or t == MSG_NEGOTIATE_VERSION:
        return True
    if t == MSG_READY:
        c[].state = _C_READY
        c[].was_ready = True
        c[].scram = None
        c[].deadline = -1
        c[].out_sent = 0
        if c[].counted_connecting:
            _worker(c[].worker)[].connecting -= 1
            c[].counted_connecting = False
        return True
    if t == MSG_ERROR:
        var e = parse_error(p, n)
        var w = _worker(c[].worker)
        if _too_many(e):
            # Keep what's open, and ask no more of this server for a
            # while. Not for good: nothing has authenticated whoever says
            # this, and a server that was full for a moment would leave
            # the worker with the connections it had then until the
            # process ended.
            w[].max_conns = max(len(w[].conns) + w[].leased - 1, 1)
            w[].limit_until = exec_at(w[].executor)[].now() + LIMIT_HOLD_NS
        _die(addr, ERR_PG, e.text())
        return False
    _die(addr, ERR_PG_PROTOCOL, String("an unexpected message during startup (", t, ")"))
    return False


def _described_columns(c: _ConnPtr, q: _QueryPtr) -> Int:
    """The column count the statement's RowDescription gave (this query's,
    or the one kept from when the statement was prepared), or -1 with
    none: a DataRow must have exactly that many."""
    if len(q[].rows.desc) >= 2:
        return get_i16(Int(q[].rows.desc.unsafe_ptr()))
    if q[].stmt >= 0:
        ref kept = _worker(c[].worker)[].stmt_desc[q[].stmt]
        if len(kept) >= 2:
            return get_i16(Int(kept.unsafe_ptr()))
    return -1


def _on_message(addr: Int, t: Int, p: Int, n: Int) -> Bool:
    var c = _conn(addr)
    if t == MSG_NOTIFICATION:
        if c[].listen != 0:
            _listen_push(c[].listen, p, n)
        return True
    if t == MSG_PARAMETER_STATUS or t == MSG_NOTICE:
        return True
    if t == MSG_ERROR:
        var e = parse_error(p, n)
        if e.is_fatal() or c[].sent == 0:
            _die(addr, ERR_PG, e.text())
            return False
    if c[].sent == 0:
        _die(addr, ERR_PG_PROTOCOL, String("an unexpected message from the database (", t, ")"))
        return False
    var qa = c[].queue[0]
    var q = _query(qa)
    if t == MSG_DATA_ROW:
        if q[].code == 0:
            if q[].rows.size() + n > q[].max_result:
                q[].fail(ERR_PG_LIMIT, "the result is larger than the client's limit")
                q[].rows = Rows()
            else:
                # A row with no description in force isn't one of this
                # statement's: every statement is described before it runs.
                # The first row is held to the description's count, the
                # rest to the first's (`rows_add`).
                var described = q[].rows.columns
                if q[].rows.count == 0:
                    described = _described_columns(c, q)
                    if q[].stmt >= 0:
                        ref was = _worker(c[].worker)[].stmt_rows
                        q[].rows.expect(min(was[2 * q[].stmt], q[].max_result), was[2 * q[].stmt + 1])
                if described < 0 or not rows_add(Int(Pointer(to=q[].rows)), p, n, described):
                    _die(addr, ERR_PG_PROTOCOL, "a malformed row from the database")
                    return False
        return True
    if t == MSG_READY:
        if q[].batch_n > 0 and q[].code == 0 and len(q[].batch) != q[].batch_n:
            # Every statement of a transaction ends in a result or the
            # transaction in an error: the application reads one each.
            _die(addr, ERR_PG_PROTOCOL, "fewer results from the database than the transaction has statements")
            return False
        c[].txn = get_u8(p) if n >= 1 else 73
        var w = _worker(c[].worker)
        if w[].fails != 0 and c[].listen == 0 and c[].epoch == w[].epoch:
            # A connection made since the last failure has answered a
            # query: the server is well, and the next connection lost is
            # replaced at once.
            w[].fails = 0
            w[].retry_at = 0
        _ = c[].queue.pop(0)
        c[].sent -= 1
        _deliver(qa)
        return True
    if t == MSG_PARSE_COMPLETE:
        q[].parse_ok = True
        return True
    if (t == MSG_EMPTY_QUERY or t == MSG_COMMAND_COMPLETE) and q[].batch_n > 0 and len(q[].batch) >= q[].batch_n:
        _die(addr, ERR_PG_PROTOCOL, "more results from the database than the transaction has statements")
        return False
    if t == MSG_EMPTY_QUERY and q[].batch_n > 0:
        q[].batch.append(Rows())  # an empty statement: no rows, no tag
        return True
    if t == MSG_BIND_COMPLETE or t == MSG_PARAMETER_DESCRIPTION or t == MSG_CLOSE_COMPLETE or t == MSG_EMPTY_QUERY or t == MSG_PORTAL_SUSPENDED:
        return True
    if t == MSG_ROW_DESCRIPTION or t == MSG_NO_DATA:
        var desc = List[UInt8]()
        # One description for a statement's result, before its rows, with
        # room in it for the columns it counts (19 bytes each at least).
        if len(q[].rows.desc) > 0 or len(q[].rows) > 0 or (t == MSG_ROW_DESCRIPTION and (n < 2 or get_i16(p) < 0 or 2 + 19 * get_i16(p) > n)):
            _die(addr, ERR_PG_PROTOCOL, "a malformed row from the database")
            return False
        if t == MSG_ROW_DESCRIPTION:
            desc = List[UInt8](Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p), length=n))
        if q[].stmt >= 0:
            _worker(c[].worker)[].stmt_desc[q[].stmt] = desc.copy()
        q[].rows.desc = desc^
        return True
    if t == MSG_COMMAND_COMPLETE:
        var end = cstring_end(p, n)
        q[].rows.tag = String(text_at(p, end if end >= 0 else n))
        if q[].stmt >= 0 and len(q[].rows.desc) == 0:
            q[].rows.desc = _worker(c[].worker)[].stmt_desc[q[].stmt].copy()
        if q[].stmt >= 0 and q[].code == 0:
            # What the statement's result took, for the next one's room
            # (`Rows.expect`): no more than _EXPECT_MAX of it.
            ref was = _worker(c[].worker)[].stmt_rows
            was[2 * q[].stmt] = min(len(q[].rows.data), _EXPECT_MAX)
            was[2 * q[].stmt + 1] = min(len(q[].rows.cells), _EXPECT_MAX // 8)
        if q[].batch_n > 0:
            # A transaction's statement is done: its rows, then the next's.
            var r = Rows()
            swap(r, q[].rows)
            q[].batch.append(r^)
        return True

    if t == MSG_ERROR:
        var e = parse_error(p, n)
        var k = q[].stmt
        if k >= 0 and k < len(c[].prepared):
            if q[].parsed and not q[].parse_ok:
                c[].prepared[k] = 0  # its Parse failed: try again next time
            elif e.code == "26000":
                c[].prepared[k] = 0  # gone from the session (DISCARD ALL?)
            elif e.code == "0A000":
                c[].prepared[k] = 2  # the plan's result changed: re-prepare
        if q[].batch_n > 0:
            # The rest are skipped, and the transaction rolled back.
            # SQLSTATE first, as every query's error (`sqlstate`), then which.
            var text = e.text()
            var rest = String(text[byte = min(e.code.byte_length() + 1, text.byte_length()) :])
            q[].fail(ERR_PG, String(e.code, " statement ", len(q[].batch) + 1, " of ", q[].batch_n, ": ", rest))
            q[].batch.clear()
        else:
            q[].fail(ERR_PG, e.text())
        q[].rows = Rows()
        return True
    if t == MSG_COPY_IN or t == MSG_COPY_OUT or t == MSG_COPY_BOTH:
        _die(addr, ERR_PG_PROTOCOL, "COPY isn't supported")
        return False
    _die(addr, ERR_PG_PROTOCOL, String("an unexpected message from the database (", t, ")"))
    return False


@no_inline
def _drive(addr: Int) -> Int:
    """Everything that can be done without waiting, then what to wait for."""
    var c = _conn(addr)
    if c[].state == _C_DEAD:
        return _STEP_DONE
    if c[].state == _C_HOLD:
        return _STEP_HOLD
    if c[].state == _C_LOOKUP:
        return _STEP_LOOKUP
    if c[].state == _C_CONNECT:
        if link_has_address(_link(c)):
            return _STEP_CONNECT
        ref cfg = _worker(c[].worker)[].config
        _die(addr, ERR_PG_CONNECT, String("can't connect to ", cfg.host, ":", cfg.port))
        return _STEP_DONE
    if not c[].link.stream.is_valid():
        _die(addr, ERR_PG_LOST, "the connection closed")
        return _STEP_DONE
    if c[].doomed:
        _die(addr, ERR_CLOSED, "a transaction left the connection in a state it can't be given back in")
        return _STEP_DONE
    for _ in range(4):
        if c[].state == _C_READY:
            if _idle_end(c):
                put_terminate(c[].out)
                _ = _flush(addr)
                _die(addr, ERR_CLOSED, "the database client is closed")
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
    """0 for another turn, IO_PENDING, ERR_CANCELLED or ERR_TIMED_OUT."""
    var c = _conn(addr)
    var ex = exec_at(_worker(c[].worker)[].executor)
    if resumed:
        c[].notify = WaitToken(0, 0, 0)
        return io_wake_check(Int(ex))
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    if c[].state == _C_DEAD or not c[].link.stream.is_valid():
        return 0
    var l = _link(c)
    var more = link_readable(l) or (_pending(c) > 0 and link_writable(l))
    more = more or (c[].state == _C_READY and c[].sent < len(c[].queue)) or _idle_end(c) or c[].doomed
    if more:
        if io_budget_yield(Int(ex)):
            return IO_PENDING
        return 0
    var due = c[].deadline if c[].deadline >= 0 else c[].release_by
    if due >= 0 and due <= ex[].now():
        return ERR_TIMED_OUT
    var tok = ex[].begin_wait()
    link_wait(l, tok, _pending(c) > 0)
    c[].notify = tok
    if due >= 0:
        ex[].arm_timer(due, tok)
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


def _held_for_nothing(c: _ConnPtr) -> Bool:
    """Whether a connection that waits to begin has nothing to begin for:
    the pool closed or the worker draining, and no query queued that
    somebody still waits for."""
    var w = _worker(c[].worker)
    if c[].lease != 0 or not (w[].closed or w[].draining):
        return False
    for i in range(len(c[].queue)):
        if _query(c[].queue[i])[].state != _Q_ABANDONED:
            return False
    return True


@no_inline
def _hold_step(addr: Int, resumed: Bool) -> Int:
    """0 once the wait before connecting is over (or there is nothing to
    connect for), IO_PENDING, or ERR_CANCELLED."""
    var c = _conn(addr)
    var ex = exec_at(_worker(c[].worker)[].executor)
    if resumed:
        c[].notify = WaitToken(0, 0, 0)
        if io_wake_check(Int(ex)) == ERR_CANCELLED:
            return ERR_CANCELLED
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    if c[].hold_until <= ex[].now() or _held_for_nothing(c):
        return 0
    var tok = ex[].begin_wait()
    c[].notify = tok
    ex[].arm_timer(c[].hold_until, tok)
    return IO_PENDING


struct _Hold:
    var addr: Int

    def __init__(out self, addr: Int):
        self.addr = addr

    @always_inline
    def __await__(self) -> Int:
        var code = _hold_step(self.addr, False)
        while code == IO_PENDING:
            suspend_into(io_slot(_worker(_conn(self.addr)[].worker)[].executor))
            code = _hold_step(self.addr, True)
        return code


@no_inline
def _conn_held(addr: Int, code: Int):
    """The wait is over: the connection begins, as `_conn_new` would have
    begun it, its time to connect counted from now."""
    var c = _conn(addr)
    var w = _worker(c[].worker)
    if code == ERR_CANCELLED:
        _die(addr, ERR_CANCELLED, "the worker stopped")
        return
    if _held_for_nothing(c):
        _die(addr, ERR_CLOSED, "the database client is closed")
        return
    c[].deadline = deadline_after(exec_at(w[].executor)[].now(), ms_to_ns(w[].config.connect_timeout_ms))
    c[].state = _C_LOOKUP if link_begin(_link(c), w[].config.host) else _C_CONNECT


@no_inline
def _conn_woke(addr: Int, code: Int):
    var c = _conn(addr)
    if code == ERR_CANCELLED:
        _die(addr, ERR_CANCELLED, "the worker stopped")
    elif code == ERR_TIMED_OUT and c[].state != _C_READY and c[].deadline >= 0:
        if c[].deadline <= exec_at(_worker(c[].worker)[].executor)[].now():
            _die(addr, ERR_TIMED_OUT, "connecting to the database took too long")
    elif code == ERR_TIMED_OUT and c[].release_by >= 0:
        if c[].release_by <= exec_at(_worker(c[].worker)[].executor)[].now():
            _die(addr, ERR_TIMED_OUT, "a dropped transaction's connection didn't come back in time")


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
        if step == _STEP_HOLD:
            var held = __await _Hold(addr)
            _conn_held(addr, held)
        elif step == _STEP_LOOKUP:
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


struct Postgres(ImplicitlyCopyable):
    """A database's handle: each worker that uses it gets its own pool."""

    var _shared: Int

    def __init__(out self, var config: PgConfig) raises:
        # The startup message is NUL-terminated strings, name then value: a
        # NUL inside one (`%00` in a URL) would end it and start another
        # parameter of the writer's choosing.
        for part in [config.user.copy(), config.database.copy(), config.application.copy(), config.host.copy()]:
            for b in part.as_bytes():
                if b == 0:
                    raise Error("postgres: a NUL in the user, database, application name or host")
        var identity = TlsIdentity()
        if config.sslcert.byte_length() > 0 or config.sslkey.byte_length() > 0:
            if config.sslcert.byte_length() == 0 or config.sslkey.byte_length() == 0:
                raise Error("postgres: sslcert and sslkey go together")
            identity = TlsIdentity.from_files(config.sslcert, config.sslkey)
        var key: pthread_key_t = 0
        if external_call["pthread_key_create", c_int](Pointer(to=key), 0) != 0:
            raise Error("postgres: no thread-specific key left")
        var verifies = config.sslmode >= SSL_VERIFY_CA or (config.sslmode == SSL_REQUIRE and config.sslrootcert.byte_length() > 0)
        var trust = TrustStore(unloaded=True)
        if verifies:
            trust = TrustStore(config.sslrootcert)
        elif config.sslmode == SSL_DEFAULT:
            # A database on another machine will be verified. Where this
            # machine has no roots to verify with, that connection fails
            # when it's made; one on this machine needs none.
            try:
                trust = TrustStore(config.sslrootcert)
            except:
                pass
        var p = unsafe_alloc[_Shared](1)
        p.unsafe_write(_Shared(config^, key, trust, identity))
        self._shared = Int(p)

    def __init__(out self, url: StringSpan, max_conns: Int = 16) raises:
        var config = PgConfig.parse(url)
        if max_conns < 1 or max_conns > 1024:
            raise Error("postgres: max_conns must be 1-1024")
        config.max_conns = max_conns
        self = Postgres(config^)

    def __init__(out self, *, copy: Self):
        self._shared = copy._shared
        _hold(self._shared)

    def __deinit__(deinit self):
        _release_shared(self._shared)

    def close(self):
        """Close this worker's connections, once each has finished what it
        has outstanding; later queries here fail with ERR_CLOSED."""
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
        _lease_refuse_waiting(w_addr)
        _unpark(w_addr)

    def connections(self) -> Int:
        """This worker's open (or opening) connections, those held by
        transactions among them."""
        var w_addr = _slot(self._shared)
        if w_addr == 0 or w_addr == _GONE:
            return 0
        return len(_worker(w_addr)[].conns) + _worker(w_addr)[].leased

    def limit(self) -> Int:
        """The connections this worker may have now: `max_conns`, or fewer
        while a server's refusal of another (53300) holds."""
        var configured = max(_SharedPtr(unsafe_from_address=self._shared)[].config.max_conns, 1)
        var w_addr = _slot(self._shared)
        if w_addr == 0 or w_addr == _GONE:
            return configured
        var w = _worker(w_addr)
        if w[].limit_until == 0 or exec_at(w[].executor)[].now() >= w[].limit_until:
            return configured
        return w[].max_conns

    @always_inline
    __async def query(self, sql: StringSpan, params: Params, deadline_ns: Int = -1) -> TaskOutcome[Rows]:
        """Run `sql` with `params` ($1, $2, ...), by `deadline_ns` (absolute,
        on the executor's clock; -1 for 30 s from now)."""
        var q = _query_new(self._shared, sql, params, True, deadline_ns)
        var code = __await _QueryWait(q)
        return _query_finish(q, code)

    @always_inline
    __async def query(self, sql: StringSpan, deadline_ns: Int = -1) -> TaskOutcome[Rows]:
        """Run `sql`, which takes no parameters."""
        var q = _query_new(self._shared, sql, Params(), False, deadline_ns)
        var code = __await _QueryWait(q)
        return _query_finish(q, code)

    def listen(self, channels: List[String], max_pending: Int = LISTEN_MAX_PENDING) -> Listener:
        """LISTEN on `channels`, on a connection of the listener's own
        (module docs); `ok()` is False outside a task or once closed."""
        return Listener(_listen_new(self._shared, channels, max_pending))

    def listen(self, channel: StringSpan, max_pending: Int = LISTEN_MAX_PENDING) -> Listener:
        var one = List[String]()
        one.append(String(channel))
        return Listener(_listen_new(self._shared, one, max_pending))

    @always_inline
    __async def notify(self, channel: StringSpan, payload: StringSpan, deadline_ns: Int = -1) -> TaskOutcome[Rows]:
        """NOTIFY, as `SELECT pg_notify($1, $2)` on the pool (delivered when
        that statement's transaction commits: at once, here)."""
        var q = _notify_new(self._shared, channel, payload, deadline_ns)
        var code = __await _QueryWait(q)
        return _query_finish(q, code)

    @always_inline
    __async def transaction(self, batch: Batch, deadline_ns: Int = -1) -> TaskOutcome[BatchRows]:
        """Run the batch's statements as one transaction (module docs): all
        commit, with each one's rows; or none, the error naming the one that
        failed."""
        var q = _batch_new(self._shared, batch, deadline_ns)
        var code = __await _QueryWait(q)
        return _batch_finish(q, code)

    @always_inline
    __async def begin(self, deadline_ns: Int = -1) -> TaskOutcome[Transaction]:
        """Start an interactive transaction (module docs): a connection of
        this worker's is set aside for it and `BEGIN` run there, by
        `deadline_ns` (waiting for a connection included)."""
        var lease = _lease_new(self._shared)
        var q = _lease_control(lease, "BEGIN", deadline_ns)
        var code = __await _QueryWait(q)
        return _begin_finish(lease, q, code)

    @always_inline
    __async def begin(self, mode: StringSpan, deadline_ns: Int = -1) -> TaskOutcome[Transaction]:
        """The same, as `BEGIN mode`: "ISOLATION LEVEL SERIALIZABLE",
        "READ ONLY", ... (the text goes into the statement as it is: a
        literal of the program's, never a request's)."""
        var lease = _lease_new(self._shared)
        var q = _lease_control(lease, String("BEGIN ", mode), deadline_ns)
        var code = __await _QueryWait(q)
        return _begin_finish(lease, q, code)


# ------------------------------------------------------------- transactions

comptime _RESET_NS = 30_000_000_000
"""How long a dropped transaction's connection has to answer its ROLLBACK
before it is closed instead."""

comptime _TX_BEGIN = 0
comptime _TX_COMMIT = 1
comptime _TX_ROLLBACK = 2


struct _Lease(Movable):
    """A transaction's hold on one of its worker's connections."""

    var worker: Int
    var conn: Int
    """Its connection: 0 until one is set aside, and again once that has
    gone back to the pool or been lost."""
    var pending: List[Int]
    """Its BEGIN, until there is a connection to queue it on."""
    var asked: Bool
    """A connection has been asked for (it has one, or waits its turn)."""
    var began: Bool
    var over: Bool
    """COMMIT or ROLLBACK is on its way: no more statements."""
    var lost: Bool
    var code: Int
    var message: String
    """Why it can't go on: its connection lost, or the client closed."""
    var dropped: Bool
    """Its `Transaction` is gone: the record goes with the connection's
    return (or loss)."""

    def __init__(out self, worker: Int):
        self.worker = worker
        self.conn = 0
        self.pending = List[Int]()
        self.asked = False
        self.began = False
        self.over = False
        self.lost = False
        self.code = 0
        self.message = String()
        self.dropped = False


comptime _LeasePtr = Pointer[_Lease, MutUntrackedOrigin]


def _lease(addr: Int) -> _LeasePtr:
    return _LeasePtr(unsafe_from_address=addr)


def _lease_free(addr: Int):
    var l = _lease(addr)
    var worker = l[].worker
    l.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=l).unsafe_with_layout(Layout[_Lease].single()))
    if worker != 0:
        _worker_unhold(worker)


def _lease_cap(w: _WorkerPtr) -> Int:
    """Connections transactions may hold at once: all but one, which stays
    the pool's (a worker with one connection lends that one)."""
    return max(w[].max_conns - 1, 1)


def _unpark(w_addr: Int):
    """A connection came back to the pool (or the pool closed): the queries
    that had nowhere to go."""
    var w = _worker(w_addr)
    if len(w[].parked) == 0:
        return
    w[].holders += 1  # the last query freed mustn't take the pool with it
    var waiting = List[Int]()
    swap(waiting, w[].parked)
    for i in range(len(waiting)):
        var qa = waiting[i]
        var q = _query(qa)
        if q[].state == _Q_ABANDONED:
            _query_free(qa)
        elif w[].closed:
            q[].fail(ERR_CLOSED, "the database client is closed")
            _deliver(qa)
        else:
            _route(w_addr, qa, 0)
    _worker_unhold(w_addr)


def _lease_grant(lease: Int):
    """Set a connection aside for the transaction: an idle one of the
    pool's, else a new one while there is room, else the pool's least busy
    (the BEGIN goes behind what that one has outstanding). Past the cap it
    waits for another transaction's end."""
    var l = _lease(lease)
    var w_addr = l[].worker
    var w = _worker(w_addr)
    l[].asked = True
    if w[].leased >= _lease_cap(w):
        w[].lease_waiters.append(lease)
        return
    var idle = 0
    var least = 0
    var least_depth = 0
    for i in range(len(w[].conns)):
        var a = w[].conns[i]
        var c = _conn(a)
        if c[].state == _C_DEAD:
            continue
        var depth = len(c[].queue)
        if c[].state == _C_READY and depth == 0 and idle == 0:
            idle = a
        if least == 0 or depth < least_depth:
            least = a
            least_depth = depth
    var target = idle
    if target == 0:
        if len(w[].conns) + w[].leased < w[].max_conns:
            target = _conn_new(w_addr, 0, lease)
        else:
            target = least
    if target == 0:
        w[].lease_waiters.append(lease)
        return
    var c = _conn(target)
    if c[].lease == 0:
        # One of the pool's: out of it, so nothing more is routed there.
        for i in range(len(w[].conns)):
            if w[].conns[i] == target:
                w[].conns[i] = w[].conns[len(w[].conns) - 1]
                _ = w[].conns.pop()
                break
        c[].lease = lease
    w[].leased += 1
    l[].conn = target
    for i in range(len(l[].pending)):
        var qa = l[].pending[i]
        _query(qa)[].conn = target
        c[].queue.append(qa)
    l[].pending.clear()
    _wake_driver(target)


def _lease_serve(w_addr: Int):
    """A transaction ended: the next ones waiting, while the cap allows."""
    var w = _worker(w_addr)
    while len(w[].lease_waiters) > 0 and w[].leased < _lease_cap(w):
        var lease = w[].lease_waiters.pop(0)
        _lease_grant(lease)
        if _lease(lease)[].conn == 0:
            break


def _lease_refuse_waiting(w_addr: Int):
    """The pool closed: the transactions still waiting for a connection
    fail."""
    var w = _worker(w_addr)
    if len(w[].lease_waiters) == 0:
        return
    w[].holders += 1
    var waiting = List[Int]()
    swap(waiting, w[].lease_waiters)
    for i in range(len(waiting)):
        var l = _lease(waiting[i])
        l[].lost = True
        l[].code = ERR_CLOSED
        l[].message = String("the database client is closed")
        var pending = List[Int]()
        swap(pending, l[].pending)
        for k in range(len(pending)):
            var qa = pending[k]
            if _query(qa)[].state == _Q_ABANDONED:
                _query_free(qa)
            else:
                _query(qa)[].fail(ERR_CLOSED, "the database client is closed")
                _deliver(qa)
    _worker_unhold(w_addr)


def _lease_return(lease: Int):
    """The transaction's connection, clean, back to the pool."""
    var l = _lease(lease)
    var a = l[].conn
    var c = _conn(a)
    var w_addr = l[].worker
    var w = _worker(w_addr)
    l[].conn = 0
    c[].lease = 0
    c[].release_by = -1
    w[].leased -= 1
    w[].conns.append(a)
    _wake_driver(a)  # a closed or draining pool's idle connection ends
    _lease_serve(w_addr)
    _unpark(w_addr)


def _lease_lost(lease: Int, code: Int, message: String):
    """The transaction's connection died (`_die`, which has failed its
    statements): the server has rolled it back."""
    var l = _lease(lease)
    var w_addr = l[].worker
    l[].conn = 0
    l[].lost = True
    if l[].code == 0:
        l[].code = code
        l[].message = message.copy()
    _worker(w_addr)[].leased -= 1
    _lease_serve(w_addr)
    _unpark(w_addr)
    if l[].dropped:
        _lease_free(lease)


def _lease_reset_done(lease: Int, clean: Bool):
    """A dropped transaction's ROLLBACK is in: its connection goes back to
    the pool if the session is idle again, else it is closed."""
    var l = _lease(lease)
    if l[].conn == 0:
        return
    var c = _conn(l[].conn)
    if clean and c[].txn == 73 and c[].state == _C_READY:
        _lease_return(lease)
        _lease_free(lease)
    else:
        c[].doomed = True  # the driver closes it; `_lease_lost` frees the record


@no_inline
def _lease_drop(lease: Int):
    """The transaction's owner let go of it. With a connection still set
    aside (no COMMIT or ROLLBACK came back clean), a ROLLBACK nobody waits
    for goes behind whatever is outstanding there, and the connection
    returns when it is answered."""
    if lease == 0:
        return
    var l = _lease(lease)
    var w_addr = l[].worker
    if w_addr == 0:
        _lease_free(lease)
        return
    var w = _worker(w_addr)
    if l[].conn == 0:
        for i in range(len(w[].lease_waiters)):
            if w[].lease_waiters[i] == lease:
                _ = w[].lease_waiters.pop(i)
                break
        for i in range(len(l[].pending)):
            _query_free(l[].pending[i])
        l[].pending.clear()
        _lease_free(lease)
        return
    var c = _conn(l[].conn)
    l[].dropped = True
    l[].over = True
    var mem = unsafe_alloc[_Query](1)
    mem.unsafe_write(_Query(w_addr, -1))
    var qa = Int(mem)
    var q = _query(qa)
    w[].holders += 1
    q[].lease = lease
    q[].reset = True
    q[].state = _Q_QUEUED
    q[].max_result = w[].config.max_result
    q[].conn = l[].conn
    put_parse(q[].msg, "", "ROLLBACK")
    put_bind(q[].msg, "", List[UInt8](), List[Int]())
    put_describe(q[].msg, 80, "")  # 'P'
    put_execute(q[].msg)
    put_sync(q[].msg)
    c[].queue.append(qa)
    c[].release_by = exec_at(w[].executor)[].now() + _RESET_NS
    _wake_driver(l[].conn)


@no_inline
def _lease_new(shared: Int) -> Int:
    """A transaction's record (never 0): a connection is asked for when its
    BEGIN is queued."""
    var mem = unsafe_alloc[_Lease](1)
    mem.unsafe_write(_Lease(0))
    var addr = Int(mem)
    var w_addr = _worker_for(shared)
    if w_addr == 0 or _worker(w_addr)[].closed:
        _lease(addr)[].code = ERR_CLOSED
        _lease(addr)[].message = String("the database client is closed")
        return addr
    _lease(addr)[].worker = w_addr
    _worker(w_addr)[].holders += 1
    return addr


def _lease_admit(q_addr: Int, lease: Int, deadline_ns: Int, kind: Int) -> Bool:
    """Whether the transaction can take another statement now; if not, the
    record has failed with why. `kind`: _TX_BEGIN, _TX_COMMIT, _TX_ROLLBACK,
    or -1 for a statement of the caller's."""
    var q = _query(q_addr)
    var ex = current_executor()
    if Int(ex) == 0:
        q[].fail(ERR_CLOSED, "a query runs in a task, on a worker")
        return False
    var now = ex[].now()
    q[].deadline = now + DEFAULT_DEADLINE_NS if deadline_ns == -1 else deadline_ns
    if q[].deadline <= now:
        q[].fail(ERR_TIMED_OUT, "the query's deadline passed")
        return False
    var l = _lease(lease)
    if l[].worker == 0 or _worker(l[].worker)[].closed:
        q[].fail(ERR_CLOSED, "the database client is closed")
        return False
    if _worker(l[].worker)[].executor != Int(ex):
        q[].fail(ERR_CLOSED, "a transaction is used on the worker that began it")
        return False
    if l[].lost:
        q[].fail(l[].code if l[].code == ERR_CLOSED else ERR_PG_LOST, l[].message.copy())
        return False
    if l[].over or (kind != _TX_BEGIN and not l[].began):
        q[].fail(ERR_CLOSED, "the transaction is over")
        return False
    var w = _worker(l[].worker)
    q[].worker = l[].worker
    w[].holders += 1
    q[].max_result = w[].config.max_result
    q[].lease = lease
    return True


def _lease_queue(lease: Int, q_addr: Int):
    """The statement onto the transaction's connection (or held until it
    has one)."""
    var l = _lease(lease)
    _query(q_addr)[].state = _Q_QUEUED
    if l[].conn != 0:
        _query(q_addr)[].conn = l[].conn
        _conn(l[].conn)[].queue.append(q_addr)
        _wake_driver(l[].conn)
        return
    l[].pending.append(q_addr)
    if not l[].asked:
        _limit_over(l[].worker)
        _lease_grant(lease)


@no_inline
def _lease_control(lease: Int, sql: StringSpan, deadline_ns: Int, kind: Int = _TX_BEGIN) -> Int:
    """BEGIN, COMMIT or ROLLBACK for the transaction: a query record,
    queued (or done already, failed)."""
    var mem = unsafe_alloc[_Query](1)
    mem.unsafe_write(_Query(0, -1))
    var addr = Int(mem)
    if not _lease_admit(addr, lease, deadline_ns, kind):
        return addr
    var q = _query(addr)
    if kind != _TX_BEGIN:
        _lease(lease)[].over = True
    put_parse(q[].msg, "", sql)
    put_bind(q[].msg, "", List[UInt8](), List[Int]())
    put_describe(q[].msg, 80, "")  # 'P'
    put_execute(q[].msg)
    put_sync(q[].msg)
    _lease_queue(lease, addr)
    return addr


@no_inline
def _lease_query_new(lease: Int, sql: StringSpan, params: Params, has_params: Bool, deadline_ns: Int) -> Int:
    """A statement of the transaction's: a query record on its connection
    (or done already, failed)."""
    var mem = unsafe_alloc[_Query](1)
    mem.unsafe_write(_Query(0, -1))
    var addr = Int(mem)
    if not _lease_admit(addr, lease, deadline_ns, -1):
        return addr
    var q = _query(addr)
    var w = _worker(q[].worker)
    var k = _stmt_index(w, sql)
    q[].stmt = k
    if k < 0:
        put_parse(q[].msg, "", sql)
        if has_params:
            put_bind(q[].msg, "", params.data, params.lens)
        else:
            put_bind(q[].msg, "", List[UInt8](), List[Int]())
        put_describe(q[].msg, 80, "")  # 'P'
    elif has_params:
        put_bind(q[].msg, w[].stmt_names[k], params.data, params.lens)
    else:
        put_bind(q[].msg, w[].stmt_names[k], List[UInt8](), List[Int]())
    put_execute(q[].msg)
    put_sync(q[].msg)
    _lease_queue(lease, addr)
    return addr


@no_inline
def _begin_finish(lease: Int, q: Int, code: Int) -> TaskOutcome[Transaction]:
    var o = _query_finish(q, code)
    if o.is_success():
        _lease(lease)[].began = True
        return TaskOutcome[Transaction].success(Transaction(lease))
    var out: TaskOutcome[Transaction]
    if o.kind == TaskOutcome[Rows].CANCELLED:
        out = TaskOutcome[Transaction].cancelled()
    else:
        out = TaskOutcome[Transaction].failed(o.error.code, o.error.message.copy())
    _lease_drop(lease)
    return out^


@no_inline
def _tx_finish(lease: Int, q: Int, code: Int, commit: Bool) -> TaskOutcome[Rows]:
    """COMMIT's or ROLLBACK's outcome. Answered, and the session idle
    again, the connection goes back to the pool at once; otherwise it is
    the drop's to give back."""
    var o = _query_finish(q, code)
    var l = _lease(lease)
    if code == 0 and l[].conn != 0:
        var c = _conn(l[].conn)
        if c[].state == _C_READY and c[].txn == 73 and len(c[].queue) == 0:
            _lease_return(lease)
    if not o.is_success():
        return o^
    var rows = o.take_value()
    if commit and rows.tag == "ROLLBACK":
        # A statement had failed: PostgreSQL answers COMMIT by rolling back.
        return TaskOutcome[Rows].failed(ERR_PG, "25P02 the transaction had failed: its COMMIT rolled it back")
    return TaskOutcome[Rows].success(rows^)


struct Transaction(Movable):
    """An interactive transaction (`Postgres.begin`), its worker's: the
    statements run in order on one connection, set aside for it until
    `commit` or `rollback`. Dropped before either, it is rolled back."""

    var _l: Int

    def __init__(out self, l: Int):
        self._l = l

    def __deinit__(deinit self):
        _lease_drop(self._l)

    def is_open(self) -> Bool:
        """Whether it can still take statements: begun, neither committed
        nor rolled back, its connection not lost."""
        var l = _lease(self._l)
        return l[].began and not l[].over and not l[].lost

    @always_inline
    __async def query(self, sql: StringSpan, params: Params, deadline_ns: Int = -1) -> TaskOutcome[Rows]:
        """Run `sql` with `params` inside the transaction. A statement the
        server refuses fails the transaction: the ones after it are refused
        (25P02) until `rollback`, and `commit` rolls back."""
        var q = _lease_query_new(self._l, sql, params, True, deadline_ns)
        var code = __await _QueryWait(q)
        return _query_finish(q, code)

    @always_inline
    __async def query(self, sql: StringSpan, deadline_ns: Int = -1) -> TaskOutcome[Rows]:
        var q = _lease_query_new(self._l, sql, Params(), False, deadline_ns)
        var code = __await _QueryWait(q)
        return _query_finish(q, code)

    @always_inline
    __async def commit(self, deadline_ns: Int = -1) -> TaskOutcome[Rows]:
        """COMMIT. Fails with SQLSTATE 25P02 if a statement had failed (the
        transaction is rolled back), and with ERR_PG_LOST if the connection
        went before the answer: it may or may not have committed."""
        var lease = self._l
        var q = _lease_control(lease, "COMMIT", deadline_ns, _TX_COMMIT)
        var code = __await _QueryWait(q)
        return _tx_finish(lease, q, code, True)

    @always_inline
    __async def rollback(self, deadline_ns: Int = -1) -> TaskOutcome[Rows]:
        var lease = self._l
        var q = _lease_control(lease, "ROLLBACK", deadline_ns, _TX_ROLLBACK)
        var code = __await _QueryWait(q)
        return _tx_finish(lease, q, code, False)


# ---------------------------------------------------------- LISTEN/NOTIFY


def _listen_sql(name: StringSpan) -> String:
    """`LISTEN "name"`, the name quoted as an identifier (its `"` doubled):
    case and characters kept as given."""
    var q = String('LISTEN "')
    for cp in name.codepoint_slices():
        q += '""' if cp == '"' else String(cp)
    q += '"'
    return q^


struct _Listen(Movable):
    """A listener: its worker, its connection (0 between connections), its
    channels, and the notifications waiting."""

    var worker: Int
    var conn: Int
    var channels: List[String]
    var inbox: List[UInt8]
    """Notifications, oldest first from `in_start`: the pid (4 bytes), then
    the channel and the payload, each a 4-byte length and its bytes."""
    var in_start: Int
    var count: Int
    var dropped: Int
    var max_pending: Int
    var lost: Bool
    var failed: String
    """A LISTEN's error, until `next` says so."""
    var closed: Bool
    var last_connect: Int
    var refs: Int
    var waiter: WaitToken
    var channel: List[UInt8]
    var payload: List[UInt8]
    var pid: Int

    def __init__(out self, worker: Int, var channels: List[String], max_pending: Int):
        self.worker = worker
        self.conn = 0
        self.channels = channels^
        self.inbox = List[UInt8]()
        self.in_start = 0
        self.count = 0
        self.dropped = 0
        self.max_pending = max(max_pending, 1)
        self.lost = False
        self.failed = String()
        self.closed = False
        self.last_connect = 0
        self.refs = 1
        self.waiter = WaitToken(0, 0, 0)
        self.channel = List[UInt8]()
        self.payload = List[UInt8]()
        self.pid = 0


comptime _ListenPtr = Pointer[_Listen, MutUntrackedOrigin]


def _listen_unref(addr: Int):
    var l = _ListenPtr(unsafe_from_address=addr)
    l[].refs -= 1
    if l[].refs > 0:
        return
    var worker = l[].worker
    l.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=l).unsafe_with_layout(Layout[_Listen].single()))
    _worker_unhold(worker)


def _listen_connect(addr: Int):
    var l = _ListenPtr(unsafe_from_address=addr)
    l[].last_connect = exec_at(_worker(l[].worker)[].executor)[].now()
    l[].refs += 1
    l[].conn = _conn_new(l[].worker, addr)


def _listen_wake(l: _ListenPtr):
    if l[].waiter.rec != 0:
        _ = exec_at(_worker(l[].worker)[].executor)[].wake(l[].waiter, WAKE_NOTIFY)
        l[].waiter = WaitToken(0, 0, 0)


def _listen_lost(addr: Int, conn: Int):
    var l = _ListenPtr(unsafe_from_address=addr)
    if l[].conn == conn:
        l[].conn = 0
        if not l[].closed:
            l[].lost = True
        _listen_wake(l)
    _conn(conn)[].listen = 0
    _listen_unref(addr)


def _listen_failed(addr: Int, message: String):
    var l = _ListenPtr(unsafe_from_address=addr)
    if l[].failed.byte_length() == 0:
        l[].failed = message.copy()
    _listen_wake(l)


def _put_part(mut out: List[UInt8], p: Int, n: Int):
    out.append(UInt8((n >> 24) & 0xFF))
    out.append(UInt8((n >> 16) & 0xFF))
    out.append(UInt8((n >> 8) & 0xFF))
    out.append(UInt8(n & 0xFF))
    for i in range(n):
        out.append(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p + i)[])


def _take_part(l: _ListenPtr, mut into: List[UInt8]):
    var at = l[].in_start
    var n = (Int(l[].inbox[at]) << 24) | (Int(l[].inbox[at + 1]) << 16) | (Int(l[].inbox[at + 2]) << 8) | Int(l[].inbox[at + 3])
    into.clear()
    for i in range(n):
        into.append(l[].inbox[at + 4 + i])
    l[].in_start = at + 4 + n


def _listen_compact(l: _ListenPtr):
    """Give back what was taken (or dropped) from the front of the inbox,
    once that is more than what remains."""
    if l[].count == 0:
        l[].inbox.clear()
        l[].in_start = 0
    elif l[].in_start > 65536 and 2 * l[].in_start > len(l[].inbox):
        var rest = len(l[].inbox) - l[].in_start
        unsafe_memmove(dest=l[].inbox.unsafe_ptr(), src=l[].inbox.unsafe_ptr().unsafe_offset(l[].in_start), count=rest)
        l[].inbox.shrink(rest)
        l[].in_start = 0


def _listen_pop(l: _ListenPtr):
    var at = l[].in_start
    l[].pid = (Int(l[].inbox[at]) << 24) | (Int(l[].inbox[at + 1]) << 16) | (Int(l[].inbox[at + 2]) << 8) | Int(l[].inbox[at + 3])
    l[].in_start = at + 4
    _take_part(l, l[].channel)
    _take_part(l, l[].payload)
    l[].count -= 1
    _listen_compact(l)


def _listen_push(addr: Int, p: Int, n: Int):
    """A NotificationResponse: the backend's pid, the channel, the payload
    (each NUL-terminated)."""
    var l = _ListenPtr(unsafe_from_address=addr)
    if n < 6:
        return
    var pid = get_i32(p)
    var c_end = cstring_end(p + 4, n - 4)
    if c_end < 0:
        return
    var rest = p + 4 + c_end + 1
    var r_end = cstring_end(rest, n - 4 - c_end - 1)
    if r_end < 0:
        return
    if l[].count >= l[].max_pending:
        var drop = List[UInt8]()
        l[].in_start += 4
        _take_part(l, drop)
        _take_part(l, drop)
        l[].count -= 1
        l[].dropped += 1
        _listen_compact(l)
    l[].inbox.append(UInt8((pid >> 24) & 0xFF))
    l[].inbox.append(UInt8((pid >> 16) & 0xFF))
    l[].inbox.append(UInt8((pid >> 8) & 0xFF))
    l[].inbox.append(UInt8(pid & 0xFF))
    _put_part(l[].inbox, p + 4, c_end)
    _put_part(l[].inbox, rest, r_end)
    l[].count += 1
    _listen_wake(l)


@no_inline
def _listen_new(shared: Int, channels: List[String], max_pending: Int) -> Int:
    var w_addr = _worker_for(shared)
    if w_addr == 0 or _worker(w_addr)[].closed or len(channels) == 0:
        return 0
    var names = List[String]()
    for i in range(len(channels)):
        names.append(channels[i].copy())
    var mem = unsafe_alloc[_Listen](1)
    mem.unsafe_write(_Listen(w_addr, names^, max_pending))
    _worker(w_addr)[].holders += 1
    var addr = Int(mem)
    _listen_connect(addr)
    return addr


@no_inline
def _listen_step(addr: Int, deadline: Int, resumed: Bool) -> Int:
    if addr == 0:
        return ERR_CLOSED
    var l = _ListenPtr(unsafe_from_address=addr)
    var ex = current_executor()
    if Int(ex) == 0 or Int(ex) != _worker(l[].worker)[].executor:
        return ERR_CLOSED
    if resumed:
        l[].waiter = WaitToken(0, 0, 0)
        if io_wake_check(Int(ex)) == ERR_CANCELLED:
            return ERR_CANCELLED
    if l[].closed:
        return ERR_CLOSED
    if l[].count > 0:
        _listen_pop(l)
        return 1
    if l[].failed.byte_length() > 0:
        l[].payload = List[UInt8](l[].failed.as_bytes())
        l[].failed = String()
        return ERR_PG
    if l[].lost:
        l[].lost = False
        return ERR_PG_LOST
    var now = ex[].now()
    var retry = 0
    if l[].conn == 0:
        retry = l[].last_connect + _LISTEN_RETRY_NS
        if now >= retry and not _worker(l[].worker)[].closed:
            _listen_connect(addr)
            retry = 0
    if rec_at(ex[].current)[].cancel_requested:
        return ERR_CANCELLED
    if deadline >= 0 and deadline <= now:
        return 0
    l[].waiter = ex[].begin_wait()
    var wake = deadline if deadline >= 0 else 0
    if retry != 0 and (wake == 0 or retry < wake):
        wake = retry
    if wake != 0:
        ex[].arm_timer(wake, l[].waiter)
    return IO_PENDING


struct _ListenWait:
    var addr: Int
    var deadline: Int

    def __init__(out self, addr: Int, deadline: Int):
        self.addr = addr
        self.deadline = deadline

    @always_inline
    def __await__(self) -> Int:
        var code = _listen_step(self.addr, self.deadline, False)
        while code == IO_PENDING:
            suspend_into(io_slot(Int(current_executor())))
            code = _listen_step(self.addr, self.deadline, True)
        return code


@no_inline
def _listen_close(addr: Int):
    if addr == 0:
        return
    var l = _ListenPtr(unsafe_from_address=addr)
    l[].closed = True
    if l[].conn != 0:
        _wake_driver(l[].conn)
    _listen_unref(addr)


@always_inline
def _view(b: List[UInt8]) -> Span[UInt8, ImmUntrackedOrigin]:
    return Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(b.unsafe_ptr())), length=len(b))


struct Listener(Movable):
    """Channels LISTENed to (`Postgres.listen`), on the worker that made
    it; closed when dropped."""

    var _l: Int

    def __init__(out self, l: Int):
        self._l = l

    def __deinit__(deinit self):
        _listen_close(self._l)

    def ok(self) -> Bool:
        return self._l != 0

    def next(self, deadline_ns: Int = -1) -> _ListenWait:
        """Awaitable: the next notification (1), or 0 at `deadline_ns`
        (absolute; -1 for none), ERR_PG_LOST once after the connection went
        (it listens again), ERR_PG once a LISTEN failed (its error in
        `payload`), ERR_CLOSED, ERR_CANCELLED."""
        return _ListenWait(self._l, deadline_ns)

    def channel(self) -> StringSpan[ImmUntrackedOrigin]:
        if self._l == 0:
            return StringSpan[ImmUntrackedOrigin]()
        return StringSpan[ImmUntrackedOrigin](unsafe_from_utf8=_view(_ListenPtr(unsafe_from_address=self._l)[].channel))

    def payload(self) -> StringSpan[ImmUntrackedOrigin]:
        """The notification's payload (text, as PostgreSQL's), until the next
        `next`."""
        if self._l == 0:
            return StringSpan[ImmUntrackedOrigin]()
        return StringSpan[ImmUntrackedOrigin](unsafe_from_utf8=_view(_ListenPtr(unsafe_from_address=self._l)[].payload))

    def pid(self) -> Int:
        """The notifying backend's process ID."""
        return _ListenPtr(unsafe_from_address=self._l)[].pid if self._l != 0 else 0

    def dropped(self) -> Int:
        return _ListenPtr(unsafe_from_address=self._l)[].dropped if self._l != 0 else 0

    def pending(self) -> Int:
        return _ListenPtr(unsafe_from_address=self._l)[].count if self._l != 0 else 0
