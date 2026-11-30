# The PostgreSQL client (mojo_http/pg/client.mojo) against a server that
# says what a server shouldn't. The server is a peer on loopback, in this
# process, that plays a script: what to wait for from the client and what
# to say then. It keeps every byte the client sent, so a test can count
# the client's answers and look for what it should never have sent.
#
# Authentication: each request is answered once and in order (a second
# SCRAM continuation, a second request, a password asked for in the clear
# once SCRAM or md5 has begun, SCRAM's result before its turn).
# Sizes: what a message may announce before the session is ready (libpq's
# bounds; a notice or an error after AuthenticationOk by the session's)
# and after (by `max_result`). A transaction's results counted
# against its statements: more, fewer, and a result it doesn't have read
# by the application. A row's column count against its description:
# the one that came with it, and the one kept for a prepared statement;
# a row with no description, or with a second one. A column the result
# doesn't have, read by the application. Bytes that aren't UTF-8 where
# the driver reads text: SCRAM's messages, an error's fields, `sqlstate`,
# a transaction's error.
#
# The pool, against a peer that takes every connection that comes and
# counts them, on a clock the test moves: the cap a refusal for want of
# slots (53300) leaves a worker with, and the cap it has once that
# refusal's time is over; the connections opened, and the clock's time
# gone, when a connection is lost and when one after another fails.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.client.outcome import TaskOutcome
from mojo_http.net import SharedListener, TcpStream
from mojo_http.http.parser import utf8_valid
from mojo_http.pg import Batch, BatchRows, Postgres, Rows, sqlstate
from mojo_http.pg.client import ERR_PG, ERR_PG_AUTH, ERR_PG_PROTOCOL, LIMIT_HOLD_NS, PgConfig
from mojo_http.pg.wire import begin, finish, get_i32, get_u8, put_bytes, put_cstr, put_i16, put_i32
from mojo_http.runtime import Runtime, now_ns, sleep_ns, spawn
from mojo_http.runtime.io import ERR_TIMED_OUT

comptime PASSWORD = "sesame-in-the-clear"

# ------------------------------------------------------------------ the peer

comptime _SAY = 0
"""Send the step's bytes."""
comptime _HEAR = 1
"""Read until the client has sent `count` messages of `kind` in all (kind
0: its startup message), or has gone."""
comptime _SAY_CONTINUE = 2
"""Send `count` SCRAM continuations for the nonce the client sent."""


struct Script(Movable):
    var steps: List[Int]
    var kinds: List[Int]
    var counts: List[Int]
    var says: List[List[UInt8]]
    var heard: List[UInt8]
    """Everything the client sent."""
    var gone: Bool
    """The client closed (or reset) the connection while the peer waited."""
    var code: Int
    var message: String
    """How the client's query ended (0: with rows)."""
    var results: Int
    """The rows it gave, or the results of a transaction."""
    var batch: Int
    """Run a transaction of this many statements, not a query."""
    var max_result: Int
    """The client's limit on a result, where the test sets one."""
    var queries: Int
    """Run the query this many times, one after another (the same
    statement: prepared the first time, reused after). `first` is how the
    first ended, `code` and `message` how the last did."""
    var first: Int
    var state: String
    """`sqlstate` of how the query (or the transaction) ended."""
    var read_past: Bool
    """Read the result as a statement that selected two columns would
    (a transaction: read its last statement's result)."""
    var past: String
    """What those reads gave."""

    def __init__(out self):
        self.steps = List[Int]()
        self.kinds = List[Int]()
        self.counts = List[Int]()
        self.says = List[List[UInt8]]()
        self.heard = List[UInt8]()
        self.gone = False
        self.code = -1
        self.message = String()
        self.results = -1
        self.batch = 0
        self.max_result = 0
        self.queries = 1
        self.first = -1
        self.state = String()
        self.read_past = False
        self.past = String()

    def _step(mut self, step: Int, kind: Int, count: Int, var say: List[UInt8]):
        self.steps.append(step)
        self.kinds.append(kind)
        self.counts.append(count)
        self.says.append(say^)

    def say(mut self, var bytes: List[UInt8]):
        self._step(_SAY, 0, 0, bytes^)

    def hear(mut self, kind: StringSpan, count: Int = 1):
        self._step(_HEAR, Int(kind.as_bytes()[0]), count, List[UInt8]())

    def hear_startup(mut self):
        self._step(_HEAR, 0, 1, List[UInt8]())

    def say_continuations(mut self, count: Int):
        self._step(_SAY_CONTINUE, 0, count, List[UInt8]())

    def messages(self, kind: StringSpan) -> Int:
        """How many whole messages of `kind` the client sent."""
        return _heard(self, Int(kind.as_bytes()[0]))

    def heard_text(self, text: StringSpan) -> Bool:
        """Whether `text` is anywhere in what the client sent."""
        var want = text.as_bytes()
        var n = len(want)
        var i = 0
        while i + n <= len(self.heard):
            var j = 0
            while j < n and self.heard[i + j] == want[j]:
                j += 1
            if j == n:
                return True
            i += 1
        return False


comptime ScriptPtr = Pointer[Script, MutUntrackedOrigin]


def _heard(ref s: Script, kind: Int) -> Int:
    return _heard_in(s.heard, kind)


def _heard_in(ref heard: List[UInt8], kind: Int) -> Int:
    """Messages of `kind` among the whole ones heard (kind 0: the startup
    message, which has no type byte and comes first)."""
    var p = Int(heard.unsafe_ptr())
    var n = len(heard)
    if n < 4 or n < get_i32(p):
        return 0
    if kind == 0:
        return 1
    var at = get_i32(p)
    var found = 0
    while at + 5 <= n and at + 1 + get_i32(p + at + 1) <= n:
        if get_u8(p + at) == kind:
            found += 1
        at += 1 + get_i32(p + at + 1)
    return found


def _nonce(ref s: Script) -> String:
    """The client's nonce: what follows `r=` in its first SCRAM message,
    the first `p` it sent."""
    var p = Int(s.heard.unsafe_ptr())
    var n = len(s.heard)
    var at = get_i32(p)
    while at + 5 <= n and get_u8(p + at) != 112:
        at += 1 + get_i32(p + at + 1)
    var end = at + 1 + get_i32(p + at + 1)
    var i = at + 5
    while i + 2 <= end and not (get_u8(p + i) == 114 and get_u8(p + i + 1) == 61 and get_u8(p + i - 1) == 44):
        i += 1
    return String(unsafe_from_utf8=Span(s.heard)[i + 2 : end])


def auth(kind: Int, body: StringSpan = "") -> List[UInt8]:
    """An authentication message: `R`, its kind, what goes with it."""
    var out = List[UInt8]()
    var at = begin(out, 82)
    put_i32(out, kind)
    put_bytes(out, Int(body.unsafe_ptr()), body.byte_length())
    finish(out, at)
    return out^


def auth_sasl() -> List[UInt8]:
    return auth(10, "SCRAM-SHA-256\x00\x00")


