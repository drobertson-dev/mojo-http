"""IPv4/IPv6 TCP on the worker's native reactor.

TcpStream and TcpListener are shared owners: their last owner or operation
lease closes the descriptor. TcpHandle is a nonowning view of that socket;
it retains only the worker control block. Explicit close invalidates every
owner/view by source generation. Operations own stable progress state and
retain a source owner plus an exclusive ByteBuffer lease across waits.
All handles and operations stay on their worker's thread.
"""

from std.collections import Optional
from std.time import perf_counter_ns
from runtime.coroutine_bridge import CoroutineControl, suspend
from runtime.executor import (
    Executor,
    Worker,
    TaskContext,
    retain_worker,
    release_worker,
    TIMED_OUT,
    CLOSED,
    RUNNING,
    WAITING,
)
from runtime.scheduling import WaitToken
from runtime.outcome import TaskOutcome
from runtime.storage import StableOwned
from runtime.reactor import SourceId
from platform.socket import (
    open_stream,
    bind_loopback,
    listen,
    connect_loopback,
    accept,
    close,
    shutdown,
    local_port,
    peer_port,
    get_option_int,
    set_option_int,
    EINTR,
    EAGAIN,
    EINPROGRESS,
    EALREADY,
    EISCONN,
    ECONNABORTED,
    SOL_SOCKET,
    SO_ERROR,
    SO_SNDBUF,
    SHUT_WR,
)
from platform.address import Address, connect_address
from net.buffer import ByteBuffer
from net.transport import (
    ByteTransport,
    WANT_NONE,
    WANT_WRITE,
    WANT_AGAIN,
    TRANSPORT_OPEN,
    TRANSPORT_SHUTDOWN,
)

comptime ERR_CANCELLED = -1
comptime ERR_CLOSED = -2
comptime ERR_TIMED_OUT = -3
comptime ERR_WRONG_WORKER = -5
comptime ERR_BUFFER_BUSY = -6
comptime ERR_ALREADY_AWAITED = -7
comptime ERR_ARGUMENT = -8
comptime ERR_TRANSPORT_BUSY = -9
comptime ERR_TRANSPORT_RESULT = -10
comptime ERR_INTERRUPTED = -11
comptime _PENDING = -100
comptime _READ = 0
comptime _WRITE = 1
comptime _ACCEPT = 2
comptime _CONNECT = 3


@fieldwise_init
struct IoResult(ImplicitlyCopyable):
    var n: Int
    var err: Int

    def ok(self) -> Bool:
        return self.err == 0

    def is_eof(self) -> Bool:
        """For a positive-length read, zero bytes with no error means EOF."""
        return self.err == 0 and self.n == 0


def _retain_source[
    T: Movable & Deinitable
](worker: Pointer[Worker[T], MutUntrackedOrigin], source: SourceId) -> Bool:
    if worker[].closed or not worker[].io:
        return False
    return worker[].io.value().retain_source(source)


def _release_source[
    T: Movable & Deinitable
](worker: Pointer[Worker[T], MutUntrackedOrigin], source: SourceId):
    if worker[].closed or not worker[].io:
        return
    if worker[].io.value().release_source(source):
        _ = worker[].close_io(source)


