"""Messages between tasks on any worker: topics, and bounded mailboxes.

    var hub = Hub()                        # once; copy it to wherever it's used
    ...
    var box = hub.subscribe("room:42")     # in a task: a mailbox, on its worker
    var st = __await box.next()            # OK: box.text(), box.payload(), box.topic()
    ...
    _ = hub.publish("room:42", "hello")    # from any worker, or any thread

Workers share nothing, so a task on one can't reach a task on another by
itself: a WebSocket's handler runs where its connection was accepted, and a
message for it may be made anywhere. A `Hub` carries it across. `publish`
gives the message to every mailbox subscribed to the topic, on whatever
worker each one is, and returns how many took it; each mailbox's task takes
its messages with `next`, in the order they were published to it.

- **A `Hub` is a handle,** as `Postgres` is: made once, copied freely (an
  application's state holds one), used from any worker or thread.
- **A `Mailbox` is its task's:** `subscribe` is called in a task, and
  `next` on that worker only. Dropped, it is unsubscribed.
- **Delivery is bounded.** A mailbox holds up to `max_pending` messages
  (1,024 unless said); one more drops its oldest (`dropped()` counts them).
  So a reader that falls behind loses messages; it never holds up a
  publisher, another reader or the memory. `publish` doesn't wait.
- **A message is stored once:** each mailbox holds a reference to it, not a
  copy, however many subscribers there are.
- **`next`** is `Status.OK` with a message (`payload`, `text` and `topic`
  are views of it, valid until the next `next`), `TIMED_OUT` at its
  deadline (absolute, on the executor's clock; -1 for none), `CANCELLED`
  when its task is, and `CLOSED` once the hub is closed (`close()`, for a
  shutdown: every mailbox's reader is woken, and `publish` delivers to
  none) or when called from another worker. A message that is already
  there counts against the task's budget, as a channel's does: a reader
  whose mailbox is kept full gives way to its worker's other tasks every
  128 messages.

The parts: a hub's topics behind one lock, held to copy a topic's list of
mailboxes; each mailbox's queue behind its own, held to add or take one
message; and a `Notice` per mailbox (notice.mojo), which is what wakes a
reader waiting on another thread. The locks spin, as the executor's inbox
lock does: what they guard is a few instructions long.
"""

from std.atomic import Atomic, Ordering
from std.collections import Dict
from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc

from ._coro import suspend_into
from .executor import _cont_slot, current_executor
from .notice import Notice, _notice_step, post_notice, rearm_notice
from .task import Status

comptime DEFAULT_MAX_PENDING = 1024


@always_inline
def _lock(mut a: Atomic[Int]):
    while True:
        var expected = 0
        if a.compare_exchange[success_ordering=Ordering.ACQUIRE, failure_ordering=Ordering.RELAXED](expected, 1):
            return


@always_inline
def _unlock(mut a: Atomic[Int]):
    a.store[ordering=Ordering.RELEASE](0)


# ------------------------------------------------------------- a message


struct _Msg(Movable):
    """A published message: its bytes, once, for every mailbox that holds
    it."""

    var refs: Atomic[Int]
    var topic: String
    var data: List[UInt8]

    def __init__(out self, topic: StringSpan, data: Span[UInt8, _]):
        self.refs = Atomic[Int](1)
        self.topic = String(topic)
        self.data = List[UInt8](data)


comptime _MsgPtr = Pointer[_Msg, MutUntrackedOrigin]


def _msg_unref(addr: Int):
    var m = _MsgPtr(unsafe_from_address=addr)
    if m[].refs.fetch_sub[ordering=Ordering.ACQUIRE_RELEASE](1) == 1:
        m.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=m).unsafe_with_layout(Layout[_Msg].single()))


# ------------------------------------------------------------- a mailbox


