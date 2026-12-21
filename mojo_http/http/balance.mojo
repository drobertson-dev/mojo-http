"""Connections moved between a server's workers, so that a worker with more to do
than it has time for is not left with it while others sleep.

Each worker serves the connections it accepted, and the kernel spreads new ones
evenly. What they then ask for is not the kernel's to spread: a few clients may send
most of the requests, or the expensive ones, and they can all be one worker's. That
worker falls behind while the rest have nothing to do.

So each worker's executor publishes how busy it is (`Executor.load`: the share of its
last window it was at work, the kernel's work for it included), and a worker that has
been busy for nearly all of a window looks at the others'. If some are well below it, it hands connections on to
them until it is back near the mean: plain HTTP/1.1 connections, each at the start of
a request and with nothing of an earlier one left to send (`server.mojo`: what is
taken, when, and what goes with it). The time a worker is busy is what is compared,
not how many requests it answered: two workers each given a few requests that take
milliseconds answer fewer than the rest and are the ones in trouble.

What is here is what the workers share: a place for each (`_Inbox`) where the others
put connections in transit (`Moved`), a `Notice` that wakes its task for them, and the
survey a busy worker makes of the others. Who waits on a place, and what a worker does
with what it finds there, is in `lifecycle.mojo`.

- **A connection in transit belongs to its record.** Put in an open place it is the
  receiving worker's; a place that is closed takes nothing (`balance_post` is False),
  and the sender keeps the connection. A worker closes its place before it stops, and
  is given what was still in it.
- **How many go.** A worker counts the connections that begin a request during one
  window, and during the next hands on the share of them by which it is above the
  mean of all the workers (itself included): with every other worker asleep nearly
  all go, shared out between them; with the others nearly as busy, hardly any. Then
  it counts again before it hands on more, so that each round starts from what the
  last one left.
- **When.** A worker hands connections on only when it has been busy for most of two
  windows running (the one it counts in comes between), is well above the mean of all
  the workers, and has somewhere to send them.
- **To whom.** Only to workers a quarter of the scale below it, so workers about as
  busy as each other send each other nothing, and a server with every worker full
  moves none. And only to workers below it by twice what one of its connections
  accounts for: a connection goes where both workers are the better for it. A
  worker kept busy by two connections gives one to an idle worker, not to one half
  busy, which would then be the busier of the two and hand it back.
"""

from std.atomic import Atomic, Ordering
from std.ffi import c_int
from std.memory import alloc, dealloc, Layout, ThinAllocation

from mojo_http.platform.socket import Ipv6, sys_close
from mojo_http.runtime.executor import ExecPtr, executor_load
from mojo_http.runtime.notice import Notice, post_notice
from .buffer import ByteBuf

comptime BALANCE_WINDOW_NS = 250_000_000
"""How long a worker measures itself for before it looks at the others. Long enough
to hold many requests of any ordinary cost: a window is what one worker's figure is
compared with another's over, and a request that takes 5 ms is a quarter of a window
of 20. With windows that short each worker read as idle in one and full in the next,
by how many such requests happened to fall in it, and the workers handed a thousand
connections a second back and forth on an even load."""
comptime BALANCE_FRESH_NS = BALANCE_WINDOW_NS + BALANCE_WINDOW_NS // 2
"""How long a worker's figure stands for it (`executor_load`): a worker that is
running publishes one every window."""
comptime BALANCE_HIGH = 850
"""Parts in a thousand of a window a worker is busy for before it hands any on. (A
worker with no more than it can do, kept at it without a pause, reads 950 and more:
the rest is the moments between one completion and the next.)"""
comptime BALANCE_GAP = 250
"""How far below it another must be to be sent any."""
comptime BALANCE_ABOVE = BALANCE_GAP // 2
"""And how far above the mean of all the workers it must be itself: one worker's
figure a little low in one window is no reason for the rest to send it theirs."""


