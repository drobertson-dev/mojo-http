# The PostgreSQL driver's pieces that don't need a server
# (mojo_http/pg/): its messages as bytes, error fields, rows and their
# conversions, parameters, the URL form of a config, the password
# exchanges (SCRAM against RFC 7677's example, md5 against Python's), and
# a listener's inbox: what it holds while its oldest are dropped. A NUL
# in what goes into the startup message.

from std.testing import assert_equal, assert_false, assert_raises, assert_true, TestSuite

from mojo_http.pg.auth import Scram, b64_decode, b64_encode, md5_password
from mojo_http.client.link import address_is_local
from mojo_http.net.tcp import IPV6
from mojo_http.pg.client import (
    _Listen,
    _listen_pop,
    _listen_push,
    SSL_ALLOW,
    SSL_DEFAULT,
    SSL_DISABLE,
    SSL_PREFER,
    SSL_REQUIRE,
    SSL_VERIFY_CA,
    SSL_VERIFY_FULL,
    PgConfig,
    Postgres,
    effective_sslmode,
)
from mojo_http.platform.socket import Ipv6, parse_ipv4, parse_ipv6
from mojo_http.pg.rows import Params, Rows
from mojo_http.pg.wire import (
    get_i16,
    get_i32,
    message_header,
    parse_error,
    put_bind,
    put_cstr,
    put_execute,
    put_i32,
    put_parse,
    put_ssl_request,
    put_startup,
    put_sync,
)


def _hex(b: List[UInt8]) -> String:
    var digits = "0123456789abcdef"
    var s = String()
    for i in range(len(b)):
        s += digits[byte = Int(b[i] >> 4) : Int(b[i] >> 4) + 1]
        s += digits[byte = Int(b[i] & 15) : Int(b[i] & 15) + 1]
    return s^


def test_startup_bytes() raises:
    var out = List[UInt8]()
    put_startup(out, "bench", "benchmark", "app")
    var p = Int(out.unsafe_ptr())
    assert_equal(get_i32(p), len(out))
    assert_equal(get_i32(p + 4), 196608)
    var body = String(unsafe_from_utf8=Span(out)[8:])
    assert_equal(body, "user\x00bench\x00database\x00benchmark\x00application_name\x00app\x00client_encoding\x00UTF8\x00\x00")
    _ = out^


def test_ssl_request_bytes() raises:
    var out = List[UInt8]()
    put_ssl_request(out)
    assert_equal(_hex(out), "0000000804d2162f")  # length 8, code 1234.5679
    _ = out^


def test_parameters_as_text() raises:
    var params = Params()
    params.add_float(2.5)
    params.add_bool(True)
    params.add_bool(False)
    params.add_int(-7)
    assert_equal(len(params), 4)
    assert_equal(String(unsafe_from_utf8=Span(params.data)), "2.5tf-7")
    assert_equal(params.lens[0], 3)
    assert_equal(params.lens[1], 1)
    assert_equal(params.lens[2], 1)
    assert_equal(params.lens[3], 2)


def test_extended_query_bytes() raises:
    var out = List[UInt8]()
    put_parse(out, "s1", "SELECT $1")
    assert_equal(_hex(out), "500000001373310053454c454354202431000000")
    out.clear()
    var params = Params()
    params.add_int(42)
    params.add_null()
    params.add_text("hé")
    put_bind(out, "s1", params.data, params.lens)
    # B, length, "" portal, "s1", 0 formats, 3 params: "42", NULL, "hé", 0 result formats.
    assert_equal(_hex(out), "420000001f0073310000000003000000023432ffffffff0000000368c3a90000")
    out.clear()
    put_execute(out)
    put_sync(out)
    assert_equal(_hex(out), "450000000900000000005300000004")
    _ = out^


