"""Mojo 1.1.0 invalid dominance reduction: field GEP used across loop suspension.

The two owners are explicitly kept alive through the scoped driver call.
"""
from std.collections import List
from std.memory import OwnedPointer
from std.testing import assert_equal
from runtime.coroutine_bridge import DriverState, Checkpoint, drive

comptime Events = Pointer[List[Int], MutUntrackedOrigin]
comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]

struct Job:
    var events: Events
    def __init__(out self, events: Events):
        self.events = events
    async def run(mut self, state: StatePtr) -> Int:
        for i in range(2):
            self.events[].append(i)
            _ = await Checkpoint(state)
        self.events[].append(2)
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
    print("PASS field/GEP reduction")
