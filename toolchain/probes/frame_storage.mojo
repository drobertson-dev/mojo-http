"""A loop that reads one integer on three resumes. Supply an argument
to also check the null conversion diagnostic on the first resume."""

from std.sys import argv
from std.memory import alloc, dealloc, Layout
from mojo_http.runtime._coro import adopt, suspend_into, resume_frame, destroy_frame


@no_inline
def next_poll(i: Int) -> Bool:
    return i < 3


@no_inline
__async def probe(slot: Int, data: Int) -> Int:
    var i = 0
    var total = 0
    while next_poll(i):
        suspend_into(Pointer[Int, MutUntrackedOrigin](unsafe_from_address=slot))
        total += Pointer[Int, MutUntrackedOrigin](unsafe_from_address=data)[]
        i += 1
    return total


def finished(done: Int):
    Pointer[Int, MutUntrackedOrigin](unsafe_from_address=done)[] = 1


def main():
    # Each raw address must name live storage until the frame has
    # finished using it, including when a resume crosses the loop edge.
    var d = alloc(Layout[Int].single())
    var s = alloc(Layout[Int].single())
    var v = alloc(Layout[Int].single())
    var a = alloc(Layout[Int].single())
    var done = d.unsafe_ptr()
    var slot = s.unsafe_ptr()
    done[] = 0
    slot[] = 0
    v.unsafe_ptr()[] = 42
    var data = Int(v.unsafe_ptr()) if len(argv()) == 1 else 0
    var frame = adopt(probe(Int(slot), data), Int(a.unsafe_ptr()), finished, Int(done))
    resume_frame(frame)
    while done[] == 0:
        resume_frame(slot[])
    destroy_frame(frame)
    print(a.unsafe_ptr()[])
    dealloc(a^)
    dealloc(v^)
    dealloc(s^)
    dealloc(d^)