def test_header_and_error_fields() raises:
    var msg = List[UInt8]()
    msg.append(69)  # 'E'
    var fields = String("SERROR\x00VERROR\x00C42P01\x00Mrelation \"nope\" does not exist\x00Hcheck the name\x00\x00")
    var n = fields.byte_length() + 4
    msg.append(UInt8(n >> 24))
    msg.append(UInt8((n >> 16) & 255))
    msg.append(UInt8((n >> 8) & 255))
    msg.append(UInt8(n & 255))
    msg.extend(fields.as_bytes())
    var t = 0
    var length = 0
    assert_false(message_header(Int(msg.unsafe_ptr()), 4, t, length))
    assert_true(message_header(Int(msg.unsafe_ptr()), len(msg), t, length))
    assert_equal(t, 69)
    assert_equal(length, fields.byte_length())
    var e = parse_error(Int(msg.unsafe_ptr()) + 5, length)
    assert_equal(e.severity, "ERROR")
    assert_equal(e.code, "42P01")
    assert_equal(e.message, "relation \"nope\" does not exist")
    assert_equal(e.text(), "42P01 relation \"nope\" does not exist hint: check the name")
    assert_false(e.is_fatal())
    _ = msg^


def _row(cells: List[String], null_at: Int) -> List[UInt8]:
    var out = List[UInt8]()
    out.append(0)
    out.append(UInt8(len(cells)))
    for i in range(len(cells)):
        if i == null_at:
            for _ in range(4):
                out.append(255)
            continue
        var n = cells[i].byte_length()
        out.append(0)
        out.append(0)
        out.append(UInt8(n >> 8))
        out.append(UInt8(n & 255))
        out.extend(cells[i].as_bytes())
    return out^


def test_rows() raises:
    var rows = Rows()
    var a = _row(["7", "Alpha Widget", "t", "-12", "2.5", "[\"a\", \"b\"]"], -1)
    var b = _row(["8", "", "f", "x", "nan", ""], 5)
    assert_true(rows.add_row(Int(a.unsafe_ptr()), len(a)))
    assert_true(rows.add_row(Int(b.unsafe_ptr()), len(b)))
    _ = a^
    _ = b^
    assert_equal(len(rows), 2)
    assert_equal(rows.columns, 6)
    assert_equal(rows.int(0, 0), 7)
    assert_equal(rows.text(0, 1), "Alpha Widget")
    assert_true(rows.bool(0, 2))
    assert_false(rows.bool(1, 2))
    assert_equal(rows.int(0, 3), -12)
    assert_equal(rows.int(1, 3), 0)  # not an integer
    assert_equal(rows.float(0, 4), 2.5)
    assert_equal(rows.text(0, 5), "[\"a\", \"b\"]")
    assert_true(rows.is_null(1, 5))
    assert_false(rows.is_null(1, 1))
    assert_equal(rows.text(1, 1), "")
    # A row with another column count is refused.
    var c = _row(["1"], -1)
    assert_false(rows.add_row(Int(c.unsafe_ptr()), len(c)))
    _ = c^
    rows.tag = "SELECT 2"
    assert_equal(rows.affected(), 2)
    rows.tag = "INSERT 0 15"
    assert_equal(rows.affected(), 15)
    rows.tag = "BEGIN"
    assert_equal(rows.affected(), 0)


