#!/bin/sh
# Guard for compiler bug C16: fail if any program here makes an LLVM `tail`
# call that receives an address of the caller's stack. Mojo 1.2 emits such
# calls, and the optimizer may then drop the caller's stores into that
# memory (it happened to a TLS KeyUpdate: wrong keys). Fix a site by keeping
# the buffer off the stack (a heap struct, the session) or inlining the
# callee; see docs/findings/compiler.md C16.
#
#   pixi run tail-scan
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
OUT=build/tail-scan
mkdir -p "$OUT"
status=0
# Negative control: probe p19 (the C16 repro) must be flagged.
mojo build --emit llvm probes/p19_var_arg_second_call.mojo -o "$OUT/p19.ll" >"$OUT/p19.log" 2>&1
case $(python3 tools/tail_alloca_scan.py "$OUT/p19.ll" | tail -1) in
"== 0 "* | "") echo "FAIL negative control: the scan finds nothing in probe p19"; exit 1 ;;
*) echo "negative control: probe p19 flagged (the scan works)" ;;
esac
for prog in examples/hello_server.mojo examples/echo_server.mojo tests/tls/bogo/shim.mojo; do
    name=$(basename "$prog" .mojo)
    if ! mojo build --emit llvm -I . "$prog" -o "$OUT/$name.ll" >"$OUT/$name.log" 2>&1; then
        echo "FAIL $prog: IR build failed (see $OUT/$name.log)"
        status=1
        continue
    fi
    result=$(python3 tools/tail_alloca_scan.py "$OUT/$name.ll")
    echo "$prog: $(echo "$result" | tail -1 | sed 's/^== //')"
    case $(echo "$result" | tail -1) in
    "== 0 "*) ;;
    *)
        echo "$result" | sed '$d' | sed 's/^/    /'
        status=1
        ;;
    esac
done
exit $status
