#!/usr/bin/env python3
"""FastAPI compatibility of mojo_http.api: one sequence of requests sent to
examples/api_server.mojo, whose answers must be FastAPI's.

    python3 tests/api/api_check.py http://127.0.0.1:8000
        compare with tests/api/fastapi_expected.json (recorded from FastAPI)
    python3 tests/api/api_check.py http://127.0.0.1:8000 --reference http://127.0.0.1:8001
        compare with a live FastAPI server (tests/api/fastapi_app.py)
    python3 tests/api/api_check.py http://127.0.0.1:8001 --record tests/api/fastapi_expected.json
        record a FastAPI server's answers
    python3 tests/api/api_check.py http://127.0.0.1:8000 --exact
        expect FastAPI's answers exactly, the differences below included:
        for FastAPI itself served by mojo-http's ASGI bridge
    python3 tests/api/api_check.py http://127.0.0.1:8000 --suite inputs
        the inputs suite instead: tests/api/inputs_server.mojo against
        tests/api/fastapi_inputs_app.py (fastapi_inputs_expected.json):
        defaults and constraints on inputs and on a model's fields,
        cookies, forms
    python3 tests/api/api_check.py http://127.0.0.1:8000 --suite deps
        the dependencies suite: tests/api/deps_server.mojo against
        tests/api/fastapi_deps_app.py (fastapi_deps_expected.json):
        dependencies with inputs, nested, cached, raising
    python3 tests/api/api_check.py http://127.0.0.1:8000 --suite auth
        the auth suite: tests/api/auth_server.mojo against
        tests/api/fastapi_auth_app.py (fastapi_auth_expected.json):
        security schemes, the token form, scopes, the document's security
    python3 tests/api/api_check.py http://127.0.0.1:8000 --suite cleanup
        the cleanup suite: tests/api/cleanup_server.mojo against
        tests/api/fastapi_cleanup_app.py (fastapi_cleanup_expected.json):
        dependencies with yield, each request followed by the log of what
        its cleanups saw
    python3 tests/api/api_check.py http://127.0.0.1:8000 --suite overrides
        the overrides suite: tests/api/overrides_server.mojo against
        tests/api/fastapi_overrides_app.py (fastapi_overrides_expected.json):
        dependency overrides, each request followed by the log
    python3 tests/api/api_check.py http://127.0.0.1:8000 --suite bodies
        the bodies suite: tests/api/bodies_server.mojo against
        tests/api/fastapi_bodies_app.py (fastapi_bodies_expected.json):
        JSON Body inputs in dependencies, alone or embedded
    python3 tests/api/api_check.py http://127.0.0.1:8000 --suite models
        the models suite: tests/api/models_server.mojo against
        tests/api/fastapi_models_app.py (fastapi_models_expected.json):
        a list's length, times and timedeltas, a narrower response model
    python3 tests/api/api_check.py http://127.0.0.1:8000 --suite routers
        the routers suite: tests/api/routers_server.mojo against
        tests/api/fastapi_routers_app.py (fastapi_routers_expected.json):
        app, router and inclusion dependencies, prefixes and tags
    python3 tests/api/api_check.py http://127.0.0.1:8000 --suite cors
        the middleware suites (cors, corsany, hosts, https):
        tests/api/<suite>_server.mojo (mojo_http.middleware's Cors,
        TrustedHost and HttpsRedirect) against Starlette's CORSMiddleware,
        TrustedHostMiddleware and HTTPSRedirectMiddleware in
        tests/api/fastapi_<suite>_app.py (fastapi_<suite>_expected.json)

Both servers must start empty (the sequence creates, changes and deletes
items). Compared: the status, the Content-Type, Allow and Location fields,
and the body as JSON (or as bytes when it isn't JSON). The OpenAPI document is
compared too, as JSON data: key order doesn't count (but a model's field
order does), and 1 and 1.0 are one number. The aim is FastAPI's contract,
not its accidents. Where mojo_http differs from FastAPI on purpose
(DIFFERENT, below), the check expects mojo_http's answer instead.
`--json PATH` also writes the results in the shared result contract
(tests/asgi/results.py): one case per request, `api.<name>`.
Standard library only.
"""

import http.client
import json
import sys
import urllib.parse

JSON = {"Content-Type": "application/json"}

# (name, method, path, headers, body)
CASES = [
    ("root", "GET", "/", {}, None),
    ("create", "POST", "/items", JSON, '{"name":"pen","price":1.5,"tags":["office"]}'),
    ("create, lax number, UTF-8", "POST", "/items", JSON,
     '{"name":"mug ☕","price":"4","tags":["kitchen","office"],"description":"big"}'),
    ("create, escapes", "POST", "/items", JSON,
     '{"name":"caf\\u00e9 \\ud83d\\ude00 \\"q\\" \\\\ \\/","price":2e1,"tags":["kitchen ware"]}'),
    ("create, extra and repeated fields", "POST", "/items", JSON,
     '{"name":"first","name":"last","price":3,"tags":[],"colour":{"deep":[1,{"x":null}]}}'),
    ("create, integral float as int", "POST", "/items", JSON, '{"name":"n","price":7.0,"tags":["a"]}'),
    ("list, tag and limit", "GET", "/items?tag=office&limit=5", {}, None),
    ("list, percent-decoded query", "GET", "/items?tag=kitchen%20ware", {}, None),
    ("list, plus as space", "GET", "/items?tag=kitchen+ware", {}, None),
    ("list, skip", "GET", "/items?skip=3", {}, None),
    ("list, repeated parameter: last wins", "GET", "/items?limit=0&limit=1", {}, None),
    ("list, bad integers", "GET", "/items?limit=x&skip=1.5", {}, None),
    ("list, empty integer", "GET", "/items?limit=", {}, None),
    ("read", "GET", "/items/2", {}, None),
    ("read, percent-decoded path", "GET", "/items/%32", {}, None),
    ("read, absent", "GET", "/items/9", {}, None),
    ("read, not an integer", "GET", "/items/abc", {}, None),
    ("read, negative", "GET", "/items/-1", {}, None),
    ("head", "HEAD", "/items/2", {}, None),
    ("create, malformed JSON", "POST", "/items", JSON, '{"name":"x","price":1,'),
    ("create, malformed: trailing data", "POST", "/items", JSON, '{"name":"x","price":1,"tags":[]} x'),
    ("create, malformed: bad literal", "POST", "/items", JSON, '{"name":"x","price":tru}'),
    ("create, malformed: unterminated string", "POST", "/items", JSON, '{"name":"x'),
    ("create, wrong types", "POST", "/items", JSON, '{"price":"cheap","tags":"no"}'),
    ("create, nested errors", "POST", "/items", JSON, '{"name":1,"price":null,"tags":["a",2,null,true]}'),
    ("create, not an object", "POST", "/items", JSON, "[1,2]"),
    ("create, a string", "POST", "/items", JSON, '"pen"'),
    ("create, no body", "POST", "/items", JSON, None),
    ("create, fractional price as string", "POST", "/items", JSON, '{"name":"y","price":" 2.5 ","tags":[]}'),
    ("update", "PUT", "/items/1", JSON, '{"name":"pencil","price":0.5,"tags":[]}'),
    ("update, absent", "PUT", "/items/99", JSON, '{"name":"pencil","price":0.5,"tags":[]}'),
    ("update, errors in path and body", "PUT", "/items/x", JSON, '{"name":"pencil"}'),
    ("delete, no token", "DELETE", "/items/1", {}, None),
    ("delete, wrong token", "DELETE", "/items/1", {"X-Token": "nope"}, None),
    ("delete", "DELETE", "/items/1", {"X-Token": "secret"}, None),
    ("delete, again", "DELETE", "/items/1", {"X-Token": "secret"}, None),
    ("list after delete", "GET", "/items", {}, None),
    ("header input", "GET", "/whoami", {"User-Agent": "probe/1.0"}, None),
    ("header input, absent", "GET", "/whoami", {"User-Agent": None}, None),
    ("method not allowed", "PATCH", "/items/2", {}, None),
    ("not found", "GET", "/nope", {}, None),
]