def test_rows_refuse_a_row_whole_and_grow() raises:
    # A row found malformed part-way (its second cell claims more bytes
    # than came) leaves the rows as they were, and the rows after it are
    # stored as if it had not come. Then thousands of rows of many sizes:
    # the storage grows under them and every cell still reads back, with
    # room asked for ahead (`expect`) or not.
    for ahead in [0, 1]:
        var rows = Rows()
        if ahead == 1:
            rows.expect(50_000, 1_000)
        var a = _row(["1", "one"], -1)
        assert_true(rows.add_row(Int(a.unsafe_ptr()), len(a)))
        var held = rows.size()
        var bad = _row(["2", "two"], -1)
        assert_false(rows.add_row(Int(bad.unsafe_ptr()), len(bad) - 2))
        assert_false(rows.add_row(Int(bad.unsafe_ptr()), 5))  # cut inside the first cell's length
        assert_false(rows.add_row(Int(bad.unsafe_ptr()), 1))
        assert_equal(len(rows), 1)
        assert_equal(rows.size(), held)
        assert_equal(len(rows.cells), 4)
        _ = a^
        _ = bad^
        for i in range(3000):
            var text = String()
            for _ in range(i % 97):
                text += "x"
            text += String(i)
            var r = _row([String(i), text], -1 if i % 5 != 0 else 1)
            assert_true(rows.add_row(Int(r.unsafe_ptr()), len(r)))
            _ = r^
        assert_equal(len(rows), 3001)
        assert_equal(rows.text(0, 1), "one")
        for i in range(3000):
            assert_equal(rows.int(i + 1, 0), i)
            if i % 5 == 0:
                assert_true(rows.is_null(i + 1, 1))
                assert_equal(rows.text(i + 1, 1), "")
            else:
                assert_equal(rows.cell_len(i + 1, 1), i % 97 + String(i).byte_length())
                assert_true(rows.text(i + 1, 1).endswith(String(i)))
        # Cells the result doesn't have read as NULL.
        assert_true(rows.is_null(3001, 0))
        assert_true(rows.is_null(0, 2))
        assert_equal(rows.int(-1, 0), 0)
        assert_equal(rows.text(5000, 1), "")


def test_row_description() raises:
    var rows = Rows()
    # Two fields: "id" int4, "name" text.
    var d = List[UInt8]()
    d.append(0)
    d.append(2)
    var names = ["id", "name"]
    var types = [23, 25]
    for i in range(2):
        d.extend(names[i].as_bytes())
        d.append(0)
        for _ in range(6):
            d.append(0)
        d.append(0)
        d.append(0)
        d.append(0)
        d.append(UInt8(types[i]))
        for _ in range(8):
            d.append(0)
    rows.desc = d^
    assert_equal(rows.column_count(), 2)
    assert_equal(rows.column_name(1), "name")
    assert_equal(rows.column_type(0), 23)
    assert_equal(rows.column_type(1), 25)
    assert_equal(rows.column("name"), 1)
    assert_equal(rows.column("nope"), -1)
    assert_equal(rows.column("id"), 0)
    assert_equal(rows.column("nam"), -1)
    assert_equal(rows.column("names"), -1)
    assert_equal(rows.column(""), -1)
    assert_equal(Rows().column("id"), -1)


def _described(columns: Int, name: Int) -> Rows:
    """A result described with `columns` columns whose names are `name`
    bytes long, each its own."""
    var d = List[UInt8]()
    d.append(UInt8(columns >> 8))
    d.append(UInt8(columns & 255))
    for i in range(columns):
        var digits = String(i)
        for _ in range(name - digits.byte_length()):
            d.append(99)  # 'c'
        d.extend(digits.as_bytes())
        for _ in range(19):
            d.append(0)
    var rows = Rows()
    rows.desc = d^
    return rows^


def test_a_column_is_found_in_one_pass_over_the_description() raises:
    # What a lookup reads of the description, counted: no more than the
    # description, however many columns it has. (Each name used to be
    # found from the description's start: for 2,000 columns of 50 bytes,
    # 100 MB read to find the last or to find none, where the description
    # is 138,002 bytes.)
    for columns in [1, 20, 2000]:
        var rows = _described(columns, 50)
        assert_equal(len(rows.desc), 2 + 69 * columns)
        var last = String("c" * (50 - String(columns - 1).byte_length()), columns - 1)
        assert_equal(rows.column_name(columns - 1), last)
        var read = 0
        assert_equal(rows._find(last, read), columns - 1)
        assert_equal(read, 51 * columns)
        read = 0
        assert_equal(rows._find("no_such_column", read), -1)
        assert_equal(read, 51 * columns)
        assert_true(read <= len(rows.desc))
        read = 0
        assert_equal(rows._find(rows.column_name(0), read), 0)
        assert_equal(read, 51)
    # A description cut short of the columns it counts (the client refuses
    # one, so only a `Rows` made by hand has it): the pass ends with it.
    var cut = _described(4, 5)
    cut.desc.resize(2 + 24 + 3, 0)
    var read = 0
    assert_equal(cut._find("cccc1", read), -1)
    assert_equal(read, 6 + 4)
    assert_equal(cut.column("cccc0"), 0)