def message(kind: StringSpan, body: StringSpan = "") -> List[UInt8]:
    """A message of the server's: its type, its length, its body."""
    var out = List[UInt8]()
    var at = begin(out, Int(kind.as_bytes()[0]))
    put_bytes(out, Int(body.unsafe_ptr()), body.byte_length())
    finish(out, at)
    return out^


def announced(kind: StringSpan, length: Int) -> List[UInt8]:
    """The start of a message whose length word says `length`: its header
    and one byte."""
    var out = List[UInt8]()
    out.append(kind.as_bytes()[0])
    put_i32(out, length)
    out.append(0)
    return out^


def login() -> List[UInt8]:
    """AuthenticationOk and ReadyForQuery: a server that asks nothing."""
    var out = auth(0)
    out.extend(Span(message("Z", "I")))
    return out^


def described(columns: Int) -> List[UInt8]:
    """What a statement's Parse, Describe and Bind are answered with: its
    result has `columns` text columns."""
    var out = message("1")
    out.extend(Span(message("t", "\x00\x00")))
    var at = begin(out, 84)  # 'T'
    put_i16(out, columns)
    for i in range(columns):
        put_cstr(out, String("c", i))
        put_i32(out, 0)
        put_i16(out, 0)
        put_i32(out, 25)
        put_i16(out, -1)
        put_i32(out, -1)
        put_i16(out, 0)
    finish(out, at)
    out.extend(Span(message("2")))
    return out^


def row(cells: List[String]) -> List[UInt8]:
    """A DataRow of these cells."""
    var out = List[UInt8]()
    var at = begin(out, 68)  # 'D'
    put_i16(out, len(cells))
    for i in range(len(cells)):
        put_i32(out, cells[i].byte_length())
        put_bytes(out, Int(cells[i].unsafe_ptr()), cells[i].byte_length())
    finish(out, at)
    return out^


def complete(tag: StringSpan) -> List[UInt8]:
    var out = List[UInt8]()
    var at = begin(out, 67)  # 'C'
    put_cstr(out, tag)
    finish(out, at)
    return out^


def raw(before: StringSpan, byte: Int, after: StringSpan = "") -> List[UInt8]:
    """Text with one byte in it that text can't hold."""
    var out = List[UInt8](before.as_bytes())
    out.append(UInt8(byte))
    out.extend(after.as_bytes())
    return out^


def auth_raw(kind: Int, body: List[UInt8]) -> List[UInt8]:
    """An authentication message whose body is these bytes."""
    var out = List[UInt8]()
    var at = begin(out, 82)
    put_i32(out, kind)
    put_bytes(out, Int(body.unsafe_ptr()), len(body))
    finish(out, at)
    return out^


def error_raw(code: StringSpan, text: List[UInt8]) -> List[UInt8]:
    """An ErrorResponse: severity ERROR, this code, these bytes its
    message."""
    var out = List[UInt8]()
    var at = begin(out, 69)  # 'E'
    out.append(83)  # 'S'
    put_cstr(out, "ERROR")
    out.append(67)  # 'C'
    put_cstr(out, code)
    out.append(77)  # 'M'
    put_bytes(out, Int(text.unsafe_ptr()), len(text))
    out.append(0)
    out.append(0)
    finish(out, at)
    return out^


def is_text(s: String) -> Bool:
    return utf8_valid(Int(s.unsafe_ptr()), s.byte_length())


@no_inline
def _prepare(at: Int, i: Int):
    """A step's bytes, where they depend on what was heard."""
    var s = ScriptPtr(unsafe_from_address=at)
    if s[].steps[i] != _SAY_CONTINUE:
        return
    # A server's first message as PostgreSQL writes it: the client's nonce
    # with its own after it, a salt, and 4096 rounds.
    var one = auth(11, String("r=", _nonce(s[]), "c2VydmVyc2lkZQ==,s=c2FsdHNhbHRzYWx0c2FsdA==,i=4096"))
    var all = List[UInt8]()
    for _ in range(s[].counts[i]):
        all.extend(Span(one))
    s[].says[i] = all^


@no_inline
def _is_hear(at: Int, i: Int) -> Bool:
    return ScriptPtr(unsafe_from_address=at)[].steps[i] == _HEAR


@no_inline
def _satisfied(at: Int, i: Int) -> Bool:
    var s = ScriptPtr(unsafe_from_address=at)
    return _heard(s[], s[].kinds[i]) >= s[].counts[i]


@no_inline
def _say_ptr(at: Int, i: Int) -> Int:
    return Int(ScriptPtr(unsafe_from_address=at)[].says[i].unsafe_ptr())


@no_inline
def _say_len(at: Int, i: Int) -> Int:
    return len(ScriptPtr(unsafe_from_address=at)[].says[i])


@no_inline
def _steps(at: Int) -> Int:
    return len(ScriptPtr(unsafe_from_address=at)[].steps)


@no_inline
def _keep(at: Int, p: Int, n: Int):
    put_bytes(ScriptPtr(unsafe_from_address=at)[].heard, p, n)


@no_inline
def _gone(at: Int):
    ScriptPtr(unsafe_from_address=at)[].gone = True


__async def peer(shared: SharedListener, at: Int) -> Int:
    """Take one connection and play the script at `at` to it. A wait for
    the client ends when it has gone, and at five seconds whatever came."""
    var l = shared.attach()
    var a = __await l.accept()
    l.close()
    if not a.ok():
        return -1
    var room = List[UInt8](length=65536, fill=0)
    var buf = Int(room.unsafe_ptr())
    var i = 0
    while i < _steps(at):
        if not _is_hear(at, i):
            _prepare(at, i)
            var w = __await a.stream.write_all(_say_ptr(at, i), _say_len(at, i))
            if not w.ok():
                _gone(at)
                break
            i += 1
        elif _satisfied(at, i):
            i += 1
        else:
            var r = __await a.stream.read_until(buf, 65536, now_ns() + 5_000_000_000)
            if not r.ok() or r.n == 0:
                _gone(at)
                break
            _keep(at, buf, r.n)
    a.stream.close()
    _ = room^
    return 0


def _second_column(rows: Rows) -> String:
    """The first row's second column through each accessor, as the
    application that wrote `SELECT a, b` reads it."""
    return String(
        "null ", rows.is_null(0, 1), " text '", rows.text(0, 1), "' bytes ", len(rows.bytes(0, 1)),
        " len ", rows.cell_len(0, 1), " int ", rows.int(0, 1), " float ", rows.float(0, 1), " bool ", rows.bool(0, 1),
    )


def _last_statement(mut done: BatchRows, i: Int) -> String:
    """Statement `i`'s tag and rows, as the application that put it in the
    transaction reads them."""
    var tag = done.tag(i)
    var rows = done.take(i)
    return String("tag '", tag, "' rows ", len(rows), " columns ", rows.column_count())


@no_inline
def _ended(at: Int, var o: TaskOutcome[Rows]):
    var s = ScriptPtr(unsafe_from_address=at)
    if o.is_success():
        s[].code = 0
        var rows = o.take_value()
        s[].results = len(rows)
        if s[].read_past:
            s[].past = _second_column(rows)
    else:
        s[].code = o.error.code
        s[].message = o.error.message.copy()
        s[].state = sqlstate(o)
    if s[].first == -1:
        s[].first = s[].code


