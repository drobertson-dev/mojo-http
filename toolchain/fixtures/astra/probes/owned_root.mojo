from std.testing import assert_equal, assert_true
from std.memory import OwnedPointer
from std.collections import Optional
from runtime.outcome import TaskOutcome
from runtime.coroutine_bridge import (
    CoroutineControl,
    NativeRoot,
    ResultSlot,
    resume,
    NativeAwait,
    ControlPtr,
)


struct Owned(Movable):
    var drops: Pointer[Int, MutUntrackedOrigin]
    var value: Int

    def __init__(out self, drops: Pointer[Int, MutUntrackedOrigin]):
        self.drops = drops
        self.value = 42

    def __deinit__(deinit self):
        self.drops[] += 1


struct Job(Movable):
    var value: Optional[Owned]

    def __init__(out self, var value: Owned):
        self.value = value^

    __async def run(mut self, control: ControlPtr) -> TaskOutcome[Owned]:
        _ = __await NativeAwait(control)
        return TaskOutcome[Owned].success(self.value.take())


def main() raises:
    var drops = 0
    var control = OwnedPointer(CoroutineControl())
    var cp = control.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var dp = Pointer(to=drops).unsafe_origin_cast[MutUntrackedOrigin]()
    var result = ResultSlot[TaskOutcome[Owned]]()
    var job = OwnedPointer(Job(Owned(dp)))
    var root = NativeRoot(job.ptr()[].run(cp), cp, result.pointer())
    resume(cp)
    resume(cp)
    assert_true(cp[].completed)
    result.initialized = True
    # Explicit scope ends root ownership after resume has returned.
    _ = root^
    _ = job^
    _ = control^
    var outcome = result.take()
    var value = outcome.take_value()
    assert_equal(value.value, 42)
    _ = value^
    assert_equal(drops, 1)
    print("PASS owned generic root outcome and exactly-once cleanup")
