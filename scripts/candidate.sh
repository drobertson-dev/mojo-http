#!/bin/sh
# Run the test suite and probes with a candidate (e.g. source-built, patched)
# Mojo compiler, alongside the pinned release lane. The release toolchain
# stays the project default; this lane shows which envelope rules a candidate
# relaxes and catches regressions in either direction.
#
#   pixi run test-candidate [FILTER]
#   MOJO_CANDIDATE=/path/to/mojo-launcher pixi run test-candidate
#
# Default: the validated source build in sibling ../mojo-native-http
# (override with COMPILER_LAB=path). The historical ../http-mojo checkout is
# a fallback. This lane checks the frozen compiler, runtime libraries
# and stdlib against the selected manifest before and after
# the run, and holds a shared lock on the lock file the manifest names
# (`lock_file`: the frozen snapshot's use.lock since the lab's M3; older
# manifests: source-work.lock) so a rebuild or re-freeze cannot swap the
# toolchain mid-run. If one is in progress, the lane skips instead of waiting.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
if [ -n "${COMPILER_LAB:-}" ]; then
    LAB=$COMPILER_LAB
elif [ -d "$ROOT/../mojo-native-http" ]; then
    LAB=$(cd "$ROOT/../mojo-native-http" && pwd)
else
    LAB=$(cd "$ROOT/.." && pwd)/http-mojo
fi
if [ -f "$LAB/build/toolchain/selected.json" ]; then
    MANIFEST=$LAB/build/toolchain/selected.json
else
    MANIFEST=$LAB/compiler-lab/validated-candidate.json
fi
LOCK=$LAB/$(perl -MJSON::PP -e '
    open(my $fh, "<", shift) or exit;
    my $m = decode_json(do { local $/; <$fh> });
    print $m->{lock_file} // "build/compiler-lab/source-work.lock";
' "$MANIFEST" 2>/dev/null)

# Print the launcher named by the manifest after checking every recorded
# artifact hash; exit 1 if anything is missing or drifted.
verify() {
    perl -MJSON::PP -MDigest::SHA -e '
        my ($manifest, $lab) = @ARGV;
        open(my $fh, "<", $manifest) or die "no manifest: $manifest\n";
        my $m = decode_json(do { local $/; <$fh> });
        my $sha = sub { my $d = Digest::SHA->new(256); $d->addfile($_[0]); $d->hexdigest };
        for my $name (sort keys %{$m->{artifacts}}) {
            my $a = $m->{artifacts}{$name} or next;
            -f $a->{path} && $sha->($a->{path}) eq $a->{sha256}
                or die "candidate artifact missing or changed: $name\n";
        }
        for my $f (sort keys %{$m->{stdlib_files} || {}}) {
            my $p = "$m->{stdlib_root}/$f";
            -f $p && $sha->($p) eq $m->{stdlib_files}{$f}
                or die "candidate stdlib file missing or changed: $f\n";
        }
        my $l = "$lab/$m->{launcher}";
        -f $l && $sha->($l) eq $m->{launcher_sha256} or die "candidate launcher changed\n";
        print "$l\n";
    ' "$MANIFEST" "$LAB"
}

if [ "${_CANDIDATE_LOCKED:-}" = "" ]; then
    if [ -z "${MOJO_CANDIDATE:-}" ] && [ -f "$LOCK" ]; then
        # Re-run this script holding a shared lock (the fd stays open across
        # exec). Exit 75 when the lab holds its exclusive build lock.
        _CANDIDATE_LOCKED=1 exec perl -MFcntl=:flock -e '
            $^F = 255;  # keep the lock fd open across exec
            open(my $fh, "<", shift) or die "cannot open lock\n";
            flock($fh, LOCK_SH | LOCK_NB) or do {
                print "compiler-lab is rebuilding or re-freezing the candidate; skipping candidate lane\n";
                exit 75;
            };
            exec @ARGV or die "exec failed\n";
        ' "$LOCK" sh "$0" "$@"
    fi
fi

if [ -n "${MOJO_CANDIDATE:-}" ]; then
    CAND=$MOJO_CANDIDATE
else
    if [ ! -f "$MANIFEST" ]; then
        echo "no validated candidate ($MANIFEST); set MOJO_CANDIDATE. Skipping."
        exit 0
    fi
    CAND=$(verify) || exit 1
fi
if [ ! -x "$CAND" ]; then
    echo "candidate compiler not found ($CAND); set MOJO_CANDIDATE. Skipping."
    exit 0
fi
echo "== candidate: $CAND ($("$CAND" --version 2>/dev/null | tail -1))"
# The sources use the __async/__await keywords (Mojo 1.2+; upstream source
# from 2026-10-02 on). An older candidate cannot parse them: skip, don't fail.
mkdir -p "$ROOT/build"
printf '__async def _f() -> Int:\n    return 1\n\n\ndef main():\n    _ = _f\n' > "$ROOT/build/keyword-check.mojo"
if ! "$CAND" build "$ROOT/build/keyword-check.mojo" -o "$ROOT/build/keyword-check" >/dev/null 2>&1; then
    echo "candidate predates the __async/__await keywords (built from Mojo source"
    echo "before 2026-10-02); rebuild it from a newer revision. Skipping."
    exit 0
fi
status=0
MOJO="$CAND" OUT="$ROOT/build/candidate-tests" sh "$ROOT/tests/run.sh" "${1:-}" || status=1
MOJO="$CAND" OUT="$ROOT/build/candidate-probes" sh "$ROOT/probes/run.sh" \
    | grep -E "^p[0-9]|^c0|BROKEN|-> OK|BUILT|failed as|EXIT" || true
if [ -z "${MOJO_CANDIDATE:-}" ]; then
    verify >/dev/null || { echo "candidate changed during the run: results invalid"; exit 1; }
    echo "== candidate artifacts unchanged after the run"
fi
exit $status