struct _Box(Movable):
    var lock: Atomic[Int]
    var refs: Atomic[Int]
    """Its `Mailbox`, and each publisher delivering to it now."""
    var queue: List[Int]
    """Messages waiting (`_Msg` addresses), the oldest at `head`."""
    var head: Int
    var max_pending: Int
    var dropped: Int
    var closed: Bool
    var notice: Notice
    var current: Int
    """The message `next` last gave, held until the next one."""
    var topics: List[String]
    var executor: Int
    """Its worker's executor: `next` from another fails."""

    def __init__(out self, var topics: List[String], max_pending: Int, executor: Int):
        self.lock = Atomic[Int](0)
        self.refs = Atomic[Int](1)
        self.queue = List[Int]()
        self.head = 0
        self.max_pending = max(max_pending, 1)
        self.dropped = 0
        self.closed = False
        self.notice = Notice()
        self.current = 0
        self.topics = topics^
        self.executor = executor


comptime _BoxPtr = Pointer[_Box, MutUntrackedOrigin]


def _box_unref(addr: Int):
    var b = _BoxPtr(unsafe_from_address=addr)
    if b[].refs.fetch_sub[ordering=Ordering.ACQUIRE_RELEASE](1) == 1:
        # Nobody else can reach it now: what it still holds goes with it.
        var i = b[].head
        while i < len(b[].queue):
            _msg_unref(b[].queue[i])
            i += 1
        if b[].current != 0:
            _msg_unref(b[].current)
        b.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=b).unsafe_with_layout(Layout[_Box].single()))


def _box_put(addr: Int, msg: Int) -> Bool:
    """The message into the mailbox (a reference taken), its oldest dropped
    if it is full; False if the mailbox is closed."""
    var b = _BoxPtr(unsafe_from_address=addr)
    var old = 0
    _lock(b[].lock)
    if b[].closed:
        _unlock(b[].lock)
        return False
    if len(b[].queue) - b[].head >= b[].max_pending:
        old = b[].queue[b[].head]
        b[].head += 1
        b[].dropped += 1
    if b[].head > 0 and b[].head * 2 >= len(b[].queue):
        # Half of it is behind the head: close the gap.
        var kept = List[Int](capacity=len(b[].queue) - b[].head + 1)
        var i = b[].head
        while i < len(b[].queue):
            kept.append(b[].queue[i])
            i += 1
        swap(kept, b[].queue)
        b[].head = 0
    _ = _MsgPtr(unsafe_from_address=msg)[].refs.fetch_add[ordering=Ordering.ACQUIRE_RELEASE](1)
    b[].queue.append(msg)
    _unlock(b[].lock)
    if old != 0:
        _msg_unref(old)
    return True


@no_inline
def _box_step(addr: Int, deadline: Int, resumed_in: Bool) -> Int:
    """0: a message is current; 1: cancelled; 2: the wait is registered;
    3: the deadline passed; 4: closed."""
    if addr == 0:
        return 4  # no mailbox: `subscribe` on a closed hub, or outside a task
    var b = _BoxPtr(unsafe_from_address=addr)
    var ex = current_executor()
    if Int(ex) == 0 or ex[].addr() != b[].executor:
        return 4
    var notice = Int(Pointer(to=b[].notice))
    var resumed = resumed_in
    while True:
        if resumed:
            var woke = _notice_step(notice, True, deadline)
            if woke == 1 or woke == 3:
                return woke
            resumed = False
        var taken = 0
        var closed = False
        _lock(b[].lock)
        if b[].head < len(b[].queue):
            taken = b[].queue[b[].head]
            b[].head += 1
            if b[].head == len(b[].queue):
                b[].queue.clear()
                b[].head = 0
        else:
            closed = b[].closed
            # Nothing waiting: a post from here on is a new message's.
            rearm_notice(notice)
        _unlock(b[].lock)
        if taken != 0:
            if b[].current != 0:
                _msg_unref(b[].current)
            b[].current = taken
            return 0
        if closed:
            return 4
        var code = _notice_step(notice, False, deadline)
        if code != 0:
            return code
        # Posted between the look and the wait: look again.


