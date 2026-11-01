#!/usr/bin/env python3
"""The ASGI bridge's server options against tests/asgi/asgi_app.py's /scope:
HTTPS and HTTP/2, the root path, and trusted proxy headers.

    python3 tests/asgi/options_check.py https://127.0.0.1:8443 [--root-path /api]
    python3 tests/asgi/options_check.py http://127.0.0.1:8000 --untrusted

With https, the server has the test certificate (tests/tls/data) and trusts
127.0.0.1 as a proxy (the default); with --untrusted, it doesn't. HTTP/2 is
checked with curl, if it has HTTP/2 (TLS's ALPN, or cleartext with prior
knowledge). Standard library only.
"""

import http.client
import json
import shutil
import ssl
import subprocess
import sys
import urllib.parse

failures = []


def check(name, cond, detail=""):
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else "  " + detail))
    if not cond:
        failures.append(name)


def scope(base, path="/scope", headers=None):
    u = urllib.parse.urlsplit(base)
    if u.scheme == "https":
        context = ssl.create_default_context()
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE
        conn = http.client.HTTPSConnection(u.hostname, u.port, timeout=10, context=context)
    else:
        conn = http.client.HTTPConnection(u.hostname, u.port, timeout=10)
    conn.putrequest("GET", path)
    for name, value in headers or []:
        conn.putheader(name, value)  # repeated names stay separate fields
    conn.endheaders()
    r = conn.getresponse()
    data = r.read()
    conn.close()
    return json.loads(data) if r.status == 200 else {"status": r.status}


def curl_scope(base, path="/scope"):
    """The scope over HTTP/2, through curl; None if curl can't."""
    curl = shutil.which("curl")
    if not curl or "HTTP2" not in subprocess.run([curl, "-V"], capture_output=True, text=True).stdout:
        return None
    mode = "--http2" if base.startswith("https") else "--http2-prior-knowledge"
    out = subprocess.run([curl, "-sk", mode, "--max-time", "10", base + path], capture_output=True, text=True)
    return json.loads(out.stdout) if out.returncode == 0 and out.stdout.startswith("{") else {"curl": out.returncode, "out": out.stdout}


def main():
    base = sys.argv[1]
    root = sys.argv[sys.argv.index("--root-path") + 1] if "--root-path" in sys.argv else ""
    untrusted = "--untrusted" in sys.argv
    tls = base.startswith("https")
    scheme = "https" if tls else "http"

    seen = scope(base, "/scope/x?q=1")
    check("HTTP/1.1: scheme " + scheme, seen.get("scheme") == scheme, str(seen))
    check("root path starts path and raw_path", seen.get("path") == root + "/scope/x" and seen.get("raw_path") == root + "/scope/x", str(seen))
    check("root_path", seen.get("root_path") == root, str(seen))
    check("client: the peer", (seen.get("client") or [""])[0] == "127.0.0.1", str(seen))
    if "--loop" in sys.argv:
        want = sys.argv[sys.argv.index("--loop") + 1]
        check("event loop: " + want, seen.get("loop_type") == want, str(seen.get("loop_type")))

    h2 = curl_scope(base)
    if h2 is None:
        print("skip HTTP/2 checks: curl without HTTP/2")
    else:
        check("HTTP/2" + (" (ALPN)" if tls else " (prior knowledge)"), h2.get("http_version") == "2" and h2.get("scheme") == scheme, str(h2))
        check("HTTP/2: the Host from :authority first", (h2.get("headers") or [[""]])[0][0] == "host", str(h2.get("headers")))

    forwarded = scope(base, "/scope", [("X-Forwarded-For", "198.51.100.1, 203.0.113.7"), ("X-Forwarded-Proto", "http" if tls else "https")])
    if untrusted:
        check("untrusted peer: X-Forwarded-For ignored", forwarded.get("client", [""])[0] == "127.0.0.1", str(forwarded))
        check("untrusted peer: X-Forwarded-Proto ignored", forwarded.get("scheme") == scheme, str(forwarded))
    else:
        check("trusted peer: the rightmost untrusted hop", forwarded.get("client") == ["203.0.113.7", 0], str(forwarded))
        check("trusted peer: X-Forwarded-Proto", forwarded.get("scheme") == ("http" if tls else "https"), str(forwarded))
        two = scope(base, "/scope", [("X-Forwarded-For", "198.51.100.1"), ("X-Forwarded-For", "203.0.113.9")])
        check("X-Forwarded-For fields joined", two.get("client") == ["203.0.113.9", 0], str(two))
        bad = scope(base, "/scope", [("X-Forwarded-For", "203.0.113.7, not-an-address")])
        check("a malformed chain: the peer", bad.get("client", [""])[0] == "127.0.0.1", str(bad))
        protos = scope(base, "/scope", [("X-Forwarded-Proto", "http"), ("X-Forwarded-Proto", "https")])
        check("two X-Forwarded-Proto: ignored", protos.get("scheme") == scheme, str(protos))

    print(f"== {len(failures)} failed" if failures else "== all passed")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
