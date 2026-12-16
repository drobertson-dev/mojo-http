#!/usr/bin/env python3
"""The check lanes, and which of them a change can reach.

    python3 scripts/lanes.py list
    python3 scripts/lanes.py affected [--since REF] [PATH...]
    python3 scripts/lanes.py run [--since REF | --all] [NAME...]

A lane is one of the checks in pixi.toml that builds Mojo programs and
drives them (conformance suites, interop, fuzzing, sanitizers). A change
reaches a lane when a Mojo file it changes is one a lane's program is built
from (read from the imports, as tests/buildkey.py reads them for the
tests), or when it changes one of the lane's own files (its script, its
checker, its fixtures). Imports alone say little about the library
itself: every server program is built from all of it (HttpServer speaks
HTTP/1.1, HTTP/2 and HTTP/3), so a change to the QUIC code is in every
lane's programs. So a library file also belongs to an area (AREAS: quic and
h3 are "h3", h2 is "h2", the event loop and the HTTP core are "core"), each
lane names the areas its traffic goes through, and a change to a library
file reaches the lanes that exercise its area. A build error still shows in
any lane that builds the file, and the full sweep (`run --all`) is for
milestones. A change to what everything is built with (the toolchain, the
locks, pixi.toml, this file, tests/buildkey.py) reaches every lane, and so
does a file no lane names and that is not documentation: that is the safe
answer when the table cannot tell.

`affected` and `run` look at the working tree's changes, and with
`--since REF` also at the commits since REF (`--since origin/main` before a
push). `run` runs the lanes one at a time and writes build/lanes/NAME.out
and build/lanes/summary.log; with LANES_LOCK set it holds that file with
flock while it runs (lanes listen on fixed ports).

The table below must name every Mojo program a lane builds: `lanes.py
lint` compares it with the `.mojo` paths each script mentions.
"""

from __future__ import annotations

import os
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "tests"))
import buildkey  # noqa: E402  (the import reader the test runner uses)


class Lane:
    def __init__(self, name, command, programs=(), paths=(), env=None, tests=False, reached_command=None,
                 exercises=()):
        self.name = name
        self.exercises = set(exercises)  # the library areas its traffic goes through
        self.command = command
        # with only what a change reaches: the tests it can reach
        self.reached_command = reached_command
        self.programs = list(programs)
        self.paths = list(paths)
        self.env = env or {}
        self.tests = tests  # reached through the test programs instead


