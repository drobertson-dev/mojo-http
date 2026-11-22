"""A bounded worker-local channel with cancellation and optional deadlines.

Waiters are intrusive task links, removed in O(1) on wake or cancellation.
Handles and pending operations retain channel storage independently. The final
reference reclaims it. A weak worker registry clears buffered payloads at scope
shutdown, while escaped handles retain closed control state safely.
"""

from std.collections import List, Optional
from std.os import abort
from std.memory import OwnedPointer
from runtime.coroutine_bridge import CoroutineControl, suspend
from runtime.executor import (
    Executor,
    Worker,
    TaskContext,
    WaitList,
    retain_worker,
    release_worker,
    TIMED_OUT,
    CLOSED,
)
from runtime.outcome import TaskOutcome
from runtime.storage import StableOwned
from runtime.resources import ResourceLink, ResourceRegistry

comptime CHANNEL_CLOSED = 10
comptime CHANNEL_TIMEOUT = 11
comptime WRONG_WORKER = 12
comptime ALREADY_AWAITED = 13


struct _ChannelState[T: Movable & Deinitable, U: Movable & Deinitable]:
    var worker: Pointer[Worker[Self.T], MutUntrackedOrigin]
    var references: Int
    var link: ResourceLink
    var buffer: List[Optional[Self.U]]
    var head: Int
    var count: Int
    var closed: Bool
    var senders: WaitList
    var receivers: WaitList

    def __init__(
        out self,
        worker: Pointer[Worker[Self.T], MutUntrackedOrigin],
        capacity: Int,
    ):
        self.worker = worker
        retain_worker(worker)
        self.references = 1
        self.link = ResourceLink()
        self.buffer = List[Optional[Self.U]](capacity=capacity)
        for _ in range(capacity):
            self.buffer.append(None)
        self.head = 0
        self.count = 0
        self.closed = False
        self.senders = WaitList()
        self.receivers = WaitList()

    def __deinit__(deinit self):
        if self.senders.count or self.receivers.count:
            abort("cannot reclaim a channel with linked waiters")
        # Discard owned payloads before releasing the worker they may observe.
        self.buffer.clear()
        release_worker(self.worker)


@no_inline
def _release_channel[
    T: Movable & Deinitable, U: Movable & Deinitable
](state: Pointer[_ChannelState[T, U], MutUntrackedOrigin],):
    state[].references -= 1
    if state[].references == 0:
        ResourceRegistry.remove(
            Pointer(to=state[].worker[].resources).unsafe_origin_cast[
                MutUntrackedOrigin
            ](),
            Pointer(to=state[].link).unsafe_origin_cast[MutUntrackedOrigin](),
        )
        _ = OwnedPointer[_ChannelState[T, U]](unsafe_from_raw_pointer=state)


@no_inline
def _retire_channel[
    T: Movable & Deinitable, U: Movable & Deinitable
](address: Int):
    var state = Pointer[_ChannelState[T, U], MutUntrackedOrigin](
        unsafe_from_address=address
    )
    # Clearing a payload may drop another handle to this channel or to another
    # registered resource. The callback owns this temporary reference throughout.
    if state[].references >= (1 << 62):
        abort("channel reference count exhausted")
    state[].references += 1
    state[].closed = True
    state[].count = 0
    state[].buffer.clear()
    _release_channel(state)


