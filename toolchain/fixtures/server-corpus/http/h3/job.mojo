"""Prepared HTTP/3 dispatch outside the movable QUIC connection storage."""
from runtime.executor import TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from runtime.scheduling import TaskId
from .stream import ConnectionRef, Stream, Handler


trait StreamJob(Deinitable, Movable):
    """Poll synchronously; transfer this same job to a child if it must wait."""

    def __init__(out self, stream: Stream, context: TaskContext[Int]):
        ...

    def poll(mut self, context: TaskContext[Int]) -> Bool:
        ...

    __async def run(mut self, context: TaskContext[Int]) -> Int:
        ...


struct HandlerJob[handler: Handler](StreamJob):
    var stream: Stream

    def __init__(out self, stream: Stream, context: TaskContext[Int]):
        self.stream = stream

    def poll(mut self, context: TaskContext[Int]) -> Bool:
        return False

    __async def run(mut self, context: TaskContext[Int]) -> Int:
        var result = __await Self.handler(self.stream, context)
        self.stream.handler_finished(result)
        return result


@fieldwise_init
struct SpawnedStream[J: StreamJob](TaskJob):
    comptime Result = Int
    var job: Self.J

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        return TaskOutcome[Int].success(__await self.job.run(context))


@no_inline
def launch[J: StreamJob](
    reference: ConnectionRef, context: TaskContext[Int], mut budget: Int
) -> Bool:
    """Return whether validated requests remain after the admission budget.

    reference retains this fixed-address state across application callbacks.
    The caller holds no mutable connection-list borrow while this runs. The
    temporary parent identity permits synchronous stream operations; promotion
    installs the child's identity before that job can resume.
    """
    var state = reference.pointer
    if state[].closed:
        return False
    var pending = False
    for i in state[].codec.active_slots:
        if state[].tasks[i].slot >= 0 or state[].codec.slots[i].joined:
            continue
        if state[].codec.slots[i].reset or state[].codec.fatal:
            state[].codec.slots[i].joined = True
            continue
        if budget <= 0:
            pending = True
            continue
        budget -= 1
        state[].tasks[i] = context.task
        var job = J(Stream(reference, i), context)
        var done = job.poll(context)
        state[].tasks[i] = TaskId()
        if done:
            state[].codec.slots[i].joined = True
        else:
            state[].tasks[i] = (
                state[].children.spawn(context, SpawnedStream(job^), i).id
            )
    return pending
