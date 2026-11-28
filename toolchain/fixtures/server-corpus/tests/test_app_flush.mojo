"""A completed transport flush survives cancellation before dispatch resumes."""
from std.time import perf_counter_ns
from std.testing import assert_equal, assert_true
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from runtime.scheduling import TaskId
from http.connection import Settings
from http.h2.stream import Stream, ConnectionRef
from tests.h2.test_state import request
from http_app.core import ControlPool, Options, ERR_CANCELLED
from http_app.adapter import flush_cleanup_response

@fieldwise_init
struct FlushWait(TaskJob):
    comptime Result = Int
    var stream: Stream

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var pool = ControlPool()
        var handle = pool.acquire(context, Options(1024, 1_000_000_000, 0, 1_000_000_000), 1)
        handle.p[].h2 = self.stream
        var code = __await flush_cleanup_response(handle)
        handle.p[].active = False
        _ = handle^
        _ = pool^
        return TaskOutcome[Int].success(code)


@fieldwise_init
struct FlushRace(TaskJob):
    comptime Result = Int
    var delivered: Bool

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var now = perf_counter_ns()
        var reference = ConnectionRef(
            context,
            Settings(
                now + 1_000_000_000,
                now + 2_000_000_000,
                1_000_000_000,
                1_000_000_000,
                1_000_000_000,
                1_000_000_000,
            ),
            False,
        )
        reference.pointer[].codec.first_settings = True
        reference.pointer[].codec.receive(request(1))
        var stream = Stream(reference, 0)
        var child = context.spawn(FlushWait(stream))
        reference.pointer[].tasks[0] = child.id
        while reference.pointer[].signal.waiting() == 0:
            _ = __await context.yield_now()
        if self.delivered:
            reference.pointer[].codec.slots[0].wire_order = 1
            reference.pointer[].flushed_completed = 1
        # Deliver closure/cancellation before the handler resumes its flush.
        reference.pointer[].closed = True
        _ = child.cancel()
        var result = __await context.join(child)
        if not result.is_success():
            return TaskOutcome[Int].failed(1, "flush result missing")
        var code = result.take_value()
        reference.pointer[].tasks[0] = TaskId()
        reference.pointer[].codec.slots[0].generation += 1
        if stream.response_flushed():
            return TaskOutcome[Int].failed(2, "flush accepted recycled slot")
        reference.pointer[].signal.close()
        _ = stream^
        _ = reference^
        return TaskOutcome[Int].success(code)


def flush_races() raises:
    for delivered in range(2):
        var executor = Executor[Int](real_time=True)
        var child = executor.spawn(FlushRace(Bool(delivered)))
        assert_true(executor.run())
        var result = child.take_result()
        assert_true(result.is_success())
        assert_equal(result.take_value(), 0 if delivered else ERR_CANCELLED)
        executor.close()



def main() raises:
    flush_races()
    print("PASS application final flush: completed write survives late cancellation; unfinished write cancels")
