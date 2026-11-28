#!/usr/bin/env python3
"""The ASGI bridge's server options against tests/asgi/asgi_app.py's /scope,
over one transport: the scheme, the HTTP version, the root path, the
client, and trusted proxy headers.

    python3 tests/asgi/options_check.py https://127.0.0.1:8443 --transport tls-alpn [--root-path /api]
    python3 tests/asgi/options_check.py http://127.0.0.1:8000 --transport h1 --untrusted

--transport is h1, h2c (prior knowledge), tls-h1 or tls-alpn (ALPN h2); it
decides the protocol every request uses, so a server whose cleartext port
speaks only HTTP/2 is never sent HTTP/1.1. With --untrusted the server
doesn't trust 127.0.0.1 as a proxy; without it, it does (mojo-http's
default). --loop NAME also checks the event loop the application runs on.
The HTTP/2 transports need hyperframe and hpack: without them every case is
not_run. Results follow tests/asgi/results.py (--json PATH writes them).
"""

import http.client
import json
import os
import ssl
import sys
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # run with -I, which leaves it out

from h2client import Client, available  # noqa: E402
from results import Results, run  # noqa: E402

TRANSPORTS = ("h1", "h2c", "tls-h1", "tls-alpn")


def arg(name, default=None):
    return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else default


class Scope:
    """GET /scope... over the chosen transport; the application's JSON."""

    def __init__(self, base, transport):
        self.base = base
        self.transport = transport
        self.h2 = Client(base) if transport in ("h2c", "tls-alpn") else None

    def __call__(self, path="/scope", fields=()):
        # Lowercase names: HTTP/2 refuses others, and HTTP/1.1 doesn't mind.
        fields = [(n.lower(), v) for n, v in fields]
        if self.h2 is not None:
            headers, body = self.h2.get(path, fields)
            status = dict(headers).get(":status")
            return json.loads(body) if status == "200" else {"status": status}
        u = urllib.parse.urlsplit(self.base)
        if self.transport == "tls-h1":
            context = ssl.create_default_context()
            context.check_hostname = False
            context.verify_mode = ssl.CERT_NONE
            context.set_alpn_protocols(["http/1.1"])
            conn = http.client.HTTPSConnection(u.hostname, u.port, timeout=10, context=context)
        else:
            conn = http.client.HTTPConnection(u.hostname, u.port, timeout=10)
        conn.putrequest("GET", path)
        for name, value in fields:
            conn.putheader(name, value)  # repeated names stay separate fields
        conn.endheaders()
        r = conn.getresponse()
        data = r.read()
        conn.close()
        return json.loads(data) if r.status == 200 else {"status": r.status}

    def close(self):
        if self.h2 is not None:
            self.h2.close()


def checks(r):
    base = sys.argv[1]
    transport = arg("--transport", "tls-alpn" if base.startswith("https") else "h1")
    root = arg("--root-path", "")
    untrusted = "--untrusted" in sys.argv
    loop = arg("--loop")
    if transport not in TRANSPORTS or (transport.startswith("tls") != base.startswith("https")):
        r.add("options.transport", "fail", f"--transport {transport} doesn't go with {base}")
        return
    tls = transport.startswith("tls")
    h2 = transport in ("h2c", "tls-alpn")
    scheme = "https" if tls else "http"
    names = ["options.scheme", "options.http_version", "options.root_path", "options.client_peer"]
    names += ["options.proxy.untrusted_for", "options.proxy.untrusted_proto"] if untrusted else [
        "options.proxy.rightmost_untrusted", "options.proxy.proto", "options.proxy.for_fields_joined",
        "options.proxy.malformed_chain", "options.proxy.two_protos"]
    if loop:
        names.append("options.loop")
    if h2 and not available():
        for name in names:
            r.not_run(name, "no HTTP/2 client: hyperframe and hpack aren't installed")
        return
    get = Scope(base, transport)

    with r.guard(*[n for n in names if not n.startswith("options.proxy.")]):
        seen = get("/scope/x?q=1")
        r.check("options.scheme", seen.get("scheme") == scheme, f"expected {scheme}: {seen}")
        r.check("options.http_version", seen.get("http_version") == ("2" if h2 else "1.1"), str(seen.get("http_version")))
        r.check("options.root_path", seen.get("path") == root + "/scope/x" and seen.get("raw_path") == root + "/scope/x"
                and seen.get("root_path") == root, f"root {root!r}: {seen}")
        r.check("options.client_peer", (seen.get("client") or [""])[0] == "127.0.0.1", str(seen.get("client")))
        if loop:
            r.check("options.loop", seen.get("loop_type") == loop, f"expected {loop}: {seen.get('loop_type')}")

    with r.guard(*[n for n in names if n.startswith("options.proxy.")]):
        forwarded = get("/scope", [("X-Forwarded-For", "198.51.100.1, 203.0.113.7"), ("X-Forwarded-Proto", "http" if tls else "https")])
        if untrusted:
            r.check("options.proxy.untrusted_for", (forwarded.get("client") or [""])[0] == "127.0.0.1", str(forwarded.get("client")))
            r.check("options.proxy.untrusted_proto", forwarded.get("scheme") == scheme, str(forwarded.get("scheme")))
        else:
            r.check("options.proxy.rightmost_untrusted", forwarded.get("client") == ["203.0.113.7", 0], str(forwarded.get("client")))
            r.check("options.proxy.proto", forwarded.get("scheme") == ("http" if tls else "https"), str(forwarded.get("scheme")))
            two = get("/scope", [("X-Forwarded-For", "198.51.100.1"), ("X-Forwarded-For", "203.0.113.9")])
            r.check("options.proxy.for_fields_joined", two.get("client") == ["203.0.113.9", 0], str(two.get("client")))
            bad = get("/scope", [("X-Forwarded-For", "203.0.113.7, not-an-address")])
            r.check("options.proxy.malformed_chain", (bad.get("client") or [""])[0] == "127.0.0.1", str(bad.get("client")))
            protos = get("/scope", [("X-Forwarded-Proto", "http"), ("X-Forwarded-Proto", "https")])
            r.check("options.proxy.two_protos", protos.get("scheme") == scheme, str(protos.get("scheme")))
    get.close()


def main():
    return run(Results("options_check"), checks)


if __name__ == "__main__":
    sys.exit(main())