@no_inline
def _queries(at: Int) -> Int:
    return ScriptPtr(unsafe_from_address=at)[].queries


@no_inline
def _ended_batch(at: Int, var o: TaskOutcome[BatchRows]):
    var s = ScriptPtr(unsafe_from_address=at)
    if o.is_success():
        s[].code = 0
        var done = o.take_value()
        s[].results = len(done)
        if s[].read_past:
            s[].past = _last_statement(done, s[].batch - 1)
    else:
        s[].code = o.error.code
        s[].message = o.error.message.copy()
        s[].state = sqlstate(o)


@no_inline
def _batch(at: Int) -> Batch:
    var b = Batch()
    for i in range(ScriptPtr(unsafe_from_address=at)[].batch):
        b.add(String("SELECT ", i))
    return b^


comptime _Db = Pointer[Postgres, MutUntrackedOrigin]


__async def one_query(l: SharedListener, db: Int, at: Int) -> Int:
    """The peer, and the script's queries through `db` against it; done
    when both are."""
    var playing = spawn(peer(l, at))
    var i = 0
    while i < _queries(at):
        var o = __await _Db(unsafe_from_address=db)[].query("SELECT 1", now_ns() + 5_000_000_000)
        _ended(at, o^)
        i += 1
    _Db(unsafe_from_address=db)[].close()
    _ = __await playing^.join()
    return 0


__async def one_batch(l: SharedListener, db: Int, at: Int) -> Int:
    """The same, the query a transaction of the script's `batch`
    statements."""
    var playing = spawn(peer(l, at))
    var b = _batch(at)
    var o = __await _Db(unsafe_from_address=db)[].transaction(b, now_ns() + 5_000_000_000)
    _ended_batch(at, o^)
    _Db(unsafe_from_address=db)[].close()
    _ = __await playing^.join()
    return 0


def play(mut script: Script) raises:
    """Run one query (or one transaction) against a peer playing `script`."""
    var l = SharedListener.bind("127.0.0.1", 0)
    var config = PgConfig.parse(String("postgres://app:", PASSWORD, "@127.0.0.1:", l.local_port(), "/app?sslmode=disable"))
    config.max_conns = 1
    if script.max_result > 0:
        config.max_result = script.max_result
    var db = Postgres(config^)
    var rt = Runtime()
    if script.batch > 0:
        _ = rt.block_on(one_batch(l, Int(Pointer(to=db)), Int(Pointer(to=script))))
    else:
        _ = rt.block_on(one_query(l, Int(Pointer(to=db)), Int(Pointer(to=script))))
    l.close()
    _ = db  # lint: ok


# ------------------------------------------------------------ authentication


def test_a_scram_continuation_is_answered_once() raises:
    # Two continuations after the client's first message. Answering one
    # costs the client PBKDF2 (4096 rounds here, a million if the server
    # says so): the second is refused, not answered.
    var s = Script()
    s.hear_startup()
    s.say(auth_sasl())
    s.hear("p", 1)
    s.say_continuations(2)
    s.hear("p", 3)
    play(s)
    # Its first message and at most the one answer; then it left.
    assert_true(s.messages("p") <= 2, String("the client sent ", s.messages("p"), " SASL messages"))
    assert_true(s.gone)
    assert_equal(s.message, "a SCRAM continuation out of turn")
    assert_equal(s.code, ERR_PG_PROTOCOL)


def test_twenty_continuations_get_no_more_answers_than_two() raises:
    var s = Script()
    s.hear_startup()
    s.say(auth_sasl())
    s.hear("p", 1)
    s.say_continuations(20)
    s.hear("p", 21)
    play(s)
    assert_true(s.messages("p") <= 2, String("the client sent ", s.messages("p"), " SASL messages"))
    assert_equal(s.message, "a SCRAM continuation out of turn")


def test_no_password_in_the_clear_once_scram_has_begun() raises:
    var s = Script()
    s.hear_startup()
    s.say(auth_sasl())
    s.hear("p", 1)
    s.say(auth(3))  # AuthenticationCleartextPassword
    s.hear("p", 2)
    play(s)
    assert_false(s.heard_text(PASSWORD), "the password was sent in the clear")
    assert_equal(s.messages("p"), 1)
    assert_equal(s.message, "the server asks for authentication a second time")
    assert_equal(s.code, ERR_PG_PROTOCOL)


def test_no_password_in_the_clear_after_md5() raises:
    var s = Script()
    s.hear_startup()
    s.say(auth(5, "salt"))  # AuthenticationMD5Password
    s.hear("p", 1)
    s.say(auth(3))
    s.hear("p", 2)
    play(s)
    assert_false(s.heard_text(PASSWORD), "the password was sent in the clear")
    assert_equal(s.messages("p"), 1)
    assert_equal(s.message, "the server asks for authentication a second time")


def test_a_second_request_of_the_same_kind_is_refused() raises:
    var again = Script()
    again.hear_startup()
    again.say(auth_sasl())
    again.hear("p", 1)
    again.say(auth_sasl())
    again.hear("p", 2)
    play(again)
    assert_equal(again.message, "the server asks for authentication a second time")
    assert_equal(again.messages("p"), 1)
    var clear = Script()
    clear.hear_startup()
    clear.say(auth(3))
    clear.hear("p", 1)
    clear.say(auth(3))
    clear.hear("p", 2)
    play(clear)
    assert_equal(clear.message, "the server asks for authentication a second time")
    assert_equal(clear.messages("p"), 1)
    assert_true(clear.heard_text(PASSWORD))  # the once it was asked


def test_startup_ends_after_authentication_ok() raises:
    # ReadyForQuery with no AuthenticationOk before it: nothing asked, and
    # in the middle of a SCRAM exchange (after the client's first message,
    # and after its proof, with the server's own signature never sent). A
    # server that doesn't know the password could end the exchange so, and
    # the client then sent its queries to it.
    var bare = Script()
    bare.hear_startup()
    bare.say(message("Z", "I"))
    bare.hear("S")
    play(bare)
    assert_equal(bare.message, "a message from the database (90) before authentication was over")
    assert_equal(bare.code, ERR_PG_PROTOCOL)
    assert_equal(bare.messages("P"), 0)  # no query went to it
    var begun = Script()
    begun.hear_startup()
    begun.say(auth_sasl())
    begun.hear("p", 1)
    begun.say(message("Z", "I"))
    begun.hear("S")
    play(begun)
    assert_equal(begun.message, "a message from the database (90) before authentication was over")
    assert_equal(begun.messages("P"), 0)
    var proved = Script()
    proved.hear_startup()
    proved.say(auth_sasl())
    proved.hear("p", 1)
    proved.say_continuations(1)
    proved.hear("p", 2)
    proved.say(message("Z", "I"))
    proved.hear("S")
    play(proved)
    assert_equal(proved.message, "a message from the database (90) before authentication was over")
    assert_equal(proved.messages("P"), 0)
    # Nor a parameter or the key data before it, which are a session's.
    var parameter = Script()
    parameter.hear_startup()
    parameter.say(message("S", "server_version\x0016.0\x00"))
    parameter.say(login())
    parameter.hear("S")
    play(parameter)
    assert_equal(parameter.message, "a message from the database (83) before authentication was over")
    # And once it has come, no request for more.
    var after = Script()
    after.hear_startup()
    after.say(auth(0))
    after.say(auth(3))
    after.hear("p")
    play(after)
    assert_equal(after.message, "an authentication request after authentication was over")
    assert_equal(after.messages("p"), 0)  # the password wasn't sent