# Mojo programs each lane builds, and the other files it reads. Paths that
# end in "/" are directories.
LANES = [
    Lane("check", ["pixi", "run", "check"], tests=True,
         reached_command=["sh", "-c", "pixi run toolchain-check && pixi run lint && pixi run hpack-tables"
                          " && pixi run qpack-table && pixi run test --reached"],
         paths=["tools/lint.mojo", "tests/lint/", "scripts/lint.sh", "scripts/gen-hpack-tables.py",
                "scripts/gen-qpack-table.py", "mojo_http/h2/tables.mojo", "mojo_http/h3/tables.mojo"]),
    Lane("sanitize", ["pixi", "run", "sanitize"], tests=True, programs=["scripts/asan_control.mojo"],
         reached_command=["pixi", "run", "sanitize", "--reached"],
         paths=["scripts/sanitize.sh"]),
    Lane("asgi-check", ["pixi", "run", "asgi-check"], env={"ASAN": "1"},
         programs=["examples/asgi_server.mojo"], paths=["python/", "tests/asgi/", "scripts/asgi-check.sh"],
         exercises={"core", "asgi", "ws"}),
    Lane("h2-check", ["pixi", "run", "h2-check"], env={"ASAN": "1"},
         programs=["tests/h2/h2_server.mojo"], paths=["tests/h2/", "scripts/h2-check.sh"],
         exercises={"core", "h2", "tls", "static"}),
    Lane("quic-check", ["pixi", "run", "quic-check"], env={"ASAN": "1"},
         programs=["tests/h3/h3_server.mojo", "tests/quic/interop_server.mojo", "tests/quic/quic_echo_server.mojo"],
         paths=["tests/h3/", "tests/quic/", "scripts/quic-check.sh"],
         exercises={"core", "h3", "tls", "static", "compress"}),
    Lane("api-check", ["pixi", "run", "api-check"],
         programs=["examples/api_server.mojo", "examples/portable_api.mojo", "tests/api/*_server.mojo"],
         # the servers it generates import the API layer
         paths=["mojo_http/api/", "tests/api/", "tools/openapi_to_mojo.py", "scripts/api-check.sh"],
         exercises={"core", "api", "middleware"}),
    Lane("ws-check", ["pixi", "run", "ws-check"], env={"ASAN": "1"},
         programs=["tests/ws/ws_server.mojo"], paths=["tests/ws/", "scripts/ws-check.sh"],
         exercises={"core", "ws", "compress", "h2", "tls"}),
    Lane("ws-check-release", ["pixi", "run", "ws-check"],
         programs=["tests/ws/ws_server.mojo"], paths=["tests/ws/", "scripts/ws-check.sh"],
         exercises={"core", "ws", "compress", "h2", "tls"}),
    Lane("ws-proxy-check", ["pixi", "run", "ws-proxy-check"],
         programs=["tests/ws/ws_server.mojo", "tests/ws/ws_proxy.mojo"], paths=["tests/ws/", "scripts/ws-proxy-check.sh"],
         exercises={"core", "ws", "compress", "proxy", "client"}),
    Lane("grpc-proxy-check", ["pixi", "run", "grpc-proxy-check"],
         programs=["tests/grpc/codegen/kitchen_server.mojo", "tests/grpc/proxy/gateway.mojo"],
         paths=["tests/grpc/", "tools/proto_to_mojo.py", "scripts/grpc-proxy-check.sh"],
         exercises={"core", "grpc", "h2", "tls", "proxy"}),
    Lane("h3-grpc-ws-check", ["pixi", "run", "h3-grpc-ws-check"],
         programs=["tests/h2/h2_server.mojo", "tests/ws/ws_server.mojo", "tests/ws/ws_proxy.mojo",
                   "tests/grpc/proxy/gateway.mojo"],
         paths=["tests/h3/h3_grpc_ws_check.py", "tests/grpc/", "scripts/h3-grpc-ws-check.sh"],
         exercises={"core", "h3", "grpc", "ws", "proxy", "h2", "tls"}),
    Lane("outbound-check", ["pixi", "run", "outbound-check"],
         programs=["examples/outbound_app.mojo", "tests/client/borrow_driver.mojo", "tests/client/client_driver.mojo"],
         paths=["tests/client/", "scripts/outbound-check.sh"],
         exercises={"core", "client", "tls", "h2", "compress"}),
    Lane("mtls-check", ["pixi", "run", "mtls-check"],
         programs=["tests/tls/mtls_server.mojo", "tests/client/client_driver.mojo"],
         paths=["tests/tls/mtls_check.py", "tests/tls/certs/", "scripts/mtls-check.sh"],
         exercises={"core", "tls", "client"}),
    Lane("regex-check", ["pixi", "run", "regex-check"],
         programs=["tests/fuzz/oracle.mojo"], paths=["tests/regex/", "scripts/regex-check.sh"],
         exercises={"regex"}),
    Lane("compress-check", ["pixi", "run", "compress-check"],
         programs=["tests/compress/gz.mojo"], paths=["tests/compress/", "scripts/compress-check.sh"],
         exercises={"compress"}),
    Lane("proto-fuzz", ["pixi", "run", "proto-fuzz"],
         programs=["tests/fuzz/proto.mojo"], paths=["scripts/proto-fuzz.sh"],
         exercises={"core", "h2", "h3", "ws", "tls", "api"}),
    Lane("net-fuzz", ["pixi", "run", "net-fuzz"],
         programs=["tests/h2/h2_server.mojo", "tests/ws/ws_server.mojo", "tests/h3/h3_server.mojo"],
         paths=["tests/fuzz/net_fuzz.py", "tests/fuzz/h3_fuzz.py", "scripts/net-fuzz.sh"],
         exercises={"core", "h2", "h3", "ws", "tls"}),
    Lane("fuzz", ["pixi", "run", "fuzz"],
         programs=["tests/fuzz/oracle.mojo"], paths=["tests/fuzz/fuzz.py", "tests/fuzz/fuzz_app.py", "tests/fuzz/run.sh"],
         exercises={"api", "regex"}),
    Lane("tls-interop", ["pixi", "run", "tls-interop"],
         programs=["examples/hello_server.mojo"], paths=["tests/tls/", "scripts/tls-interop.sh"],
         exercises={"core", "tls"}),
    Lane("tlsfuzzer", ["pixi", "run", "tlsfuzzer"],
         programs=["examples/hello_server.mojo", "tests/tls/bogo/shim.mojo", "tests/tls/mtls_server.mojo"],
         paths=["tests/tls/", "scripts/tlsfuzzer.sh"],
         exercises={"core", "tls"}),
    Lane("bogo", ["pixi", "run", "bogo"],
         programs=["tests/tls/bogo/shim.mojo"], paths=["tests/tls/bogo/", "scripts/bogo.sh"],
         exercises={"tls"}),
    Lane("redis-check", ["pixi", "run", "redis-check"],
         programs=["tests/redis/redis_check.mojo"], paths=["tests/redis/", "scripts/redis-check.sh"],
         exercises={"core", "redis", "client"}),
    Lane("pg-check", ["pixi", "run", "pg-check"],
         programs=["tests/pg/pg_check.mojo"], paths=["tests/pg/", "scripts/pg-check.sh"],
         exercises={"core", "pg"}),
    Lane("app-check", ["pixi", "run", "app-check"],
         programs=["examples/forms/summarizer.mojo", "examples/forms/api.mojo", "examples/forms/gateway.mojo"],
         paths=["examples/forms/", "tests/app/", "tools/proto_to_mojo.py", "scripts/app-check.sh"],
         exercises={"core", "api", "middleware", "pg", "grpc", "proxy", "h2", "tls", "template", "static", "cache"}),
    Lane("soak", ["pixi", "run", "soak"],
         programs=["tests/soak/soak_server.mojo"], paths=["tests/soak/", "scripts/soak.sh"],
         exercises={"core", "h2", "tls", "static"}),
    Lane("ws-autobahn", ["pixi", "run", "ws-autobahn"],
         programs=["tests/ws/ws_server.mojo"], paths=["tests/ws/", "scripts/ws-autobahn.sh"],
         exercises={"core", "ws", "compress"}),
    Lane("ws-client-autobahn", ["pixi", "run", "ws-client-autobahn"],
         programs=["tests/ws/ws_client.mojo"], paths=["tests/ws/", "scripts/ws-client-autobahn.sh"],
         exercises={"core", "ws", "client", "compress"}),
    Lane("grpc-codegen-check", ["pixi", "run", "grpc-codegen-check"],
         programs=["tests/grpc/codegen/kitchen_client.mojo", "tests/grpc/codegen/kitchen_server.mojo"],
         paths=["tests/grpc/", "tools/proto_to_mojo.py", "scripts/grpc-codegen-check.sh"],
         exercises={"core", "grpc", "h2"}),
]

