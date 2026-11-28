# EXPECT: compiler crash (with an awaitable of mojo_http's request context in
# the body instead: "cannot guarantee tail call due to mismatched return
# types", "failed to lower module to LLVM IR")
# FIXED: c13 42 0
# (Mojo 1.2.0, found 2026-11-03 building async dependency cleanup.) An
# `__async` trait method with a parameter of the trait's associated type,
# `value: Self.Out`, called from generic code, where the conforming type's
# `Out` is register-passable (`Int`, `Bool`). With `Out = String`, or with
# `ref value` in both the trait and the conformance, it builds and runs.
# mojo_http.api's `AsyncCleanup` takes `ref value: Self.Out` for this. Needs
# -I <repo root>. If this builds, expect "c13 42 0".
from mojo_http.runtime import Runtime, sleep_ms
from mojo_http.runtime.executor import spawn_raising


trait Hook(Copyable, Deinitable):
    comptime Out: Copyable & Deinitable = Self

    __async def finish(self, value: Self.Out) raises:
        ...


struct Counter(Hook):
    comptime Out = Int
    var step: Int

    def __init__(out self, step: Int):
        self.step = step

    __async def finish(self, value: Int) raises:
        _ = __await sleep_ms(1)
        print("c13", value + self.step, end=" ")


__async def run[H: Hook](hook: Int, value: Int) -> Int:
    var t = spawn_raising(
        Pointer[H, ImmUntrackedOrigin](unsafe_from_address=hook)[].finish(
            Pointer[H.Out, ImmUntrackedOrigin](unsafe_from_address=value)[]
        )
    )
    try:
        __await t^.join_linked()
    except:
        return 1
    return 0


def main():
    var hook = Counter(1)
    var value = 41
    var rt = Runtime()
    print(rt.block_on(run[Counter](Int(Pointer(to=hook)), Int(Pointer(to=value)))))
    _ = hook^
    _ = value