struct TcpStream[T: Movable & Deinitable](ImplicitlyCopyable):
    var worker: Pointer[Worker[Self.T], MutUntrackedOrigin]
    var source: SourceId

    def __init__(
        out self,
        worker: Pointer[Worker[Self.T], MutUntrackedOrigin],
        source: SourceId,
    ):
        self.worker = worker
        self.source = source if _retain_source(worker, source) else SourceId()
        retain_worker(worker)

    def __init__(out self, *, copy: Self):
        self = Self(copy.worker, copy.source)

    def __deinit__(deinit self):
        _release_source(self.worker, self.source)
        release_worker(self.worker)

    def borrow(self) -> TcpHandle[Self.T]:
        return TcpHandle(self)

    def fd(self) -> Int:
        """Borrow the descriptor; retain an owner through any raw-fd syscall."""
        if self.worker[].closed or not self.worker[].io:
            return -1
        return self.worker[].io.value().fd(self.source)

    def close(self) -> Int:
        return self.worker[].close_io(self.source)

    def shutdown_write(self) -> Int:
        var descriptor = self.fd()
        if descriptor < 0:
            return ERR_CLOSED
        return shutdown(descriptor, SHUT_WR)

    def local_port(self) -> Int:
        var descriptor = self.fd()
        return local_port(descriptor) if descriptor >= 0 else ERR_CLOSED

    def set_send_buffer(self, size: Int) -> Int:
        var descriptor = self.fd()
        if descriptor < 0:
            return ERR_CLOSED
        if size < 1:
            return ERR_ARGUMENT
        return set_option_int(descriptor, SOL_SOCKET, SO_SNDBUF, size)

    @no_inline
    def read(
        self,
        context: TaskContext[Self.T],
        buffer: ByteBuffer,
        count: Int = -1,
        offset: Int = 0,
        deadline: Optional[Int] = None,
    ) -> Transfer[Self.T]:
        return Transfer(self, context, buffer, count, offset, deadline, _READ)

    @no_inline
    def write_all(
        self,
        context: TaskContext[Self.T],
        buffer: ByteBuffer,
        count: Int = -1,
        offset: Int = 0,
        deadline: Optional[Int] = None,
    ) -> Transfer[Self.T]:
        return Transfer(self, context, buffer, count, offset, deadline, _WRITE)

    @no_inline
    def try_write_empty(
        self,
        context: TaskContext[Self.T],
        buffer: ByteBuffer,
        deadline: Optional[Int] = None,
    ) -> Optional[IoResult]:
        """Complete a zero-byte write immediately, or request normal awaiting.

        This is the synchronous subset of Transfer(start + poll + finish),
        with offset/count both zero. It preserves their validation ordering and
        charges one operation. None releases the lease and requires a normal await.
        Use count=0 to retry an empty write, or flush the prepared byte count.
        Retain the stream, buffer, context and deadline; no callback runs here.
        """
        if self.worker != context.worker:
            return IoResult(0, ERR_WRONG_WORKER)
        if (
            self.worker[].closed
            or self.worker[].closing
            or not self.worker[].io
            or not self.worker[].valid(context.task)
        ):
            return IoResult(0, ERR_CLOSED)
        if context.is_cancelled():
            return IoResult(0, ERR_CANCELLED)
        var record = self.worker[].record(context.task)
        if record[].state != RUNNING:
            return IoResult(0, ERR_CLOSED)
        if self.worker[].io.value().fd(self.source) < 0:
            return IoResult(0, ERR_CLOSED)
        # Offset/count zero is in range even for a zero-capacity buffer.
        if not buffer._acquire():
            return IoResult(0, ERR_BUFFER_BUSY)
        var code = 0
        if deadline and deadline.value() <= perf_counter_ns():
            code = ERR_TIMED_OUT
        elif record[].budget <= 0:
            buffer._release()
            return None
        else:
            record[].budget -= 1
        buffer._release()
        return IoResult(0, code)


struct TcpHandle[T: Movable & Deinitable](ImplicitlyCopyable):
    """Worker-local view. Keeping this value does not keep the socket open."""

    var worker: Pointer[Worker[Self.T], MutUntrackedOrigin]
    var source: SourceId

    def __init__(out self, stream: TcpStream[Self.T]):
        self.worker = stream.worker
        self.source = stream.source
        retain_worker(self.worker)

    def __init__(out self, *, copy: Self):
        self.worker = copy.worker
        self.source = copy.source
        retain_worker(self.worker)

    def __deinit__(deinit self):
        release_worker(self.worker)

    def fd(self) -> Int:
        if self.worker[].closed or not self.worker[].io:
            return -1
        return self.worker[].io.value().fd(self.source)

    def retain(self) -> TcpStream[Self.T]:
        """Return a shared owner, or a closed stream if the source is retired.
        """
        return TcpStream(self.worker, self.source)

    def read(
        self,
        context: TaskContext[Self.T],
        buffer: ByteBuffer,
        count: Int = -1,
        offset: Int = 0,
        deadline: Optional[Int] = None,
    ) -> Transfer[Self.T]:
        return self.retain().read(context, buffer, count, offset, deadline)

    def write_all(
        self,
        context: TaskContext[Self.T],
        buffer: ByteBuffer,
        count: Int = -1,
        offset: Int = 0,
        deadline: Optional[Int] = None,
    ) -> Transfer[Self.T]:
        return self.retain().write_all(context, buffer, count, offset, deadline)