FORM = {"Content-Type": "application/x-www-form-urlencoded"}
MULTIPART = {"Content-Type": "multipart/form-data; boundary=XyZ"}


def multipart(**fields):
    parts = [f'--XyZ\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n' for k, v in fields.items()]
    return "".join(parts) + "--XyZ--\r\n"


def parts(*items):
    """A multipart body: (name, value) text parts, and (name, filename,
    content type or None, content) file parts, in order."""
    out = ""
    for item in items:
        if len(item) == 2:
            out += f'--XyZ\r\nContent-Disposition: form-data; name="{item[0]}"\r\n\r\n{item[1]}\r\n'
        else:
            name, filename, ctype, data = item
            out += f'--XyZ\r\nContent-Disposition: form-data; name="{name}"; filename="{filename}"\r\n'
            out += (f"Content-Type: {ctype}\r\n" if ctype else "") + f"\r\n{data}\r\n"
    return out + "--XyZ--\r\n"


# The inputs suite (--suite inputs): no state between requests.
INPUT_CASES = [
    ("search, defaults", "GET", "/search", {}, None),
    ("search, at the bounds", "GET", "/search?q=ab&limit=100&page=999&ratio=1", {}, None),
    ("search, bounds broken", "GET", "/search?q=a&limit=0&page=1000&ratio=1.5", {}, None),
    ("search, too long and not a number", "GET", "/search?q=abcdefghijk&limit=x", {}, None),
    ("search, below", "GET", "/search?limit=101&page=0&ratio=-0.1", {}, None),
    ("search, characters, not bytes", "GET", "/search?q=%C3%A9%C3%A9%C3%A9%C3%A9%C3%A9%C3%A9%C3%A9%C3%A9%C3%A9%C3%A9", {}, None),
    ("search, empty value", "GET", "/search?q=&limit=", {}, None),
    ("session, missing", "GET", "/session", {}, None),
    ("session, too short", "GET", "/session", {"Cookie": "session_id=abc; theme=dark"}, None),
    ("session, repeated: last wins", "GET", "/session", {"Cookie": "session_id=abcd; theme=dark; session_id=wxyz"}, None),
    ("session, quoted", "GET", "/session", {"Cookie": 'session_id="a b c"'}, None),
    ("session, escaped quote", "GET", "/session", {"Cookie": 'session_id="ab\\"cd"'}, None),
    ("session, a part with no name", "GET", "/session", {"Cookie": "abcd; session_id=wxyz"}, None),
    ("login", "POST", "/login", FORM, "username=al&password=x&remember=on&attempts=2"),
    ("login, empty and negative", "POST", "/login", FORM, "username=&attempts=-1"),
    ("login, JSON is not a form", "POST", "/login", JSON, '{"username":"a"}'),
    ("login, multipart", "POST", "/login", MULTIPART, multipart(username="bo", password="y")),
    ("login, percent and plus", "POST", "/login", FORM, "username=a%20b+c&password=x&remember=maybe"),
    ("login, too long", "POST", "/login", FORM, "username=" + "u" * 21 + "&password=x"),
    ("codes, valid", "GET", "/codes?code=AB123&slug=a-1&word=%CE%B1%CE%B2&anything=x", {"X-Tag": "t_1"}, None),
    ("codes, missing", "GET", "/codes", {}, None),
    ("codes, too short: length before pattern", "GET", "/codes?code=AB12", {}, None),
    ("codes, patterns broken", "GET", "/codes?code=ab123&slug=A_B&word=abc", {"X-Tag": "a-b"}, None),
    ("codes, (?i) and a script", "GET", "/codes?code=ZZ999&word=%CE%91%CE%92%CE%93", {}, None),
    ("codes, $ is the end of the text", "GET", "/codes?code=AB123%0A", {}, None),
    ("codes, the empty pattern", "GET", "/codes?code=AB123&anything=%F0%9F%98%80", {}, None),
    ("tagged", "POST", "/tagged", JSON, '{"code":"AB","inner":{"slug":"abc"},"items":[{"slug":"x"},{}]}'),
    ("tagged, nested patterns broken", "POST", "/tagged", JSON, '{"code":"ab","inner":{"slug":"ABC"},"items":[{"slug":"ok"},{"slug":"NO"}]}'),
    ("tagged, null skips the pattern", "POST", "/tagged", JSON, '{"code":"AB","inner":{"slug":null}}'),
    ("tagged, too short: length before pattern", "POST", "/tagged", JSON, '{"code":"a","inner":{}}'),
    ("agent, defaults", "GET", "/agent", {"User-Agent": None}, None),
    ("agent, over the limit", "GET", "/agent", {"X-Count": "11", "User-Agent": "t"}, None),
    ("agent, Latin-1 header", "GET", "/agent", {"User-Agent": "caf\xe9"}, None),
    ("product", "POST", "/products", JSON, '{"name":"pen","price":1.5,"stock":3,"tags":["office"],"note":"blue"}'),
    ("product, defaults", "POST", "/products", JSON, '{"name":"pen","price":2}'),
    ("product, constraints broken", "POST", "/products", JSON,
     '{"name":"","price":0,"stock":-1,"note":"too long"}'),
    ("product, at the bounds", "POST", "/products", JSON, '{"name":"x","price":1000,"stock":0,"note":"12345"}'),
    ("product, past the top", "POST", "/products", JSON, '{"name":"' + "n" * 21 + '","price":"1000.5"}'),
    ("product, wrong types and missing", "POST", "/products", JSON, '{"price":"cheap","stock":1.5,"tags":"x"}'),
    ("product, characters, not bytes", "POST", "/products", JSON, '{"name":"\u00e9","price":1,"note":"\u00e9\u00e9\u00e9\u00e9\u00e9"}'),
    ("upload", "POST", "/upload", MULTIPART, parts(("title", "hello"), ("file", "a.txt", "text/plain", "abc"))),
    ("upload, missing file", "POST", "/upload", MULTIPART, parts(("title", "hello"))),
    ("upload, text instead of a file", "POST", "/upload", MULTIPART, parts(("title", "hello"), ("file", "just text"))),
    ("upload, no file chosen", "POST", "/upload", MULTIPART,
     parts(("title", "hello"), ("file", "", "application/octet-stream", ""))),
    ("upload, no content type", "POST", "/upload", MULTIPART, parts(("title", "t"), ("file", "n.bin", None, "\x00\x01"))),
    ("upload, UTF-8 filename", "POST", "/upload", MULTIPART, parts(("title", "t"), ("file", "café.txt", "text/plain", "x"))),
    ("upload, urlencoded", "POST", "/upload", FORM, "title=x"),
    ("upload, a boundary's prefix in the file", "POST", "/upload", MULTIPART,
     parts(("title", "t"), ("file", "p.txt", "text/plain", "prefix\r\n--XyZ-not-a-boundary\r\nsuffix"))),
    ("upload, past the spool size", "POST", "/upload", MULTIPART,
     parts(("title", "big"), ("file", "big.bin", "application/octet-stream", "0123456789abcdef" * (160 * 1024)))),
    ("upload, a field past 1 MiB", "POST", "/upload", MULTIPART,
     parts(("title", "x" * (1024 * 1024 + 1)), ("file", "a.txt", "text/plain", "abc"))),
    ("upload, 1001 fields", "POST", "/upload", MULTIPART,
     parts(*[(f"f{k}", "v") for k in range(1000)], ("title", "t"), ("file", "a.txt", "text/plain", "abc"))),
    ("uploads", "POST", "/uploads", MULTIPART,
     parts(("files", "a.txt", "text/plain", "a"), ("files", "b.txt", "text/plain", "bb"))),
    ("uploads, none", "POST", "/uploads", MULTIPART, parts()),
    ("raw", "POST", "/raw", MULTIPART, parts(("data", "d.bin", "application/octet-stream", "12345"))),
    ("raw, text part and a note", "POST", "/raw", MULTIPART, parts(("data", "as text"), ("note", "n.txt", "text/plain", "n"))),
    ("raw, missing", "POST", "/raw", MULTIPART, parts(("note", "n.txt", "text/plain", "n"))),
    ("color", "GET", "/colors/red", {}, None),
    ("color, not one of them", "GET", "/colors/purple?size=x", {}, None),
    ("color, case matters", "GET", "/colors/RED", {}, None),
    ("color, with a size", "GET", "/colors/green?size=m", {}, None),
    ("shirt", "POST", "/shirts", JSON, '{"color":"red","size":"m"}'),
    ("shirt, none of them", "POST", "/shirts", JSON, '{"color":"pink","size":"xl","fit":"tight"}'),
    ("shirt, not strings", "POST", "/shirts", JSON, '{"color":1,"size":2}'),
    ("shirt, missing", "POST", "/shirts", JSON, '{"size":"s"}'),
    ("shirt, a null fit", "POST", "/shirts", JSON, '{"color":"blue","size":"l","fit":null}'),
    ("later", "GET", "/later/21", {}, None),
    ("later, raised after the wait", "GET", "/later/-1?wait_ms=1", {}, None),
    ("later, invalid before it", "GET", "/later/x?wait_ms=500", {}, None),
    ("order", "GET", "/orders/3?note=hi", {"X-Caller": "ada"}, None),
    ("order, no caller", "GET", "/orders/3", {}, None),
    ("order, invalid, with a caller", "GET", "/orders/x", {"X-Caller": "ada"}, None),
    ("order, invalid and no caller", "GET", "/orders/x", {}, None),
    ("order, forbidden", "GET", "/orders/3", {"X-Caller": "ada", "X-Forbid": "1"}, None),
    ("order, forbidden and no caller", "GET", "/orders/3", {"X-Forbid": "1"}, None),
    ("whoami", "GET", "/whoami", {"X-Caller": "ada"}, None),
    ("whoami, forbidden and no caller", "GET", "/whoami", {"X-Forbid": "1"}, None),
    ("event", "GET", "/events/123e4567-e89b-12d3-a456-426614174000?on=2024-01-15", {}, None),
    ("event, other forms", "GET", "/events/%7B123E4567-E89B-12D3-A456-426614174000%7D?on=1705276800&at=2024-01-15%2010:20:30.5%2B02:00&since=2024-02-29", {}, None),
    ("event, a timestamp and a URN", "GET", "/events/urn:uuid:123e4567-e89b-12d3-a456-426614174000?on=2024-01-15T00:00:00Z&at=1700000000000", {}, None),
    ("event, none of them", "GET", "/events/123e4567-e89b-12d3-a456-42661417400g?on=2024-02-30&at=2024-01-15T25:00&since=2023-02-29", {}, None),
    ("event, a date with a time", "GET", "/events/123e4567e89b12d3a45642661417400?on=2024-01-15T10:00:00&at=abc", {}, None),
    ("event, missing the date", "GET", "/events/123e4567-e89b-12d3-a456-426614174000", {}, None),
    ("new event", "POST", "/events", JSON, '{"id":"123e4567-e89b-12d3-a456-426614174000","on":"2024-01-15","at":"2024-01-15T10:20:30Z"}'),
    ("new event, numbers", "POST", "/events", JSON, '{"id":"123e4567e89b12d3a456426614174000","on":1705276800,"at":1700000000.25,"until":86400}'),
    ("new event, wrong types", "POST", "/events", JSON, '{"id":12,"on":true,"at":[],"until":"x"}'),
    ("new event, inexact and out of range", "POST", "/events", JSON, '{"id":"","on":1700000000.5,"at":1e20,"until":"0000-01-01"}'),
    ("pick", "GET", "/pick/2", {}, None),
    ("pick, none of them", "GET", "/pick/4?level=3", {}, None),
    ("pick, not numbers", "GET", "/pick/x?level=a", {}, None),
    ("pick, lax integer", "GET", "/pick/02", {}, None),
    ("pick, a level from the query", "GET", "/pick/2?level=2", {}, None),
    ("pick, past 64 bits", "GET", "/pick/99999999999999999999?level=99999999999999999999", {}, None),
    ("task", "POST", "/tasks", JSON, '{"priority":1,"level":2,"scores":{"a":1,"b":2}}'),
    ("task, numbers as strings", "POST", "/tasks", JSON, '{"priority":"2","level":"2","scores":{"a":"3"}}'),
    ("task, wrong everywhere", "POST", "/tasks", JSON, '{"priority":5,"level":4,"scores":[1],"tags":{"x":"y"}}'),
    ("task, bad values in the map", "POST", "/tasks", JSON, '{"priority":1,"level":1,"scores":{"a":"x","b":1.5}}'),
    ("task, a repeated key and lax values", "POST", "/tasks", JSON, '{"priority":true,"level":1.0,"scores":{"a":1,"a":2}}'),
    ("task, missing scores", "POST", "/tasks", JSON, '{"priority":1,"level":1}'),
    ("task, a repeated key with a bad first value", "POST", "/tasks", JSON, '{"priority":1,"level":1,"scores":{"a":"x","a":1}}'),
    ("task, a repeated key keeps its first place", "POST", "/tasks", JSON, '{"priority":1,"level":1,"scores":{"a":1,"b":"y","a":"z","c":2}}'),
    ("task, just past 64 bits, as text", "POST", "/tasks", JSON, '{"priority":"-9223372036854775809","level":1,"scores":{"a":"-9223372036854775809"}}'),
    ("task, integers past 64 bits", "POST", "/tasks", JSON,
     '{"priority":99999999999999999999,"level":-99999999999999999999,"scores":{"a":1}}'),
    ("task, tags", "POST", "/tasks", JSON, '{"priority":3,"level":3,"scores":{},"tags":{"x":["a","b"],"y":[]}}'),
]

