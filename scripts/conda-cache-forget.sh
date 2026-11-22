#!/bin/sh
# Forget what rattler's package cache keeps of packages this checkout is
# about to build again under the same name and version.
#
#   sh scripts/conda-cache-forget.sh NAME-VERSION-BUILD-PREFIX...
#
# A conda package is cached by its file name. A local rebuild of one
# version has that name again with other contents, and rattler-build was
# seen to test the copy unpacked before (the old test script, with the new
# package's files beside it). Only this project's own packages are named
# here, and only their cache entries go; they are unpacked again from
# build/conda when wanted.
set -eu
CACHE=${RATTLER_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/rattler/cache}/pkgs
[ -d "$CACHE" ] || exit 0
for prefix in "$@"; do
    case $prefix in
        mojo-http-*) ;;
        *) echo "conda-cache-forget: not one of this project's packages: $prefix" >&2; exit 2 ;;
    esac
    for entry in "$CACHE/$prefix"*; do
        [ -e "$entry" ] || continue
        rm -rf "$entry"
    done
done
