"""Fake nonblocking connection with native, non-inlined child coroutines.

DriverState and Observation pointers borrow main's live stack only until drive
returns; each iteration explicitly consumes its observer after inspection.
Read script: WOULD_BLOCK, 7, WOULD_BLOCK, WOULD_BLOCK, 11, CLOSED.
"""
from std.collections import List
from std.testing import assert_equal, assert_true
from runtime.coroutine_bridge import Checkpoint, DriverState, drive
comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]

struct Observation(Movable):
    var events: List[Int]
    var reads: Int
    var made: Int
    var dropped: Int

    def __init__(out self):
        self.events = List[Int]()
        self.reads = 0
        self.made = 0
        self.dropped = 0

comptime ObsPtr = Pointer[Observation, MutUntrackedOrigin]

@no_inline
def event(p: ObsPtr, value: Int):
    p[].events.append(value)

@no_inline
def attempt_read(p: ObsPtr) -> Int:
    var index = p[].reads
    p[].reads += 1
    var result = -1
    if index == 1:
        result = 7
    elif index == 4:
        result = 11
    elif index >= 5:
        result = 0
    event(p, 100 + result)
    return result

struct Guard(Movable):
    var observer: ObsPtr
    var code: Int

    def __init__(out self, observer: ObsPtr, code: Int):
        self.observer = observer
        self.code = code
        observer[].made += 1

    def __deinit__(deinit self):
        event(self.observer, self.code)
        self.observer[].dropped += 1

@no_inline
async def wait_readable(state: StatePtr, observer: ObsPtr) -> Int:
    var sentry = Guard(observer, 290)
    event(observer, 201)
    if not await Checkpoint(state):
        event(observer, -202)
        _ = sentry^
        return -1
    event(observer, 202)
    _ = sentry^
    return 0

@no_inline
async def consume_chunk(state: StatePtr, observer: ObsPtr, count: Int) -> Int:
    var sentry = Guard(observer, 390)
    event(observer, 300 + count)
    if not await Checkpoint(state):
        event(observer, -(400 + count))
        _ = sentry^
        return -1
    event(observer, 400 + count)
    _ = sentry^
    return count

@no_inline
async def finish_connection(state: StatePtr, observer: ObsPtr) -> Int:
    var sentry = Guard(observer, 590)
    event(observer, 501)
    if not await Checkpoint(state):
        event(observer, -502)
        _ = sentry^
        return -1
    event(observer, 502)
    _ = sentry^
    return 0

@no_inline
async def connection(state: StatePtr, observer: ObsPtr) -> Int:
    var sentry = Guard(observer, 990)
    var total = 0
    while True:
        var chunk = attempt_read(observer)
        if chunk == -1:
            var waited = await wait_readable(state, observer)
            if waited < 0:
                _ = sentry^
                return -1
            continue
        if chunk == 0:
            break
        var consumed = await consume_chunk(state, observer, chunk)
        if consumed < 0:
            _ = sentry^
            return -1
        total += consumed
    var finished = await finish_connection(state, observer)
    _ = sentry^
    if finished < 0:
        return -1
    return total

def main() raises:
    var success = List[Int]([99, 201, 202, 290, 107, 307, 407, 390,
                            99, 201, 202, 290, 99, 201, 202, 290,
                            111, 311, 411, 390, 100, 501, 502, 590, 990])
    var completions = List[Int]([2, 6, 10, 14, 18, 22])
    for _ in range(100):
        for stop in range(7):
            var observer = Observation()
            var state = DriverState()
            var op = Pointer(to=observer).unsafe_origin_cast[MutUntrackedOrigin]()
            var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
            var result = drive(connection(sp, op), state, 64 if stop == 0 else stop)
            assert_equal(result, 18 if stop == 0 else -1)
            assert_equal(state.suspensions, 6 if stop == 0 else stop)
            assert_equal(state.resumes, state.suspensions + 1)
            assert_true(state.done)
            assert_true(not state.next)
            assert_equal(observer.made, 7 if stop == 0 else stop + 1)
            assert_equal(observer.dropped, observer.made)
            if stop == 0:
                assert_equal(len(observer.events), len(success))
                for i in range(len(success)):
                    assert_equal(observer.events[i], success[i])
            else:
                var end = completions[stop - 1]
                assert_equal(len(observer.events), end + 3)
                for i in range(end):
                    assert_equal(observer.events[i], success[i])
                assert_equal(observer.events[end], -success[end])
                assert_equal(observer.events[end + 1], success[end + 1])
                assert_equal(observer.events[end + 2], 990)
            _ = observer^
    print("PASS 700 fake connection traces, cancellation at all six waits, exact guard cleanup")