# The inputs suite's deliberate differences.
def _inputs_document(want):
    """An empty pattern is a pattern: `pattern=""` is documented, as
    Pydantic documents `Field(pattern="")` (handoff 60)."""
    for p in want["json"]["paths"]["/codes"]["get"]["parameters"]:
        if p["name"] == "anything":
            p["schema"]["pattern"] = ""
    return want


DIFFERENT_INPUTS = {
    "openapi": (
        _inputs_document,
        "a parameter's pattern=\"\" is documented (\"pattern\": \"\"), as Pydantic documents Field(pattern=\"\"); "
        "FastAPI's Query drops a falsy pattern (`pattern or regex`), validation and document alike",
    ),
    "upload, text instead of a file": (
        {"json": {"detail": [{"type": "value_error", "loc": ["body", "file"],
                              "msg": "Value error, Expected UploadFile, received text", "input": "just text"}]}},
        "FastAPI's message names a Python class (\"received: <class 'str'>\") and its ctx is an empty exception",
    ),
    "pick, a level from the query": (
        {"status": 200, "json": {"priority": 2, "level": 2}},
        "an integer Literal takes \"2\" from a query string; Pydantic compares it with the integers, so no query string matches",
    ),
    "pick, past 64 bits": (
        {"json": {"detail": [
            {"type": "int_parsing_size", "loc": ["path", "priority"],
             "msg": "Unable to parse input string as an integer, exceeded maximum size", "input": "99999999999999999999"},
            {"type": "literal_error", "loc": ["query", "level"], "msg": "Input should be 1 or 2",
             "input": "99999999999999999999", "ctx": {"expected": "1 or 2"}}]}},
        "the input is the text as sent; Pydantic echoes the number it parsed from it",
    ),
    "task, just past 64 bits, as text": (
        {"json": {"detail": [
            {"type": "int_parsing_size", "loc": ["body", "priority"],
             "msg": "Unable to parse input string as an integer, exceeded maximum size", "input": "-9223372036854775809"},
            {"type": "int_parsing_size", "loc": ["body", "scores", "a"],
             "msg": "Unable to parse input string as an integer, exceeded maximum size", "input": "-9223372036854775809"}]}},
        "integers are 64-bit here (Pydantic's are unbounded, so the map takes the value), and the input is the text as sent",
    ),
    "task, numbers as strings": (
        {"status": 200, "json": {"priority": 2, "level": 2, "scores": {"a": 3}, "tags": {}}},
        "an integer Literal reads its value as an Int does (\"2\" too), as an IntEnum does in Pydantic",
    ),
}