def test_config_urls() raises:
    var c = PgConfig.parse("postgres://bench:bench@localhost:5432/benchmark")
    assert_equal(c.user, "bench")
    assert_equal(c.password, "bench")
    assert_equal(c.host, "localhost")
    assert_equal(c.port, 5432)
    assert_equal(c.database, "benchmark")
    var d = PgConfig.parse("postgresql://us%40er:p%3Ass@[::1]:6543/db%20x?application_name=svc&connect_timeout=3")
    assert_equal(d.user, "us@er")
    assert_equal(d.password, "p:ss")
    assert_equal(d.host, "::1")
    assert_equal(d.port, 6543)
    assert_equal(d.database, "db x")
    assert_equal(d.application, "svc")
    assert_equal(d.connect_timeout_ms, 3000)
    var e = PgConfig.parse("postgres://alice@db.internal")
    assert_equal(e.port, 5432)
    assert_equal(e.database, "alice")
    with assert_raises():
        _ = PgConfig.parse("mysql://x@y/z")
    assert_equal(e.sslmode, SSL_DEFAULT)  # none given: by where the database is
    var f = PgConfig.parse("postgres://x@y/z?sslmode=verify-full&sslrootcert=/etc/ca.pem")
    assert_equal(f.sslmode, SSL_VERIFY_FULL)
    assert_equal(f.sslrootcert, "/etc/ca.pem")
    var g = PgConfig.parse("postgres://x@y/z?sslmode=require&sslcert=/etc/client.pem&sslkey=/etc/client.key")
    assert_equal(g.sslcert, "/etc/client.pem")
    assert_equal(g.sslkey, "/etc/client.key")
    assert_equal(f.sslcert, "")
    assert_equal(PgConfig.parse("postgres://x@y/z?sslmode=disable").sslmode, SSL_DISABLE)
    assert_equal(PgConfig.parse("postgres://x@y/z?sslmode=require").sslmode, SSL_REQUIRE)
    with assert_raises():
        _ = PgConfig.parse("postgres://x@y/z?sslmode=sometimes")
    with assert_raises():
        _ = PgConfig.parse("postgres://localhost/z")
    with assert_raises():
        _ = PgConfig.parse("postgres://x@y:99999/z")


def test_the_mode_with_none_given() raises:
    """With no sslmode, a database on another machine is verified
    (verify-full) and one on this machine is as libpq's `prefer`. A mode
    that is given is the mode, wherever the database is."""
    assert_equal(effective_sslmode(SSL_DEFAULT, False), SSL_VERIFY_FULL)
    assert_equal(effective_sslmode(SSL_DEFAULT, True), SSL_PREFER)
    for mode in [SSL_DISABLE, SSL_ALLOW, SSL_PREFER, SSL_REQUIRE, SSL_VERIFY_CA, SSL_VERIFY_FULL]:
        assert_equal(effective_sslmode(mode, False), mode)
        assert_equal(effective_sslmode(mode, True), mode)
    assert_equal(PgConfig().sslmode, SSL_DEFAULT)
    assert_equal(PgConfig.parse("postgres://x@y/z?sslmode=prefer").sslmode, SSL_PREFER)


def _v4_is_local(text: StringSpan) -> Bool:
    return address_is_local(parse_ipv4(text), Ipv6(0, 0))


def _v6_is_local(text: StringSpan) raises -> Bool:
    var a = Ipv6(0, 0)
    assert_true(parse_ipv6(text, a), String(text))
    return address_is_local(IPV6, a)