def test_scram_ends_in_its_turn() raises:
    # The server's signature before the client's final message, and a
    # continuation with no SCRAM begun.
    var early = Script()
    early.hear_startup()
    early.say(auth_sasl())
    early.hear("p", 1)
    early.say(auth(12, "v=AAAA"))
    early.hear("p", 2)
    play(early)
    assert_equal(early.message, "a SCRAM result out of turn")
    assert_equal(early.code, ERR_PG_PROTOCOL)
    var none = Script()
    none.hear_startup()
    none.say(auth(11, "r=abc,s=c2FsdA==,i=4096"))
    none.hear("p", 1)
    play(none)
    assert_equal(none.message, "a SCRAM continuation out of turn")
    assert_equal(none.messages("p"), 0)


# ------------------------------------------------ bytes that aren't text
#
# What the server says is bytes, and the driver reads some of it as text:
# SCRAM's messages (before anything about the server is known) and an
# error's fields. A byte slice of text that isn't UTF-8, or one that ends
# inside a character, ends the process; so before each of these was
# read by bytes, the test that plays it could only end this program
# (`Assert Error: String span starts on N which is not a codepoint
# boundary`, the test's name in the trace). One test for each place.


def test_a_scram_first_message_that_isnt_text() raises:
    # The server's nonce begins with a byte no character begins with.
    var s = Script()
    s.hear_startup()
    s.say(auth_sasl())
    s.hear("p", 1)
    s.say(auth_raw(11, raw("r=", 0x80, "abc,s=c2FsdHNhbHRzYWx0c2FsdA==,i=4096")))
    s.hear("p", 2)
    play(s)
    assert_equal(s.message, "the server's SCRAM nonce doesn't extend ours")
    assert_equal(s.code, ERR_PG_AUTH)
    assert_equal(s.messages("p"), 1)
    # And its salt, and its count.
    var salt = Script()
    salt.hear_startup()
    salt.say(auth_sasl())
    salt.hear("p", 1)
    salt.say(auth_raw(11, raw("s=", 0x80, "AAA,i=4096")))
    salt.hear("p", 2)
    play(salt)
    assert_equal(salt.code, ERR_PG_AUTH)
    assert_equal(salt.messages("p"), 1)


def test_a_scram_final_message_that_isnt_text() raises:
    # The exchange as a server plays it, and then a signature that isn't
    # base64, or text at all.
    var s = Script()
    s.hear_startup()
    s.say(auth_sasl())
    s.hear("p", 1)
    s.say_continuations(1)
    s.hear("p", 2)
    s.say(auth_raw(12, raw("v=", 0x80, "AAAA")))
    s.hear("p", 3)
    play(s)
    assert_equal(s.message, "the server's SCRAM signature is malformed")
    assert_equal(s.code, ERR_PG_AUTH)
    # The same in the error a server may send there.
    var refused = Script()
    refused.hear_startup()
    refused.say(auth_sasl())
    refused.hear("p", 1)
    refused.say_continuations(1)
    refused.hear("p", 2)
    refused.say(auth_raw(12, raw("e=", 0xBF, "other-error")))
    refused.hear("p", 3)
    play(refused)
    assert_equal(refused.code, ERR_PG_AUTH)
    assert_true(is_text(refused.message), "the failure's message isn't UTF-8")


def _failing(var error: List[UInt8], batch: Int = 0) -> Script:
    """A query (or a transaction of `batch` statements) answered with
    `error`."""
    var s = Script()
    s.batch = batch
    s.hear_startup()
    s.say(login())
    s.hear("S")
    s.say(error^)
    s.say(message("Z", "I"))
    return s^


def test_an_error_s_message_that_isnt_text() raises:
    # The message is given as text, with U+FFFD where it wasn't. (This one
    # ended nothing: the bytes were handed on as they came, for the
    # application's first slice or `lower()` to meet.)
    var s = _failing(error_raw("42601", raw("", 0x80, "x")))
    play(s)
    assert_equal(s.code, ERR_PG)
    assert_true(is_text(s.message), "the error's message isn't UTF-8")
    assert_equal(s.message, "42601 �x")
    assert_equal(s.state, "42601")


def test_the_sqlstate_of_an_error_whose_code_is_short() raises:
    # `sqlstate` takes the first five bytes. A code of three, a space, and
    # a message that begins with a two-byte character: the fifth byte is
    # in the middle of it, in text that is UTF-8 throughout.
    var s = _failing(error_raw("abc", List[UInt8]("éx".as_bytes())))
    play(s)
    assert_equal(s.code, ERR_PG)
    assert_equal(s.message, "abc éx")
    assert_equal(s.state, "")
    # A code is five digits or upper-case letters, or it isn't one.
    var four = _failing(error_raw("ABCD", List[UInt8]("éx".as_bytes())))
    play(four)
    assert_equal(four.state, "")
    var six = _failing(error_raw("42P011", List[UInt8]("éx".as_bytes())))
    play(six)
    assert_equal(six.state, "")
    var five = _failing(error_raw("42P01", List[UInt8]("éx".as_bytes())))
    play(five)
    assert_equal(five.state, "42P01")


def test_a_transaction_s_error_that_isnt_text() raises:
    # A transaction's error says which statement failed, after the code:
    # the text is cut there. No code, and a message that begins with a
    # byte no character begins with.
    var s = _failing(error_raw("", raw("", 0x80, "x")), 2)
    play(s)
    assert_equal(s.code, ERR_PG)
    assert_true(is_text(s.message), "the error's message isn't UTF-8")
    assert_equal(s.message, " statement 1 of 2: �x")
    assert_equal(s.state, "")
    # And with a code, whose SQLSTATE is read through the transaction.
    var coded = _failing(error_raw("23505", raw("duplicate ", 0xBF, "")), 2)
    play(coded)
    assert_equal(coded.message, "23505 statement 1 of 2: duplicate �")
    assert_equal(coded.state, "23505")


# --------------------------------------------------------------------- sizes

comptime TOO_LARGE = "a message from the database larger than the client's limit"


def _start(text: StringSpan) -> String:
    """The first ten bytes: enough to tell a long message by."""
    return String(text[byte = 0 : min(10, text.byte_length())])


