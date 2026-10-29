#!/bin/sh
# Guards for two silent miscompiles of Mojo 1.2, on the IR of the examples
# and the BoGo shim (docs/findings/compiler.md):
# - C16: an LLVM `tail` call that receives an address of the caller's stack.
#   The optimizer may then drop the caller's stores into that memory (it
#   happened to a TLS KeyUpdate: wrong keys). Fix a site by keeping the
#   buffer off the stack (a heap struct, the session) or inlining the callee.
# - C17: a load, store or call on a stack slot after its llvm.lifetime.end
#   (a field store after a `mut self` call, probe p20). Fix a site by
#   assigning a whole new value instead of the field.
#
#   pixi run tail-scan
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
OUT=build/tail-scan
mkdir -p "$OUT"
status=0
# Negative controls: each scan must flag its probe.
control() { # probe scanner what
    name=$(basename "$1" .mojo)
    mojo build --emit llvm "$1" -o "$OUT/$name.ll" >"$OUT/$name.log" 2>&1
    case $(python3 "$2" "$OUT/$name.ll" | tail -1) in
    "== 0 "* | "") echo "FAIL negative control: the $3 scan finds nothing in $name"; exit 1 ;;
    *) echo "negative control: $name flagged (the $3 scan works)" ;;
    esac
}
control probes/p19_var_arg_second_call.mojo tools/tail_alloca_scan.py tail-call
control probes/p20_field_store_after_mutating_call.mojo tools/lifetime_scan.py lifetime
control probes/p21_field_store_variants.mojo tools/lifetime_scan.py lifetime
for prog in examples/hello_server.mojo examples/echo_server.mojo examples/app_server.mojo examples/portable_app.mojo tests/ws/ws_server.mojo tests/tls/bogo/shim.mojo; do
    name=$(basename "$prog" .mojo)
    if ! mojo build --emit llvm -I . "$prog" -o "$OUT/$name.ll" >"$OUT/$name.log" 2>&1; then
        echo "FAIL $prog: IR build failed (see $OUT/$name.log)"
        status=1
        continue
    fi
    for scanner in tools/tail_alloca_scan.py tools/lifetime_scan.py; do
        result=$(python3 "$scanner" "$OUT/$name.ll")
        echo "$prog: $(echo "$result" | tail -1 | sed 's/^== //')"
        case $(echo "$result" | tail -1) in
        "== 0 "*) ;;
        *)
            echo "$result" | sed '$d' | sed 's/^/    /'
            status=1
            ;;
        esac
    done
done
exit $status
