# EXPECT: build failure "'pop.store' op failed to verify that pointer element type"
# FIXED: 10
# (Mojo 1.2.0, found 2026-11-01.) In a raising coroutine, an `Int` returned
# by a raising call and still live after a later `__await`, before the first
# suspension or after one. A raising call has two results, its error flag
# and its value; the release's async lowering spills only the first into the
# value's frame slot (a Bool stored through an index pointer).
# mojo-native-http's patch 0005 (store-all-spilled-results) stores each
# surviving result in its own slot. Workarounds: get the value from a
# non-raising helper, or after the last suspension. Binding it in a `try`
# that re-raises builds, but loses a field in other shapes (probes/p22).
# A String result builds and is right. If this builds, expect "10". Needs
# -I <repo root>.
from mojo_http.runtime import Runtime, sleep_ms
from mojo_http.runtime.executor import spawn_raising


@no_inline
def first(n: Int) raises -> Int:
    if n < 0:
        raise Error("negative")
    return n * 2


__async def task(n: Int) raises -> Int:
    var at = first(n)
    _ = __await sleep_ms(1)
    return at


__async def root(n: Int) -> Int:
    var h = spawn_raising(task(n))
    try:
        return __await h^.join_linked()
    except:
        return -1


def main():
    var rt = Runtime()
    print(rt.block_on(root(5)))