def test_a_query_answered_as_a_server_would() raises:
    # The peer itself: a login, and a statement's answer.
    var s = Script()
    s.hear_startup()
    s.say(login())
    s.hear("S")  # the query's Sync
    s.say(described(1))
    var cells = List[String]()
    cells.append("1")
    s.say(row(cells))
    s.say(complete("SELECT 1"))
    s.say(message("Z", "I"))
    play(s)
    assert_equal(s.message, "")
    assert_equal(s.code, 0)
    assert_equal(s.results, 1)


def test_an_authentication_request_is_at_most_2000_bytes() raises:
    # One that says it is a megabyte, with nothing authenticated yet: it
    # is refused when its length is read, and no room is made for it.
    var huge = Script()
    huge.hear_startup()
    huge.say(announced("R", 1 << 20))
    huge.hear("p")
    play(huge)
    assert_equal(huge.message, TOO_LARGE)
    assert_equal(huge.code, ERR_PG_PROTOCOL)
    # libpq's bound, the length's own four bytes counted: 2000 is answered
    # (here a SASL request offering a mechanism with a very long name
    # after the one the client does), 2001 is not.
    var most = Script()
    most.hear_startup()
    most.say(auth(10, String("SCRAM-SHA-256\x00", String("X") * 1976, "\x00\x00")))
    most.hear("p")
    play(most)
    assert_equal(most.messages("p"), 1)
    var over = Script()
    over.hear_startup()
    over.say(auth(10, String("SCRAM-SHA-256\x00", String("X") * 1977, "\x00\x00")))
    over.hear("p")
    play(over)
    assert_equal(over.message, TOO_LARGE)
    assert_equal(over.messages("p"), 0)
    var negotiation = Script()
    negotiation.hear_startup()
    negotiation.say(announced("v", 2001))
    negotiation.hear("p")
    play(negotiation)
    assert_equal(negotiation.message, TOO_LARGE)


def test_a_message_before_the_session_is_ready_is_at_most_30000_bytes() raises:
    # An error of 30,000 bytes (the length's own four counted) is read...
    var fields = String("SFATAL\x00C28000\x00M")
    var text = String("m") * (30000 - 4 - fields.byte_length() - 2)
    var most = Script()
    most.hear_startup()
    most.say(message("E", String(fields, text, "\x00\x00")))
    most.hear("p")
    play(most)
    assert_equal(most.code, ERR_PG)
    assert_equal(most.message.byte_length(), 6 + text.byte_length())
    assert_equal(_start(most.message), "28000 mmmm")
    # ...and one byte more is not, nor a megabyte of a parameter after
    # the server has said the login is good.
    var over = Script()
    over.hear_startup()
    over.say(message("E", String(fields, text, "m\x00\x00")))
    over.hear("p")
    play(over)
    assert_equal(over.message.byte_length(), TOO_LARGE.byte_length())
    assert_equal(_start(over.message), _start(TOO_LARGE))
    assert_equal(over.code, ERR_PG_PROTOCOL)
    var parameter = Script()
    parameter.hear_startup()
    parameter.say(auth(0))
    parameter.say(announced("S", 1 << 20))
    parameter.hear("p")
    play(parameter)
    assert_equal(parameter.message, TOO_LARGE)


def test_a_long_notice_after_authentication_is_read() raises:
    # A server's warning as the login ends (a role's setting it can't
    # apply, say) is as long as the server makes it: 200,000 bytes here,
    # between AuthenticationOk and ReadyForQuery, and the query runs.
    var notice = String("SWARNING\x00C22023\x00M", String("w") * 200000, "\x00\x00")
    var s = Script()
    s.hear_startup()
    s.say(auth(0))
    s.say(message("N", notice))
    s.say(message("Z", "I"))
    s.hear("S")
    s.say(described(1))
    s.say(row(_cells(1)))
    s.say(complete("SELECT 1"))
    s.say(message("Z", "I"))
    play(s)
    assert_equal(s.message, "")
    assert_equal(s.code, 0)
    assert_equal(s.results, 1)
    # An error there keeps its text.
    var fatal = Script()
    fatal.hear_startup()
    fatal.say(auth(0))
    fatal.say(message("E", String("SFATAL\x00C53300\x00M", String("e") * 40000, "\x00\x00")))
    fatal.hear("p")
    play(fatal)
    assert_equal(fatal.code, ERR_PG)
    assert_equal(fatal.message.byte_length(), 6 + 40000)
    assert_equal(_start(fatal.message), "53300 eeee")
    # Before AuthenticationOk the same notice is refused, as it was...
    var early = Script()
    early.hear_startup()
    early.say(message("N", notice))
    early.say(login())
    early.hear("S")
    play(early)
    assert_equal(early.message, TOO_LARGE)
    assert_equal(early.code, ERR_PG_PROTOCOL)
    # ...and after it, what isn't a notice or an error is still short:
    # 30,000 bytes of a parameter, and not one more.
    var name = String("p") * (30000 - 4 - 2)
    var most = Script()
    most.hear_startup()
    most.say(auth(0))
    most.say(message("S", String(name, "\x00\x00")))
    most.say(message("Z", "I"))
    most.hear("S")
    most.say(described(1))
    most.say(row(_cells(1)))
    most.say(complete("SELECT 1"))
    most.say(message("Z", "I"))
    play(most)
    assert_equal(most.message, "")
    assert_equal(most.results, 1)
    var over = Script()
    over.hear_startup()
    over.say(auth(0))
    over.say(message("S", String(name, "p\x00\x00")))
    over.say(message("Z", "I"))
    over.hear("S")
    play(over)
    assert_equal(over.message, TOO_LARGE)
    # An authentication request stays at 2,000 whenever it comes.
    var again = Script()
    again.hear_startup()
    again.say(auth(0))
    again.say(announced("R", 2001))
    again.hear("p")
    play(again)
    assert_equal(again.message, TOO_LARGE)


def test_a_message_goes_by_max_result_once_the_session_is_ready() raises:
    # A megabyte past the limit on a result is the most a message may be.
    var s = Script()
    s.max_result = 65536
    s.hear_startup()
    s.say(login())
    s.hear("S")
    s.say(described(1))
    s.say(announced("D", 4 + 65536 + (1 << 20) + 1))
    s.hear("X")
    play(s)
    assert_equal(s.message, TOO_LARGE)
    assert_equal(s.code, ERR_PG_PROTOCOL)


def test_a_transaction_takes_a_result_for_each_statement() raises:
    # Two statements answered with two results...
    var two = Script()
    two.batch = 2
    two.hear_startup()
    two.say(login())
    two.hear("S")
    for _ in range(2):
        two.say(message("1"))
        two.say(message("2"))
        two.say(message("n"))
        two.say(complete("SELECT 0"))
    two.say(message("Z", "I"))
    play(two)
    assert_equal(two.message, "")
    assert_equal(two.results, 2)
    # ...and with ten, each of which used to be kept.
    var ten = Script()
    ten.batch = 2
    ten.hear_startup()
    ten.say(login())
    ten.hear("S")
    for _ in range(5):
        ten.say(complete("SELECT 0"))
        ten.say(message("I"))
    ten.say(message("Z", "I"))
    play(ten)
    assert_equal(ten.message, "more results from the database than the transaction has statements")
    assert_equal(ten.code, ERR_PG_PROTOCOL)
    assert_equal(ten.results, -1)