@no_inline
def _box_turn_used(addr: Int) -> Bool:
    """Charge one `next` to the running task's budget, as a channel does: a
    message that is already there counts, so a reader whose mailbox is kept
    full cannot keep its worker from the other tasks. True when the budget
    is used up and the task has been requeued (the caller suspends)."""
    if addr == 0:
        return False
    var ex = current_executor()
    if Int(ex) == 0 or ex[].addr() != _BoxPtr(unsafe_from_address=addr)[].executor:
        return False  # not this mailbox's worker: `next` answers CLOSED
    if ex[].consume_budget():
        ex[].requeue_current()
        return True
    return False


@fieldwise_init
struct MailboxNext:
    var addr: Int
    var deadline: Int

    @always_inline
    def __await__(self) -> Status:
        if _box_turn_used(self.addr):
            suspend_into(_cont_slot(current_executor()[].current))
        var code = _box_step(self.addr, self.deadline, False)
        while code == 2:
            suspend_into(_cont_slot(current_executor()[].current))
            code = _box_step(self.addr, self.deadline, True)
        return Status.OK if code == 0 else (Status.TIMED_OUT if code == 3 else (Status.CLOSED if code == 4 else Status.CANCELLED))


# ----------------------------------------------------------------- the hub


struct _Shared(Movable):
    var lock: Atomic[Int]
    var refs: Atomic[Int]
    var topics: Dict[String, List[Int]]
    """Each topic's mailboxes (`_Box` addresses)."""
    var closed: Bool

    def __init__(out self):
        self.lock = Atomic[Int](0)
        self.refs = Atomic[Int](1)
        self.topics = Dict[String, List[Int]]()
        self.closed = False


comptime _SharedPtr = Pointer[_Shared, MutUntrackedOrigin]


def _release(shared: Int):
    var s = _SharedPtr(unsafe_from_address=shared)
    if s[].refs.fetch_sub[ordering=Ordering.ACQUIRE_RELEASE](1) == 1:
        s.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=s).unsafe_with_layout(Layout[_Shared].single()))


@no_inline
def _subscribe(shared: Int, topics: List[String], max_pending: Int) -> Int:
    """A mailbox on the calling task's worker, listed under each topic; 0
    outside a task, with no topic, or once the hub is closed."""
    var ex = current_executor()
    if Int(ex) == 0 or len(topics) == 0:
        return 0
    var names = List[String]()
    for i in range(len(topics)):
        if topics[i] not in names:
            names.append(topics[i].copy())
    var mem = unsafe_alloc[_Box](1)
    mem.unsafe_write(_Box(names.copy(), max_pending, ex[].addr()))
    var addr = Int(mem)
    var s = _SharedPtr(unsafe_from_address=shared)
    var refused = False
    _lock(s[].lock)
    if s[].closed:
        refused = True
    else:
        for i in range(len(names)):
            if names[i] not in s[].topics:
                s[].topics[names[i].copy()] = List[Int]()
            try:
                s[].topics[names[i]].append(addr)
            except:
                pass  # it is there: just added, under the lock
    _unlock(s[].lock)
    if refused:
        _box_unref(addr)
        return 0
    _ = s[].refs.fetch_add[ordering=Ordering.ACQUIRE_RELEASE](1)  # the mailbox's hold on the hub
    return addr


def _without(mut list: List[Int], addr: Int) -> Int:
    """`addr` out of the list (its last put in its place); how many are
    left."""
    var k = 0
    while k < len(list):
        if list[k] == addr:
            list[k] = list[len(list) - 1]
            _ = list.pop()
            break
        k += 1
    return len(list)