# The dependencies suite (--suite deps): tests/api/deps_server.mojo against
# tests/api/fastapi_deps_app.py (fastapi_deps_expected.json). Its answers'
# WWW-Authenticate and X- fields are compared too.
TOKEN = {"X-Token": "ana"}
DEP_CASES = [
    ("page, defaults", "GET", "/items", {}, None),
    ("page, given", "GET", "/items?limit=5&offset=2&q=7", {}, None),
    ("page, the dependency's errors first", "GET", "/items?q=x&limit=500&offset=y", {}, None),
    ("errors by kind: path before query", "GET", "/things/x?q=y", {}, None),
    ("nested, header missing", "GET", "/me", {}, None),
    ("nested, refused with a header", "GET", "/me", {"X-Token": "bad"}, None),
    ("nested, with a cookie", "GET", "/me", {"X-Token": "ana", "Cookie": "lang=fr"}, None),
    ("async below a route", "GET", "/me/slow", {"X-Token": "root"}, None),
    ("sync over async, refused", "GET", "/admin", TOKEN, None),
    ("sync over async", "GET", "/admin?limit=3", {"X-Token": "root"}, None),
    ("a raise wins over earlier errors", "GET", "/admin?limit=500", {"X-Token": "bad"}, None),
    ("errors in resolution order", "GET", "/admin?limit=500", {}, None),
    ("one run per request", "GET", "/stamps", {}, None),
    ("a dependency sets a header", "GET", "/marked", {}, None),
    ("form dependency", "POST", "/login", FORM, "username=ana&password=secret&remember=true"),
    ("form dependency, errors", "POST", "/login", FORM, "username=ana&password=no"),
    ("form dependency, missing", "POST", "/login", FORM, ""),
    ("path in a dependency", "GET", "/users/3/items?limit=2", {}, None),
    ("path in a dependency, invalid", "GET", "/users/0/items?limit=x", {}, None),
    ("shared dependency, errors once", "GET", "/twice", {}, None),
    ("shared dependency", "GET", "/twice", TOKEN, None),
    ("HTTPException headers", "GET", "/teapot", {}, None),
]

# The dependencies suite's deliberate differences.
DIFFERENT_DEPS = {
    "shared dependency, errors once": (
        {"json": {"detail": [{"type": "missing", "loc": ["header", "x-token"], "msg": "Field required", "input": None}]}},
        "a dependency used twice is checked once, so its error is listed once; FastAPI lists it once per use",
    ),
}

# The auth suite (--suite auth): tests/api/auth_server.mojo against
# tests/api/fastapi_auth_app.py (fastapi_auth_expected.json): the security
# schemes, the token form, scopes, and the document's security.
def basic_auth(text):
    return {"Authorization": "Basic " + __import__("base64").b64encode(text.encode("latin-1")).decode()}


AUTH_CASES = [
    ("token", "POST", "/token", FORM, "username=ana&password=pw&scope=items%20me"),
    ("token, another grant", "POST", "/token", FORM, "username=ana&password=pw&grant_type=client"),
    ("token, password grant", "POST", "/token", FORM, "username=ana&password=pw&grant_type=password"),
    ("token, missing", "POST", "/token", FORM, "password=pw"),
    ("token, Unicode spaces between scopes", "POST", "/token", FORM,
     "username=ana&password=pw&scope=a%E2%80%83b%E2%80%AFc%E3%80%80d%C2%A0e%E2%80%8Bf%0Ag"),
    ("token, strict without grant", "POST", "/token/strict", FORM, "username=ana&password=pw"),
    ("token, strict", "POST", "/token/strict", FORM, "grant_type=password&username=ana&password=pw"),
    ("oauth, none", "GET", "/oauth", {}, None),
    ("oauth, another scheme", "GET", "/oauth", {"Authorization": "Basic abc"}, None),
    ("oauth, spaces and case", "GET", "/oauth", {"Authorization": "bearer  abc "}, None),
    ("oauth, no token", "GET", "/oauth", {"Authorization": "Bearer"}, None),
    ("oauth maybe, none", "GET", "/oauth/maybe", {}, None),
    ("oauth maybe, another scheme", "GET", "/oauth/maybe", {"Authorization": "Basic abc"}, None),
    ("oauth maybe, no token", "GET", "/oauth/maybe", {"Authorization": "Bearer"}, None),
    ("oauth maybe", "GET", "/oauth/maybe", {"Authorization": "Bearer t"}, None),
    ("authorization code, none", "GET", "/code", {}, None),
    ("authorization code, another scheme", "GET", "/code", {"Authorization": "Basic abc"}, None),
    ("authorization code", "GET", "/code", {"Authorization": "Bearer abc"}, None),
    ("authorization code maybe, none", "GET", "/code/maybe", {}, None),
    ("authorization code maybe", "GET", "/code/maybe", {"Authorization": "bearer t"}, None),
    ("openid connect, none", "GET", "/oidc", {}, None),
    ("openid connect, bearer", "GET", "/oidc", {"Authorization": "Bearer abc"}, None),
    ("openid connect, any scheme, as sent", "GET", "/oidc", {"Authorization": "Whatever  xyz"}, None),
    ("openid connect maybe, none", "GET", "/oidc/maybe", {}, None),
    ("openid connect maybe", "GET", "/oidc/maybe", {"Authorization": "Token t"}, None),
    ("bearer, none", "GET", "/bearer", {}, None),
    ("bearer, no credentials", "GET", "/bearer", {"Authorization": "Bearer"}, None),
    ("bearer, another scheme", "GET", "/bearer", {"Authorization": "Token x"}, None),
    ("bearer, scheme as sent", "GET", "/bearer", {"Authorization": "bEaRer  x y "}, None),
    ("bearer maybe, none", "GET", "/bearer/maybe", {}, None),
    ("bearer maybe, another scheme", "GET", "/bearer/maybe", {"Authorization": "Token x"}, None),
    ("bearer maybe", "GET", "/bearer/maybe", {"Authorization": "Bearer t"}, None),
    ("basic, none", "GET", "/basic", {}, None),
    ("basic, bad base64", "GET", "/basic", {"Authorization": "Basic !!"}, None),
    ("basic, no colon", "GET", "/basic", basic_auth("nocolon"), None),
    ("basic, not ASCII", "GET", "/basic", basic_auth("an\u00e9:pw"), None),
    ("basic, colons and case", "GET", "/basic", {"Authorization": "basic YW5hOnA6dw=="}, None),
    ("basic maybe, none", "GET", "/basic/maybe", {}, None),
    ("basic maybe, another scheme", "GET", "/basic/maybe", {"Authorization": "Bearer x"}, None),
    ("basic maybe, malformed", "GET", "/basic/maybe", {"Authorization": "Basic !!"}, None),
    ("basic maybe", "GET", "/basic/maybe", basic_auth("ana:pw"), None),
    ("keys, none", "GET", "/keys", {}, None),
    ("keys, empty header", "GET", "/keys", {"X-Key": ""}, None),
    ("keys, query only", "GET", "/keys?key=k2", {}, None),
    ("keys, both", "GET", "/keys?key=k2", {"x-key": "k1"}, None),
    ("session cookie", "GET", "/session", {"Cookie": "session=s1"}, None),
    ("session, none", "GET", "/session", {}, None),
    ("scopes, refused", "GET", "/items", {"Authorization": "Bearer bad"}, None),
    ("scopes", "GET", "/items", {"Authorization": "Bearer good"}, None),
    ("scopes, none", "GET", "/items", {}, None),
    ("route-level security, refused", "GET", "/me", {"Authorization": "Bearer bad"}, None),
    ("route-level security", "GET", "/me", {"Authorization": "Bearer good"}, None),
    ("two schemes, one missing", "GET", "/both", {"Authorization": "Bearer t"}, None),
    ("two schemes", "GET", "/both", {"Authorization": "Bearer t", "X-Key": "k"}, None),
]


