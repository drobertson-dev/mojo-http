# Probe 31: the address of a value on the stack, given to a function.
#
# Two things that look alike, and are not: one is the language's rule, the
# other a fault of the stock compiler.
#
# A. A value ends where it is last mentioned. An address of it taken there
#    points at nothing: the stores that filled it may be dropped, and are
#    here. Every compiler does this (the patched toolchain's too): it is
#    how Mojo's lifetimes work, and an address held as an `Int` does not
#    extend one. Envelope rule 8; the lint's E5, the one rule that is not
#    retired on the patched toolchain. Nothing is BROKEN in it: the lines
#    say what was read, and that nothing promises it. As here, the rule
#    does not wait for the statement to end: the value's last mention is
#    the evaluation of the call's arguments, so it has ended before the
#    callee runs. The same goes for a value that owns heap memory
#    (`f(Int(owned.unsafe_ptr()), owned.byte_length())`: `owned` is freed
#    before `f` is called).
#
# B. With the value kept alive after the call (a transfer, a read, a second
#    call), a function that isn't inlined must read what was stored. The
#    stock release emits the call as `tail call`, which tells LLVM that the
#    callee cannot reach the caller's stack; LLVM then drops the stores, or
#    forwards old values across the call. The second form of probes/p19's fault,
#    reached here without a `var` argument. Heap memory is not affected.
#    toolchain/checks/tail_alloca_scan.py finds such calls in a build's IR.
#    The toolchain's patch 0020 (no `tail` marker from the front end) fixes
#    it: right on the patched toolchain.
#
# Default optimization.

from std.sys import argv


@fieldwise_init
struct Changes(Movable):
    var count: Int
    var pad: Int


@no_inline
def read_count(addr: Int) -> Int:
    return Pointer[Changes, MutUntrackedOrigin](unsafe_from_address=addr)[].count


# ---- A: the address at the value's last mention (the language's rule)


@no_inline
def at_its_last_mention(n: Int) -> Int:
    var changes = Changes(0, 0)
    changes.count = n
    return read_count(Int(Pointer(to=changes)))


# ---- B: the value kept alive (the stock compiler's fault)


@no_inline
def kept_by_a_transfer(n: Int) -> Int:
    var changes = Changes(0, 0)
    changes.count = n
    var got = read_count(Int(Pointer(to=changes)))
    _ = changes^
    return got


@no_inline
def kept_by_a_read(n: Int) -> Int:
    var changes = Changes(0, 0)
    changes.count = n
    var got = read_count(Int(Pointer(to=changes)))
    return got + changes.pad


@no_inline
def read_twice(n: Int) -> Int:
    var changes = Changes(0, 0)
    changes.count = n
    var got = read_count(Int(Pointer(to=changes)))
    changes.pad = got
    var again = read_count(Int(Pointer(to=changes)))
    _ = changes^
    return got + again


@no_inline
def on_the_heap(n: Int) -> Int:
    var changes = List[Changes]()
    changes.append(Changes(n, 0))
    var got = read_count(Int(changes.unsafe_ptr()))
    _ = changes^
    return got


def check(name: StringSpan, got: Int, expect: Int):
    print(name, got, "expect", expect, "->", "OK" if got == expect else "BROKEN")


def main():
    var n = len(argv()) + 40
    var gone = at_its_last_mention(n)
    if gone == n:
        print("A address at the last mention: read", gone, "(still there this time: nothing promises it)")
    else:
        print("A address at the last mention: read", gone, "not", n, "(the value had ended: the language's rule, on every compiler)")
    check("B kept by a transfer", kept_by_a_transfer(n), n)
    check("B kept by a read", kept_by_a_read(n), n)
    check("B read twice, kept after both", read_twice(n), 2 * n)
    check("B on the heap (control)", on_the_heap(n), n)