struct Channel[T: Movable & Deinitable, U: Movable & Deinitable](
    ImplicitlyCopyable
):
    var worker: Pointer[Worker[Self.T], MutUntrackedOrigin]
    var _state: Pointer[_ChannelState[Self.T, Self.U], MutUntrackedOrigin]

    def __init__(out self, executor: Executor[Self.T], capacity: Int):
        if capacity < 1 or executor.worker[].closing:
            abort("channel needs positive capacity and an open scope")
        self.worker = executor.worker
        var resource = OwnedPointer(
            _ChannelState[Self.T, Self.U](self.worker, capacity)
        )
        self._state = resource^.unsafe_take_allocation().unsafe_leak()
        self._state[].link = ResourceLink(
            Int(self._state), _retire_channel[Self.T, Self.U]
        )
        ResourceRegistry.insert(
            Pointer(to=self.worker[].resources).unsafe_origin_cast[
                MutUntrackedOrigin
            ](),
            Pointer(to=self._state[].link).unsafe_origin_cast[
                MutUntrackedOrigin
            ](),
        )

    def __init__(out self, *, copy: Self):
        self.worker = copy.worker
        self._state = copy._state
        if self._state[].references >= (1 << 62):
            abort("channel reference count exhausted")
        self._state[].references += 1

    def __deinit__(deinit self):
        _release_channel(self._state)

    def size(self) -> Int:
        if self.worker[].closed:
            return 0
        return self._state[].count

    def waiting_senders(self) -> Int:
        if self.worker[].closed:
            return 0
        return self._state[].senders.count

    def waiting_receivers(self) -> Int:
        if self.worker[].closed:
            return 0
        return self._state[].receivers.count

    def close(self):
        if self.worker[].closed:
            return
        self._state[].closed = True
        var senders = Pointer(to=self._state[].senders).unsafe_origin_cast[
            MutUntrackedOrigin
        ]()
        var receivers = Pointer(to=self._state[].receivers).unsafe_origin_cast[
            MutUntrackedOrigin
        ]()
        while self.worker[].wake_first(senders, CLOSED):
            pass
        while self.worker[].wake_first(receivers, CLOSED):
            pass

    @no_inline
    def send(
        self,
        context: TaskContext[Self.T],
        var value: Self.U,
        deadline: Optional[Int] = None,
    ) -> Send[Self.T, Self.U]:
        return Send(self, context, value^, deadline)

    @no_inline
    def receive(
        self, context: TaskContext[Self.T], deadline: Optional[Int] = None
    ) -> Receive[Self.T, Self.U]:
        return Receive(self, context, deadline)


# Each awaitable owns typed, fixed-address state. The immutable await receiver
# mutates that allocation while retaining the channel and task context through
# suspension. No callback stores a pointer into the movable awaitable itself.
comptime _PENDING = -1
comptime _OK = 0
comptime _CANCEL = 1


struct _Operation[T: Movable & Deinitable, U: Movable & Deinitable]:
    var channel: Channel[Self.T, Self.U]
    var context: TaskContext[Self.T]
    var deadline: Optional[Int]
    var value: Optional[Self.U]
    var waiting: Bool
    var started: Bool

    def __init__(
        out self,
        channel: Channel[Self.T, Self.U],
        context: TaskContext[Self.T],
        deadline: Optional[Int],
        var value: Optional[Self.U],
    ):
        self.channel = channel
        self.context = context
        self.deadline = deadline
        self.value = value^
        self.waiting = False
        self.started = False

    @no_inline
    def start(mut self) -> Int:
        if self.started:
            return ALREADY_AWAITED
        self.started = True
        if self.channel.worker != self.context.worker:
            return WRONG_WORKER
        if self.context.worker[].closed:
            return CHANNEL_CLOSED
        var rec = self.context.worker[].record(self.context.task)
        if rec[].cancelled:
            return _CANCEL
        rec[].budget -= 1
        if rec[].budget <= 0:
            return _PENDING
        return _OK

    @no_inline
    def control(self) -> Pointer[CoroutineControl, MutUntrackedOrigin]:
        return Pointer(
            to=self.context.worker[].record(self.context.task)[].control
        ).unsafe_origin_cast[MutUntrackedOrigin]()

    @no_inline
    def poll[send: Bool](mut self) -> Int:
        var worker = self.context.worker
        var rec = worker[].record(self.context.task)
        var channel = self.channel._state
        if rec[].cancelled:
            return _CANCEL
        if self.waiting and rec[].wake_reason == TIMED_OUT:
            return CHANNEL_TIMEOUT
        self.waiting = False
        comptime if send:
            if channel[].closed:
                return CHANNEL_CLOSED
            if channel[].count < len(channel[].buffer):
                var tail = (channel[].head + channel[].count) % len(
                    channel[].buffer
                )
                channel[].buffer[tail] = self.value.take()
                channel[].count += 1
                _ = worker[].wake_first(
                    Pointer(to=channel[].receivers).unsafe_origin_cast[
                        MutUntrackedOrigin
                    ]()
                )
                return _OK
        else:
            if channel[].count > 0:
                self.value = channel[].buffer[channel[].head].take()
                channel[].head = (channel[].head + 1) % len(channel[].buffer)
                channel[].count -= 1
                _ = worker[].wake_first(
                    Pointer(to=channel[].senders).unsafe_origin_cast[
                        MutUntrackedOrigin
                    ]()
                )
                return _OK
            if channel[].closed:
                return CHANNEL_CLOSED
        if self.deadline and self.deadline.value() <= worker[].now:
            return CHANNEL_TIMEOUT
        var token = worker[].begin_wait(self.context.task)
        comptime if send:
            worker[].link_wait(
                token,
                Pointer(to=channel[].senders).unsafe_origin_cast[
                    MutUntrackedOrigin
                ](),
            )
        else:
            worker[].link_wait(
                token,
                Pointer(to=channel[].receivers).unsafe_origin_cast[
                    MutUntrackedOrigin
                ](),
            )
        if self.deadline:
            rec[].timer = worker[].timers.schedule(self.deadline.value(), token)
        self.waiting = True
        return _PENDING


