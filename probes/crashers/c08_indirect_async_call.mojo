# EXPECT: build failure "TODO: indirect calls to async functions not yet supported"
# FIXED: direct 12 (expect 12) table 3 30 (expect 3 30) loop 68 (expect 68)
# Calling an `__async def` through a runtime function value (compiler finding
# C8; Modular's TODO(MOCO-788) in MojoParser/UncheckedCallEmission.cpp).
# Acceptance test for an implementation: a value picked at runtime from a
# table is called and awaited, both directly and through a loop, and each
# result is checked. Stdlib AsyncRT only. Expected output once supported:
#   direct 12 (expect 12) table 3 30 (expect 3 30) loop 68 (expect 68)
from std.runtime._asyncrt import _run, create_task

comptime Handler = __async def(Int) thin -> Int


__async def double(x: Int) -> Int:
    return 2 * x


__async def tenfold(x: Int) -> Int:
    return __await create_task(one()) * 10 * x  # suspends before returning


__async def one() -> Int:
    return 1


__async def call(h: Handler, x: Int) -> Int:
    return __await h(x)


__async def sum_all(n: Int) -> Int:
    var table = List[Handler]()
    table.append(double)
    table.append(tenfold)
    var total = 0
    var i = 0
    while i < n:
        var h = table.unsafe_get(i % 2)
        total += __await h(i + 1)
        i += 1
    return total


def main():
    var picked: Handler = double if String("ab").byte_length() == 2 else tenfold
    var direct = _run(call(picked, 6))
    var a = _run(call(double, 1)) + 1
    var b = _run(call(tenfold, 3))
    print("direct", direct, "(expect 12) table", a, b, "(expect 3 30) loop", _run(sum_all(4)), "(expect 68)")
