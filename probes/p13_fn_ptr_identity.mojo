# Probe 13: are thin function pointer values canonical?
# The same function converted to `def(Int) thin -> None` at different sites
# can produce different addresses (thunks), so the runtime must never
# identify frames or tasks by comparing callback pointers.

@always_inline
def fn_addr(f: def(Int) thin -> None) -> Int:
    var cell = f
    return Pointer(to=cell).unsafe_bitcast[Int]()[]


def empty_cb(x: Int):
    pass


def busy_cb(x: Int):
    if x == 12345:
        print("never")


@no_inline
def addr_empty_elsewhere() -> Int:
    return fn_addr(empty_cb)


@no_inline
def addr_busy_elsewhere() -> Int:
    return fn_addr(busy_cb)


def main():
    var e1 = fn_addr(empty_cb)
    var e2 = addr_empty_elsewhere()
    var b1 = fn_addr(busy_cb)
    var b2 = addr_busy_elsewhere()
    print("empty body: main", e1, "other", e2, "->", "same" if e1 == e2 else "DIFFERENT")
    print("real body : main", b1, "other", b2, "->", "same" if b1 == b2 else "DIFFERENT")