def test_this_machine_is_its_loopback_addresses() raises:
    for local in ["127.0.0.1", "127.8.9.10", "127.255.255.254", "localhost"]:
        assert_true(_v4_is_local(local), local)
    for remote in ["10.0.0.5", "172.17.0.2", "192.168.1.1", "126.255.255.255", "128.0.0.1", "0.0.0.0", "1.127.0.1"]:
        assert_false(_v4_is_local(remote), remote)
    for local in ["::1", "::ffff:127.0.0.1", "::ffff:127.1.2.3"]:
        assert_true(_v6_is_local(local), local)
    for remote in ["::", "::2", "fe80::1", "2001:db8::1", "::ffff:10.0.0.1", "1::1", "::1:0:0:1"]:
        assert_false(_v6_is_local(remote), remote)


def test_base64() raises:
    var s = "any carnal pleas"
    assert_equal(b64_encode(Int(s.unsafe_ptr()), 16), "YW55IGNhcm5hbCBwbGVhcw==")
    assert_equal(b64_encode(Int(s.unsafe_ptr()), 15), "YW55IGNhcm5hbCBwbGVh")
    assert_equal(b64_encode(Int(s.unsafe_ptr()), 14), "YW55IGNhcm5hbCBwbGU=")
    var out = List[UInt8]()
    assert_true(b64_decode("YW55IGNhcm5hbCBwbGVhcw==", out))
    assert_equal(String(unsafe_from_utf8=Span(out)), "any carnal pleas")
    out.clear()
    assert_true(b64_decode("YW55IGNhcm5hbCBwbGU=", out))
    assert_equal(len(out), 14)
    var junk = List[UInt8]()
    assert_false(b64_decode("YW55=GNh", junk))
    assert_false(b64_decode("abc", junk))
    assert_false(b64_decode("ab!d", junk))
    _ = s


def test_scram_rfc7677() raises:
    var s = Scram("pencil", "rOprNGfwEbeRWgbNEkqO", "user")
    assert_equal(s.first(), "n,,n=user,r=rOprNGfwEbeRWgbNEkqO")
    var final = String()
    assert_true(s.final("r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096", final))
    assert_equal(final, "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=")
    assert_true(s.verify("v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4="))
    var wrong = Scram("pencil", "rOprNGfwEbeRWgbNEkqO", "user")
    assert_true(wrong.final("r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096", final))
    assert_false(wrong.verify("v=AAAATRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4="))


def test_scram_refusals() raises:
    var out = String()
    var a = Scram("pw", "abc")
    assert_false(a.final("r=xyz123,s=AAAA,i=4096", out))  # not our nonce
    var b = Scram("pw", "abc")
    assert_false(b.final("r=abc123,s=AAAA,i=0", out))
    var c = Scram("pw", "abc")
    assert_false(c.final("r=abc123,s=!!,i=4096", out))
    var d = Scram("pw", "abc")
    assert_false(d.final("m=ext,r=abc123,s=AAAA,i=4096", out))
    var e = Scram("pw", "abc")
    assert_false(e.final("r=abc,s=AAAA,i=4096", out))  # nothing of the server's
    var f = Scram("pw", "abc")
    assert_true(f.final("r=abc123,s=AAAA,i=1", out))
    assert_false(f.verify("e=invalid-proof"))


def test_md5_password() raises:
    var salt = List[UInt8]()
    for i in range(4):
        salt.append(UInt8(i + 1))
    assert_equal(md5_password("md5user", "md5pass", Int(salt.unsafe_ptr())), "md5b5dfd8fbdd6fc9174cc8e85dfa598fa2")
    _ = salt^


def _notification(pid: Int, channel: StringSpan, payload: StringSpan) -> List[UInt8]:
    """A NotificationResponse's body."""
    var out = List[UInt8]()
    put_i32(out, pid)
    put_cstr(out, channel)
    put_cstr(out, payload)
    return out^