@always_inline
def _lock(mut a: Atomic[Int]):
    while True:
        var expected = 0
        if a.compare_exchange[success_ordering=Ordering.acquire, failure_ordering=Ordering.relaxed](expected, 1):
            return


@always_inline
def _unlock(mut a: Atomic[Int]):
    a.store[ordering=Ordering.release](0)


# ------------------------------------------------- a connection in transit


struct Moved(Movable):
    """A connection between two workers: its descriptor, and what its next worker
    needs to go on as the last would have."""

    var fd: Int
    var peer: Int
    var peer6: Ipv6
    """Its client's address, as the source it was accepted on had it."""
    var input: ByteBuf
    """What was received and not yet parsed: the start of a request, or more."""
    var requests: Int
    """Requests answered on it so far (`max_requests_per_conn`)."""
    var waited: Int
    """How long ago that request's first byte came, in nanoseconds: its head's
    deadline goes on from there."""
    var alt_svc_sent: Bool
    var home: Int
    """The worker whose place under `max_connections` it holds: the one that accepted
    it, wherever it has been since."""

    def __init__(out self, fd: Int, peer: Int, peer6: Ipv6, room: Int):
        self.fd = fd
        self.peer = peer
        self.peer6 = peer6
        self.input = ByteBuf(room)
        self.requests = 0
        self.waited = 0
        self.alt_svc_sent = False
        self.home = 0


comptime MovedPtr = Pointer[Moved, MutUntrackedOrigin]


@always_inline
def moved_at(addr: Int) -> MovedPtr:
    return MovedPtr(unsafe_from_address=addr)


def moved_new(fd: Int, peer: Int, peer6: Ipv6, room: Int) -> Int:
    var mem = alloc(Layout[Moved].single())
    mem.unsafe_ptr().unsafe_write(Moved(fd, peer, peer6, room))
    return Int(mem^.unsafe_leak())


def moved_free(addr: Int):
    """The record's memory. Its descriptor is whoever took it's."""
    var m = moved_at(addr)
    m.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=m).unsafe_with_layout(Layout[Moved].single()))


def moved_drop(addr: Int):
    """A connection no worker is left to take: closed."""
    _ = sys_close(c_int(moved_at(addr)[].fd))
    moved_free(addr)


# ------------------------------------------------------- the workers' places


struct _Inbox(Movable):
    var lock: Atomic[Int]
    """Guards `items`, `places` and the change of `open` (a spinlock, as the executor's inbox
    has: a few stores are done under it)."""
    var open: Atomic[Int]
    """1 while the worker takes what is put here."""
    var executor: Int
    """The worker's executor, for its load; 0 until the worker has opened its place."""
    var items: List[Int]
    var places: Int
    """Places under `max_connections` that connections this worker accepted, and handed
    on, held until they closed (`balance_give_place`)."""
    var notice: Notice
    """Posted when something is put here; the worker's task rearms it."""

    def __init__(out self):
        self.lock = Atomic[Int](0)
        self.open = Atomic[Int](0)
        self.executor = 0
        self.items = List[Int]()
        self.places = 0
        self.notice = Notice()


comptime _InboxPtr = Pointer[_Inbox, MutUntrackedOrigin]


struct Balance(Movable):
    var workers: Int
    var boxes: Int
    """`workers` `_Inbox`es."""

    def __init__(out self, workers: Int):
        self.workers = workers
        var mem = alloc(Layout[_Inbox](length=workers))
        var p = mem.unsafe_ptr()
        for i in range(workers):
            p.unsafe_offset(i).unsafe_write(_Inbox())
        self.boxes = Int(mem^.unsafe_leak())


comptime _BalancePtr = Pointer[Balance, MutUntrackedOrigin]


@always_inline
def _box(b: Int, worker: Int) -> _InboxPtr:
    return _InboxPtr(unsafe_from_address=_BalancePtr(unsafe_from_address=b)[].boxes).unsafe_offset(worker)


