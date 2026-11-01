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

Both servers must start empty (the sequence creates, changes and deletes
items). Compared: the status, the Content-Type, Allow and Location fields,
and the body as JSON (or as bytes when it isn't JSON). The OpenAPI document is
compared too, as JSON. Where mojo_http differs from FastAPI on purpose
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


def request(base, method, path, headers, body):
    u = urllib.parse.urlsplit(base)
    conn = http.client.HTTPConnection(u.hostname, u.port, timeout=10)
    conn.putrequest(method, path, skip_accept_encoding=True, skip_host=False)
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
    out = {
        "status": r.status,
        "content-type": r.getheader("Content-Type"),
        "allow": methods(r.getheader("Allow")),
        "location": r.getheader("Location"),
    }
    try:
        out["json"] = json.loads(raw) if raw else None
    except ValueError:
        out["body"] = raw.decode("utf-8", "replace")
    conn.close()
    return out


def run(base):
    results = {}
    for name, method, path, headers, body in CASES:
        results[name] = request(base, method, path, headers, body)
    results["openapi"] = request(base, "GET", "/openapi.json", {}, None)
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
    if a != b or type(a) is not type(b):
        return [f"{where}: {json.dumps(a)[:300]} != reference {json.dumps(b)[:300]}"]
    return []


def main():
    args = sys.argv[1:]
    if not args:
        print(__doc__)
        return 2
    base = args[0]
    results = run(base)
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
        expected = run(args[args.index("--reference") + 1])
    else:
        with open(__file__.rsplit("/", 1)[0] + "/fastapi_expected.json") as f:
            expected = json.load(f)
    failed = 0
    contract = []
    for name in [c[0] for c in CASES] + ["openapi"]:
        want = dict(expected[name])
        if want.get("allow"):
            want["allow"] = methods(want["allow"])
        note = ""
        if name in DIFFERENT and "--exact" not in args:
            want.update(DIFFERENT[name][0])
            note = f" (differs on purpose: {DIFFERENT[name][1]})"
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
    print(f"{len(CASES) + 1 - failed}/{len(CASES) + 1} match FastAPI")
    if "--json" in args:
        with open(args[args.index("--json") + 1], "w") as f:
            json.dump({"checker": "api_check", "results": contract}, f, indent=1, ensure_ascii=False)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