struct TcpListener[T: Movable & Deinitable](ImplicitlyCopyable):
    var stream: TcpStream[Self.T]

    def __init__(
        out self, executor: Executor[Self.T], port: Int = 0, backlog: Int = 128
    ) raises:
        if port < 0 or port > 65535 or backlog < 1:
            raise Error("invalid listener port or backlog")
        executor.enable_io()
        var descriptor = open_stream()
        if descriptor < 0:
            raise Error("socket creation failed")
        var error = bind_loopback(descriptor, port)
        if error == 0:
            error = listen(descriptor, backlog)
        if error != 0:
            _ = close(descriptor)
            raise Error("TCP bind/listen failed")
        var source = executor.worker[].io.value().adopt(descriptor)
        self.stream = TcpStream(executor.worker, source)

    def local_port(self) -> Int:
        return self.stream.local_port()

    def close(self) -> Int:
        return self.stream.close()

    @no_inline
    def accept(
        self, context: TaskContext[Self.T], deadline: Optional[Int] = None
    ) -> Establish[Self.T]:
        return Establish(
            self.stream.worker,
            self.stream.source,
            context,
            deadline,
            _ACCEPT,
            0,
        )


@no_inline
def connect[
    T: Movable & Deinitable
](
    context: TaskContext[T], port: Int, deadline: Optional[Int] = None
) -> Establish[T]:
    """Connect to 127.0.0.1. Call executor.enable_io() before client-only use.
    """
    return Establish(
        context.worker, SourceId(), context, deadline, _CONNECT, port
    )


@no_inline
def connect[
    T: Movable & Deinitable
](
    context: TaskContext[T], address: Address, deadline: Optional[Int] = None
) -> Establish[T]:
    """Connect to a numeric IPv4/IPv6 endpoint with the native reactor."""
    return Establish(
        context.worker,
        SourceId(),
        context,
        deadline,
        _CONNECT,
        address.port(),
        address,
    )


