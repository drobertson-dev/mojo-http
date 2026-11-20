# EXPECT: the build never finishes (no message; stopped by the runner's timeout)
# FIXED: 1
# (Mojo 1.2.0, found 2026-11-19 in the Forms example's feed.) A loop whose
# condition reads a field of the struct an await returned, the same variable
# given the next await's result in the body: `var st = __await box.next()`,
# `while st.code == 0: ...; st = __await box.next()`. The compiler runs until
# it is killed. With the awaited struct read where it is made and the loop
# on a plain Bool, it builds (envelope rule 13; the lint's E6). The same loop
# over `sleep_ms`, whose awaitable is simpler, builds: the mailbox's waits in
# a loop with early returns. Not known on mojo-native-http's patches. Needs
# -I <repo root>. If this builds, expect "1".
from mojo_http.runtime import Runtime, now_ns
from mojo_http.runtime.hub import Hub


__async def task(hub: Hub) -> Int:
    var box = hub.subscribe("t")
    _ = hub.publish("t", "one")
    var total = 0
    var st = __await box.next(now_ns() + 50_000_000)
    while st.code == 0:
        total += 1
        st = __await box.next(now_ns() + 50_000_000)
    return total


def main():
    var hub = Hub()
    var rt = Runtime()
    print(rt.block_on(task(hub)))