# The library's areas, the most specific first. A file under mojo_http/
# that none of these names is "core".
AREAS = [
    ("mojo_http/quic/", "h3"), ("mojo_http/h3/", "h3"), ("mojo_http/net/udp.mojo", "h3"),
    ("mojo_http/h2/", "h2"), ("mojo_http/http/relay_h2.mojo", "h2"),
    ("mojo_http/tls/", "tls"),
    ("mojo_http/http/websocket.mojo", "ws"), ("mojo_http/client/websocket.mojo", "ws"),
    ("mojo_http/grpc/", "grpc"),
    ("mojo_http/api/", "api"), ("mojo_http/middleware/", "middleware"), ("mojo_http/http/middleware.mojo", "middleware"),
    ("mojo_http/asgi/", "asgi"),
    ("mojo_http/pg/", "pg"), ("mojo_http/redis/", "redis"), ("mojo_http/regex/", "regex"),
    ("mojo_http/template/", "template"), ("mojo_http/cache/", "cache"),
    ("mojo_http/compress/", "compress"), ("mojo_http/http/compress.mojo", "compress"),
    ("mojo_http/client/", "client"),
    ("mojo_http/http/proxy.mojo", "proxy"), ("mojo_http/http/relay.mojo", "proxy"), ("mojo_http/http/upstream.mojo", "proxy"),
    ("mojo_http/http/static.mojo", "static"),
]


