#!/bin/sh
# Rebuild and run every probe: the reproductions of what Modular's Mojo
# 1.2.0 gets wrong (probes/README.md), which this project's toolchain
# repairs. Re-run after any change of compiler. The crashers are programs
# 1.2.0 fails to build; one that builds is run, and where its file says
# what a fixed compiler's program prints (`# FIXED: text`), anything else
# is WRONG and fails this script: a build that succeeds with the wrong
# answer is worse than one that fails. A crasher's build is stopped after
# CRASHER_BUILD_S seconds (300): on 1.2.0 some of them never finish.
#
# This script fails (exit 1) on what it didn't expect. PROBES_LANE says what
# to expect of the `p*` probes:
#   fixed (the default; `pixi run probes`, with this project's compiler, and
#     scripts/candidate.sh, with one on trial): each builds, exits 0 and
#     prints no `BROKEN` line, and every crasher builds and runs. No
#     exceptions.
#   stock (`pixi run -e stock probes-stock`, with Modular's release): each
#     builds and exits 0, except where its file says what the release does
#     instead (`# STOCK: no build`, `# STOCK: no finish`). Their wrong
#     answers (`BROKEN` lines) are the release's known ones and aren't
#     counted: this lane shows the faults, for a report upstream. A crasher
#     that imports mojo_http is not shown: the release no longer builds
#     that library (release 0.0.3 was the last it built), so its failure would say
#     nothing about the crasher.
# MOJO selects the compiler (default: `mojo` on PATH). Paths are absolute so
# directory-changing launcher scripts work.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MOJO=${MOJO:-mojo}
OUT=${OUT:-${TMPDIR:-/tmp}/mojo-http-probes}
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)  # (absolute: this script changes directory)
cd "$ROOT/probes" || exit 1

run_with_timeout() {
    perl -e 'alarm shift; exec @ARGV' "$@"
}

LANE=${PROBES_LANE:-fixed}
bad=0
echo "== probes (expected to build and run; lane: $LANE)"
for f in p*.mojo; do
    name=${f%.mojo}
    known=""
    [ "$LANE" = stock ] && known=$(sed -n 's/^# STOCK: //p' "$f" | head -1)
    rm -f "$OUT/$name"
    if run_with_timeout 300 "$MOJO" build "$ROOT/probes/$f" -o "$OUT/$name" >"$OUT/$name.log" 2>&1 && [ -x "$OUT/$name" ]; then
        printf '%-28s ' "$name"
        run_with_timeout 60 "$OUT/$name" >"$OUT/$name.out" 2>&1
        rc=$?
        if [ $rc -eq 0 ]; then
            if [ "$LANE" = fixed ] && grep -q "BROKEN" "$OUT/$name.out"; then
                echo "ran, with a WRONG answer"
                bad=$((bad + 1))
            else
                echo "ran ok"
            fi
        elif [ "$known" = "no finish" ] && { [ $rc -eq 142 ] || [ $rc -eq 14 ]; }; then
            echo "EXIT $rc (doesn't finish, as known on Modular's release)"
        else
            echo "EXIT $rc"
            bad=$((bad + 1))
        fi
        sed 's/^/    /' "$OUT/$name.out" | tail -8
    elif [ "$known" = "no build" ]; then
        printf '%-28s BUILD FAILED, as known on Modular'"'"'s release (see %s)\n' "$name" "$OUT/$name.log"
    else
        printf '%-28s BUILD FAILED (see %s)\n' "$name" "$OUT/$name.log"
        bad=$((bad + 1))
    fi
done

echo "== crashers (Modular's release fails to build them)"
cd "$ROOT/probes/crashers" || exit 1
wrong=0
for f in c*.mojo; do
    name=${f%.mojo}
    expect=$(sed -n 's/^# EXPECT: //p' "$f" | head -1)
    fixed=$(sed -n 's/^# FIXED: //p' "$f" | head -1)
    if [ "$LANE" = stock ] && grep -qE '^[[:space:]]*(from|import)[[:space:]]+mojo_http' "$f"; then
        printf '%-40s not shown (it imports mojo_http, which this compiler no longer builds); on 0.0.3: %s\n' "$name" "$expect"
        continue
    fi
    rm -f "$OUT/$name"
    run_with_timeout "${CRASHER_BUILD_S:-300}" "$MOJO" build -I "$ROOT/probes/crashers" -I "$ROOT" "$ROOT/probes/crashers/$f" -o "$OUT/$name" >"$OUT/$name.log" 2>&1
    rc=$?
    if [ $rc -eq 0 ] && [ -x "$OUT/$name" ]; then
        run_with_timeout 60 "$OUT/$name" >"$OUT/$name.out" 2>&1
        ran=$?
        got=$(tail -1 "$OUT/$name.out")
        if [ $ran -ne 0 ]; then
            # Built, and the program then failed: not fixed, whatever it printed first.
            printf '%-40s BUILT but WRONG: exited %s (printed "%s")\n' "$name" "$ran" "$got"
            wrong=$((wrong + 1))
        elif [ -z "$fixed" ] && [ "$LANE" = fixed ]; then
            printf '%-40s BUILT and ran -> OK (fixed; printed: %s)\n' "$name" "$got"
        elif [ -z "$fixed" ]; then
            printf '%-40s BUILT (compiler may be fixed!)  printed: %s  expected to fail: %s\n' "$name" "$got" "$expect"
        elif [ "$got" = "$fixed" ]; then
            printf '%-40s BUILT and printed %s -> OK (fixed)\n' "$name" "$got"
        else
            printf '%-40s BUILT but WRONG: printed "%s", a fixed compiler prints "%s"\n' "$name" "$got" "$fixed"
            wrong=$((wrong + 1))
        fi
    elif [ "$LANE" = fixed ]; then
        # This project's compiler builds every one of them: one that it
        # does not is a fault come back.
        printf '%-40s DOES NOT BUILD (exit %s; see %s): %s\n' "$name" "$rc" "$OUT/$name.log" "$expect"
        wrong=$((wrong + 1))
    elif [ $rc -eq 142 ] || [ $rc -eq 14 ]; then
        printf '%-40s failed as expected (still building after %s s): %s\n' "$name" "${CRASHER_BUILD_S:-300}" "$expect"
    else
        printf '%-40s failed as expected: %s\n' "$name" "$expect"
    fi
done
if [ $bad -ne 0 ] || [ $wrong -ne 0 ]; then
    echo "== unexpected: $bad probe(s), $wrong crasher(s) that were wrong or did not build"
    exit 1
fi
