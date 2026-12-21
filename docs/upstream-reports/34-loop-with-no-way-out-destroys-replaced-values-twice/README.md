# [BUG] A loop with no way out that stores a field destroys the replaced values twice

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: present. Not on Modular's tracker.

**Reproduction:** [loop_with_no_way_out.mojo](loop_with_no_way_out.mojo) · **Fix:** [0069-a-loops-search-ends-only-on-what-its-body-gives-back.patch](0069-a-loops-search-ends-only-on-what-its-body-gives-back.patch)
<!-- status:end -->

Suggested labels: `mojo`, `compiler`.

From the security audit of this project ([where these came from](../README.md#where-these-came-from)).

### Bug description

### Actual behavior

Found in this project's own testing, not by the audit. A loop with no `break` and no
`return`, like a server's main loop:

```mojo
# A loop with no way out (no `break`, no `return`: a server's loop) that
# stores a field of a value on every pass and then reads it. Every value made
# must be destroyed once at most: after 100 passes, 102 values were made and
# one or two are alive (the fields; the last one stored may already have
# ended after its last use). Never fewer than none.
from std.ffi import external_call
from std.memory import OwnedPointer


struct Counts:
    var made: Int
    var drops: Int

    def __init__(out self):
        self.made = 0
        self.drops = 0


comptime CountsPtr = Pointer[Counts, MutUntrackedOrigin]


struct K(Movable):
    var counts: CountsPtr

    @no_inline
    def __init__(out self, counts: CountsPtr):
        self.counts = counts
        self.counts[].made += 1

    @no_inline
    def __deinit__(deinit self):
        self.counts[].drops += 1

    @no_inline
    def one(self) -> Int:
        return 1


struct S(Movable):
    var a: K
    var b: K

    def __init__(out self, p: CountsPtr):
        self.a = K(p)
        self.b = K(p)


@no_inline
def use(x: Int):
    pass


@no_inline
def serve(p: CountsPtr):
    var s = S(p)
    var u = 0
    while True:
        if u == 100:
            print("made", p[].made, "alive", p[].made - p[].drops, "(expect made 102, alive 1 or 2)")
            external_call["exit", NoneType](Int32(0))
        s.a = K(p)
        use(s.a.one())
        u += 1


def main():
    # (on the heap: `serve` never returns, so a local would end before it)
    var counts = OwnedPointer(Counts())
    serve(counts.ptr().unsafe_origin_cast[MutUntrackedOrigin]())
    _ = counts^
```

On 1.2.0 and the nightly, at `-O0` and at `-O3`:

```
made 102 alive -99 (expect made 102, alive 1 or 2)
```

That is 201 destructor calls for 102 values. On 1.3.0rc1, which has the fix
for issue #7759 (reverted on main on 11 December), the program prints
`made 102 alive 101`: the replaced values are never destroyed at all.

This project's patch 0069 ends the lifetime check's search of a loop only on what the loop's body gives back, so a loop with no way out is searched like any other (patches 0063 and 0067, of report 13, are the same search's other repairs).

### Expected behavior

`made 102 alive 1` (or 2): every replaced value destroyed once.

### Steps to reproduce

```sh
mojo build loop_with_no_way_out.mojo
./loop_with_no_way_out
```

### System information

First seen on Mojo 1.2.0; the status lines above say where it shows now. Linux x86-64.
