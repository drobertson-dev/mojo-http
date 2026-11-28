"""Private, worker-local lifetime for a single cleanup callback's services.

The unique owner invalidates the call before releasing it. Escaped contexts
retain this allocation and its task identity, never an unowned request pointer.
Only completed calls may be closed; the caller owns and joins their execution.
"""
from std.memory import OwnedPointer
from std.os import abort
from std.time import perf_counter_ns
from runtime.executor import TaskContext


struct _CallState:
    var refs: Int
    var active: Bool
    var task: TaskContext[Int]
    var deadline: Int

    def __init__(out self, task: TaskContext[Int], deadline: Int):
        self.refs = 1
        self.active = True
        self.task = task
        self.deadline = deadline


def _release_call(p: Pointer[_CallState, MutUntrackedOrigin]):
    p[].refs -= 1
    if p[].refs == 0:
        _ = OwnedPointer[_CallState](unsafe_from_raw_pointer=p)


struct _CallRef(ImplicitlyCopyable):
    var p: Pointer[_CallState, MutUntrackedOrigin]

    def __init__(out self, p: Pointer[_CallState, MutUntrackedOrigin]):
        self.p = p
        if p[].refs >= (1 << 62):
            abort("cleanup context reference count exhausted")
        p[].refs += 1

    def __init__(out self, *, copy: Self):
        self = Self(copy.p)

    def __deinit__(deinit self):
        _release_call(self.p)

    def cancelled(self) -> Bool:
        return (
            not self.p[].active
            or self.p[].task.is_cancelled()
            or (
                self.p[].deadline != 0
                and perf_counter_ns() >= self.p[].deadline
            )
        )


struct _CallOwner(Movable):
    var p: Pointer[_CallState, MutUntrackedOrigin]

    def __init__(out self, task: TaskContext[Int], deadline: Int):
        var owner = OwnedPointer(_CallState(task, deadline))
        self.p = owner^.unsafe_take_allocation().unsafe_leak()

    def __deinit__(deinit self):
        self.p[].active = False
        _release_call(self.p)

    def close(self):
        self.p[].active = False

    def ref(self) -> _CallRef:
        return _CallRef(self.p)