def test_a_listener_s_inbox_gives_back_what_it_drops() raises:
    # A listener nobody takes from: 100 may wait, 5000 arrive, each about
    # a kilobyte. What it holds is what waits (and as much again before it
    # tidies), not everything that ever came.
    var names = List[String]()
    names.append("ch")
    var l = _Listen(0, names^, 100)
    var at = Int(Pointer(to=l))
    var one = 4 + 4 + 2 + 4 + 1000  # the pid, and each part behind its length
    var most = 0
    for i in range(5000):
        var payload = String(i)
        payload += String("x") * (1000 - payload.byte_length())
        var m = _notification(i, "ch", payload)
        _listen_push(at, Int(m.unsafe_ptr()), len(m))
        _ = m^
        most = max(most, len(l.inbox))
    assert_equal(l.count, 100)
    assert_equal(l.dropped, 4900)
    assert_true(most <= 2 * 100 * one + 65536 + one, String("the inbox came to ", most, " bytes"))
    # And what waits is the last hundred, whole and in order.
    for i in range(4900, 5000):
        _listen_pop(Pointer[_Listen, MutUntrackedOrigin](unsafe_from_address=at))
        assert_equal(l.pid, i)
        assert_equal(String(unsafe_from_utf8=Span(l.channel)), "ch")
        assert_equal(len(l.payload), 1000)
        assert_true(String(unsafe_from_utf8=Span(l.payload)).startswith(String(i, "x")))
    assert_equal(l.count, 0)
    assert_equal(len(l.inbox), 0)
    _ = l^


def _refused(url: StringSpan) -> Bool:
    try:
        _ = Postgres(url)
    except e:
        return String(e) == "postgres: a NUL in the user, database, application name or host"
    return False


def test_a_nul_in_a_startup_parameter_is_refused() raises:
    # The startup message is names and values, each ended by a NUL: one
    # inside a value would end it there, and what follows would be read as
    # parameters nobody set (`options`, here).
    var out = List[UInt8]()
    put_startup(out, "app\x00options\x00-c search_path=other", "d", "svc")
    assert_true(String(unsafe_from_utf8=Span(out)[8:]).startswith("user\x00app\x00options\x00-c search_path=other\x00database\x00"))
    _ = out^
    # So a handle isn't made from one. `%00` is how a URL carries it.
    assert_true(_refused("postgres://app%00options%00-c%20search_path=other:pw@127.0.0.1:5432/d?sslmode=disable"))
    assert_true(_refused("postgres://app:pw@127.0.0.1:5432/d%00options%00-c%20role=other?sslmode=disable"))
    assert_true(_refused("postgres://app:pw@127.0.0.1:5432/d?sslmode=disable&application_name=svc%00options%00-c%20role=other"))
    # And a config filled in by hand, its host included (a URL's host is
    # taken as written, `%00` three characters).
    var config = PgConfig.parse("postgres://app:pw@127.0.0.1:5432/d?sslmode=disable")
    config.user = String("app\x00role\x00other")
    var refused = False
    try:
        _ = Postgres(config^)
    except:
        refused = True
    assert_true(refused)
    var named = PgConfig.parse("postgres://app:pw@db%00.internal:5432/d?sslmode=disable")
    assert_equal(named.host, "db%00.internal")
    named.host = String("127.0.0.1\x00.internal")
    refused = False
    try:
        _ = Postgres(named^)
    except:
        refused = True
    assert_true(refused)
    # Anything else a URL can escape is the value's own.
    assert_false(_refused("postgres://a%20b%3D:pw@127.0.0.1:5432/d%2Fe?sslmode=disable&application_name=s%26vc"))
    var made = False
    try:
        _ = Postgres("postgres://a%20b%3D:pw@127.0.0.1:5432/d%2Fe?sslmode=disable")
        made = True
    except:
        pass
    assert_true(made)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
