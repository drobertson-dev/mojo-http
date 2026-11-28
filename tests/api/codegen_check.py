#!/usr/bin/env python3
"""tools/openapi_to_mojo.py, end to end: a server generated from FastAPI's
own document of tests/api/fastapi_app.py must publish that same document,
and validate its inputs before its (unwritten) handlers answer 501. With
`--suite inputs`, the same for tests/api/fastapi_inputs_app.py (defaults,
constraints, cookies and forms); with `--suite models`, for
tests/api/fastapi_models_app.py (list lengths, times and timedeltas).

    python3 tests/api/codegen_check.py http://127.0.0.1:8000 [--suite inputs]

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


# Per suite: the recorded answers, a request whose input is invalid (and
# the error's location), and one an unwritten handler answers.
SUITES = {
    "items": ("fastapi_expected.json", "/items/abc", ["path", "item_id"], "/items/3", "ReadItem"),
    "inputs": ("fastapi_inputs_expected.json", "/search?limit=0", ["query", "limit"], "/search", "Search"),
    "models": ("fastapi_models_expected.json", "/pick?n=1", ["query", "n"], "/pick?n=1&n=2", "Pick"),
}


def main():
    base = sys.argv[1]
    recorded, invalid, loc, unwritten, route = SUITES[sys.argv[sys.argv.index("--suite") + 1] if "--suite" in sys.argv else "items"]
    with open(os.path.join(os.path.dirname(__file__), recorded)) as f:
        expected = json.load(f)["openapi"]["json"]
    failed = 0
    status, doc = get(base + "/openapi.json")
    d = diff(doc, expected)
    print(("ok   " if not d else "FAIL ") + "the generated server's document is FastAPI's")
    for line in d[:12]:
        print("    " + line)
    failed += bool(d)
    status, body = get(base + invalid)
    ok = status == 422 and body["detail"][0]["loc"] == loc
    print(("ok   " if ok else "FAIL ") + "inputs are validated (422)")
    failed += not ok
    status, body = get(base + unwritten)
    ok = status == 501 and body == {"detail": f"Not implemented: {route}"}
    print(("ok   " if ok else "FAIL ") + "unwritten handlers answer 501")
    failed += not ok
    print("all passed" if not failed else f"{failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