struct _Operation[T: Movable & Deinitable]:
    var worker: Pointer[Worker[Self.T], MutUntrackedOrigin]
    var context: TaskContext[Self.T]
    var source: SourceId
    var deadline: Optional[Int]
    var absolute_deadline: Optional[Int]
    var stall_ns: Int
    var buffer: Optional[ByteBuffer]
    var mode: Int
    var count: Int
    var offset: Int
    var progress: Int
    var port: Int
    var address: Address
    var started: Bool
    var finished: Bool
    var waiting: Bool
    var interrupted: Bool
    var interrupt_timeout: Bool
    var leased: Bool
    var owns_source: Bool
    var source_leased: Bool
    var connecting: Bool
    var accepted: SourceId
    var transport: ByteTransport
    var transport_leased: Bool

    def __init__(
        out self,
        worker: Pointer[Worker[Self.T], MutUntrackedOrigin],
        source: SourceId,
        context: TaskContext[Self.T],
        deadline: Optional[Int],
        mode: Int,
        var buffer: Optional[ByteBuffer],
        count: Int,
        offset: Int,
        port: Int,
        transport: ByteTransport = ByteTransport(),
        address: Address = Address(),
    ):
        self.worker = worker
        retain_worker(worker)
        self.context = context
        self.source_leased = mode != _CONNECT and _retain_source(worker, source)
        self.source = source if self.source_leased else SourceId()
        self.deadline = deadline
        self.absolute_deadline = deadline
        self.stall_ns = 0
        self.buffer = buffer^
        self.mode = mode
        self.count = count
        self.offset = offset
        self.progress = 0
        self.port = port
        self.address = address
        if self.mode == _CONNECT and not self.address.size():
            _ = self.address.parse("127.0.0.1", port)
        self.started = False
        self.finished = False
        self.waiting = False
        self.interrupted = False
        self.interrupt_timeout = False
        self.leased = False
        self.owns_source = False
        self.connecting = False
        self.accepted = SourceId()
        self.transport = transport
        self.transport_leased = False

    def __deinit__(deinit self):
        if self.transport_leased:
            if self.transport.custom():
                _ = self.worker[].close_io(self.source)
            self.transport._release(True)
        if self.leased:
            self.buffer.value()._release()
        if self.owns_source:
            _ = self.worker[].close_io(self.accepted)
        if self.source_leased:
            _release_source(self.worker, self.source)
        release_worker(self.worker)

    @no_inline
    def control(self) -> Pointer[CoroutineControl, MutUntrackedOrigin]:
        return Pointer(
            to=self.context.worker[].record(self.context.task)[].control
        ).unsafe_origin_cast[MutUntrackedOrigin]()

    @no_inline
    def start(mut self) -> Int:
        if self.started:
            return ERR_ALREADY_AWAITED
        self.started = True
        if self.worker != self.context.worker:
            return ERR_WRONG_WORKER
        if (
            self.worker[].closed
            or self.worker[].closing
            or not self.worker[].io
            or not self.worker[].valid(self.context.task)
        ):
            return ERR_CLOSED
        if self.context.is_cancelled():
            return ERR_CANCELLED
        if self.worker[].record(self.context.task)[].state != RUNNING:
            return ERR_CLOSED
        if self.mode == _CONNECT:
            if self.port < 1 or self.port > 65535:
                return ERR_ARGUMENT
            if not self.address.size():
                return ERR_ARGUMENT
            var descriptor = open_stream(self.address.family)
            if descriptor < 0:
                return -descriptor
            self.source = self.worker[].io.value().adopt(descriptor)
            self.accepted = self.source
            self.owns_source = True
        elif self.worker[].io.value().fd(self.source) < 0:
            return ERR_CLOSED
        if self.buffer:
            var size = self.buffer.value().size()
            if self.count == -1:
                self.count = size - self.offset
            if (
                self.offset < 0
                or self.offset > size
                or self.count < 0
                or self.count > size - self.offset
            ):
                return ERR_ARGUMENT
            if not self.buffer.value()._acquire():
                return ERR_BUFFER_BUSY
            self.leased = True
        if (
            self.mode <= _WRITE
            or self.mode == TRANSPORT_OPEN
            or self.mode == TRANSPORT_SHUTDOWN
        ):
            var error = self.transport._acquire()
            if error:
                return error
            self.transport_leased = True
        return 0

    @no_inline
    def poll(mut self) -> Int:
        var worker = self.worker
        var rec = worker[].record(self.context.task)
        if rec[].cancelled:
            return ERR_CANCELLED
        if self.interrupted:
            return ERR_INTERRUPTED
        if self.waiting:
            self.waiting = False
            if rec[].wake_reason == TIMED_OUT:
                return (
                    ERR_INTERRUPTED if self.interrupt_timeout else ERR_TIMED_OUT
                )
            if rec[].wake_reason == CLOSED:
                return ERR_CLOSED
            if rec[].io_error != 0:
                return rec[].io_error
        while True:
            var descriptor = worker[].io.value().fd(self.source)
            if descriptor < 0:
                return ERR_CLOSED
            if self.deadline and self.deadline.value() <= perf_counter_ns():
                return (
                    ERR_INTERRUPTED if self.interrupt_timeout else ERR_TIMED_OUT
                )
            if self.mode <= _WRITE and self.progress == self.count:
                if self.count == 0:
                    if rec[].budget <= 0:
                        return _PENDING
                    rec[].budget -= 1
                return 0
            if rec[].budget <= 0:
                return _PENDING
            rec[].budget -= 1
            var error: Int
            var wants_write = self.mode == _WRITE or self.mode == _CONNECT
            if (
                self.mode <= _WRITE
                or self.mode == TRANSPORT_OPEN
                or self.mode == TRANSPORT_SHUTDOWN
            ):
                var writing = self.mode == _WRITE
                if self.mode <= _WRITE and worker[].io.value().metrics_enabled:
                    if writing:
                        worker[].io.value().write_attempts += 1
                    else:
                        worker[].io.value().read_attempts += 1
                var remaining = self.count - self.progress
                var step = self.transport.poll(
                    descriptor,
                    self.mode,
                    self.buffer.value()._address(
                        self.offset + self.progress
                    ) if self.buffer else 0,
                    remaining,
                )
                if (
                    step.n < 0
                    or step.n > remaining
                    or step.err < 0
                    or step.want < WANT_NONE
                    or step.want > WANT_AGAIN
                    or (
                        step.want != WANT_NONE
                        and (step.n != 0 or step.err != 0)
                    )
                    or (step.err != 0 and step.n != 0)
                ):
                    return ERR_TRANSPORT_RESULT
                if step.want == WANT_AGAIN:
                    continue
                if step.want != WANT_NONE:
                    wants_write = step.want == WANT_WRITE
                    error = EAGAIN
                elif step.err:
                    error = step.err
                elif not writing:
                    self.progress = step.n
                    return 0
                elif step.n > 0:
                    self.progress += step.n
                    # The deadline was checked before this attempt. Once all
                    # bytes have been accepted, there is no next attempt or
                    # stalled remainder for which to renew/check the clock.
                    if self.progress == self.count:
                        return 0
                    if self.stall_ns > 0:
                        var renewed = perf_counter_ns() + self.stall_ns
                        self.deadline = min(
                            renewed, self.absolute_deadline.value()
                        ) if self.absolute_deadline else renewed
                    continue
                else:
                    return ERR_CLOSED
            elif self.mode == _ACCEPT:
                if worker[].io.value().metrics_enabled:
                    worker[].io.value().accept_attempts += 1
                var accepted_fd = accept(descriptor)
                if accepted_fd >= 0:
                    self.accepted = worker[].io.value().adopt(accepted_fd)
                    self.owns_source = True
                    return 0
                error = -accepted_fd
                if error == ECONNABORTED:
                    continue
            else:
                if not self.connecting:
                    if worker[].io.value().metrics_enabled:
                        worker[].io.value().connect_attempts += 1
                    error = connect_address(descriptor, self.address)
                    if error == 0 or error == EISCONN:
                        return 0
                    self.connecting = True
                else:
                    var socket_error = 0
                    if worker[].io.value().metrics_enabled:
                        worker[].io.value().socket_status_attempts += 1
                    error = get_option_int(
                        descriptor, SOL_SOCKET, SO_ERROR, socket_error
                    )
                    if error == 0:
                        error = socket_error
                    if error == 0:
                        if worker[].io.value().metrics_enabled:
                            worker[].io.value().socket_status_attempts += 1
                        if peer_port(descriptor) >= 0:
                            return 0
                        error = EINPROGRESS
                if error == EINPROGRESS or error == EALREADY or error == EINTR:
                    error = EAGAIN
            if error == EINTR:
                continue
            if error != EAGAIN:
                return error
            error = worker[].wait_io(
                self.context.task,
                self.source,
                wants_write,
                self.deadline,
            )
            if error != 0:
                return error
            self.waiting = True
            return _PENDING

    @no_inline
    def finish_transfer(mut self, code: Int) -> IoResult:
        # A requested read interruption returns no plaintext and keeps a custom
        # driver's buffered state usable for an explicit shutdown notification.
        var failed = code != 0 and code != ERR_INTERRUPTED
        if self.transport_leased:
            if failed and self.transport.custom():
                _ = self.worker[].close_io(self.source)
            self.transport._release(failed)
            self.transport_leased = False
        if self.leased:
            self.buffer.value()._release()
            self.leased = False
        self.finished = True
        return IoResult(self.progress, code)

    @no_inline
    def finish_stream(mut self, code: Int) -> TaskOutcome[TcpStream[Self.T]]:
        self.finished = True
        if code == 0:
            self.owns_source = False
            return TaskOutcome[TcpStream[Self.T]].success(
                TcpStream(self.worker, self.accepted)
            )
        if self.owns_source:
            _ = self.worker[].close_io(self.accepted)
            self.owns_source = False
        if code == ERR_CANCELLED:
            return TaskOutcome[TcpStream[Self.T]].cancelled()
        return TaskOutcome[TcpStream[Self.T]].failed(
            code, "TCP operation failed"
        )