def area(path):
    """A library file's area, or None for a file outside the library."""
    if not path.startswith("mojo_http/"):
        return None
    for prefix, name in AREAS:
        if _under(path, [prefix]):
            return name
    return "core"


# A change to one of these reaches every lane.
EVERYTHING = ["pixi.toml", "pixi.lock", "toolchain/", "tests/buildkey.py", "tests/run.sh", "scripts/lanes.py"]
# Nothing a lane builds or reads: documentation and the site.
NOTHING = ["docs/", "site/", "bench/", "probes/", "README.md", "CHANGELOG.md", "SECURITY.md", "LICENSE",
           ".github/", "build/"]


def _under(path, prefixes):
    return any(path == p or (p.endswith("/") and path.startswith(p)) for p in prefixes)


def changed(since=None):
    """Repository-relative paths changed in the working tree, and since
    `since` if given."""
    out = set()
    status = subprocess.run(["git", "-C", ROOT, "status", "--porcelain", "--untracked-files=all"],
                            stdout=subprocess.PIPE, text=True, check=True).stdout.splitlines()
    out.update(line[3:].split(" -> ")[-1].strip('"') for line in status)
    if since:
        diff = subprocess.run(["git", "-C", ROOT, "diff", "--name-only", f"{since}...HEAD"],
                              stdout=subprocess.PIPE, text=True, check=True).stdout.splitlines()
        out.update(diff)
    return sorted(p for p in out if p)


def programs_of(lane):
    import glob
    out = []
    for p in lane.programs:
        out.extend(sorted(glob.glob(os.path.join(ROOT, p))) if "*" in p else [os.path.join(ROOT, p)])
    return out


def affected(paths):
    """{lane name: reason} for the lanes `paths` reach."""
    if not paths:
        return {}
    every = [p for p in paths if _under(p, EVERYTHING)]
    if every:
        return {lane.name: "everything is built with " + every[0] for lane in LANES}
    mojo = {os.path.join(ROOT, p) for p in paths if p.endswith(".mojo")}
    named = set()
    for lane in LANES:
        named.update(lane.paths)
    unknown = [p for p in paths if not p.endswith(".mojo") and not p.endswith(".md") and not _under(p, NOTHING)
               and not any(_under(p, lane.paths) for lane in LANES) and not p.startswith("tests/")]
    if unknown:
        return {lane.name: "no lane names " + unknown[0] for lane in LANES}
    reached_tests = buildkey.reached(paths) if any(lane.tests for lane in LANES) else []
    out = {}
    for lane in LANES:
        own = [p for p in paths if _under(p, lane.paths)]
        if own:
            out[lane.name] = "its file " + own[0]
            continue
        hit = None
        for program in programs_of(lane):
            files, _ = buildkey.sources(program)
            for path in sorted(files & mojo):
                rel = os.path.relpath(path, ROOT)
                where = area(rel)
                # a library file: only if this lane's traffic goes through
                # its area (or no lane names the area at all)
                if where is None or where in lane.exercises or where not in EXERCISED:
                    hit = f"{os.path.relpath(program, ROOT)} is built from {rel}" + (f" ({where})" if where else "")
                    break
            if hit:
                break
        if hit:
            out[lane.name] = hit
        elif lane.tests and reached_tests:
            out[lane.name] = f"{len(reached_tests)} test program(s), e.g. {reached_tests[0]}"
    return out


