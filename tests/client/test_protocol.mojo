# The outbound client's messages (mojo_http/client/protocol.mojo): URLs,
# their forms and refusals; requests as bytes, and the fields the client
# refuses; response heads, their framing (length, chunked, until close,
# none) and their errors.

from std.testing import assert_equal, assert_false, assert_raises, assert_true, TestSuite

from mojo_http.client.client import read_response
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import (
    ERR_HTTP_CLIENT,
    ERR_HTTP_LIMIT,
    FRAME_CHUNKED,
    FRAME_EOF,
    FRAME_LENGTH,
    FRAME_NONE,
    Request,
    Response,
    URL,
    encode_request,
    host_is_an_address_or_a_name,
    parse_response_head,
    resolve_location,
)


def test_url_forms() raises:
    var u = URL("http://Example.COM")
    assert_true(not u.secure and u.host == "example.com" and u.port == 80)
    assert_equal(u.authority, "example.com")
    assert_equal(u.target, "/")
    var s = URL("HTTPS://api.example.com:443/v1/items?q=a%20b")
    assert_true(s.secure and s.port == 443)
    assert_equal(s.authority, "api.example.com")
    assert_equal(s.target, "/v1/items?q=a%20b")
    var p = URL("http://127.0.0.1:8080?x=1")
    assert_equal(p.authority, "127.0.0.1:8080")
    assert_equal(p.target, "/?x=1")
    var six = URL("https://[::1]:8443/")
    assert_equal(six.host, "::1")
    assert_equal(six.authority, "[::1]:8443")
    assert_true(URL("http://localhost/").same_origin(URL("http://LOCALHOST:80/x")))
    # Names with numbers in them, and the one way an IPv4 address is written.
    for name in ["1.example", "0x7f.example", "a.b.c1", "example.0xg", "1e3", "10.0.0.255", "0.0.0.0"]:
        assert_equal(URL(String("http://", name, "/")).host, name)


def test_url_refusals() raises:
    for bad in [
        "example.com/x", "ftp://example.com/", "http:///x", "http://user@example.com/",
        "http://example.com/#frag", "http://example.com/café", "http://example.com/%zz",
        "http://[fe80::1%25en0]/", "http://[::1/", "http://[::1]x/", "http://example.com:0/",
        "http://example.com:65536/", "http://example.com:/", "http://example.com:8o/",
        "http://under_score.com/", "http://-lead.com/", "http://trail-.com/", "http://a..b/",
        String("http://", "a" * 64, ".com/"),
    ]:
        with assert_raises():
            _ = URL(bad)


def test_a_host_that_ends_in_a_number_is_an_address_or_refused() raises:
    """What `getaddrinfo` would take for an address without asking a
    resolver (`inet_aton`'s forms: 127.0.0.1 each time), and what no
    address is."""
    for host in [
        "2130706433", "017700000001", "0x7f000001", "0X7F.1", "0x7f.0.0.1", "127.1", "127.0.1", "0177.0.0.1",
        "127.000.000.001", "127.0.0.01", "1.2.3.4.5", "256.0.0.1", "example.123", "example.0x1f", "example.0x", "0x",
    ]:
        with assert_raises(contains="a.b.c.d"):
            _ = URL(String("http://", host, ":8080/"))
    # The check itself, which every way a host comes in goes through: in
    # either case, and an IPv6 address is not its business.
    for host in ["2130706433", "0X7F.1", "0x7F000001", "127.1", "127.0.0.01", "example.123"]:
        assert_false(host_is_an_address_or_a_name(host), host)
    for host in ["127.0.0.1", "0.0.0.0", "localhost", "example.com", "1.example", "::1", "::ffff:127.0.0.1", "2001:db8::1"]:
        assert_true(host_is_an_address_or_a_name(host), host)
    # So a redirect there isn't one this client follows.
    with assert_raises(contains="a.b.c.d"):
        _ = resolve_location(URL("http://example.com/a"), "//2130706433/x")
    with assert_raises(contains="a.b.c.d"):
        _ = resolve_location(URL("http://example.com/a"), "http://0x7f.1:8080/")


def _with_byte(before: StringSpan, byte: Int, after: StringSpan = "") -> String:
    """Text as a peer may send it: with a byte in it that text can't
    hold."""
    var b = List[UInt8](before.as_bytes())
    b.append(UInt8(byte))
    b.extend(after.as_bytes())
    return String(StringSlice(unsafe_from_utf8=Span(b)))