comptime FEWER = "fewer results from the database than the transaction has statements"


def _answered(statements: Int, results: Int) -> Script:
    """A transaction of `statements` that the server ends, with no error,
    after `results` of them."""
    var s = Script()
    s.batch = statements
    s.read_past = True
    s.hear_startup()
    s.say(login())
    s.hear("S")
    for _ in range(results):
        s.say(message("1"))
        s.say(message("2"))
        s.say(message("n"))
        s.say(complete("UPDATE 1"))
    s.say(message("Z", "I"))
    return s^


def test_a_transaction_answered_with_fewer_results_fails() raises:
    # The application reads the result of each statement it put in the
    # transaction. (Before the results were counted when the transaction
    # ended, the transaction was a success with one result of two, and
    # reading the second ended the process: an index past the results'
    # end.)
    var whole = _answered(2, 2)
    play(whole)
    assert_equal(whole.message, "")
    assert_equal(whole.results, 2)
    assert_equal(whole.past, "tag 'UPDATE 1' rows 0 columns 0")
    var short = _answered(2, 1)
    play(short)
    assert_equal(short.message, FEWER)
    assert_equal(short.code, ERR_PG_PROTOCOL)
    assert_equal(short.results, -1)
    assert_equal(short.past, "")
    var none = _answered(2, 0)
    play(none)
    assert_equal(none.message, FEWER)
    assert_equal(none.results, -1)
    var one = _answered(1, 0)
    play(one)
    assert_equal(one.message, FEWER)
    # A statement left unfinished: described, a row, and no end to it.
    var cut = Script()
    cut.batch = 2
    cut.read_past = True
    cut.hear_startup()
    cut.say(login())
    cut.hear("S")
    cut.say(complete("UPDATE 1"))
    cut.say(described(1))
    cut.say(row(_cells(1)))
    cut.say(message("Z", "I"))
    play(cut)
    assert_equal(cut.message, FEWER)
    assert_equal(cut.results, -1)


def test_a_result_the_transaction_doesnt_have_is_empty() raises:
    # Whatever index the application asks for: no tag, no rows.
    var done = BatchRows()
    assert_equal(len(done), 0)
    assert_equal(_last_statement(done, 0), "tag '' rows 0 columns 0")
    assert_equal(_last_statement(done, -1), "tag '' rows 0 columns 0")
    var r = Rows()
    r.tag = "UPDATE 3"
    done.results.append(r^)
    assert_equal(done.tag(0), "UPDATE 3")
    assert_equal(_last_statement(done, 1), "tag '' rows 0 columns 0")
    assert_equal(_last_statement(done, 1 << 40), "tag '' rows 0 columns 0")
    assert_equal(len(done), 1)
    assert_equal(done.take(0).affected(), 3)
    assert_equal(len(done), 1)
    assert_equal(done.tag(0), "")


# ---------------------------------------------------------------------- rows

comptime BAD_ROW = "a malformed row from the database"


def _cells(n: Int) -> List[String]:
    var cells = List[String]()
    for i in range(n):
        cells.append(String("v", i))
    return cells^


def _answer(columns: Int, cells: Int) -> Script:
    """A query whose result is described with `columns` columns and whose
    one row has `cells`."""
    var s = Script()
    s.hear_startup()
    s.say(login())
    s.hear("S")
    s.say(described(columns))
    s.say(row(_cells(cells)))
    s.say(complete("SELECT 1"))
    s.say(message("Z", "I"))
    return s^


def test_a_row_has_the_columns_its_description_gave() raises:
    var good = _answer(2, 2)
    play(good)
    assert_equal(good.message, "")
    assert_equal(good.results, 1)
    # One column where two were described: the application's
    # `rows.text(0, 1)` would be past the row's end. And three, and none.
    var short = _answer(2, 1)
    play(short)
    assert_equal(short.message, BAD_ROW)
    assert_equal(short.code, ERR_PG_PROTOCOL)
    assert_equal(short.results, -1)
    var long = _answer(2, 3)
    play(long)
    assert_equal(long.message, BAD_ROW)
    var empty = _answer(2, 0)
    play(empty)
    assert_equal(empty.message, BAD_ROW)


def test_a_prepared_statement_s_rows_go_by_the_description_kept() raises:
    # The statement runs twice on one connection. The second time it is
    # only bound and executed, so no description comes with its rows: the
    # one from when it was prepared still says two columns.
    var s = _answer(2, 2)
    s.queries = 2
    s.hear("S", 2)
    s.say(message("2"))
    s.say(row(_cells(1)))
    s.say(complete("SELECT 1"))
    s.say(message("Z", "I"))
    play(s)
    assert_equal(s.first, 0)
    assert_equal(s.messages("P"), 1)  # parsed once: the second was the kept one
    assert_equal(s.message, BAD_ROW)
    assert_equal(s.code, ERR_PG_PROTOCOL)


def test_a_transaction_s_rows_go_by_each_statement_s_description() raises:
    var s = Script()
    s.batch = 2
    s.hear_startup()
    s.say(login())
    s.hear("S")
    s.say(described(1))
    s.say(row(_cells(1)))
    s.say(complete("SELECT 1"))
    s.say(described(3))
    s.say(row(_cells(2)))
    s.say(complete("SELECT 1"))
    s.say(message("Z", "I"))
    play(s)
    assert_equal(s.message, BAD_ROW)
    assert_equal(s.code, ERR_PG_PROTOCOL)


def _result(var answer: List[UInt8]) -> Script:
    """A query answered with `answer`, then ReadyForQuery."""
    var s = Script()
    s.hear_startup()
    s.say(login())
    s.hear("S")
    s.say(answer^)
    s.say(message("Z", "I"))
    return s^


def _then(var a: List[UInt8], b: List[UInt8]) -> List[UInt8]:
    a.extend(Span(b))
    return a^


def test_a_row_comes_after_its_one_description() raises:
    # No description at all, then a row.
    var none = message("1")
    none = _then(none^, message("2"))
    none = _then(none^, row(_cells(1)))
    none = _then(none^, complete("SELECT 1"))
    var undescribed = _result(none^)
    play(undescribed)
    assert_equal(undescribed.message, BAD_ROW)
    assert_equal(undescribed.code, ERR_PG_PROTOCOL)
    # NoData, which says the statement returns no rows, then a row.
    var nodata = message("1")
    nodata = _then(nodata^, message("n"))
    nodata = _then(nodata^, message("2"))
    nodata = _then(nodata^, row(_cells(1)))
    nodata = _then(nodata^, complete("SELECT 1"))
    var after_nodata = _result(nodata^)
    play(after_nodata)
    assert_equal(after_nodata.message, BAD_ROW)
    assert_equal(after_nodata.code, ERR_PG_PROTOCOL)
    # Two columns described, then one, then a row of one.
    var twice = described(2)
    twice = _then(twice^, described(1))
    twice = _then(twice^, row(_cells(1)))
    twice = _then(twice^, complete("SELECT 1"))
    var replaced = _result(twice^)
    play(replaced)
    assert_equal(replaced.message, BAD_ROW)
    assert_equal(replaced.code, ERR_PG_PROTOCOL)
    # A row of two, then a description of one and a row of one.
    var mid = described(2)
    mid = _then(mid^, row(_cells(2)))
    mid = _then(mid^, described(1))
    mid = _then(mid^, row(_cells(1)))
    mid = _then(mid^, complete("SELECT 2"))
    var changed = _result(mid^)
    play(changed)
    assert_equal(changed.message, BAD_ROW)
    # A description that counts more columns than it has room for.
    var claims = message("1")
    var at = begin(claims, 84)  # 'T'
    put_i16(claims, 32767)
    finish(claims, at)
    claims = _then(claims^, message("2"))
    claims = _then(claims^, complete("SELECT 0"))
    var counted = _result(claims^)
    play(counted)
    assert_equal(counted.message, BAD_ROW)