EXERCISED = set()


def lint():
    """Mojo paths each lane's script names that the table leaves out."""
    import re
    bad = 0
    for lane in LANES:
        script = next((p for p in lane.paths if p.startswith("scripts/") and p.endswith(".sh")), None)
        if not script:
            continue
        text = open(os.path.join(ROOT, script)).read()
        for m in sorted(set(re.findall(r"(?:examples|tests)/[A-Za-z0-9_/]+\.mojo", text))):
            if os.path.isfile(os.path.join(ROOT, m)) and os.path.join(ROOT, m) not in programs_of(lane):
                if not any(m.startswith(p) for p in lane.paths if p.endswith("/")):
                    print(f"{lane.name}: {script} names {m}, which the table does not")
                    bad += 1
    print(f"lanes lint: {bad} problem(s)")
    return 1 if bad else 0


def run(names, since, everything):
    os.makedirs(os.path.join(ROOT, "build", "lanes"), exist_ok=True)
    summary = os.path.join(ROOT, "build", "lanes", "summary.log")
    lock = os.environ.get("LANES_LOCK")
    failed = []
    with open(summary, "w") as log:
        for lane in LANES:
            if lane.name not in names:
                continue
            env = dict(os.environ, **lane.env)
            command = list(lane.command)
            if lane.reached_command and not everything:
                command = list(lane.reached_command)
                if since:
                    env["REACHED_SINCE"] = since
            if lock:
                command = ["flock", lock] + command
            t0 = time.time()
            out = os.path.join(ROOT, "build", "lanes", lane.name + ".out")
            with open(out, "w") as f:
                code = subprocess.run(command, cwd=ROOT, env=env, stdout=f, stderr=subprocess.STDOUT).returncode
            line = f"{lane.name}: {'ok' if code == 0 else f'FAILED ({code})'} after {time.time() - t0:.0f} s"
            print(line, flush=True)
            log.write(line + "\n")
            log.flush()
            if code:
                failed.append(lane.name)
    print(f"lanes: {len(names) - len(failed)} of {len(names)} ok" + (f"; failed: {' '.join(failed)}" if failed else ""))
    return 1 if failed else 0


def main(argv):
    args = argv[1:]
    if not args or args[0] not in ("list", "affected", "run", "lint"):
        print(__doc__.strip())
        return 2
    cmd, rest = args[0], args[1:]
    since = None
    if "--since" in rest:
        i = rest.index("--since")
        since = rest[i + 1]
        rest = rest[:i] + rest[i + 2:]
    if cmd == "list":
        for lane in LANES:
            print(f"{lane.name:20s} {' '.join(lane.command)}{' ' + str(lane.env) if lane.env else ''}")
        return 0
    if cmd == "lint":
        return lint()
    if cmd == "affected":
        paths = rest or changed(since)
        hits = affected(paths)
        for lane in LANES:
            if lane.name in hits:
                print(f"{lane.name:20s} {hits[lane.name]}")
        print(f"== {len(hits)} of {len(LANES)} lanes reached by {len(paths)} changed file(s)")
        return 0
    # run
    everything = "--all" in rest
    if everything:
        names = [lane.name for lane in LANES]
        rest.remove("--all")
    elif rest:
        names = rest
    else:
        names = list(affected(changed(since)))
    if not names:
        print("lanes: nothing reached")
        return 0
    return run(names, since, everything or bool(rest))


for _lane in LANES:
    EXERCISED |= _lane.exercises

if __name__ == "__main__":
    sys.exit(main(sys.argv))
