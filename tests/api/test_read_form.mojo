"""read_form (Starlette's `request.form()`, for a plain handler), and the
limits Starlette's form parser puts on an urlencoded body, which a route's
Form inputs answer as FastAPI does: 400, in Starlette's words."""

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.api import Api, Form, Route, read_form
from mojo_http.http import Request, Response, Router, ServerConfig
from mojo_http.testing import TestClient


def summary(req: Request, res: Response):
    """POST /form: what read_form found, as text: `name=value` per text
    field, `name:filename:size` per file; 400 and the reason if it refused."""
    try:
        var f = read_form(req)
        var out = String(len(f), "|")
        for k in range(len(f.keys)):
            out += String(f.keys[k], "=", f.values[k], ";")
        for k in range(len(f.files)):
            var data = f.files[k].read()
            out += String(f.file_keys[k], ":", f.files[k].filename, ":", f.files[k].size, ":", StringSlice(unsafe_from_utf8=Span(data)), ";")
        var last = f.get("a")
        out += String("|a=", last.value() if last else String("none"), "|", len(f.getlist("a")))
        res.text(out)
    except e:
        res.status(400)
        res.text(String(e))


def router() -> Router:
    var r = Router()
    r.post("/form", summary)
    return r^


def roomy() -> ServerConfig:
    """Bodies of a few MiB (the default takes 1 MiB), to reach the form's own limits."""
    var cfg = ServerConfig.default()
    cfg.max_body = 4 * 1024 * 1024
    return cfg


def fields(n: Int, value: StringSpan = "1") -> String:
    var out = String()
    for i in range(n):
        if i:
            out += "&"
        out += String("k", i, "=", value)
    return out^


def test_urlencoded() raises:
    var c = TestClient(router())
    var r = c.post("/form", "a=1&b=x%20y&&a=2+3&c", content_type="application/x-www-form-urlencoded")
    assert_equal(r.status, 200)
    assert_equal(r.text(), "3|a=1;b=x y;a=2 3;c=;|a=2 3|2")  # three names, as Starlette counts


def test_other_types_are_an_empty_form() raises:
    var c = TestClient(router())
    assert_equal(c.post("/form", '{"a":1}', content_type="application/json").text(), "0||a=none|0")
    assert_equal(c.post("/form", "a=1").text(), "0||a=none|0")
    # The media type must be the form's exactly, as Starlette compares it.
    assert_equal(c.post("/form", "a=1", content_type="application/x-www-form-urlencodedx").text(), "0||a=none|0")
    assert_equal(c.post("/form", "a=1", content_type=" Application/X-WWW-Form-Urlencoded ; charset=utf-8").text(), "1|a=1;|a=1|1")


def test_urlencoded_limits() raises:
    var c = TestClient(router(), roomy())
    assert_equal(c.post("/form", fields(1000), content_type="application/x-www-form-urlencoded").status, 200)
    var r = c.post("/form", fields(1001), content_type="application/x-www-form-urlencoded")
    assert_equal(r.status, 400)
    assert_true("Too many fields. Maximum number of fields is 1000." in r.text())
    # A name and value of 1 MiB together, as sent, and one byte more.
    var big = String("a=") + String("x") * (1024 * 1024 - 1)
    assert_equal(c.post("/form", big, content_type="application/x-www-form-urlencoded").status, 200)
    r = c.post("/form", big + "x", content_type="application/x-www-form-urlencoded")
    assert_equal(r.status, 400)
    assert_true("Field exceeded maximum size of 1024KB." in r.text())
    # The first problem met is the one reported: an oversized field before the 1001st.
    r = c.post("/form", big + "x&" + fields(2000), content_type="application/x-www-form-urlencoded")
    assert_true("Field exceeded maximum size of 1024KB." in r.text())


def test_multipart() raises:
    var c = TestClient(router())
    var body = String(
        "--XyZ\r\n",
        'Content-Disposition: form-data; name="a"\r\n\r\n',
        "one\r\n",
        "--XyZ\r\n",
        'Content-Disposition: form-data; name="up"; filename="n.txt"\r\n',
        "Content-Type: text/plain\r\n\r\n",
        "hello\r\n",
        "--XyZ\r\n",
        'Content-Disposition: form-data; name="a"\r\n\r\n',
        "two\r\n",
        "--XyZ--\r\n",
    )
    var r = c.post("/form", body, content_type="multipart/form-data; boundary=XyZ")
    assert_equal(r.status, 200)
    assert_equal(r.text(), "2|a=one;a=two;up:n.txt:5:hello;|a=two|2")


def test_multipart_refusals() raises:
    var c = TestClient(router())
    var r = c.post("/form", "--XyZ--\r\n", content_type="multipart/form-data")
    assert_equal(r.status, 400)
    assert_true("Missing boundary in multipart." in r.text())
    var many = String()
    for _ in range(1001):
        many += '--B\r\nContent-Disposition: form-data; name="f"\r\n\r\nx\r\n'
    many += "--B--\r\n"
    r = c.post("/form", many, content_type="multipart/form-data; boundary=B")
    assert_equal(r.status, 400)
    assert_true("Too many fields. Maximum number of fields is 1000." in r.text())


@fieldwise_init
struct Echo(Copyable):
    var name: String


struct Named(Route):
    comptime Out = Echo
    var name: Form[String]

    def handle(self) raises -> Echo:
        return Echo(self.name.value.copy())


def test_form_inputs_refuse_what_fastapi_refuses() raises:
    var api = Api()
    api.post[Named]("/named")
    var c = TestClient(api^, roomy())
    assert_equal(c.post("/named", "name=pen&" + fields(999), content_type="application/x-www-form-urlencoded").text(), '{"name":"pen"}')
    var r = c.post("/named", "name=pen&" + fields(1000), content_type="application/x-www-form-urlencoded")
    assert_equal(r.status, 400)
    assert_equal(r.text(), '{"detail":"Too many fields. Maximum number of fields is 1000."}')
    r = c.post("/named", String("name=") + String("x") * (1024 * 1024), content_type="application/x-www-form-urlencoded")
    assert_equal(r.status, 400)
    assert_equal(r.text(), '{"detail":"Field exceeded maximum size of 1024KB."}')


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