comptime NOT_THERE = "null True text '' bytes 0 len 0 int 0 float 0.0 bool False"


def test_a_column_the_result_doesnt_have_reads_as_null() raises:
    # The application selected two columns and reads the second. What the
    # server describes and sends agree with each other, and have fewer.
    # (Before the accessors checked, each of these ended the process: an
    # index past the cells' end.)
    var there = _answer(2, 2)
    there.read_past = True
    play(there)
    assert_equal(there.past, "null False text 'v1' bytes 2 len 2 int 0 float 0.0 bool False")
    var one = _answer(1, 1)
    one.read_past = True
    play(one)
    assert_equal(one.message, "")
    assert_equal(one.results, 1)
    assert_equal(one.past, NOT_THERE)
    var zero = _answer(0, 0)
    zero.read_past = True
    play(zero)
    assert_equal(zero.results, 1)
    assert_equal(zero.past, NOT_THERE)
    # Two rows of one column: the first row's second column is not the
    # second row's first.
    var two = described(1)
    two = _then(two^, row(_cells(1)))
    two = _then(two^, row(_cells(1)))
    two = _then(two^, complete("SELECT 2"))
    var rows = _result(two^)
    rows.read_past = True
    play(rows)
    assert_equal(rows.results, 2)
    assert_equal(rows.past, NOT_THERE)
    # And no rows at all.
    var empty = described(2)
    empty = _then(empty^, complete("SELECT 0"))
    var nothing = _result(empty^)
    nothing.read_past = True
    play(nothing)
    assert_equal(nothing.results, 0)
    assert_equal(nothing.past, NOT_THERE)


# ------------------------------------------------------------------ the pool

comptime FAR_NS = 3_600_000_000_000
"""Longer than any wait of the client's: the peer's own waits never end
one of these tests."""


struct Crowd(Movable):
    """A peer for every connection that comes: what it does with each, and
    what it and the test's task saw."""

    var refuse: Int
    """The first this many are refused when they start: FATAL, `code`."""
    var code: String
    var stray: Int
    """A ReadyForQuery nothing asked for: 1 after each login, 2 after each
    query's answer. The client ends a connection that says one."""
    var most: Int
    """Connections past this many are taken and told nothing."""
    var heard: List[List[UInt8]]
    """What each connection's client sent."""
    var says: List[List[UInt8]]
    """What each is being told now."""
    var stage: List[Int]
    """0: its startup message is due; 1: logged in; 2: nothing more."""
    var answered: List[Int]
    """The queries each has answered."""
    var notes: List[Int]
    """What the test's task wrote down, in order."""

    def __init__(out self):
        self.refuse = 0
        self.code = String("53300")
        self.stray = 0
        self.most = 1000
        self.heard = List[List[UInt8]]()
        self.says = List[List[UInt8]]()
        self.stage = List[Int]()
        self.answered = List[Int]()
        self.notes = List[Int]()

    def came(self) -> Int:
        """The connections taken."""
        return len(self.heard)

    def noted(self) -> String:
        var out = String()
        for i in range(len(self.notes)):
            out += String(" " if i > 0 else "", self.notes[i])
        return out^


comptime CrowdPtr = Pointer[Crowd, MutUntrackedOrigin]


@no_inline
def _crowd_came(at: Int) -> Int:
    """Another connection: its number, from 0."""
    var c = CrowdPtr(unsafe_from_address=at)
    c[].heard.append(List[UInt8]())
    c[].says.append(List[UInt8]())
    c[].stage.append(0)
    c[].answered.append(0)
    return len(c[].heard) - 1


@no_inline
def _crowd_keep(at: Int, k: Int, p: Int, n: Int):
    put_bytes(CrowdPtr(unsafe_from_address=at)[].heard[k], p, n)


@no_inline
def _crowd_due(at: Int, k: Int) -> Int:
    """What connection `k` is to be told now, made ready in `says[k]`: its
    length, 0 for nothing yet."""
    var c = CrowdPtr(unsafe_from_address=at)
    var say = List[UInt8]()
    if c[].stage[k] == 0:
        if _heard_in(c[].heard[k], 0) == 0:
            return 0
        if k >= c[].most:
            c[].stage[k] = 2
        elif k < c[].refuse:
            say = message("E", String("SFATAL\x00C", c[].code, "\x00Mnot now\x00\x00"))
            c[].stage[k] = 2
        else:
            say = login()
            if c[].stray == 1:
                say.extend(Span(message("Z", "I")))
            c[].stage[k] = 1
    elif c[].stage[k] == 1:
        # Each Sync is a query: one row, as a server would answer it.
        var asked = _heard_in(c[].heard[k], 83)
        while c[].answered[k] < asked:
            say.extend(Span(described(1)))
            var cells = List[String]()
            cells.append("1")
            say.extend(Span(row(cells)))
            say.extend(Span(complete("SELECT 1")))
            say.extend(Span(message("Z", "I")))
            if c[].stray == 2:
                say.extend(Span(message("Z", "I")))
            c[].answered[k] += 1
    var n = len(say)
    c[].says[k] = say^
    return n


@no_inline
def _crowd_say(at: Int, k: Int) -> Int:
    return Int(CrowdPtr(unsafe_from_address=at)[].says[k].unsafe_ptr())


@no_inline
def _note(at: Int, value: Int):
    CrowdPtr(unsafe_from_address=at)[].notes.append(value)


__async def crowd_serve(stream: TcpStream, at: Int, k: Int) -> Int:
    """One connection of the crowd's, until its client has gone."""
    var room = List[UInt8](length=65536, fill=0)
    var buf = Int(room.unsafe_ptr())
    while True:
        var n = _crowd_due(at, k)
        if n > 0:
            var w = __await stream.write_all(_crowd_say(at, k), n)
            if not w.ok():
                break
            continue
        var r = __await stream.read_until(buf, 65536, now_ns() + FAR_NS)
        if not r.ok() or r.n == 0:
            break
        _crowd_keep(at, k, buf, r.n)
    stream.close()
    _ = room^
    return 0


