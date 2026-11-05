"""The Autobahn testsuite's results (its reports' index.json), by section.

    python3 autobahn_summary.py REPORTS/index.json

A case's behavior is OK, NON-STRICT, INFORMATIONAL, UNIMPLEMENTED or
FAILED; its close behavior is judged apart. Prints the counts per section
and every case that isn't OK or INFORMATIONAL in either. Exit status 1 if
any case FAILED or is UNIMPLEMENTED.
"""

import json
import sys
from collections import defaultdict

PASSING = ("OK", "INFORMATIONAL", "NON-STRICT")


def number(case):
    return [int(x) for x in case.split(".")]


def main():
    index = json.load(open(sys.argv[1]))
    bad = 0
    for agent, cases in index.items():
        sections = defaultdict(lambda: defaultdict(int))
        closes = defaultdict(int)
        notes = []
        for case, r in cases.items():
            sections[case.split(".")[0]][r["behavior"]] += 1
            closes[r["behaviorClose"]] += 1
            if r["behavior"] not in ("OK", "INFORMATIONAL") or r["behaviorClose"] not in ("OK", "INFORMATIONAL"):
                notes.append((case, r["behavior"], r["behaviorClose"], r.get("remoteCloseCode")))
            if r["behavior"] not in PASSING:
                bad += 1
        print("%s: %d cases" % (agent, len(cases)))
        total = defaultdict(int)
        for sec in sorted(sections, key=int):
            counts = sections[sec]
            print("  %-3s %s" % (sec, ", ".join("%s %d" % kv for kv in sorted(counts.items()))))
            for k, v in counts.items():
                total[k] += v
        print("  all %s" % ", ".join("%s %d" % kv for kv in sorted(total.items())))
        print("  close behavior: %s" % ", ".join("%s %d" % kv for kv in sorted(closes.items())))
        for case, behavior, close, code in sorted(notes, key=lambda n: number(n[0])):
            print("    %-10s %-14s close %-17s (code %s)" % (case, behavior, close, code))
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