def _auth_document(want):
    """The document's security, as handoffs 51-52 settle it: required
    schemes ANDed in one requirement, optional ones each beside them."""
    paths = want["json"]["paths"]
    paths["/keys"]["get"]["security"] = [{"APIKeyHeader": []}, {"APIKeyHeader": [], "APIKeyQuery": []}]
    paths["/both"]["get"]["security"] = [{"OAuth2PasswordBearer": [], "APIKeyHeader": []}]
    return want


# The auth suite's deliberate differences.
DIFFERENT_AUTH = {
    "oauth, no token": (
        {"status": 401, "json": {"detail": "Not authenticated"}, "www-authenticate": "Bearer"},
        "a bearer header with no token is refused, as HTTPBearer refuses it; OAuth2PasswordBearer passes on the token \"\"",
    ),
    "oauth maybe, no token": (
        {"json": {"token": None}},
        "with auto_error=False, a bearer header with no token is no token",
    ),
    "openapi": (
        _auth_document,
        "required schemes are ANDed in one security requirement (the route needs them all); FastAPI lists each as an alternative",
    ),
}

# The cleanup suite (--suite cleanup): tests/api/cleanup_server.mojo against
# tests/api/fastapi_cleanup_app.py (fastapi_cleanup_expected.json). Each
# request is followed by GET /log: the cleanups' order and what each one saw
# (ok, a status, error), once they have all run, then forgotten.
CLEANUP_REQUESTS = [
    ("ok, in reverse order, once each", "/ok"),
    ("the same dependency at both scopes", "/scopes"),
    ("an HTTPException seen by each", "/teapot"),
    ("translated at function scope", "/boom"),
    ("translated at request scope", "/boom-late"),
    ("translated by an async one", "/boom-async"),
    ("an unhandled error", "/crash"),
    ("a commit failing after success", "/commit"),
    ("validation after setup", "/invalid"),
    ("a failed setup", "/setup-fails"),
    ("async, request scope", "/pooled"),
    ("async, function scope", "/pooled-early"),
    ("raising after the response", "/late"),
    ("an error a cleanup would swallow", "/swallowed"),
]
CLEANUP_CASES = [("start", "GET", "/log", {}, None)]
for _name, _path in CLEANUP_REQUESTS:
    CLEANUP_CASES += [(_name, "GET", _path, {}, None), (_name + ", log", "GET", "/log", {}, None)]

# The cleanup suite's deliberate differences.
DIFFERENT_CLEANUP = {
    "an error a cleanup would swallow": (
        lambda want: {**{k: v for k, v in want.items() if k != "body"},
                      "status": 418, "content-type": "application/json", "json": {"detail": "teapot"}},
        "returning from a cleanup keeps the ending: the error can't be swallowed. FastAPI answers 500"
        " (\"Response not awaited\"), an accident of yield",
    ),
}

# The overrides suite (--suite overrides): tests/api/overrides_server.mojo
# against tests/api/fastapi_overrides_app.py (fastapi_overrides_expected.json):
# app.dependency_overrides, each request followed by GET /log.
OVERRIDE_REQUESTS = [
    ("every use replaced, once", "/who?user=ana", {}),
    ("the replacement's input missing, the original's given", "/me", {"X-Token": "t"}),
    ("an async original replaced", "/slow", {}),
    ("a replacement with a cleanup, at both spellings of request scope", "/faked", {}),
    ("scopes through a replaced scope-blind dependency", "/scoped", {}),
]
OVERRIDE_CASES = [("start", "GET", "/log", {}, None)]
for _name, _path, _headers in OVERRIDE_REQUESTS:
    OVERRIDE_CASES += [(_name, "GET", _path, _headers, None), (_name + ", log", "GET", "/log", {}, None)]
OVERRIDE_CASES += [("a replacement with a body, where the original has none", "POST", "/posted", JSON, '{"name": "n"}')]

# The overrides suite's deliberate differences (handoff 59's response).
DIFFERENT_OVERRIDES = {
    "a replacement with a cleanup, at both spellings of request scope, log": (
        {"json": {"log": ["fake:setup", "handler", "fake:exit ok"]}},
        "Depends(plain) and Depends(plain, scope=\"request\") are one request-scope resolution, shared; FastAPI"
        " resolves the replacement twice",
    ),
    "scopes through a replaced scope-blind dependency": (
        {"json": {"text": "read,write"}},
        "scope sensitivity comes from the effective graph: the replacement reads SecurityScopes, so each scopes asked"
        " for gets its own resolution; FastAPI keeps the original's scope-blind key and answers read,read",
    ),
    "scopes through a replaced scope-blind dependency, log": (
        {"json": {"log": ["reads:read", "reads:write"]}},
        "the two resolutions above, one per scopes asked for",
    ),
    "a replacement with a body, where the original has none": (
        {"status": 200, "json": {"text": "body:n"}},
        "the body is read as the effective graph needs it; FastAPI plans the body from the declared graph, reads"
        " none, and answers 422 (body missing)",
    ),
}