def test_a_location_that_isnt_text_is_refused() raises:
    """A redirect's `Location` is the origin's bytes, and is taken apart
    by byte slices, which end the process where one begins inside a
    character. Before the text was checked, this test could only end the
    program at its first case (`Assert Error: String span starts on N
    which is not a codepoint boundary`)."""
    var base = URL("http://example.com/a/b?c")
    for after in ["http://", "//", "/", "?", "#", "http://h:", "http://[::1]:", "http://h/", "", "a/../"]:
        with assert_raises(contains="UTF-8"):
            _ = resolve_location(base, _with_byte(after, 0x80, "/"))
    # A character cut short, last.
    with assert_raises(contains="UTF-8"):
        _ = resolve_location(base, _with_byte("/x", 0xE2))
    # And a URL itself.
    for before in ["http://", "http://h:", "http://[::1]:", "http://h/"]:
        with assert_raises(contains="UTF-8"):
            _ = URL(_with_byte(before, 0x80, "/"))
    # Text that is UTF-8 is what it was: refused in a URL for its own
    # reason (raw non-ASCII), not for this one.
    with assert_raises(contains="invalid"):
        _ = resolve_location(base, "/café")


def _text(b: List[UInt8]) -> String:
    return String(StringSlice(unsafe_from_utf8=Span(b)))


def test_request_bytes() raises:
    var get = Request("http://example.com:8080/a?b=1")
    get.header("Accept", "application/json")
    var out = List[UInt8]()
    var r = encode_request(get, 1 << 20, out)
    assert_equal(r[0], 0)
    assert_equal(_text(out), "GET /a?b=1 HTTP/1.1\r\nHost: example.com:8080\r\naccept: application/json\r\n\r\n")
    var post = Request("https://example.com/items", "POST", '{"a":1}')
    var out2 = List[UInt8]()
    _ = encode_request(post, 1 << 20, out2)
    assert_equal(_text(out2), 'POST /items HTTP/1.1\r\nHost: example.com\r\nContent-Length: 7\r\n\r\n{"a":1}')
    var empty = Request("http://example.com/", "PUT")
    var out3 = List[UInt8]()
    _ = encode_request(empty, 1 << 20, out3)
    assert_true("Content-Length: 0\r\n" in _text(out3))


def test_request_refusals() raises:
    for name in ["Host", "Content-Length", "transfer-encoding", "Connection", "Keep-Alive", "TE", "Upgrade", "Expect"]:
        var r = Request("http://example.com/")
        r.header(name, "x")
        var out = List[UInt8]()
        var e = encode_request(r, 1 << 20, out)
        assert_equal(e[0], ERR_HTTP_CLIENT, name)
        assert_equal(len(out), 0)
    var bad_name = Request("http://example.com/")
    bad_name.header("bad name", "x")
    var bad_value = Request("http://example.com/")
    bad_value.header("x-a", "line\r\nx-b: smuggled")
    var connect = Request("http://example.com/", "CONNECT")
    var big = Request("http://example.com/", "POST", "0123456789")
    var out = List[UInt8]()
    assert_equal(encode_request(bad_name, 1 << 20, out)[0], ERR_HTTP_CLIENT)
    assert_equal(encode_request(bad_value, 1 << 20, out)[0], ERR_HTTP_CLIENT)
    assert_equal(encode_request(connect, 1 << 20, out)[0], ERR_HTTP_CLIENT)
    assert_equal(encode_request(big, 9, out)[0], ERR_HTTP_LIMIT)


def head(text: String, head_request: Bool = False, max_body: Int = 1 << 20) -> Tuple[Int, Int, String, Response]:
    var resp = Response()
    var r = parse_response_head(text.as_bytes(), head_request, max_body, resp)
    return (r[0], r[1], r[2].copy(), resp^)


def test_response_framing() raises:
    var t = String("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-A: 1\r\nx-a: 2\r\n\r\nhello")
    var r = head(t)
    assert_equal(r[0], t.byte_length() - 5)
    assert_equal(r[1], FRAME_LENGTH)
    ref resp = r[3]
    assert_true(resp.status == 200 and resp.length == 5 and resp.reusable and not resp.chunked)
    assert_equal(len(resp.headers), 3)
    assert_equal(resp.headers[1].name, "x-a")
    assert_equal(resp.headers[2].text(), "2")
    var c = head("HTTP/1.1 201 Created\r\nTransfer-Encoding: Chunked\r\n\r\n")
    assert_true(c[1] == FRAME_CHUNKED and c[3].chunked)
    var eof = head("HTTP/1.1 200 OK\r\n\r\n")
    assert_true(eof[1] == FRAME_EOF and not eof[3].reusable)
    var close = head("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: keep-alive, Close\r\n\r\n")
    assert_true(close[1] == FRAME_LENGTH and not close[3].reusable)
    var old = head("HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\n")
    assert_false(old[3].reusable)
    for none in ["HTTP/1.1 204 No Content\r\n\r\n", "HTTP/1.1 304 Not Modified\r\nContent-Length: 9\r\n\r\n", "HTTP/1.1 100 Continue\r\n\r\n"]:
        assert_equal(head(none)[1], FRAME_NONE, none)
    assert_equal(head("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n", head_request=True)[1], FRAME_NONE)
    var bare = head("HTTP/1.1 200\r\nContent-Length: 0\r\n\r\n")
    assert_true(bare[0] > 0 and bare[3].status == 200)
    assert_equal(head("HTTP/1.1 200 OK\r\nContent-Le")[0], 0)  # more bytes needed
    # A fold is one space (RFC 9112 5.2).
    var fold = head("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nX-A: a\r\n\tb\r\n  c\r\n\r\nhi")
    assert_equal(fold[1], FRAME_LENGTH)
    assert_equal(fold[3].length, 2)
    assert_equal(fold[3].headers[1].text(), "a b c")


