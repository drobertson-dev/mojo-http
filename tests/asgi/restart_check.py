#!/usr/bin/env python3
"""A server process that dies once it is serving is replaced (the
launcher with --workers 2; mojo_http/asgi/processes.mojo): one is killed
with SIGKILL, as a crash would end it; the supervisor says so in its log,
and starts another, which says it listens; requests go on being answered.

    python3 tests/asgi/restart_check.py http://127.0.0.1:8000 SERVER_LOG
"""

import json
import os
import signal
import sys
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # run with -I, which leaves it out

from results import Results, run  # noqa: E402


def pid(base):
    with urllib.request.urlopen(base + "/pid", timeout=5) as r:
        return json.loads(r.read())["pid"]


def lines(log, text):
    with open(log, errors="replace") as f:
        return [line for line in f if text in line]


def checks(r):
    base, log = sys.argv[1], sys.argv[2]
    with r.guard("launcher.restart_after_crash"):
        listening = len(lines(log, "mojo_http listening on"))
        victim = pid(base)
        os.kill(victim, signal.SIGKILL)
        deadline = time.time() + 15
        said = []
        while time.time() < deadline and not said:
            said = lines(log, f"process {victim} exited")
            time.sleep(0.1)
        new = int(said[0].rsplit(",", 1)[1]) if said else 0
        # The new one has started once it says it listens, as each does.
        while time.time() < deadline and len(lines(log, "mojo_http listening on")) <= listening:
            time.sleep(0.1)
        answers = set()
        for _ in range(16):
            try:
                answers.add(pid(base))
            except OSError:
                pass  # a connection the killed process had taken
        alive = new > 0 and _alive(new)
        r.check("launcher.restart_after_crash",
                bool(said) and alive and len(lines(log, "mojo_http listening on")) > listening
                and bool(answers) and victim not in answers,
                f"log: {said[0].strip() if said else None!r}; answered by {sorted(answers)}")


def _alive(p):
    try:
        os.kill(p, 0)
        return True
    except OSError:
        return False


def main():
    return run(Results("restart_check"), checks)


if __name__ == "__main__":
    sys.exit(main())