@no_inline
def _unsubscribe(shared: Int, addr: Int):
    """The mailbox out of every topic's list and closed; its memory goes
    once no publisher is delivering to it."""
    if addr == 0:
        return
    var b = _BoxPtr(unsafe_from_address=addr)
    var s = _SharedPtr(unsafe_from_address=shared)
    _lock(s[].lock)
    for i in range(len(b[].topics)):
        try:
            var left = _without(s[].topics[b[].topics[i]], addr)
            if left == 0:
                _ = s[].topics.pop(b[].topics[i])
        except:
            pass  # not listed (the hub closed first)
    _unlock(s[].lock)
    _lock(b[].lock)
    b[].closed = True
    _unlock(b[].lock)
    _box_unref(addr)
    _release(shared)


def _hold_all(list: List[Int], mut targets: List[Int]):
    """A topic's mailboxes, each held (a reference) for a delivery."""
    for i in range(len(list)):
        _ = _BoxPtr(unsafe_from_address=list[i])[].refs.fetch_add[ordering=Ordering.ACQUIRE_RELEASE](1)
        targets.append(list[i])


@no_inline
def _publish(shared: Int, topic: StringSpan, data: Span[UInt8, _]) -> Int:
    """The message to every mailbox under `topic`; how many took it."""
    var s = _SharedPtr(unsafe_from_address=shared)
    var targets = List[Int]()
    var key = String(topic)
    _lock(s[].lock)
    if not s[].closed:
        try:
            _hold_all(s[].topics[key], targets)
        except:
            pass  # no such topic: nobody to give it to
    _unlock(s[].lock)
    if len(targets) == 0:
        return 0
    var mem = unsafe_alloc[_Msg](1)
    mem.unsafe_write(_Msg(topic, data))
    var msg = Int(mem)
    var delivered = 0
    for i in range(len(targets)):
        if _box_put(targets[i], msg):
            delivered += 1
            post_notice(Int(Pointer(to=_BoxPtr(unsafe_from_address=targets[i])[].notice)))
        _box_unref(targets[i])
    _msg_unref(msg)
    return delivered


@no_inline
def _close(shared: Int):
    var s = _SharedPtr(unsafe_from_address=shared)
    var all = List[Int]()
    _lock(s[].lock)
    s[].closed = True
    for entry in s[].topics.items():
        for i in range(len(entry.value)):
            var addr = entry.value[i]
            if addr not in all:
                _ = _BoxPtr(unsafe_from_address=addr)[].refs.fetch_add[ordering=Ordering.ACQUIRE_RELEASE](1)
                all.append(addr)
    s[].topics = Dict[String, List[Int]]()
    _unlock(s[].lock)
    for i in range(len(all)):
        var b = _BoxPtr(unsafe_from_address=all[i])
        _lock(b[].lock)
        b[].closed = True
        _unlock(b[].lock)
        post_notice(Int(Pointer(to=b[].notice)))
        _box_unref(all[i])


def _view(b: List[UInt8]) -> Span[UInt8, ImmUntrackedOrigin]:
    return Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(b.unsafe_ptr())), length=len(b))


