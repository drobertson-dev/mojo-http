"""Worker-owned readiness registrations; no coroutine or scheduler dependency.

Source generations protect descriptor reuse. A fresh monotonic ticket protects
successive waits, including events already copied out of the poller. Each source
stores its two waits inline. A descriptor index locates the source, but only an
exact ticket match authorizes an event. Tickets retain all 64 bits; no generation
bits are traded for slot bits. All access except Poller.wake is confined to the
owning worker.

The optional persistent mode retains edge-triggered socket filters. Their kernel
identities belong to sources, while poll rewrites copied events to the wait
tickets active at that instant. Runtime callers must use Reactor.poll, never
Poller.wait directly in this mode, and must attempt I/O before each wait.
"""
from std.collections import List, Optional
from std.os import abort
from platform.poller import (
    Poller,
    KEvent,
    EVFILT_READ,
    EVFILT_WRITE,
    EV_DELETE,
    EV_RECEIPT,
    EVFILT_USER,
)
from platform.socket import close, ENOENT, EBADF, EBUSY, valid_descriptor
from runtime.scheduling import WaitToken


struct SourceId(ImplicitlyCopyable):
    var slot: Int
    var generation: UInt64

    def __init__(out self, slot: Int = -1, generation: UInt64 = 0):
        self.slot = slot
        self.generation = generation

    def __eq__(self, other: Self) -> Bool:
        return self.slot == other.slot and self.generation == other.generation

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct _Source(ImplicitlyCopyable):
    var fd: Int
    var generation: UInt64
    var reader: UInt64
    var writer: UInt64
    var next_free: Int
    var owners: Int
    var read_filter: UInt64
    var write_filter: UInt64
    var read_token: WaitToken
    var write_token: WaitToken
    var read_deadline: Optional[Int]
    var write_deadline: Optional[Int]

    def __init__(out self):
        self.fd = -1
        self.generation = 1
        self.reader = 0
        self.writer = 0
        self.next_free = -1
        self.owners = 0
        self.read_filter = 0
        self.write_filter = 0
        self.read_token = WaitToken()
        self.write_token = WaitToken()
        self.read_deadline = None
        self.write_deadline = None


struct Registration(ImplicitlyCopyable):
    var source: SourceId
    var token: WaitToken
    var write: Bool
    var deadline: Optional[Int]

    def __init__(
        out self,
        source: SourceId = SourceId(),
        token: WaitToken = WaitToken(),
        write: Bool = False,
        deadline: Optional[Int] = None,
    ):
        self.source = source
        self.token = token
        self.write = write
        self.deadline = deadline