# The bodies suite (--suite bodies): tests/api/bodies_server.mojo against
# tests/api/fastapi_bodies_app.py (fastapi_bodies_expected.json): Body
# inputs in dependencies, alone (the body) or several (embedded by name).
ITEM = '{"name": "a", "price": 1}'
BODY_CASES = [
    ("a dependency's body, alone", "POST", "/one", JSON, ITEM),
    ("a dependency's body, alone, invalid", "POST", "/one", JSON, '{"name": "a"}'),
    ("embedded: a dependency's and the route's", "POST", "/two", JSON, '{"item": ' + ITEM + ', "user": {"username": "u"}}'),
    ("embedded, sent flat", "POST", "/two", JSON, ITEM),
    ("embedded, a number", "POST", "/two", JSON, "3"),
    ("embedded, a list", "POST", "/two", JSON, "[1]"),
    ("embedded, malformed", "POST", "/two", JSON, '{"item": '),
    ("embedded, one member missing", "POST", "/two", JSON, '{"item": ' + ITEM + "}"),
    ("embedded, empty", "POST", "/two", JSON, ""),
    ("embedded, a member invalid", "POST", "/two", JSON, '{"item": {"name": "a", "price": "x"}, "user": {"username": "u"}}'),
    ("embedded, a key repeated", "POST", "/two", JSON,
     '{"item": ' + ITEM + ', "user": {"username": "u"}, "item": {"name": "b", "price": 2}}'),
    ("embedded: two dependencies'", "POST", "/embed", JSON, '{"item": ' + ITEM + ', "user": {"username": "u"}}'),
    ("a scalar body in a dependency", "POST", "/scalar", JSON, "3"),
    ("a scalar body in a dependency, as an object", "POST", "/scalar", JSON, '{"count": 3}'),
    ("embedded, an optional member missing", "POST", "/opt", JSON, '{"item": ' + ITEM + "}"),
    ("embedded, an optional member null", "POST", "/opt", JSON, '{"item": ' + ITEM + ', "user": null}'),
    ("embed=True alone", "POST", "/embed-one", JSON, '{"item": ' + ITEM + "}"),
    ("embed=True alone, sent flat", "POST", "/embed-one", JSON, ITEM),
    ("embedded, a scalar member", "POST", "/counted", JSON, '{"count": 2, "item": ' + ITEM + "}"),
    ("an optional body alone", "POST", "/maybe", JSON, ITEM),
    ("an optional body alone, absent", "POST", "/maybe", JSON, ""),
    ("one name in two dependencies: one body", "POST", "/dup", JSON, '{"name": "n"}'),
    ("one name in two dependencies, sent embedded", "POST", "/dup", JSON, '{"item": {"name": "n"}}'),
    ("one name in two dependencies of two types", "POST", "/dup-types", JSON, '{"item": {"name": "n"}}'),
    ("embed=True in a dependency, a scalar", "POST", "/scalar-embed", JSON, '{"n": 3}'),
    ("embed=True in a dependency, sent bare", "POST", "/scalar-embed", JSON, "3"),
    ("embed=True in a dependency, the member null", "POST", "/scalar-embed", JSON, '{"n": null}'),
    ("a body dependency used twice: one body", "POST", "/twice", JSON, '{"name": "n"}'),
    ("a body dependency used twice, invalid", "POST", "/twice", JSON, '{"item": {"name": "n"}}'),
    ("malformed JSON first: before dependencies and other inputs", "POST", "/guarded?q=x", JSON, '{"name": '),
    ("a well-formed body: the dependency refuses", "POST", "/guarded?q=x", JSON, '{"name": "n"}'),
]

# The bodies suite's deliberate differences.
DIFFERENT_BODIES = {
    "a body dependency used twice, invalid": (
        {"json": {"detail": [{"type": "missing", "loc": ["body", "name"], "msg": "Field required",
                              "input": {"item": {"name": "n"}}}]}},
        "a dependency used twice is checked once, so its error is listed once (as in the deps suite); FastAPI lists"
        " it once per use",
    ),
}

# The routers suite (--suite routers): tests/api/routers_server.mojo against
# tests/api/fastapi_routers_app.py (fastapi_routers_expected.json). Each
# request is followed by GET /log, which runs the app's dependencies too.
APP_OK = {"X-App": "ok"}
ROUTER_CASES = [("start", "GET", "/log", APP_OK, None)]
for _name, _path, _headers in [
    ("their order, a shared value once", "/inc/r/x?q=1", APP_OK),
    ("an app dependency refuses", "/inc/r/x", {"X-App": "bad"}),
    ("their errors first, the others still run", "/inc/r/x?q=z", {}),
    ("the route's own errors after theirs", "/inc/r/x?q=z", {"X-Router": "r"}),
]:
    ROUTER_CASES += [(_name, "GET", _path, _headers, None), (_name + ", log", "GET", "/log", APP_OK, None)]
for _name, _body in [
    ("a router dependency's body beside the route's", '{"item": {"text": "i"}, "note": {"text": "n"}}'),
    ("a router dependency's body beside the route's, sent flat", '{"text": "i"}'),
]:
    ROUTER_CASES += [(_name, "POST", "/notes/item", dict(APP_OK, **JSON), _body), (_name + ", log", "GET", "/log", APP_OK, None)]

# The models suite (--suite models): tests/api/models_server.mojo against
# tests/api/fastapi_models_app.py (fastapi_models_expected.json): a list's
# length, times and timedeltas, and a response model narrower than the
# value returned.
MODEL_CASES = [
    ("a list too short", "POST", "/basket", JSON, '{"tags": []}'),
    ("a list too long", "POST", "/basket", JSON, '{"tags": ["a", "b", "c", "d"]}'),
    ("a list at each bound", "POST", "/basket", JSON, '{"tags": ["a", "b", "c"], "counts": [1, 2], "notes": ["x", "y"]}'),
    ("two lists out of bounds", "POST", "/basket", JSON, '{"tags": ["a"], "counts": [1, 2, 3], "notes": ["x"]}'),
    ("an optional list, null", "POST", "/basket", JSON, '{"tags": ["a"], "notes": null}'),
    ("an optional list, absent, a default list", "POST", "/basket", JSON, '{"tags": ["a"]}'),
    ("a list of one item wanted, none", "POST", "/basket", JSON, '{"tags": [], "notes": []}'),
    ("too long, an item invalid: the length is the error", "POST", "/basket", JSON, '{"tags": ["a"], "counts": ["x", 2, 3]}'),
    ("too long, every item invalid", "POST", "/basket", JSON, '{"tags": [1, 2, 3, 4]}'),
    ("too short, an item invalid: the item is the error", "POST", "/basket", JSON, '{"tags": ["a"], "notes": [1]}'),
    ("within bounds, an item invalid", "POST", "/basket", JSON, '{"tags": ["a"], "counts": ["x", 2]}'),
    ("not a list", "POST", "/basket", JSON, '{"tags": "a"}'),
    ("a query list too short", "GET", "/pick?n=1", {}, None),
    ("a query list too long", "GET", "/pick?n=1&n=2&n=3&n=4&n=5", {}, None),
    ("a query list within bounds", "GET", "/pick?n=1&n=2&n=3", {}, None),
    ("a query list absent", "GET", "/pick", {}, None),
    ("a query list, an item invalid", "GET", "/pick?n=x", {}, None),
    ("a query list too long, an item invalid", "GET", "/pick?n=x&n=2&n=3&n=4&n=5", {}, None),
    ("a query list, two items invalid", "GET", "/pick?n=x&n=y", {}, None),
    ("an optional query list, every value", "GET", "/pick-optional?s=a&s=b", {}, None),
    ("an optional query list too long", "GET", "/pick-optional?s=a&s=b&s=c", {}, None),
    ("an optional query list absent", "GET", "/pick-optional", {}, None),
    ("a time and a timedelta", "POST", "/slot", JSON, '{"opens": "09:30", "wait": "PT1H30M"}'),
    ("with an offset, Z, seconds and a day's clock", "POST", "/slot", JSON,
     '{"opens": "09:30:15.250000+02:00", "closes": "23:59:59Z", "wait": 90, "grace": "1 day, 2:03:04"}'),
    ("neither is one", "POST", "/slot", JSON, '{"opens": "25:00", "wait": "soon"}'),
    ("numbers of seconds", "POST", "/slot", JSON, '{"opens": 3600, "wait": 1.5}'),
    ("a short time; weeks", "POST", "/slot", JSON, '{"opens": "9:30", "wait": "P1W"}'),
    ("no separators; a negative timedelta", "POST", "/slot", JSON, '{"opens": "09:30:00", "wait": "-PT5M"}'),
    ("other JSON types", "POST", "/slot", JSON, '{"opens": true, "wait": [1]}'),
    ("null where one is required", "POST", "/slot", JSON, '{"opens": null, "wait": null}'),
    ("a timedelta from true", "POST", "/slot", JSON, '{"opens": "00:00", "wait": true}'),
    ("past a day; past the range", "POST", "/slot", JSON, '{"opens": 86400, "wait": 1e20}'),
    ("a time in the query, the default timedelta", "GET", "/at?t=12:00", {}, None),
    ("both in the query", "GET", "/at?t=12:00:01.5&d=P1DT2H", {}, None),
    ("neither is one, in the query", "GET", "/at?t=noon&d=x", {}, None),
    ("numbers in the query are text", "GET", "/at?t=86400&d=3600", {}, None),
    ("a timedelta as a clock, in the query", "GET", "/at?t=00:00&d=100:00:00", {}, None),
    ("a time missing", "GET", "/at", {}, None),
    ("a response model: fields left out, nested too", "GET", "/accounts/1", {}, None),
    ("a response model: an optional model inside", "GET", "/accounts/2", {}, None),
    ("a response model: a list of them", "GET", "/accounts", {}, None),
]