__async def crowd(shared: SharedListener, at: Int) -> Int:
    """Take connections until cancelled, each served by a task of its own."""
    var l = shared.attach()
    while True:
        var a = __await l.accept()
        if not a.ok():
            break
        spawn(crowd_serve(a.stream, at, _crowd_came(at))).detach()
    l.close()
    return 0


__async def ask(db: Int, at: Int) -> Int:
    """One query; how it ended goes in the notes (0: with rows)."""
    var o = __await _Db(unsafe_from_address=db)[].query("SELECT 1", now_ns() + 5_000_000_000)
    _note(at, 0 if o.is_success() else o.error.code)
    return 0


__async def three_at_once(db: Int, at: Int) -> Int:
    """Three queries outstanding together: a pool with room opens a
    connection for each that finds the others busy."""
    var a = spawn(ask(db, at))
    var b = spawn(ask(db, at))
    var c = spawn(ask(db, at))
    _ = __await a^.join()
    _ = __await b^.join()
    _ = __await c^.join()
    return 0


__async def refused_then_room(l: SharedListener, db: Int, at: Int) -> Int:
    var taking = spawn(crowd(l, at))
    _ = __await ask(db, at)  # the connection the server refuses
    _note(at, _Db(unsafe_from_address=db)[].limit())
    _ = __await three_at_once(db, at)
    _note(at, _Db(unsafe_from_address=db)[].connections())
    # The refusal's time, but for a millisecond: it still holds.
    _ = __await sleep_ns(LIMIT_HOLD_NS - 1_000_000)
    _note(at, _Db(unsafe_from_address=db)[].limit())
    _ = __await three_at_once(db, at)
    _note(at, _Db(unsafe_from_address=db)[].connections())
    # Over: the configuration's cap again.
    _ = __await sleep_ns(1_000_000)
    _note(at, _Db(unsafe_from_address=db)[].limit())
    _ = __await three_at_once(db, at)
    _note(at, _Db(unsafe_from_address=db)[].connections())
    _Db(unsafe_from_address=db)[].close()
    taking.cancel()
    _ = __await taking^.join()
    return 0


def test_a_refusal_for_want_of_slots_lowers_the_cap_for_a_while() raises:
    # The first connection is refused with 53300 before anything is
    # authenticated: the worker keeps to what it has open (one connection
    # at least) for LIMIT_HOLD_NS, and then `max_conns` is its cap again.
    # Kept for good, one such message, from whoever answered at the
    # database's address or from a server full for a moment, left the
    # worker with one connection until the process ended. The clock is
    # the test's: it moves when every task waits.
    var seen = Crowd()
    seen.refuse = 1
    var l = SharedListener.bind("127.0.0.1", 0)
    var config = PgConfig.parse(String("postgres://app:", PASSWORD, "@127.0.0.1:", l.local_port(), "/app?sslmode=disable"))
    config.max_conns = 4
    var db = Postgres(config^)
    assert_equal(db.limit(), 4)
    var rt = Runtime(manual_clock=True)
    _ = rt.block_on(refused_then_room(l, Int(Pointer(to=db)), Int(Pointer(to=seen))))
    l.close()
    _ = db  # lint: ok
    # The refused query (ERR_PG); a cap of 1; three queries answered, on
    # one connection; the same a millisecond before the time is over;
    # then a cap of 4, three answered, and three connections: the one
    # there was, and one for each query that found it busy.
    assert_equal(seen.noted(), String(ERR_PG, " 1 0 0 0 1 1 0 0 0 1 4 0 0 0 3"))
    # In all: the one refused, the one the lower cap allowed, two more.
    assert_equal(seen.came(), 4)


__async def one_after_another(l: SharedListener, db: Int, at: Int, queries: Int, deadline_ns: Int) -> Int:
    """This many queries, each begun when the one before has ended, each
    with `deadline_ns` to end in: how each ended, then the connections the
    peer has taken and the milliseconds gone on the clock."""
    var taking = spawn(crowd(l, at))
    var began = now_ns()
    var i = 0
    while i < queries:
        var o = __await _Db(unsafe_from_address=db)[].query("SELECT 1", now_ns() + deadline_ns)
        _note(at, 0 if o.is_success() else o.error.code)
        i += 1
    _note(at, CrowdPtr(unsafe_from_address=at)[].came())
    _note(at, (now_ns() - began) // 1_000_000)
    _Db(unsafe_from_address=db)[].close()
    taking.cancel()
    _ = __await taking^.join()
    return 0


def crowded(mut seen: Crowd, queries: Int, deadline_ns: Int) raises:
    """Run the queries, one worker and its pool, against a peer doing what
    `seen` says, on a clock that moves when every task waits."""
    var l = SharedListener.bind("127.0.0.1", 0)
    var config = PgConfig.parse(String("postgres://app:", PASSWORD, "@127.0.0.1:", l.local_port(), "/app?sslmode=disable"))
    config.max_conns = 4
    var db = Postgres(config^)
    var rt = Runtime(manual_clock=True)
    _ = rt.block_on(one_after_another(l, Int(Pointer(to=db)), Int(Pointer(to=seen)), queries, deadline_ns))
    l.close()
    _ = db  # lint: ok


def test_a_connection_lost_is_replaced_at_once() raises:
    # Every connection answers one query and then says what ends it (a
    # server that restarts between queries, or closes what is idle). Each
    # query finds the pool empty and has a new connection at once: five
    # queries, five connections, and no time gone, since each connection
    # answered before it was lost.
    var seen = Crowd()
    seen.stray = 2
    crowded(seen, 5, 2_000_000_000)
    assert_equal(seen.noted(), "0 0 0 0 0 5 0")


def test_a_connection_that_dies_ready_is_replaced_after_a_wait() raises:
    # Every connection logs in and at once says what ends it, with the
    # query still to send: the query goes to a new connection, which does
    # the same. One after another as fast as the peer answered, that was
    # as many connections as fit in the query's deadline. The second is
    # made at once, the third 100 ms after the second failed, then 200,
    # 400 and 800 ms: six in the query's two seconds (the seventh would
    # begin at 3.1 s), and the deadline ends the query. The peer stops
    # answering at forty, so that the count is one without the waits too.
    var seen = Crowd()
    seen.stray = 1
    seen.most = 40
    crowded(seen, 1, 2_000_000_000)
    assert_equal(seen.noted(), String(ERR_TIMED_OUT, " 6 2000"))


def test_a_server_that_refuses_is_asked_again_after_a_wait() raises:
    # A server that is starting up refuses every connection (57P03). Each
    # query fails with what the server said. The first two connect at
    # once; the third waits 100 ms, the fourth 200, the fifth 400: five
    # connections for five queries, in 700 ms of the clock.
    var seen = Crowd()
    seen.refuse = 1000
    seen.code = String("57P03")
    crowded(seen, 5, 2_000_000_000)
    assert_equal(seen.noted(), String(ERR_PG, " ", ERR_PG, " ", ERR_PG, " ", ERR_PG, " ", ERR_PG, " 5 700"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
