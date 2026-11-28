"""Runtime-selected ready/delayed children with owned response storage.

Observation and DriverState borrow each synchronous run's stack. Their owners
remain explicitly live until drive and all checks finish. Native stack-address
samples are integers only; the expired local pointers are never dereferenced.
"""
from std.collections import List
from std.os import abort
from std.sys import argv
from std.testing import assert_equal, assert_true
from runtime.coroutine_bridge import Checkpoint, DriverState, drive

comptime StatePtr = Pointer[DriverState, MutUntrackedOrigin]

struct Observation(Movable):
    var entered: Int
    var returned: Int
    var made: Int
    var dropped: Int
    var stack_min: UInt
    var stack_max: UInt
    def __init__(out self):
        self.entered = 0
        self.returned = 0
        self.made = 0
        self.dropped = 0
        self.stack_min = UInt.MAX
        self.stack_max = 0

comptime ObsPtr = Pointer[Observation, MutUntrackedOrigin]

@no_inline
def observe_stack(obs: ObsPtr, value: Int):
    var local = value
    var address = UInt(Pointer(to=local))
    obs[].stack_min = min(obs[].stack_min, address)
    obs[].stack_max = max(obs[].stack_max, address)
    _ = local

struct Response(Movable):
    var observer: ObsPtr
    var code: Int
    var value: Int
    var bytes: List[UInt8]
    def __init__(out self, observer: ObsPtr, value: Int, code: Int = 0):
        self.observer = observer
        self.code = code
        self.value = value
        self.bytes = List[UInt8]()
        for i in range(8):
            self.bytes.append(UInt8((value + i) % 251))
        observer[].made += 1
    def __deinit__(deinit self):
        self.observer[].dropped += 1

@no_inline
def validate(response: Response, expected: Int, obs: ObsPtr) -> Int:
    if response.value != expected or len(response.bytes) != 8:
        abort("owned response was not initialized before parent resumed")
    if obs[].returned != expected + 1 or obs[].entered != expected + 1:
        abort("duplicate, premature or skipped child completion")
    for i in range(8):
        if response.bytes[i] != UInt8((expected + i) % 251):
            abort("owned response bytes changed across await")
    return response.code

@always_inline
async def child(state: StatePtr, obs: ObsPtr, value: Int, delayed: Bool) -> Response:
    observe_stack(obs, value)
    obs[].entered += 1
    var code = 0
    if delayed:
        if not await Checkpoint(state):
            code = -1
    obs[].returned += 1
    return Response(obs, value, code)

@always_inline
async def nested(state: StatePtr, obs: ObsPtr, value: Int, delayed: Bool) -> Response:
    return await child(state, obs, value, delayed)

@no_inline
async def request_loop(state: StatePtr, obs: ObsPtr, count: Int, mode: Int) -> Int:
    var i = 0
    var total = 0
    while i < count:
        observe_stack(obs, i)
        var delayed = mode == 1 or (mode == 2 and i % 2 == 1)
        var response = await nested(state, obs, i, delayed)
        var code = validate(response, i, obs)
        _ = response^
        if code < 0:
            return -i - 1
        total += i
        i += 1
    return total

def run(count: Int, mode: Int, stop: Int, check_stack: Bool) raises:
    var obs = Observation()
    var state = DriverState()
    var op = Pointer(to=obs).unsafe_origin_cast[MutUntrackedOrigin]()
    var sp = Pointer(to=state).unsafe_origin_cast[MutUntrackedOrigin]()
    var result = drive(request_loop(sp, op, count, mode), state, stop)
    var completed = count if stop < 0 else 2 * stop
    var waits = 0 if mode == 0 else (count if mode == 1 else count // 2)
    if stop >= 0:
        waits = stop
    assert_equal(result, count * (count - 1) // 2 if stop < 0 else -completed)
    assert_equal(state.suspensions, waits)
    assert_equal(state.resumes, waits + 1)
    assert_equal(obs.entered, completed)
    assert_equal(obs.returned, completed)
    assert_equal(obs.made, completed)
    assert_equal(obs.dropped, completed)
    assert_true(state.done)
    assert_true(not state.next)
    var span = obs.stack_max - obs.stack_min
    print("mode", mode, "count", completed, "waits", waits, "stack_span_bytes", span)
    if check_stack:
        assert_true(span < 65536, "native stack grew at fixed coroutine depth")
    _ = obs^

def main() raises:
    var args = argv()
    var count = 100_000 if len(args) < 2 else Int(args[1])
    var check_stack = len(args) < 3 or args[2] != "skip-stack"
    assert_true(count >= 16 and count % 2 == 0)
    for mode in range(3):
        run(count, mode, -1, check_stack)
    for stop in range(1, 9):
        run(16, 2, stop, check_stack)
    print("PASS immediate/delayed/alternating owned responses and cancellation")