# The middleware suites (--suite cors, corsany, hosts, https):
# tests/api/{cors,corsany,hosts,https}_server.mojo (mojo_http.middleware)
# against Starlette's own middleware in tests/api/fastapi_*_app.py. The
# Access-Control fields and Vary are compared too, and a Location's port
# is not (each server has its own).
APP = "https://app.example"
EVIL = "https://evil.example"
ACRM = "Access-Control-Request-Method"
ACRH = "Access-Control-Request-Headers"
CORS_CASES = [
    ("no origin", "GET", "/items", {}, None),
    ("a listed origin", "GET", "/items", {"Origin": APP}, None),
    ("the other listed origin, a POST", "POST", "/items", {"Origin": "https://other.example"}, ""),
    ("an origin that is not listed", "GET", "/items", {"Origin": EVIL}, None),
    ("a listed origin with a cookie", "GET", "/items", {"Origin": APP, "Cookie": "a=b"}, None),
    ("an error's response has the fields", "GET", "/fail", {"Origin": APP}, None),
    ("so has a 404's", "GET", "/nowhere", {"Origin": APP}, None),
    ("preflight", "OPTIONS", "/items", {"Origin": APP, ACRM: "POST", ACRH: "X-Token, content-type"}, None),
    ("preflight without request fields", "OPTIONS", "/items", {"Origin": APP, ACRM: "GET"}, None),
    ("preflight, the origin not listed", "OPTIONS", "/items", {"Origin": EVIL, ACRM: "GET"}, None),
    ("preflight, the method not allowed", "OPTIONS", "/items", {"Origin": APP, ACRM: "DELETE"}, None),
    ("preflight, a field not allowed", "OPTIONS", "/items", {"Origin": APP, ACRM: "GET", ACRH: "X-Other"}, None),
    ("preflight, all three refused", "OPTIONS", "/items", {"Origin": EVIL, ACRM: "PUT", ACRH: "X-Token, X-Other"}, None),
    ("preflight for a path no route has", "OPTIONS", "/nowhere", {"Origin": APP, ACRM: "GET"}, None),
    ("OPTIONS that is no preflight", "OPTIONS", "/items", {"Origin": APP}, None),
    ("a preflight's fields without an origin: an ordinary OPTIONS", "OPTIONS", "/items", {ACRM: "GET"}, None),
    # allow_origin_regex: https://(.+\.)?example\.org(:\d+)?, the whole origin.
    ("an origin the pattern matches", "GET", "/items", {"Origin": "https://api.example.org"}, None),
    ("the pattern's optional parts: none", "GET", "/items", {"Origin": "https://example.org"}, None),
    ("the pattern's optional parts: both", "GET", "/items", {"Origin": "https://a.b.example.org:8443"}, None),
    ("the pattern at the start only", "GET", "/items", {"Origin": "https://api.example.org.evil.example"}, None),
    ("the pattern at the end only", "GET", "/items", {"Origin": "x-https://api.example.org"}, None),
    ("another scheme", "GET", "/items", {"Origin": "http://api.example.org"}, None),
    ("a dot that is not one", "GET", "/items", {"Origin": "https://apiXexample.org"}, None),
    ("an error's response, for an origin the pattern matches", "GET", "/fail", {"Origin": "https://api.example.org"}, None),
    ("preflight, an origin the pattern matches", "OPTIONS", "/items", {"Origin": "https://api.example.org", ACRM: "POST", ACRH: "X-Token"}, None),
    ("preflight, an origin it does not", "OPTIONS", "/items", {"Origin": "https://example.org.evil.example", ACRM: "POST"}, None),
]
CORSANY_CASES = [
    ("no origin", "GET", "/items", {}, None),
    ("any origin", "GET", "/items", {"Origin": "https://anyone.example"}, None),
    ("any origin with a cookie", "GET", "/items", {"Origin": "https://anyone.example", "Cookie": "a=b"}, None),
    ("preflight: every method, the fields asked for", "OPTIONS", "/items", {"Origin": APP, ACRM: "PATCH", ACRH: "X-Anything, X-Else"}, None),
    ("preflight without request fields", "OPTIONS", "/items", {"Origin": APP, ACRM: "DELETE"}, None),
    ("preflight, a method that is none of the seven", "OPTIONS", "/items", {"Origin": APP, ACRM: "PROPFIND"}, None),
    ("an error's response", "GET", "/fail", {"Origin": APP}, None),
]
HOST_CASES = [
    ("the server's own address", "GET", "/items", {}, None),
    ("a listed name", "GET", "/items", {"Host": "example.com"}, None),
    ("a listed name with a port", "GET", "/items", {"Host": "example.com:8443"}, None),
    ("a subdomain of a wildcard", "GET", "/items", {"Host": "api.example.com"}, None),
    ("a name that only ends like one", "GET", "/items", {"Host": "notexample.com"}, None),
    ("a name that is not listed", "GET", "/items", {"Host": "evil.test"}, None),
    ("a name that is not listed, a POST", "POST", "/items", {"Host": "evil.test"}, ""),
    ("a name listed with www. in front", "GET", "/items?x=1", {"Host": "other.test"}, None),
    ("the same, with a port", "GET", "/items", {"Host": "other.test:8000"}, None),
    ("a path no route has, a listed name", "GET", "/nowhere", {"Host": "example.com"}, None),
    ("a path no route has, a name not listed", "GET", "/nowhere", {"Host": "evil.test"}, None),
]
HTTPS_CASES = [
    ("a GET", "GET", "/items", {"Host": "example.com"}, None),
    ("with a query", "GET", "/items?x=1&y=two", {"Host": "example.com"}, None),
    ("a port is kept", "GET", "/items", {"Host": "example.com:8000"}, None),
    ("unless it is 80", "GET", "/items", {"Host": "example.com:80"}, None),
    ("or 443", "GET", "/items", {"Host": "example.com:443"}, None),
    ("a POST", "POST", "/items", {"Host": "example.com"}, ""),
    ("a path no route has", "GET", "/nowhere", {"Host": "example.com"}, None),
]
MIDDLEWARE_CASES = (CORS_CASES, CORSANY_CASES, HOST_CASES, HTTPS_CASES)
DIFFERENT_MIDDLEWARE = {
    "OPTIONS that is no preflight": (
        {"allow": "GET, HEAD, POST"}, "Allow lists every method of the path, HEAD with GET; Starlette lists the first route's"),
    "a preflight's fields without an origin: an ordinary OPTIONS": (
        {"allow": "GET, HEAD, POST"}, "Allow lists every method of the path, HEAD with GET; Starlette lists the first route's"),
}