def balance_new(workers: Int) -> Int:
    var mem = alloc(Layout[Balance].single())
    mem.unsafe_ptr().unsafe_write(Balance(workers))
    return Int(mem^.unsafe_leak())


def balance_free(addr: Int):
    """Once every worker has stopped. A connection still in a place (its worker never
    came to close it) is closed."""
    var b = _BalancePtr(unsafe_from_address=addr)
    for i in range(b[].workers):
        var box = _box(addr, i)
        for item in box[].items:
            moved_drop(item)
        box.unsafe_deinit_pointee()
    var boxes = _InboxPtr(unsafe_from_address=b[].boxes)
    dealloc(ThinAllocation(unsafe_owned_ptr=boxes).unsafe_with_layout(Layout[_Inbox](length=b[].workers)))
    b.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=b).unsafe_with_layout(Layout[Balance].single()))


def balance_open(b: Int, worker: Int, executor: Int) -> Int:
    """`worker` takes connections from now on. Returns its place's notice, which its
    task waits on (`wait_notice`) and rearms before each `balance_take`."""
    var box = _box(b, worker)
    _lock(box[].lock)
    box[].executor = executor
    box[].open.store[ordering=Ordering.release](1)
    _unlock(box[].lock)
    return Int(Pointer(to=box[].notice))


def balance_take(b: Int, worker: Int, mut places: Int) -> List[Int]:
    """What has been put in `worker`'s place, its own now; and in `places` how many of
    its places under `max_connections` have come back."""
    var box = _box(b, worker)
    var taken = List[Int]()
    _lock(box[].lock)
    swap(taken, box[].items)
    places = box[].places
    box[].places = 0
    _unlock(box[].lock)
    return taken^


def balance_close(b: Int, worker: Int) -> List[Int]:
    """`worker` takes no more: what its place still held, which it must deal with. A
    post from here on is refused."""
    var box = _box(b, worker)
    var taken = List[Int]()
    _lock(box[].lock)
    box[].open.store[ordering=Ordering.release](0)
    swap(taken, box[].items)
    _unlock(box[].lock)
    return taken^


def balance_post(b: Int, worker: Int, moved: Int) -> Bool:
    """Give the connection `moved` to `worker`, from any thread. False if its place is
    closed: the connection is still the caller's."""
    var box = _box(b, worker)
    _lock(box[].lock)
    if box[].open.load[ordering=Ordering.relaxed]() == 0:
        _unlock(box[].lock)
        return False
    box[].items.append(moved)
    _unlock(box[].lock)
    post_notice(Int(Pointer(to=box[].notice)))
    return True


def balance_give_place(b: Int, worker: Int):
    """A connection `worker` accepted has closed on another: its place under
    `max_connections` is `worker`'s again. (One that has closed its own place here is
    stopping, and accepts no more.)"""
    var box = _box(b, worker)
    _lock(box[].lock)
    if box[].open.load[ordering=Ordering.relaxed]() == 0:
        _unlock(box[].lock)
        return
    box[].places += 1
    _unlock(box[].lock)
    post_notice(Int(Pointer(to=box[].notice)))


def balance_survey(b: Int, worker: Int, busy: Int, gap: Int, now_ns: Int, mut targets: List[Int]) -> Int:
    """For `worker`, which has just been busy for `busy` parts in a thousand of a
    window: the mean over every worker (itself at `busy`), and in `targets` the
    workers that take connections and are `gap` or more below it."""
    var p = _BalancePtr(unsafe_from_address=b)
    targets.clear()
    var sum = busy
    for i in range(p[].workers):
        if i == worker:
            continue
        var box = _box(b, i)
        var load = 1000
        if box[].open.load[ordering=Ordering.acquire]() != 0:
            load = executor_load(ExecPtr(unsafe_from_address=box[].executor), now_ns, BALANCE_FRESH_NS)
            if load <= busy - gap:
                targets.append(i)
        sum += load
    return sum // p[].workers
