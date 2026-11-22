"""Validated source-shape workaround for the await field/GEP compiler failure.

The two owners are explicitly kept alive through the scoped driver call.
"""
from std.collections import List
from std.memory import OwnedPointer
from std.testing import assert_equal
from runtime.coroutine_bridge import DriverState, Checkpoint, drive

comptime Events = Pointer[List[Int], MutUntrackedOrigin]
comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]

@no_inline
def append_event(events: Events, value: Int):
    events[].append(value)

struct Job:
    var events: Events
    def __init__(out self, events: Events):
        self.events = events
    async def run(mut self, state: StatePtr) -> Int:
        var events = self.events
        for i in range(2):
            append_event(events, i)
            _ = await Checkpoint(state)
        append_event(events, 2)
        return 2

def main() raises:
    var owner = OwnedPointer(List[Int]())
    var events = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var job = Job(events)
    var state = DriverState()
    var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    assert_equal(drive(job.run(sp), state), 2)
    assert_equal(len(events[]), 3)
    _ = job^
    _ = owner^
    print("PASS field/GEP safe source shape")