def test_response_errors() raises:
    for bad in [
        "HTTP/2 200 OK\r\n\r\n", "HTTP/1.1 20 OK\r\n\r\n", "HTTP/1.1 2000 OK\r\n\r\n", "HTTP/1.1 099 Low\r\n\r\n",
        "HTTP/1.1 200 OK\r\n folded: x\r\n\r\n", "HTTP/1.1 200 OK\r\nBad Name: x\r\n\r\n",
        "HTTP/1.1 200 OK\r\nX-A: a\rb\r\n\r\n",
        "HTTP/1.1 200 OK\r\nX-A : x\r\n\r\n", "HTTP/1.1 200 OK\r\nX-A: a\x01b\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nContent-Length: 4\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 3, 4\r\n\r\n", "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 3\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nContent-Length: 3\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 3, 3\r\n\r\n",
        "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n", "HTTP/1.1 100 Continue\r\nTransfer-Encoding: chunked\r\n\r\n",
        # A bare LF (lines end in CRLF only), refused before the head ends.
        "HTTP/1.1 200 OK\nContent-Length: 0\n\n", "HTTP/1.1 200 OK\r\nX-A: a\nContent-Length: 0\r\n\r\n", "HTTP/1.1 200 OK\nX",
    ]:
        assert_equal(head(bad)[0], -ERR_HTTP_CLIENT, bad)
    assert_equal(head("HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\n", max_body=10)[0], -ERR_HTTP_LIMIT)
    assert_equal(head("HTTP/1.1 200 OK\r\nContent-Length: 99999999999999999999\r\n\r\n")[0], -ERR_HTTP_LIMIT)
    var many = String("HTTP/1.1 200 OK\r\n")
    for i in range(101):
        many += String("x-", i, ": v\r\n")
    assert_equal(head(many + "\r\n")[0], -ERR_HTTP_LIMIT)
    assert_equal(head(String("HTTP/1.1 200 OK\r\nx: ", "a" * 9000, "\r\n\r\n"))[0], -ERR_HTTP_LIMIT)  # a long line
    # The limit is the field's, unfolded.
    assert_equal(head(String("HTTP/1.1 200 OK\r\nx: ", "a" * 8100, "\r\n ", "b" * 100, "\r\n\r\n"))[0], -ERR_HTTP_LIMIT)
    assert_true(head(String("HTTP/1.1 200 OK\r\nx: ", "a" * 4000, "\r\n ", "b" * 4000, "\r\n\r\n"))[0] > 0)
    var long_head = String("HTTP/1.1 200 OK\r\n")
    for _ in range(40):
        long_head += String("x-long: ", "a" * 1000, "\r\n")
    assert_equal(head(long_head + "\r\n")[0], -ERR_HTTP_LIMIT)


def _read(text: String) -> String:
    """status|body, or "failed: why", read whole and byte by byte (the same
    either way)."""
    var out = List[String]()
    for piece in [1 << 20, 1]:
        var o = read_response(text.as_bytes(), False, 1 << 20, piece)
        if o.is_success():
            var r = o.take_value()
            out.append(String(r.status, "|", String(StringSlice(unsafe_from_utf8=Span(r.body)))))
        else:
            out.append(String("failed: ", o.error.message))
    if out[0] != out[1]:
        return String(out[0], " / ", out[1])
    return out[0]


def test_folded_trailers() raises:
    """A response's trailer section with obsolete folds: unfolded into the
    field before (RFC 9112 5.2), so a continuation that looks like a
    framing field isn't one. Forbidden names, orphan continuations and
    control bytes stay refused."""
    var start = String("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n")
    assert_equal(_read(start + "X-Test: yes\r\n folded\r\n Content-Length: 500\r\n\r\n"), "200|hello")
    assert_equal(_read(start + "X-A: 1\r\n\tb\r\nX-B: 2\r\n\r\n"), "200|hello")
    assert_true(_read(start + " orphan\r\n\r\n").startswith("failed: malformed chunked"))
    assert_true(_read(start + "Content-Length: 5\r\n folded\r\n\r\n").startswith("failed: malformed chunked"))
    assert_true(_read(start + "X-A: 1\r\n b\x01c\r\n\r\n").startswith("failed: malformed chunked"))


def test_outcome() raises:
    var ok = TaskOutcome[Int].success(7)
    assert_true(ok.is_success())
    assert_equal(ok.take_value(), 7)
    var failed = TaskOutcome[Int].failed(ERR_HTTP_CLIENT, "no")
    assert_true(not failed.is_success() and failed.kind == TaskOutcome[Int].FAILED and failed.error.code == ERR_HTTP_CLIENT)
    assert_equal(TaskOutcome[Int].cancelled().kind, TaskOutcome[Int].CANCELLED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
