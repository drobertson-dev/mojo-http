# Signed sessions (mojo_http/middleware/sessions.mojo), and the digest they
# are signed with (digest.mojo) against the standards' own vectors.

from std.testing import assert_equal, assert_false, assert_true, TestSuite
from std.time import sleep

from mojo_http.client.protocol import Header
from mojo_http.http import Request, Response, Router, WithMiddleware
from mojo_http.middleware import Sessions, session
from mojo_http.middleware.digest import base64url, base64url_decode, hmac_sha256, same_bytes, sha256
from mojo_http.runtime import sleep_ms
from mojo_http.testing import TestClient


def hex(data: List[UInt8]) -> String:
    var digits = "0123456789abcdef".as_bytes()
    var out = List[UInt8](capacity=2 * len(data))
    for b in data:
        out.append(digits[Int(b >> 4)])
        out.append(digits[Int(b & 15)])
    return String(StringSpan(unsafe_from_utf8=Span(out)))


def repeated(byte: UInt8, n: Int) -> List[UInt8]:
    return List[UInt8](length=n, fill=byte)


def test_sha256() raises:
    # FIPS 180-4's examples, and lengths around a block's end.
    assert_equal(hex(sha256("".as_bytes())), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    assert_equal(hex(sha256("abc".as_bytes())), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    assert_equal(
        hex(sha256("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".as_bytes())),
        "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
    )
    assert_equal(hex(sha256(Span(repeated(97, 55)))), "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318")
    assert_equal(hex(sha256(Span(repeated(97, 64)))), "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb")
    assert_equal(hex(sha256(Span(repeated(97, 1000)))), "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")


def test_hmac_sha256() raises:
    # RFC 4231: test cases 1, 2, 3 and 6 (a key longer than a block).
    assert_equal(
        hex(hmac_sha256(Span(repeated(0x0B, 20)), "Hi There".as_bytes())),
        "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7",
    )
    assert_equal(
        hex(hmac_sha256("Jefe".as_bytes(), "what do ya want for nothing?".as_bytes())),
        "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
    )
    assert_equal(
        hex(hmac_sha256(Span(repeated(0xAA, 20)), Span(repeated(0xDD, 50)))),
        "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe",
    )
    assert_equal(
        hex(hmac_sha256(Span(repeated(0xAA, 131)), "Test Using Larger Than Block-Size Key - Hash Key First".as_bytes())),
        "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54",
    )


def test_base64url() raises:
    # RFC 4648's examples, in the URL alphabet and without padding.
    assert_equal(base64url("".as_bytes()), "")
    assert_equal(base64url("f".as_bytes()), "Zg")
    assert_equal(base64url("fo".as_bytes()), "Zm8")
    assert_equal(base64url("foo".as_bytes()), "Zm9v")
    assert_equal(base64url("foobar".as_bytes()), "Zm9vYmFy")
    var odd: List[UInt8] = [0xFB, 0xFF, 0xBE]
    assert_equal(base64url(Span(odd)), "-_--")
    for text in ["", "f", "fo", "foo", "foob", "fooba", "foobar"]:
        var back = List[UInt8]()
        assert_true(base64url_decode(base64url(text.as_bytes()).as_bytes(), back))
        assert_equal(String(StringSpan(unsafe_from_utf8=Span(back))), text)
    var kept: List[UInt8] = [1, 2]
    assert_false(base64url_decode("Zm9v=".as_bytes(), kept))
    assert_false(base64url_decode("Zm9vY".as_bytes(), kept))
    # One spelling for each value: "Zg" is "f"; "Zh" has the same eight
    # bits and a spare one set.
    assert_false(base64url_decode("Zh".as_bytes(), kept))
    assert_false(base64url_decode("Zm9".as_bytes(), kept))
    assert_equal(len(kept), 2)
    assert_true(same_bytes("abc".as_bytes(), "abc".as_bytes()))
    assert_false(same_bytes("abc".as_bytes(), "abd".as_bytes()))
    assert_false(same_bytes("abc".as_bytes(), "ab".as_bytes()))


# ------------------------------------------------------------ the sessions


def read(req: Request, res: Response):
    """What the session holds: `key=value` lines, in order."""
    var s = session(req)
    var out = String()
    for key in s.keys():
        out += String(key, "=", s.get(key), "\n")
    res.text(out)


def write(req: Request, res: Response):
    """`?key=value` kept in the session."""
    var s = session(req)
    var kept = s.set(req.query_param("k"), req.query_param("v"))
    res.text("kept" if kept else "refused")


def forget(req: Request, res: Response):
    res.text(session(req).pop(req.query_param("k")))


def logout(req: Request, res: Response):
    session(req).clear()
    res.text("out")


__async def pieces(req: Request, res: Response) -> Int:
    _ = session(req).set("streamed", "yes")
    _ = __await res.send("one;")
    _ = __await sleep_ms(1)
    _ = __await res.send("two;")
    return 0


def no_sessions(req: Request, res: Response):
    var s = session(req)
    res.text(String(s.available(), " ", s.set("a", "b"), " ", s.get("a")))


def routes() -> Router:
    var r = Router()
    r.get("/read", read)
    r.get("/write", write)
    r.get("/forget", forget)
    r.get("/logout", logout)
    r.get[pieces]("/pieces")
    r.get("/none", no_sessions)
    return r^


comptime KEY = "0123456789abcdef0123456789abcdef"


def next_letter(text: String) -> String:
    """The base64url letter after `text`'s last one (differs from it in
    the lowest bit only)."""
    var letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    var last = String(text[byte = text.byte_length() - 1 :])
    var at = letters.find(last).or_else(-1)
    return String(letters[byte = at + 1 : at + 2])


def app(max_age: Int = 3600) raises -> TestClient:
    var a = WithMiddleware(routes())
    a.add(Sessions(KEY, max_age=max_age))
    return TestClient(a^)


def test_a_session_is_kept_between_requests() raises:
    var client = app()
    assert_equal(client.get("/read").text(), "")
    var w = client.get("/write?k=user&v=ada")
    assert_equal(w.text(), "kept")
    var cookie = w.header("set-cookie")
    assert_true(cookie.startswith("session=v1."), cookie)
    assert_true(cookie.endswith("; Max-Age=3600; Path=/; HttpOnly; SameSite=lax"), cookie)
    assert_equal(client.get("/read").text(), "user=ada\n")
    _ = client.get("/write?k=cart&v=3-items")
    assert_equal(client.get("/read").text(), "user=ada\ncart=3-items\n")
    # Reading sends no cookie; neither does writing what is already there.
    assert_equal(client.get("/read").header("set-cookie"), "")
    assert_equal(client.get("/write?k=user&v=ada").header("set-cookie"), "")
    assert_equal(client.get("/forget?k=cart").text(), "3-items")
    assert_equal(client.get("/read").text(), "user=ada\n")


def test_clearing_takes_the_cookie_back() raises:
    var client = app()
    _ = client.get("/write?k=user&v=ada")
    var out = client.get("/logout")
    assert_equal(out.header("set-cookie"), "session=; Max-Age=0; Path=/; HttpOnly; SameSite=lax")
    assert_equal(client.get("/read").text(), "")
    # Nothing to take back from a browser that had none.
    var fresh = app()
    assert_equal(fresh.get("/logout").header("set-cookie"), "")


def test_a_cookie_that_was_changed_is_no_session() raises:
    var client = app()
    _ = client.get("/write?k=user&v=ada")
    var good = client.cookie("session")
    assert_equal(client.get("/read").text(), "user=ada\n")
    var parts = good.split(".")
    assert_equal(len(parts), 4)
    var mac = String(parts[3])
    var signed = String(parts[0], ".", parts[1], ".", parts[2], ".")
    var bad = List[String]()
    # Other values under the same signature.
    bad.append(String(parts[0], ".NDp1c2VyMzpldmU.", parts[2], ".", mac))
    # Another time of writing.
    bad.append(String(parts[0], ".", parts[1], ".", Int(String(parts[2])) + 1, ".", mac))
    # The signature's first character changed; its last one, to the next
    # in the alphabet (the same bytes spelled another way, were its spare
    # bits not checked); the signature cut short; none; another version.
    bad.append(String(signed, "B" if mac.startswith("A") else "A", mac[byte=1:]))
    bad.append(String(signed, mac[byte = 0 : mac.byte_length() - 1], next_letter(mac)))
    bad.append(String(signed, mac[byte=0:20]))
    bad.append(String(signed))
    bad.append(String("v2.", good[byte=3:]))
    for cookie in bad:
        client.set_cookie("session", cookie)
        assert_equal(client.get("/read").text(), "", cookie)
    client.set_cookie("session", good)
    assert_equal(client.get("/read").text(), "user=ada\n")


def test_another_key_does_not_read_it_unless_listed() raises:
    var client = app()
    _ = client.get("/write?k=user&v=ada")
    var signed = client.cookie("session")
    var other = WithMiddleware(routes())
    other.add(Sessions("another key, thirty-two bytes!!!"))
    var stranger = TestClient(other^)
    stranger.set_cookie("session", signed)
    assert_equal(stranger.get("/read").text(), "")
    # With the old key listed, the session is read, and signed anew when written.
    var rotated = WithMiddleware(routes())
    var old: List[String] = [KEY]
    rotated.add(Sessions("another key, thirty-two bytes!!!", fallback_keys=old))
    var newer = TestClient(rotated^)
    newer.set_cookie("session", signed)
    assert_equal(newer.get("/read").text(), "user=ada\n")
    _ = newer.get("/write?k=seen&v=1")
    var resigned = newer.cookie("session")
    stranger.set_cookie("session", resigned)
    assert_equal(stranger.get("/read").text(), "user=ada\nseen=1\n")


def test_a_session_too_old_is_no_session() raises:
    var client = app(max_age=1)
    _ = client.get("/write?k=user&v=ada")
    var signed = client.cookie("session")
    assert_equal(client.get("/read").text(), "user=ada\n")
    sleep(2.2)
    client.set_cookie("session", signed)  # (the client's jar does not expire cookies)
    assert_equal(client.get("/read").text(), "")


def test_what_does_not_fit_is_refused() raises:
    var client = app()
    var big = String("x") * 2900
    assert_equal(client.get(String("/write?k=a&v=", big)).text(), "kept")
    assert_equal(client.get(String("/write?k=b&v=", String("y") * 200)).text(), "refused")
    assert_equal(client.get("/write?k=b&v=small").text(), "kept")
    var cookie = client.cookie("session")
    assert_true(cookie.byte_length() < 4096, String(cookie.byte_length()))
    assert_true(client.get("/read").text().endswith("b=small\n"))


def test_a_response_sent_in_pieces_carries_it() raises:
    var client = app()
    var p = client.get("/pieces")
    assert_equal(p.text(), "one;two;")
    assert_true(p.header("set-cookie").startswith("session=v1."), p.header("set-cookie"))
    assert_equal(client.get("/read").text(), "streamed=yes\n")


def test_its_attributes() raises:
    var a = WithMiddleware(routes())
    a.add(Sessions(KEY, cookie="sid", max_age=0, path="/app", same_site="strict", https_only=True, domain="example.com"))
    var client = TestClient(a^)
    var cookie = client.get("/write?k=a&v=b").header("set-cookie")
    assert_true(cookie.startswith("sid=v1."), cookie)
    assert_true(cookie.endswith("; Path=/app; HttpOnly; SameSite=strict; Secure; Domain=example.com"), cookie)
    assert_true("Max-Age" not in cookie, cookie)


def test_without_the_middleware() raises:
    var client = TestClient(routes())
    assert_equal(client.get("/none").text(), "False False ")


def test_many_requests_many_sessions() raises:
    var client = app()
    for i in range(150):
        assert_equal(client.get(String("/write?k=n&v=", i)).text(), "kept")
        assert_equal(client.get("/read").text(), String("n=", i, "\n"))


def test_a_session_good_for_longer_than_the_clock_counts_is_kept() raises:
    # (When it was written and how long it is good for used to be added, and a
    # sum past the largest number was a time long ago: no session.)
    var client = app(max_age=Int.max)
    _ = client.get("/write?k=user&v=ada")
    assert_equal(client.get("/read").text(), "user=ada\n")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