struct Mailbox(Movable):
    """A task's bounded inbox for a hub's topics (`Hub.subscribe`), on the
    worker that made it; unsubscribed when dropped."""

    var _b: Int
    var _shared: Int

    def __init__(out self, b: Int, shared: Int):
        self._b = b
        self._shared = shared

    def __deinit__(deinit self):
        _unsubscribe(self._shared, self._b)

    def ok(self) -> Bool:
        """False for one made outside a task, with no topic, or on a closed
        hub: its `next` is CLOSED."""
        return self._b != 0

    def next(self, deadline_ns: Int = -1) -> MailboxNext:
        """Awaitable: `Status.OK` with the next message, `TIMED_OUT` at
        `deadline_ns` (absolute, as `now_ns()`; -1 for none), `CANCELLED`,
        or `CLOSED` (the hub closed; or this isn't the mailbox's worker)."""
        return MailboxNext(self._b, deadline_ns)

    def payload(self) -> Span[UInt8, ImmUntrackedOrigin]:
        """The message `next` gave, until the next `next`."""
        if self._b == 0 or _BoxPtr(unsafe_from_address=self._b)[].current == 0:
            return Span[UInt8, ImmUntrackedOrigin]()
        return _view(_MsgPtr(unsafe_from_address=_BoxPtr(unsafe_from_address=self._b)[].current)[].data)

    def text(self) -> StringSpan[ImmUntrackedOrigin]:
        """`payload`, as text (the publisher's to have made valid UTF-8)."""
        var p = self.payload()
        return StringSpan[ImmUntrackedOrigin](unsafe_from_utf8=p)

    def topic(self) -> StringSpan[ImmUntrackedOrigin]:
        """The topic the message was published to."""
        if self._b == 0 or _BoxPtr(unsafe_from_address=self._b)[].current == 0:
            return StringSpan[ImmUntrackedOrigin]()
        ref t = _MsgPtr(unsafe_from_address=_BoxPtr(unsafe_from_address=self._b)[].current)[].topic
        return StringSpan[ImmUntrackedOrigin](unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(t.unsafe_ptr())), length=t.byte_length()))

    def pending(self) -> Int:
        """Messages waiting to be taken."""
        if self._b == 0:
            return 0
        var b = _BoxPtr(unsafe_from_address=self._b)
        _lock(b[].lock)
        var n = len(b[].queue) - b[].head
        _unlock(b[].lock)
        return n

    def dropped(self) -> Int:
        """Messages lost because the mailbox was full when they came."""
        if self._b == 0:
            return 0
        var b = _BoxPtr(unsafe_from_address=self._b)
        _lock(b[].lock)
        var n = b[].dropped
        _unlock(b[].lock)
        return n


struct Hub(ImplicitlyCopyable):
    """Topics that tasks on any worker publish to and subscribe to (module
    docs). A handle: every copy is the same hub."""

    var _shared: Int

    def __init__(out self):
        var p = unsafe_alloc[_Shared](1)
        p.unsafe_write(_Shared())
        self._shared = Int(p)

    def __init__(out self, *, copy: Self):
        self._shared = copy._shared
        _ = _SharedPtr(unsafe_from_address=self._shared)[].refs.fetch_add[ordering=Ordering.ACQUIRE_RELEASE](1)

    def __deinit__(deinit self):
        _release(self._shared)

    def subscribe(self, topic: StringSpan, max_pending: Int = DEFAULT_MAX_PENDING) -> Mailbox:
        """A mailbox for `topic`, the calling task's, on its worker."""
        var one = List[String]()
        one.append(String(topic))
        return Mailbox(_subscribe(self._shared, one, max_pending), self._shared)

    def subscribe(self, topics: List[String], max_pending: Int = DEFAULT_MAX_PENDING) -> Mailbox:
        """One mailbox for several topics: their messages in the order
        they reach it, each with its `topic`."""
        return Mailbox(_subscribe(self._shared, topics, max_pending), self._shared)

    def publish(self, topic: StringSpan, data: Span[UInt8, _]) -> Int:
        """Give `data` to every mailbox subscribed to `topic`, on whatever
        worker; from any task or thread, without waiting. The number that
        took it (0 with no subscriber, or once closed)."""
        return _publish(self._shared, topic, data)

    def publish(self, topic: StringSpan, text: StringSpan) -> Int:
        return _publish(self._shared, topic, text.as_bytes())

    def subscribers(self, topic: StringSpan) -> Int:
        """Mailboxes subscribed to `topic` now."""
        var s = _SharedPtr(unsafe_from_address=self._shared)
        var key = String(topic)
        var n = 0
        _lock(s[].lock)
        try:
            n = len(s[].topics[key])
        except:
            pass  # no such topic
        _unlock(s[].lock)
        return n

    def close(self):
        """For a shutdown: every mailbox's reader is woken with CLOSED, and
        `publish` and `subscribe` do nothing from here on."""
        _close(self._shared)