struct Transfer[T: Movable & Deinitable](Movable):
    var _owner: StableOwned[_Operation[Self.T]]

    def __init__(
        out self,
        stream: TcpStream[Self.T],
        context: TaskContext[Self.T],
        buffer: ByteBuffer,
        count: Int,
        offset: Int,
        deadline: Optional[Int],
        mode: Int,
        transport: ByteTransport = ByteTransport(),
    ):
        if stream.worker[].io and stream.worker[].io.value().metrics_enabled:
            stream.worker[].io.value().operation_records += 1
        self._owner = StableOwned(
            _Operation(
                stream.worker,
                stream.source,
                context,
                deadline,
                mode,
                Optional[ByteBuffer](buffer),
                count,
                offset,
                0,
                transport,
            )
        )

    def __init__(
        out self,
        stream: TcpStream[Self.T],
        context: TaskContext[Self.T],
        deadline: Optional[Int],
        mode: Int,
        transport: ByteTransport,
    ):
        if stream.worker[].io and stream.worker[].io.value().metrics_enabled:
            stream.worker[].io.value().operation_records += 1
        self._owner = StableOwned(
            _Operation(
                stream.worker,
                stream.source,
                context,
                deadline,
                mode,
                Optional[ByteBuffer](None),
                0,
                0,
                0,
                transport,
            )
        )

    @no_inline
    def _state(self) -> Pointer[_Operation[Self.T], MutUntrackedOrigin]:
        # The borrowed await receiver retains this worker-local mutable state.
        return self._owner.pointer

    def read_again(
        self,
        context: TaskContext[Self.T],
        deadline: Optional[Int] = None,
    ) -> Bool:
        """Reuse a completed read's storage on the same task and socket.

        Buffer, range and transport stay fixed. Each await still acquires fresh
        leases and each suspension receives a new wait identity. Failed reset
        leaves the operation unchanged. This does not revive a cancelled task,
        a closed source, or a task slot whose generation has changed.
        """
        return self._restart(context, _READ, deadline)

    def write_again(
        self,
        context: TaskContext[Self.T],
        buffer: ByteBuffer,
        count: Int = -1,
        offset: Int = 0,
        deadline: Optional[Int] = None,
    ) -> Bool:
        """Reuse a completed write on the same task, socket and transport.

        Retain the new buffer before releasing the old one. Its exclusive lease
        is acquired by await, not by reset. Pending writes, invalid ranges and
        stale/foreign contexts are rejected without changing the operation.
        """
        var size = buffer.size()
        var length = size - offset if count == -1 else count
        if offset < 0 or offset > size or length < 0 or length > size - offset:
            return False
        if not self._restart(context, _WRITE, deadline):
            return False
        var state = self._state()
        state[].buffer = buffer
        state[].count = length
        state[].offset = offset
        return True

    def _restart(
        self, context: TaskContext[Self.T], mode: Int, deadline: Optional[Int]
    ) -> Bool:
        var state = self._state()
        var worker = state[].worker
        if (
            not state[].finished
            or state[].mode != mode
            or state[].leased
            or state[].transport_leased
            or context.worker != worker
            or context.task != state[].context.task
            or worker[].closed
            or worker[].closing
            or not worker[].valid(context.task)
            or context.is_cancelled()
            or worker[].record(context.task)[].state != RUNNING
            or not worker[].io
            or worker[].io.value().fd(state[].source) < 0
        ):
            return False
        state[].deadline = deadline
        state[].absolute_deadline = deadline
        state[].stall_ns = 0
        state[].progress = 0
        state[].started = False
        state[].finished = False
        state[].waiting = False
        state[].interrupted = False
        state[].interrupt_timeout = False
        return True

    def stall_timeout(self, duration_ns: Int):
        """Before awaiting a write, renew this inactivity limit on progress.

        The original absolute deadline remains an independent upper bound.
        Only accepted payload bytes renew it; readiness without progress does
        not. The same operation/wait identity still owns every suspension.
        """
        var state = self._state()
        if not state[].started and state[].mode == _WRITE and duration_ns > 0:
            state[].stall_ns = duration_ns
            var deadline = perf_counter_ns() + duration_ns
            state[].deadline = min(
                deadline, state[].absolute_deadline.value()
            ) if state[].absolute_deadline else deadline

    def interrupt_on_timeout(self) -> Bool:
        """Before awaiting a read, make its deadline a nonfatal interruption.

        Returns ERR_INTERRUPTED without cancelling the task or poisoning a
        custom transport. Its buffered input survives for protocol shutdown.
        This opt-in is reset by read_again; writes and started reads reject it.
        """
        var state = self._state()
        if state[].started or state[].finished or state[].mode != _READ:
            return False
        state[].interrupt_timeout = True
        return True

    def interrupt_read(self) -> Bool:
        """Owner-thread interruption of this particular pending read operation.

        The operation stays owned until await returns ERR_INTERRUPTED. This is
        not task cancellation: a caller may still flush protocol shutdown. A
        completed operation or a write/open/shutdown operation cannot interrupt
        a later wait, even if its task slot or descriptor has been reused.
        """
        var state = self._state()
        if state[].finished or state[].mode != _READ:
            return False
        state[].interrupted = True
        var worker = state[].worker
        if worker[].valid(state[].context.task) and state[].waiting:
            var rec = worker[].record(state[].context.task)
            if rec[].state == WAITING:
                _ = worker[].wake(
                    WaitToken(state[].context.task, rec[].wait_generation)
                )
        return True

    @always_inline
    def __await__(self) -> IoResult:
        var state = self._state()
        var code = state[].start()
        if code == 0:
            code = state[].poll()
        while code == _PENDING:
            suspend(state[].control())
            code = state[].poll()
        return state[].finish_transfer(code)


struct Establish[T: Movable & Deinitable](Movable):
    var _owner: StableOwned[_Operation[Self.T]]

    def __init__(
        out self,
        worker: Pointer[Worker[Self.T], MutUntrackedOrigin],
        source: SourceId,
        context: TaskContext[Self.T],
        deadline: Optional[Int],
        mode: Int,
        port: Int,
        address: Address = Address(),
    ):
        if worker[].io and worker[].io.value().metrics_enabled:
            worker[].io.value().operation_records += 1
        self._owner = StableOwned(
            _Operation(
                worker,
                source,
                context,
                deadline,
                mode,
                Optional[ByteBuffer](),
                0,
                0,
                port,
                address=address,
            )
        )

    @no_inline
    def _state(self) -> Pointer[_Operation[Self.T], MutUntrackedOrigin]:
        # The borrowed await receiver retains this worker-local mutable state.
        return self._owner.pointer

    @always_inline
    def __await__(self) -> TaskOutcome[TcpStream[Self.T]]:
        var state = self._state()
        var code = state[].start()
        if code == 0:
            code = state[].poll()
        while code == _PENDING:
            suspend(state[].control())
            code = state[].poll()
        return state[].finish_stream(code)
