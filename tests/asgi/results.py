"""Results for the ASGI checkers, in the shared result contract
(tests/compat/README.md): every case is pass, fail, unsupported or not_run.

    r = Results("asgi_check")
    r.check("scope.method", seen["method"] == "POST", seen["method"])
    r.not_run("h2.cookies", "no HTTP/2 client (hyperframe, hpack)")
    sys.exit(r.finish())

Lines go to stdout as before ("ok   ...", "FAIL ...", and "skip" for the
other two); `--json PATH` on a checker's command line also writes them as a
JSON list of {case_id, status, reason, observations}. A harness adds the
evidence about the server, its build and the interpreter. Only fail makes
the exit status nonzero: unsupported and not_run are never passes, but they
are reported, not failed.
"""

import json
import sys


class Results:
    def __init__(self, checker, argv=None):
        self.checker = checker
        self.items = []
        argv = sys.argv if argv is None else argv
        self.json_path = argv[argv.index("--json") + 1] if "--json" in argv else None

    def add(self, case_id, status, reason="", observations=None):
        self.items.append({
            "case_id": case_id,
            "status": status,
            "reason": reason,
            "observations": observations if observations is not None else {},
        })
        mark = {"pass": "ok  ", "fail": "FAIL", "unsupported": "skip", "not_run": "skip"}[status]
        tail = "" if status == "pass" else "  " + (status + ": " if status != "fail" else "") + reason
        print(f"{mark} {case_id}{tail}", flush=True)

    def check(self, case_id, cond, detail="", observations=None):
        self.add(case_id, "pass" if cond else "fail", "" if cond else str(detail), observations)
        return cond

    def not_run(self, case_id, reason, observations=None):
        self.add(case_id, "not_run", reason, observations)

    def unsupported(self, case_id, reason, observations=None):
        self.add(case_id, "unsupported", reason, observations)

    def guard(self, *case_ids):
        """`with r.guard("a", "b"):` around the requests of cases a and b: an
        exception (a refused connection, a protocol error, a timeout) makes
        those of them not yet reported fail, and the checker goes on."""
        return _Guard(self, case_ids)

    def recorded(self, case_id):
        return any(item["case_id"] == case_id for item in self.items)

    def finish(self):
        counts = {}
        for item in self.items:
            counts[item["status"]] = counts.get(item["status"], 0) + 1
        if self.json_path:
            with open(self.json_path, "w") as f:
                json.dump({"checker": self.checker, "results": self.items}, f, indent=1)
        failed = counts.get("fail", 0)
        others = ", ".join(f"{counts[s]} {s}" for s in ("unsupported", "not_run") if counts.get(s))
        print(("== all passed" if not failed else f"== {failed} failed") + (f" ({others})" if others else ""))
        return 1 if failed else 0


class NotRun(Exception):
    """Raised inside `with r.guard(...)`: its cases are not_run, with this
    reason, instead of failed."""


class _Guard:
    def __init__(self, results, case_ids):
        self.results = results
        self.case_ids = case_ids

    def __enter__(self):
        return self

    def __exit__(self, kind, error, trace):
        if kind is None or not issubclass(kind, Exception):
            return False
        for case_id in self.case_ids:
            if not self.results.recorded(case_id):
                if issubclass(kind, NotRun):
                    self.results.not_run(case_id, str(error))
                else:
                    self.results.add(case_id, "fail", f"{kind.__name__}: {error}")
        return True


def run(results, main):
    """Run a checker's `main(results)`; whatever it raises, the results so
    far are reported (and written with --json), the error as a fail."""
    try:
        main(results)
    except Exception as error:
        results.add("checker.error", "fail", f"{type(error).__name__}: {error}")
    return results.finish()