SUITES = {
    "cors": (CORS_CASES, "fastapi_cors_expected.json"),
    "corsany": (CORSANY_CASES, "fastapi_corsany_expected.json"),
    "hosts": (HOST_CASES, "fastapi_hosts_expected.json"),
    "https": (HTTPS_CASES, "fastapi_https_expected.json"),
    "models": (MODEL_CASES, "fastapi_models_expected.json"),
    "items": (CASES, "fastapi_expected.json"),
    "inputs": (INPUT_CASES, "fastapi_inputs_expected.json"),
    "deps": (DEP_CASES, "fastapi_deps_expected.json"),
    "auth": (AUTH_CASES, "fastapi_auth_expected.json"),
    "cleanup": (CLEANUP_CASES, "fastapi_cleanup_expected.json"),
    "overrides": (OVERRIDE_CASES, "fastapi_overrides_expected.json"),
    "bodies": (BODY_CASES, "fastapi_bodies_expected.json"),
    "routers": (ROUTER_CASES, "fastapi_routers_expected.json"),
}


# Answers that differ from FastAPI's on purpose: what mojo_http sends, and why.
DIFFERENT = {
    "head": ({"status": 200, "allow": None},
             "a GET route answers HEAD (RFC 9110 9.3.2); FastAPI's routes answer 405"),
    "delete": ({"content-type": None},
               "a 204 has no body, so no Content-Type; FastAPI sends application/json"),
    "method not allowed": ({"allow": "DELETE, GET, HEAD, PUT"},
                           "Allow lists every method of the path, HEAD with GET; Starlette lists the first route's"),
}


def methods(allow):
    """An Allow value as a set (sorted): its order and spacing don't matter."""
    return ", ".join(sorted({m.strip() for m in allow.split(",") if m.strip()})) if allow else allow


def request(base, method, path, headers, body, fields=False):
    u = urllib.parse.urlsplit(base)
    conn = http.client.HTTPConnection(u.hostname, u.port, timeout=10)
    conn.putrequest(method, path, skip_accept_encoding=True, skip_host="Host" in headers)
    for k, v in headers.items():
        if v is not None:
            conn.putheader(k, v)
    if "User-Agent" not in headers:
        conn.putheader("User-Agent", "api_check")
    data = body.encode() if body is not None else b""
    if body is not None or method in ("POST", "PUT", "PATCH"):
        conn.putheader("Content-Length", str(len(data)))
    conn.endheaders(data if data else None)
    r = conn.getresponse()
    raw = r.read()
    location = r.getheader("Location")
    if location and fields == "middleware":
        location = location.replace(f":{u.port}", ":PORT")  # (each server's own)
    out = {
        "status": r.status,
        "content-type": r.getheader("Content-Type"),
        "allow": methods(r.getheader("Allow")),
        "location": location,
    }
    if fields:
        for k, v in r.getheaders():
            k = k.lower()
            if k == "www-authenticate" or k.startswith("x-") or (fields == "middleware" and (k.startswith("access-control-") or k == "vary")):
                out[k] = out[k] + ", " + v if k in out else v
    try:
        out["json"] = json.loads(raw) if raw else None
    except ValueError:
        out["body"] = raw.decode("utf-8", "replace")
    conn.close()
    return out


def run(base, cases):
    results = {}
    for name, method, path, headers, body in cases:
        try:
            fields = "middleware" if any(cases is m for m in MIDDLEWARE_CASES) else cases is DEP_CASES or cases is AUTH_CASES
            results[name] = request(base, method, path, headers, body, fields)
        except OSError as e:
            raise SystemExit(f"FAIL {name}: {type(e).__name__}: {e}") from e
    results["openapi"] = request(base, "GET", "/openapi.json", {}, None, "middleware" if any(cases is m for m in MIDDLEWARE_CASES) else False)
    return results


def diff(a, b, where=""):
    """Paths where two JSON values differ."""
    if isinstance(a, dict) and isinstance(b, dict):
        out = []
        for k in sorted(set(a) | set(b)):
            if k not in a:
                out.append(f"{where}/{k}: only in reference: {json.dumps(b[k])[:200]}")
            elif k not in b:
                out.append(f"{where}/{k}: only here: {json.dumps(a[k])[:200]}")
            else:
                out += diff(a[k], b[k], f"{where}/{k}")
        if list(a) != list(b) and not out and where.endswith("properties"):
            out.append(f"{where}: key order {list(a)} vs {list(b)}")
        return out
    if isinstance(a, list) and isinstance(b, list) and len(a) == len(b):
        out = []
        for i, (x, y) in enumerate(zip(a, b)):
            out += diff(x, y, f"{where}/{i}")
        return out
    if a != b or (type(a) is not type(b) and not (number(a) and number(b))):
        return [f"{where}: {json.dumps(a)[:300]} != reference {json.dumps(b)[:300]}"]
    return []


def number(x):
    """A JSON number: 1 and 1.0 are the same value (FastAPI writes some
    integer bounds as 1.0, a side effect, not a contract); true is never 1."""
    return isinstance(x, (int, float)) and not isinstance(x, bool)


def main():
    args = sys.argv[1:]
    if not args:
        print(__doc__)
        return 2
    base = args[0]
    cases, recorded = SUITES[args[args.index("--suite") + 1] if "--suite" in args else "items"]
    results = run(base, cases)
    if "--record" in args:
        path = args[args.index("--record") + 1]
        with open(path, "w") as f:
            json.dump(results, f, indent=1, ensure_ascii=False)
            f.write("\n")
        if "--note" in args:
            results["_note"] = args[args.index("--note") + 1]
        print(f"recorded {len(results)} answers to {path}")
        return 0
    if "--reference" in args:
        expected = run(args[args.index("--reference") + 1], cases)
    else:
        with open(__file__.rsplit("/", 1)[0] + "/" + recorded) as f:
            expected = json.load(f)
    failed = 0
    contract = []
    for name in [c[0] for c in cases] + ["openapi"]:
        want = dict(expected[name])
        if want.get("allow"):
            want["allow"] = methods(want["allow"])
        note = ""
        different = {
            id(INPUT_CASES): DIFFERENT_INPUTS,
            id(DEP_CASES): DIFFERENT_DEPS,
            id(AUTH_CASES): DIFFERENT_AUTH,
            id(CLEANUP_CASES): DIFFERENT_CLEANUP,
            id(OVERRIDE_CASES): DIFFERENT_OVERRIDES,
            id(BODY_CASES): DIFFERENT_BODIES,
            id(CORS_CASES): DIFFERENT_MIDDLEWARE,
            id(CORSANY_CASES): {},
            id(HOST_CASES): {},
            id(HTTPS_CASES): {},
        }.get(id(cases), DIFFERENT)
        if name in different and "--exact" not in args:
            change = different[name][0]
            want = change(json.loads(json.dumps(want))) if callable(change) else {**want, **change}
            note = f" (differs on purpose: {different[name][1]})"
        d = diff(results[name], want)
        contract.append({"case_id": "api." + name.replace(" ", "_"), "status": "fail" if d else "pass",
                         "reason": "; ".join(d[:12]), "observations": {"answer": results[name]} if d else {}})
        if d:
            failed += 1
            print(f"FAIL {name}")
            for line in d[:12]:
                print(f"    {line}")
        else:
            print(f"ok   {name}{note}")
    print(f"{len(cases) + 1 - failed}/{len(cases) + 1} match FastAPI")
    if "--json" in args:
        with open(args[args.index("--json") + 1], "w") as f:
            json.dump({"checker": "api_check", "results": contract}, f, indent=1, ensure_ascii=False)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