struct Reactor(Movable):
    var poller: Poller
    var sources: List[_Source]
    # Entries are source slots, not pointers. Source-list growth cannot move
    # callback state. The directory is bounded by the highest adopted fd, not
    # by request count; unowned descriptor numbers contain -1.
    var _source_by_fd: List[Int]
    var active_waits: Int
    var _persistent: Bool
    var filter_count: Int
    var free_slot: Int
    var next_ticket: UInt64
    var last_error: Int
    var last_close_error: Int
    var open_count: Int
    var polls: Int
    var events: Int
    var stale_events: Int
    var pending_count: Int
    # Optional worker-local diagnostics. These count named calls/records only,
    # not every OS syscall or allocation (compiler frames remain uncounted).
    var metrics_enabled: Bool
    var read_attempts: Int
    var write_attempts: Int
    var accept_attempts: Int
    var connect_attempts: Int
    var socket_status_attempts: Int
    var registration_adds: Int
    var registration_deletes: Int
    var operation_records: Int
    var registration_calls: Int
    var useful_wakes: Int
    var removal_batches: Array[Int, 4]
    var _batch_removals: Bool
    var _removal_count: Int
    var _removals: Array[KEvent, 64]

    def __init__(out self, capacity: Int = 256) raises:
        self.poller = Poller(capacity)
        self.sources = List[_Source]()
        self._source_by_fd = List[Int]()
        self.active_waits = 0
        self._persistent = False
        self.filter_count = 0
        self.free_slot = -1
        self.next_ticket = 1
        self.last_error = 0
        self.last_close_error = 0
        self.open_count = 0
        self.polls = 0
        self.events = 0
        self.stale_events = 0
        self.pending_count = 0
        self.metrics_enabled = False
        self.read_attempts = 0
        self.write_attempts = 0
        self.accept_attempts = 0
        self.connect_attempts = 0
        self.socket_status_attempts = 0
        self.registration_adds = 0
        self.registration_deletes = 0
        self.operation_records = 0
        self.registration_calls = 0
        self.useful_wakes = 0
        self.removal_batches = Array[Int, 4](fill=0)
        self._batch_removals = False
        self._removal_count = 0
        self._removals = Array[KEvent, 64](fill=KEvent(0, 0, 0, 0, 0, 0))

    def __deinit__(deinit self):
        # Scope shutdown drains tasks before destroying this reactor. There
        # are no later polls; destroying the poller releases all kernel interest.
        for source in self.sources:
            if source.fd >= 0:
                _ = close(source.fd)

    def valid(self, source: SourceId) -> Bool:
        return (
            source.slot >= 0
            and source.slot < len(self.sources)
            and self.sources[source.slot].generation == source.generation
            and self.sources[source.slot].fd >= 0
        )

    def fd(self, source: SourceId) -> Int:
        return self.sources[source.slot].fd if self.valid(source) else -1

    def retain_source(mut self, source: SourceId) -> Bool:
        if not self.valid(source):
            return False
        if self.sources[source.slot].owners >= (1 << 62):
            abort("socket owner count exhausted")
        self.sources[source.slot].owners += 1
        return True

    def release_source(mut self, source: SourceId) -> Bool:
        """Release an owner and report whether the caller must close the source.

        The worker closes it after this borrow ends, so close/wakeup callbacks
        never retain a borrow of the source directory. Generations reject old
        owners after explicit close and descriptor reuse.
        """
        if not self.valid(source):
            return False
        if self.sources[source.slot].owners <= 0:
            abort("socket owner count underflow")
        self.sources[source.slot].owners -= 1
        return self.sources[source.slot].owners == 0

    def adopt(mut self, fd: Int) -> SourceId:
        """Consume a newly-owned configured descriptor, never a borrowed fd."""
        if not valid_descriptor(fd):
            abort("cannot adopt an invalid descriptor")
        while len(self._source_by_fd) <= fd:
            self._source_by_fd.append(-1)
        if self._source_by_fd[fd] >= 0:
            abort("descriptor already owned by this reactor")
        var slot = self.free_slot
        if slot < 0:
            slot = len(self.sources)
            self.sources.append(_Source())
        else:
            self.free_slot = self.sources[slot].next_free
        self.sources[slot].fd = fd
        self.sources[slot].owners = 0
        self.sources[slot].reader = 0
        self.sources[slot].writer = 0
        self.sources[slot].read_filter = 0
        self.sources[slot].write_filter = 0
        self._source_by_fd[fd] = slot
        self.open_count += 1
        return SourceId(slot, self.sources[slot].generation)

    def use_persistent_filters(mut self):
        """Opt in before the first wait. Every wait must follow would-block.

        Filters stay attached until source close. Each operation must try its
        syscall before parking, including after a budget yield; readiness is
        only a hint to retry. Calls to poll snapshot active wait identities.
        """
        if self.active_waits or self.filter_count or self.pending_count:
            abort("cannot change readiness mode with active waits or events")
        self._persistent = True

    def poll(mut self, timeout_ns: Int) -> Int:
        """Poll and freeze each event's current wait ticket before callbacks."""
        var count = self.poller.wait(timeout_ns)
        if not self._persistent or count <= 0:
            return count
        for i in range(count):
            var event = self.poller.event(i)
            if event.filter == EVFILT_USER:
                continue
            var ticket = UInt64(0)
            var slot = self._event_slot(event)
            if slot >= 0 and event.udata != 0:
                if (
                    event.filter == EVFILT_READ
                    and self.sources[slot].read_filter == event.udata
                ):
                    ticket = self.sources[slot].reader
                elif (
                    event.filter == EVFILT_WRITE
                    and self.sources[slot].write_filter == event.udata
                ):
                    ticket = self.sources[slot].writer
            # Zero means there was no active wait at poll time. A later wait
            # cannot adopt the event; its own syscall must establish readiness.
            self.poller._set_ticket(i, ticket)
        return count

    def _event_slot(self, event: KEvent) -> Int:
        # Compare unsigned before converting: malformed/high-bit identities
        # must not become negative array indices.
        if event.ident >= UInt64(len(self._source_by_fd)):
            return -1
        var slot = self._source_by_fd[Int(event.ident)]
        if slot < 0 or self.sources[slot].fd != Int(event.ident):
            return -1
        return slot

    def registration(
        self, source: SourceId, ticket: UInt64
    ) -> Optional[Registration]:
        """Inspect one live wait without weakening source or ticket checks."""
        if ticket == 0 or not self.valid(source):
            return None
        var slot = source.slot
        if self.sources[slot].reader == ticket:
            return Registration(
                source,
                self.sources[slot].read_token,
                False,
                self.sources[slot].read_deadline,
            )
        if self.sources[slot].writer == ticket:
            return Registration(
                source,
                self.sources[slot].write_token,
                True,
                self.sources[slot].write_deadline,
            )
        return None

    def arm(
        mut self,
        source: SourceId,
        token: WaitToken,
        write: Bool,
        mut ticket: UInt64,
        deadline: Optional[Int] = None,
    ) -> Int:
        ticket = 0
        # No earlier deletion may run after a replacement registration.
        self.flush_removals()
        if not self.valid(source):
            return -2
        var occupied = (
            self.sources[source.slot]
            .writer if write else self.sources[source.slot]
            .reader
        )
        if occupied != 0:
            return EBUSY
        if self.next_ticket == ~UInt64(0):
            abort("I/O registration identity exhausted")
        var candidate = self.next_ticket
        self.next_ticket += 1
        var filter_id = (
            self.sources[source.slot]
            .write_filter if write else self.sources[source.slot]
            .read_filter
        )
        if not self._persistent or filter_id == 0:
            if self.metrics_enabled:
                self.registration_adds += 1
                self.registration_calls += 1
            var error = self.poller.add(
                self.sources[source.slot].fd,
                candidate,
                write,
                clear=self._persistent,
            )
            if error != 0:
                return error
            if self._persistent:
                self.filter_count += 1
                if write:
                    self.sources[source.slot].write_filter = candidate
                else:
                    self.sources[source.slot].read_filter = candidate
        if write:
            self.sources[source.slot].write_token = token
            self.sources[source.slot].write_deadline = deadline
            self.sources[source.slot].writer = candidate
        else:
            self.sources[source.slot].read_token = token
            self.sources[source.slot].read_deadline = deadline
            self.sources[source.slot].reader = candidate
        self.active_waits += 1
        ticket = candidate
        return 0

    def disarm(mut self, source: SourceId, ticket: UInt64):
        if ticket == 0 or not self.valid(source):
            return
        var slot = source.slot
        var write = self.sources[slot].writer == ticket
        if not write and self.sources[slot].reader != ticket:
            return
        self.active_waits -= 1
        if write:
            self.sources[slot].writer = 0
            self.sources[slot].write_token = WaitToken()
            self.sources[slot].write_deadline = None
        else:
            self.sources[slot].reader = 0
            self.sources[slot].read_token = WaitToken()
            self.sources[slot].read_deadline = None
        if self._persistent:
            # Invalidate only this logical wait. The persistent filter retains
            # its source identity until close_source removes it.
            return
        if self.metrics_enabled:
            self.registration_deletes += 1
        if self._batch_removals:
            if self._removal_count == 64:
                self.flush_removals()
            self._removals[self._removal_count] = KEvent(
                UInt64(self.sources[slot].fd),
                EVFILT_WRITE if write else EVFILT_READ,
                EV_DELETE | EV_RECEIPT,
                0,
                0,
                0,
            )
            self._removal_count += 1
        else:
            if self.metrics_enabled:
                self.registration_calls += 1
            var error = self.poller.remove(self.sources[slot].fd, write)
            if error != 0 and error != ENOENT and error != EBADF:
                self.last_error = error

    def begin_removals(mut self):
        """Only around dispatch of copied events; never across task resume."""
        if self._batch_removals or self._removal_count != 0:
            abort("nested readiness-removal batch")
        self._batch_removals = True

    def flush_removals(mut self):
        var count = self._removal_count
        if count == 0:
            return
        self._removal_count = 0
        if self.metrics_enabled:
            self.registration_calls += self.poller.removal_call_count(count)
            var bucket = (
                0 if count
                == 1 else 1 if count
                <= 4 else 2 if count
                <= 16 else 3
            )
            self.removal_batches[bucket] += 1
        var error = self.poller.remove_batch(
            Int(self._removals.unsafe_ptr()), count
        )
        if error:
            self.last_error = error

    def end_removals(mut self):
        self.flush_removals()
        self._batch_removals = False

    def event_registration(mut self, event: KEvent) -> Optional[Registration]:
        """Validate the complete event identity before the executor accepts it.
        """
        var slot = self._event_slot(event)
        if slot >= 0 and event.udata != 0:
            var source = SourceId(slot, self.sources[slot].generation)
            if (
                event.filter == EVFILT_READ
                and self.sources[slot].reader == event.udata
            ):
                return Registration(
                    source,
                    self.sources[slot].read_token,
                    False,
                    self.sources[slot].read_deadline,
                )
            if (
                event.filter == EVFILT_WRITE
                and self.sources[slot].writer == event.udata
            ):
                return Registration(
                    source,
                    self.sources[slot].write_token,
                    True,
                    self.sources[slot].write_deadline,
                )
        self.stale_events += 1
        return None

    def close_source(mut self, source: SourceId) -> List[WaitToken]:
        self.last_close_error = 0
        var wake = List[WaitToken]()
        if not self.valid(source):
            return wake^
        var slot = source.slot
        var reader = self.sources[slot].reader
        var writer = self.sources[slot].writer
        if reader != 0:
            wake.append(self.sources[slot].read_token)
        if writer != 0:
            wake.append(self.sources[slot].write_token)
        self.disarm(source, reader)
        self.disarm(source, writer)
        # All queued changes resolve while the old descriptors are still ours.
        # A later adopt may reuse the number, but can never inherit this delete.
        self.flush_removals()
        if self._persistent:
            self.filter_count -= Int(self.sources[slot].read_filter != 0)
            self.filter_count -= Int(self.sources[slot].write_filter != 0)
        if self.metrics_enabled:
            var calls = self.poller.forget_call_count(self.sources[slot].fd)
            self.registration_calls += calls
            self.registration_deletes += calls
        var removal_error = self.poller.forget(self.sources[slot].fd)
        if removal_error != 0 and removal_error != ENOENT:
            self.last_error = removal_error
        var error = close(self.sources[slot].fd)
        self.last_close_error = error
        # Never retry close after EINTR: the descriptor may already be retired.
        if error != 0:
            self.last_error = error
        self._source_by_fd[self.sources[slot].fd] = -1
        self.sources[slot].fd = -1
        self.sources[slot].owners = 0
        self.open_count -= 1
        if self.sources[slot].generation != ~UInt64(0):
            self.sources[slot].generation += 1
            self.sources[slot].next_free = self.free_slot
            self.free_slot = slot
        return wake^
