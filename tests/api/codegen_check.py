#!/usr/bin/env python3
"""tools/openapi_to_mojo.py, end to end: a server generated from FastAPI's
own document of tests/api/fastapi_app.py must publish that same document,
and validate its inputs before its (unwritten) handlers answer 501.

    python3 tests/api/codegen_check.py http://127.0.0.1:8000

scripts/api-check.sh generates, builds and starts the server. Standard
library only.
"""

import json
import os
import sys
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(__file__))
from api_check import diff  # noqa: E402


def get(url):
    try:
        with urllib.request.urlopen(url) as r:
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        return e.code, json.load(e)


def main():
    base = sys.argv[1]
    with open(os.path.join(os.path.dirname(__file__), "fastapi_expected.json")) as f:
        expected = json.load(f)["openapi"]["json"]
    failed = 0
    status, doc = get(base + "/openapi.json")
    d = diff(doc, expected)
    print(("ok   " if not d else "FAIL ") + "the generated server's document is FastAPI's")
    for line in d[:12]:
        print("    " + line)
    failed += bool(d)
    status, body = get(base + "/items/abc")
    ok = status == 422 and body["detail"][0]["loc"] == ["path", "item_id"]
    print(("ok   " if ok else "FAIL ") + "inputs are validated (422)")
    failed += not ok
    status, body = get(base + "/items/3")
    ok = status == 501 and body == {"detail": "Not implemented: ReadItem"}
    print(("ok   " if ok else "FAIL ") + "unwritten handlers answer 501")
    failed += not ok
    print("all passed" if not failed else f"{failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