@no_inline
def _failure[V: Movable & Deinitable](code: Int) -> TaskOutcome[V]:
    if code == _CANCEL:
        return TaskOutcome[V].cancelled()
    if code == CHANNEL_CLOSED:
        return TaskOutcome[V].failed(code, "channel or scope is closed")
    if code == CHANNEL_TIMEOUT:
        return TaskOutcome[V].failed(code, "channel deadline expired")
    if code == ALREADY_AWAITED:
        return TaskOutcome[V].failed(
            code, "channel operations may be awaited once"
        )
    return TaskOutcome[V].failed(code, "channel belongs to another executor")


struct Send[T: Movable & Deinitable, U: Movable & Deinitable](Movable):
    var _owner: StableOwned[_Operation[Self.T, Self.U]]

    def __init__(
        out self,
        channel: Channel[Self.T, Self.U],
        context: TaskContext[Self.T],
        var value: Self.U,
        deadline: Optional[Int],
    ):
        self._owner = StableOwned(
            _Operation(channel, context, deadline, Optional[Self.U](value^))
        )

    @no_inline
    def _state(self) -> Pointer[_Operation[Self.T, Self.U], MutUntrackedOrigin]:
        # The borrowed await receiver retains this worker-local mutable state.
        return self._owner.pointer

    @staticmethod
    @no_inline
    def _finish(code: Int) -> TaskOutcome[Bool]:
        if code == _OK:
            return TaskOutcome[Bool].success(True)
        return _failure[Bool](code)

    @always_inline
    def __await__(self) -> TaskOutcome[Bool]:
        var state = self._state()
        var code = state[].start()
        if code == _OK:
            code = state[].poll[True]()
        while code == _PENDING:
            suspend(state[].control())
            code = state[].poll[True]()
        return Self._finish(code)


struct Receive[T: Movable & Deinitable, U: Movable & Deinitable](Movable):
    var _owner: StableOwned[_Operation[Self.T, Self.U]]

    def __init__(
        out self,
        channel: Channel[Self.T, Self.U],
        context: TaskContext[Self.T],
        deadline: Optional[Int],
    ):
        self._owner = StableOwned(
            _Operation(channel, context, deadline, Optional[Self.U]())
        )

    @no_inline
    def _state(self) -> Pointer[_Operation[Self.T, Self.U], MutUntrackedOrigin]:
        # The borrowed await receiver retains this worker-local mutable state.
        return self._owner.pointer

    @staticmethod
    @no_inline
    def _finish(
        state: Pointer[_Operation[Self.T, Self.U], MutUntrackedOrigin],
        code: Int,
    ) -> TaskOutcome[Self.U]:
        if code == _OK:
            return TaskOutcome[Self.U].success(state[].value.take())
        return _failure[Self.U](code)

    @always_inline
    def __await__(self) -> TaskOutcome[Self.U]:
        var state = self._state()
        var code = state[].start()
        if code == _OK:
            code = state[].poll[False]()
        while code == _PENDING:
            suspend(state[].control())
            code = state[].poll[False]()
        return Self._finish(state, code)
