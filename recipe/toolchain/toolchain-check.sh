#!/bin/sh
# The installed conda package of the toolchain: its files are the archive's,
# byte for byte, and `mojo-patched` builds and runs programs from another
# directory.
set -eu
ENV_PREFIX=${CONDA_PREFIX:-${PREFIX:?run in the environment the package is installed in}}
TREE=$ENV_PREFIX/opt/mojo-http-toolchain
(cd "$TREE" && sha256sum -c --quiet share/mojo-http-toolchain/SHA256SUMS)
echo "ok   the toolchain's files are the archive's"
[ "$(readlink "$ENV_PREFIX/bin/mojo-patched")" = ../opt/mojo-http-toolchain/bin/mojo ]
WORK=$(mktemp -d "${TMPDIR:-/tmp}/mojo-http-toolchain-check.XXXXXX")
cd "$WORK"
mojo-patched --version
printf 'def main():\n    print("ok")\n' >plain.mojo
mojo-patched build plain.mojo -o plain
[ "$(./plain)" = ok ]
printf '__async def _f() -> Int:\n    return 1\n\n\ndef main():\n    _ = _f\n    print("ok")\n' >async.mojo
mojo-patched build async.mojo -o async
[ "$(./async)" = ok ]
[ "$(mojo-patched run plain.mojo)" = ok ]
echo "ok   mojo-patched builds and runs a plain and an async program"
cd /
rm -rf "$WORK"
