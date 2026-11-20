# EXPECT: compiler crash, e.g. "failed to lower module to LLVM IR" (Mojo 1.2.0)
# FIXED: result 3 (expect 3)
# An `Optional[Int]` used in a coroutine before its first `__await` (here
# only to compute an Int; nothing Optional lives across the suspension).
# The same line after the `__await`, or in a `@no_inline` helper, builds.
# The message varies: "parsed use-list orders were invalid", "Operand is
# null / store {} undef", "'pop.pointer.bitcast' has a null operand",
# "'pop.union.bitcast' op operand #0 must be pointer to a parameterized
# union type". Bounds-checked List indexing hits it through check_bounds'
# `Optional[SourceLocation]` argument (c06). Stdlib AsyncRT only. Builds and
# prints 3 on the http-mojo lab's patched compilers.
# Report draft: docs/upstream-reports/04-optional-before-first-await-crashes.md
from std.runtime._asyncrt import _run, create_task


__async def one() -> Int:
    return 1


__async def run(n: Int) -> Int:
    var v = Optional[Int](None).or_else(n)
    var t = __await create_task(one())
    return t + v


def main():
    print("result", _run(run(2)), "(expect 3)")
