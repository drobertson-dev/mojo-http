"""Bounded worker-local spool service backed by two persistent native threads.

Each admitted session owns every temporary file for one request. Slots and job
buffers stay address-stable until completion, including after cancellation.
Helpers see only pool/job storage, never executor or task pointers. A mutex
publishes commands/results; a private nonblocking socketpair wakes the native
waiter through its generation-checked I/O registration. Cleanup is a sideband
flag, so a full pool cannot prevent reclamation. Final stop joins helpers and
may wait for an outstanding kernel filesystem call. Call it after tasks join.
"""
from std.collections import Optional
from std.memory import OwnedPointer
from std.os import abort
from platform.threads import Mutex, Condition, NativeThread, VoidPtr
from platform.socket import (
    socket_pair,
    close,
    send,
    recv,
    EINTR,
    EAGAIN,
    EPIPE,
    ECONNRESET,
)
from platform.files import temporary, write_all, read_at, unlink
from platform.read_files import FileInfo, open_under, duplicate
from runtime.executor import (
    TaskContext,
    Worker,
    retain_worker,
    release_worker,
    CLOSED,
    TIMED_OUT,
)
from runtime.signal import WakeSignal
from net.tcp import TcpStream
from net.buffer import ByteBuffer

comptime CREATE = 1
comptime APPEND = 2
comptime READ = 3
comptime OPEN_READ = 4  # root-confined existing regular file; never unlinked
# Private injection point for deterministic filesystem fault/latency tests.
comptime Operation = def(Int, Int) thin -> NoneType


@fieldwise_init
struct _File(Movable):
    var fd: Int
    var path: String
    var size: Int


struct Result(Movable):
    var index: Int
    var path: String
    var data: List[UInt8]
    var info: FileInfo
    var error: Int

    def __init__(out self):
        self.index = -1
        self.path = String()
        self.data = List[UInt8]()
        self.info = FileInfo.empty()
        self.error = 0


struct _Job:
    var occupied: Bool
    var generation: Int
    var pending: Bool
    var busy: Bool
    var done: Bool
    var closing: Bool
    var closed: Bool
    var released: Bool
    var cleanup_acknowledged: Bool
    var notify: Int
    var command: Int
    var index: Int
    var offset: Int
    var count: Int
    var error: Int
    var input: List[UInt8]
    var result: Result
    var suffixes: List[String]
    var files: List[_File]

    def __init__(out self):
        self.occupied = False
        self.generation = 0
        self.pending = False
        self.busy = False
        self.done = False
        self.closing = False
        self.closed = False
        self.released = False
        self.cleanup_acknowledged = False
        self.notify = -1
        self.command = 0
        self.index = -1
        self.offset = 0
        self.count = 0
        self.error = 0
        self.input = List[UInt8]()
        self.result = Result()
        self.suffixes = List[String]()
        self.files = List[_File]()


struct _Pool:
    var mutex: Mutex
    var ready: Condition
    var jobs: List[OwnedPointer[_Job]]
    var directory: String
    var stopping: Bool
    var cursor: Int
    var operation: Operation
    var cleanup_error: Int
    var read_root: Int
    var capacity_notify: Int

    def __init__(
        out self,
        capacity: Int,
        directory: String,
        operation: Operation,
        read_root: Int,
    ) raises:
        self.mutex = Mutex()
        self.ready = Condition()
        self.jobs = List[OwnedPointer[_Job]]()
        for _ in range(capacity):
            self.jobs.append(OwnedPointer(_Job()))
        self.directory = directory
        self.stopping = False
        self.cursor = 0
        self.operation = operation
        self.cleanup_error = 0
        self.read_root = -1
        self.capacity_notify = -1
        if read_root >= 0:
            self.read_root = duplicate(read_root)
            if self.read_root < 0:
                raise Error("static root duplication failed")

    def __deinit__(deinit self):
        if self.capacity_notify >= 0:
            _ = close(self.capacity_notify)
        if self.read_root >= 0:
            _ = close(self.read_root)


def _signal_capacity(pool: Pointer[_Pool, MutUntrackedOrigin]):
    # Called with the pool mutex held. The owner closes this sender only after
    # both helpers join. A full socket already carries the required wakeup.
    if pool[].capacity_notify < 0:
        return
    var one = UInt8(1)
    var n = send(pool[].capacity_notify, Int(Pointer(to=one)), 1)
    while n == -EINTR:
        n = send(pool[].capacity_notify, Int(Pointer(to=one)), 1)
    _ = one
    if n != 1 and n != -EAGAIN and n != -EPIPE and n != -ECONNRESET:
        abort("spool capacity notification failed")


def _cleanup(job: Pointer[_Job, MutUntrackedOrigin]):
    job[].error = 0
    for i in range(len(job[].files)):
        var error = (
            unlink(job[].files[i].path) if job[]
            .files[i]
            .path.byte_length() else 0
        )
        var closed = close(job[].files[i].fd)
        if error or closed:
            job[].error = error if error else closed
    job[].files.clear()
    job[].input = List[UInt8]()
    job[].result = Result()


def _open_read(job: Pointer[_Job, MutUntrackedOrigin], root: Int):
    if root < 0:
        job[].error = 22
        return
    var path = String(unsafe_from_utf8=Span(job[].input))
    job[].input = List[UInt8]()
    var info = FileInfo.empty()
    var fd = open_under(root, path, info)
    if fd < 0:
        job[].result.error = -fd
        return
    # Optional siblings are tried in caller preference order. Keep the original
    # descriptor until a regular sibling has passed the same confined open.
    if len(job[].suffixes):
        if info.index:
            path += "/index.html"
        for suffix in job[].suffixes:
            var variant = FileInfo.empty()
            var other = open_under(root, String(path, suffix), variant)
            if other < 0:
                continue
            if variant.index:
                _ = close(other)
                continue
            _ = close(fd)
            fd = other
            variant.index = info.index
            info = variant
            job[].result.path = suffix.copy()
            break
    job[].result.info = info
    # Only snapshot complete small files. Large files and metadata-only opens
    # keep the selected descriptor for subsequent bounded reads.
    if 0 < job[].count and info.size <= min(job[].count, 65536):
        job[].error = read_at(fd, 0, info.size, job[].result.data)
        if job[].error or len(job[].result.data) == info.size:
            var error = close(fd)
            if not job[].error:
                job[].error = error
            return
        job[].result.data.clear()
    job[].result.index = len(job[].files)
    job[].files.append(_File(fd, String(), info.size))


def _execute(
    job: Pointer[_Job, MutUntrackedOrigin],
    directory: StringSpan,
    read_root: Int,
):
    job[].error = 0
    job[].result = Result()
    if job[].command == OPEN_READ:
        _open_read(job, read_root)
        job[].suffixes = List[String]()
        return
    if read_root >= 0 and job[].command != READ:
        job[].error = 22
        return
    if job[].command == CREATE:
        var path = String()
        var fd = temporary(directory, path)
        if fd < 0:
            job[].error = -fd
            return
        var index = len(job[].files)
        job[].files.append(_File(fd, path.copy(), 0))
        job[].result.index = index
        job[].result.path = path^
        job[].index = index
    var index = job[].index
    if index < 0 or index >= len(job[].files):
        job[].error = 22
        return
    if job[].command == CREATE or job[].command == APPEND:
        job[].error = write_all(job[].files[index].fd, job[].input)
        if not job[].error:
            job[].files[index].size += len(job[].input)
        job[].input = List[UInt8]()
    elif job[].command == READ:
        var count = min(
            job[].count, max(0, job[].files[index].size - job[].offset)
        )
        job[].error = read_at(
            job[].files[index].fd, job[].offset, count, job[].result.data
        )


def _operate(pool_address: Int, job_address: Int):
    var pool = Pointer[_Pool, MutUntrackedOrigin](
        unsafe_from_address=pool_address
    )
    var job = Pointer[_Job, MutUntrackedOrigin](unsafe_from_address=job_address)
    _execute(job, pool[].directory, pool[].read_root)


def _helper(argument: VoidPtr) abi("C") -> VoidPtr:
    var pool = argument.value().unsafe_bitcast[_Pool]()
    var mutex = pool[].mutex.handle()
    while True:
        if mutex.lock():
            abort("spool lock failed")
        var found = -1
        while found < 0:
            for j in range(len(pool[].jobs)):
                var i = (pool[].cursor + j) % len(pool[].jobs)
                ref job = pool[].jobs[i].ptr()[]
                if (
                    job.occupied
                    and not job.busy
                    and not job.closed
                    and (job.closing or (job.pending and not job.done))
                ):
                    found = i
                    break
            if found >= 0:
                break
            if pool[].stopping:
                _ = mutex.unlock()
                return VoidPtr()
            pool[].ready.wait(mutex)
        pool[].cursor = (found + 1) % len(pool[].jobs)
        var job = (
            pool[].jobs[found].ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        )
        job[].busy = True
        var cleaning = job[].closing
        _ = mutex.unlock()
        if cleaning:
            _cleanup(job)
        else:
            pool[].operation(Int(pool), Int(job))
        _ = mutex.lock()
        job[].busy = False
        job[].done = True
        if cleaning:
            job[].closed = True
            if job[].error and not pool[].cleanup_error:
                pool[].cleanup_error = job[].error
            if job[].released:
                # The owner already abandoned this slot. A normal close wakes
                # the head locally when it consumes the cleanup notification.
                _signal_capacity(pool)
        # Publishing and send share the mutex with close/reuse of the sender.
        # At most a command and cleanup byte can be outstanding for this slot.
        var one = UInt8(1)
        var n = send(job[].notify, Int(Pointer(to=one)), 1)
        while n == -EINTR:
            n = send(job[].notify, Int(Pointer(to=one)), 1)
        _ = one
        if n != 1 and n != -EPIPE and n != -ECONNRESET:
            abort("spool notification failed")
        pool[].ready.broadcast()
        _ = mutex.unlock()


@fieldwise_init
struct _Admission[T: Movable & Deinitable](ImplicitlyCopyable):
    var ticket: UInt64
    var signal: WakeSignal[Self.T]


struct _Owner[T: Movable & Deinitable]:
    # refs, receivers and worker are used ONLY on the owning executor thread.
    var refs: Int
    var worker: Pointer[Worker[Self.T], MutUntrackedOrigin]
    var pool: OwnedPointer[_Pool]
    var threads: List[NativeThread]
    var receivers: List[Optional[TcpStream[Self.T]]]
    var stopped: Bool
    var capacity_receiver: Optional[TcpStream[Self.T]]
    var admissions: List[_Admission[Self.T]]
    var admission_head: Int
    var next_admission: UInt64

    def __init__(
        out self,
        context: TaskContext[Self.T],
        capacity: Int,
        directory: String,
        operation: Operation,
        read_root: Int,
    ) raises:
        self.refs = 1
        self.worker = context.worker
        self.pool = OwnedPointer(
            _Pool(capacity, directory, operation, read_root)
        )
        retain_worker(self.worker)
        self.threads = List[NativeThread]()
        self.receivers = List[Optional[TcpStream[Self.T]]]()
        for _ in range(capacity):
            self.receivers.append(None)
        self.stopped = False
        self.capacity_receiver = None
        self.admissions = List[_Admission[Self.T]]()
        self.admission_head = 0
        self.next_admission = 1

    def notify_head(self):
        if self.admission_head < len(self.admissions):
            self.admissions[self.admission_head].signal.notify()

    def stop(mut self):
        if self.stopped:
            return
        self.stopped = True
        for i in range(self.admission_head, len(self.admissions)):
            self.admissions[i].signal.close()
        var mutex = self.pool.ptr()[].mutex.handle()
        _ = mutex.lock()
        self.pool.ptr()[].stopping = True
        for i in range(len(self.pool.ptr()[].jobs)):
            self.pool.ptr()[].jobs[i].ptr()[].closing = True
        self.pool.ptr()[].ready.broadcast()
        _ = mutex.unlock()
        self.threads.clear()  # joins before releasing shared state or receivers
        if self.pool.ptr()[].capacity_notify >= 0:
            _ = close(self.pool.ptr()[].capacity_notify)
            self.pool.ptr()[].capacity_notify = -1
        if self.capacity_receiver:
            _ = self.capacity_receiver.value().close()
            self.capacity_receiver = None
        for i in range(len(self.pool.ptr()[].jobs)):
            ref job = self.pool.ptr()[].jobs[i].ptr()[]
            if job.notify >= 0:
                _ = close(job.notify)
                job.notify = -1
        self.receivers.clear()

    def __deinit__(deinit self):
        self.stop()
        _ = self.pool^
        release_worker(self.worker)


struct SpoolService[T: Movable & Deinitable](ImplicitlyCopyable):
    var _owner: Pointer[_Owner[Self.T], MutUntrackedOrigin]

    def __init__(
        out self,
        context: TaskContext[Self.T],
        directory: String = "/tmp",
        capacity: Int = 16,
        *,
        _operation: Operation = _operate,
        read_root: Int = -1,
    ) raises:
        if (
            capacity < 1
            or capacity > 64
            or context.worker[].closed
            or not context.worker[].io
            or directory.byte_length() == 0
            or "\x00" in directory
        ):
            raise Error("invalid spool service configuration")
        var owner = OwnedPointer(
            _Owner(context, capacity, directory, _operation, read_root)
        )
        for _ in range(2):
            var thread = NativeThread()
            var p = (
                owner.ptr()[]
                .pool.ptr()
                .unsafe_origin_cast[MutUntrackedOrigin]()
            )
            if thread.start(_helper, VoidPtr(p.unsafe_bitcast[NoneType]())):
                owner.ptr()[].stop()
                raise Error("spool helper startup failed")
            owner.ptr()[].threads.append(thread^)
        self._owner = owner^.unsafe_take_allocation().unsafe_leak()

    def __init__(out self, *, copy: Self):
        self._owner = copy._owner
        if self._owner[].refs >= 1 << 62:
            abort("spool reference count exhausted")
        self._owner[].refs += 1

    def __deinit__(deinit self):
        self._owner[].refs -= 1
        if self._owner[].refs == 0:
            _ = OwnedPointer[_Owner[Self.T]](
                unsafe_from_raw_pointer=self._owner
            )

    def stop(self):
        self._owner[].stop()

    def cleanup_error(self) -> Int:
        var pool = self._owner[].pool.ptr()
        var mutex = pool[].mutex.handle()
        _ = mutex.lock()
        var error = pool[].cleanup_error
        _ = mutex.unlock()
        return error

    def try_open(self) raises -> Optional[SpoolSession[Self.T]]:
        """Return None only for full capacity; closed/system errors still raise.
        """
        if self._owner[].stopped or self._owner[].worker[].closed:
            raise Error("spool service closed")
        if self._owner[].admission_head < len(self._owner[].admissions):
            return None
        return self._try_open_unqueued()

    def _try_open_unqueued(self) raises -> Optional[SpoolSession[Self.T]]:
        if self._owner[].stopped or self._owner[].worker[].closed:
            raise Error("spool service closed")
        var pool = self._owner[].pool.ptr()
        var mutex = pool[].mutex.handle()
        _ = mutex.lock()
        var slot = -1
        for i in range(len(pool[].jobs)):
            ref job = pool[].jobs[i].ptr()[]
            if job.occupied and job.closed and job.released:
                # An abandoned waiter may still hold the old receiver. Give
                # that generation a private channel until its last reader exits.
                if not job.cleanup_acknowledged:
                    _ = close(job.notify)
                    job.notify = -1
                    self._owner[].receivers[i] = None
                job.occupied = False
            if not job.occupied and slot < 0:
                slot = i
        if slot < 0:
            _ = mutex.unlock()
            return None
        ref job = pool[].jobs[slot].ptr()[]
        if job.notify < 0:
            var a = -1
            var b = -1
            if socket_pair(a, b):
                _ = mutex.unlock()
                raise Error("spool socketpair failed")
            self._owner[].receivers[slot] = TcpStream(
                self._owner[].worker, self._owner[].worker[].io.value().adopt(a)
            )
            job.notify = b
        var generation = job.generation + 1
        if generation <= 0:
            abort("spool generation exhausted")
        # Cleanup has released all files and result buffers. Each new
        # command supplies its own arguments before it wakes a helper.
        job.generation = generation
        job.occupied = True
        job.pending = False
        job.done = False
        job.closing = False
        job.closed = False
        job.released = False
        job.cleanup_acknowledged = False
        _ = mutex.unlock()
        return SpoolSession(self, slot, generation)

    def open(self) raises -> SpoolSession[Self.T]:
        var session = self.try_open()
        if not session:
            raise Error("spool capacity exhausted")
        return session.take()

    def _enable_capacity_wait(self) raises:
        if self._owner[].capacity_receiver:
            return
        var a = -1
        var b = -1
        if socket_pair(a, b):
            raise Error("spool capacity socketpair failed")
        self._owner[].capacity_receiver = TcpStream(
            self._owner[].worker, self._owner[].worker[].io.value().adopt(a)
        )
        var pool = self._owner[].pool.ptr()
        var mutex = pool[].mutex.handle()
        _ = mutex.lock()
        pool[].capacity_notify = b
        _ = mutex.unlock()

    def _finish_admission(self, ticket: UInt64):
        # Worker-local tickets identify individual admission waits, not task
        # slots. No pointer into this growable queue survives a callback/await.
        var owner = self._owner
        var first = owner[].admission_head
        if first >= len(owner[].admissions):
            return
        if owner[].admissions[first].ticket != ticket:
            for i in range(first + 1, len(owner[].admissions)):
                if owner[].admissions[i].ticket == ticket:
                    _ = owner[].admissions.pop(i)
                    break
            return
        first += 1
        owner[].admission_head = first
        var count = len(owner[].admissions) - first
        if not count:
            owner[].admissions.clear()
            owner[].admission_head = 0
        elif first >= 64 and first >= count:
            for i in range(count):
                owner[].admissions.swap_elements(i, first + i)
            while len(owner[].admissions) > count:
                _ = owner[].admissions.pop()
            owner[].admission_head = 0
        owner[].notify_head()

    __async def open_wait(
        self, context: TaskContext[Self.T], var deadline: Optional[Int] = None
    ) raises -> SpoolSession[Self.T]:
        """Admit waiting requests in FIFO order, with cancellation-safe tickets.

        The head observes capacity readiness. Every ticket retains a private
        signal, so advancing the queue wakes only its next member. New arrivals and try_open cannot bypass queued requests. The
        retained service owns the queue and receiver through every suspension.
        """
        var retained = self
        if context.worker != retained._owner[].worker:
            raise Error("spool service belongs to another worker")
        if retained._owner[].stopped or context.is_cancelled():
            raise Error("spool service closed or wait cancelled")
        var available = retained.try_open()
        if available:
            return available.take()
        retained._enable_capacity_wait()
        var signal = WakeSignal(retained._owner[].worker)
        var receiver = retained._owner[].capacity_receiver.value()
        var ticket = retained._owner[].next_admission
        if ticket == ~UInt64(0):
            abort("spool admission ticket exhausted")
        retained._owner[].next_admission += 1
        retained._owner[].admissions.append(_Admission[Self.T](ticket, signal))
        try:
            while True:
                if context.is_cancelled():
                    raise Error("spool capacity wait cancelled")
                var epoch = signal.epoch()
                var observer = (
                    retained._owner[].admissions[
                        retained._owner[].admission_head
                    ].ticket == ticket
                )
                if observer:
                    var session = retained._try_open_unqueued()
                    if session:
                        retained._finish_admission(ticket)
                        return session.take()
                var wake = __await signal.wait(
                    context, epoch, deadline, source=receiver.source,
                    want_read=observer,
                )
                if observer:
                    # Only this retained receiver drains shared capacity bytes.
                    var bytes = Array[UInt8, 256](fill=0)
                    for _ in range(8):
                        var n = recv(receiver.fd(), Int(bytes.unsafe_ptr()), 256)
                        if n <= 0 and n != -EINTR:
                            break
                    _ = bytes^
                if not wake.is_success():
                    raise Error("spool capacity wait cancelled or failed")
                var reason = wake.take_value()
                if reason == CLOSED or reason == TIMED_OUT:
                    raise Error("spool capacity wait closed or timed out")
        except e:
            retained._finish_admission(ticket)
            raise e


@fieldwise_init
struct SpoolSession[T: Movable & Deinitable](ImplicitlyCopyable):
    var service: SpoolService[Self.T]
    var slot: Int
    var generation: Int

    def live(self) -> Bool:
        if self.service._owner[].stopped:
            return False
        var pool = self.service._owner[].pool.ptr()
        var mutex = pool[].mutex.handle()
        _ = mutex.lock()
        ref job = pool[].jobs[self.slot].ptr()[]
        var live = (
            job.occupied
            and job.generation == self.generation
            and not job.closing
        )
        _ = mutex.unlock()
        return live

    def abandon(self):
        if self.service._owner[].stopped:
            return
        var pool = self.service._owner[].pool.ptr()
        var mutex = pool[].mutex.handle()
        _ = mutex.lock()
        ref job = pool[].jobs[self.slot].ptr()[]
        if not job.occupied or job.generation != self.generation or job.released:
            _ = mutex.unlock()
            return
        var closed = job.closed
        job.closing = True
        job.released = True
        pool[].ready.broadcast()
        _ = mutex.unlock()
        if closed:
            self.service._owner[].notify_head()

    __async def run(
        self,
        context: TaskContext[Self.T],
        command: Int,
        index: Int = -1,
        var bytes: List[UInt8] = List[UInt8](),
        offset: Int = 0,
        count: Int = 0,
        *,
        read_ahead: Int = 0,
        var suffixes: List[String] = List[String](),
    ) raises -> Result:
        var retained = self
        if (
            context.worker != retained.service._owner[].worker
            or not retained.live()
            or context.is_cancelled()
        ):
            raise Error("upload session closed or cancelled")
        if command < CREATE or command > OPEN_READ or offset < 0 or count < 0:
            raise Error("invalid upload operation")
        var pool = retained.service._owner[].pool.ptr()
        var mutex = pool[].mutex.handle()
        _ = mutex.lock()
        var job = (
            pool[]
            .jobs[retained.slot]
            .ptr()
            .unsafe_origin_cast[MutUntrackedOrigin]()
        )
        if job[].pending:
            _ = mutex.unlock()
            raise Error("upload operation already in progress")
        job[].command = command
        job[].index = index
        job[].offset = offset
        job[].count = read_ahead if command == OPEN_READ else count
        job[].input = bytes^
        if command == OPEN_READ:
            job[].suffixes = suffixes^
        job[].pending = True
        job[].done = False
        pool[].ready.broadcast()
        _ = mutex.unlock()
        var receiver = (
            retained.service._owner[].receivers[retained.slot].value()
        )
        var signal = ByteBuffer(1)
        var got = __await receiver.read(context, signal, 1)
        if got.err or got.n != 1:
            retained.abandon()
            raise Error("upload wait cancelled or failed")
        _ = mutex.lock()
        if (
            job[].generation != retained.generation
            or not job[].occupied
            or job[].closing
            or not job[].done
            or job[].busy
        ):
            _ = mutex.unlock()
            retained.abandon()
            raise Error("upload closed during operation")
        var error = job[].error
        var result = Result()
        swap(result, job[].result)
        job[].pending = False
        _ = mutex.unlock()
        if error:
            raise Error(String("upload filesystem error: ", error))
        return result^

    __async def close(
        self, context: TaskContext[Self.T], var deadline: Optional[Int] = None
    ) raises:
        """Wait for cleanup within a caller's budget, retaining late helper work.

        A timed-out/cancelled wait abandons only the request-side capability.
        The service still owns the job and charges its slot until close/unlink
        completes; final service shutdown joins its helpers.
        """
        var retained = self
        if not retained.live():
            return
        if context.worker != retained.service._owner[].worker:
            raise Error("upload belongs to another worker")
        if context.is_cancelled():
            retained.abandon()
            return
        var pool = retained.service._owner[].pool.ptr()
        var mutex = pool[].mutex.handle()
        _ = mutex.lock()
        var job = (
            pool[]
            .jobs[retained.slot]
            .ptr()
            .unsafe_origin_cast[MutUntrackedOrigin]()
        )
        if job[].pending:
            _ = mutex.unlock()
            retained.abandon()
            return
        job[].closing = True
        if pool[].read_root >= 0 and not len(job[].files):
            # A completed inline read closed its own descriptor on the helper.
            # No command or completion byte is outstanding on this receiver.
            job[].closed = True
            job[].released = True
            job[].cleanup_acknowledged = True
            _ = mutex.unlock()
            retained.service._owner[].notify_head()
            return
        pool[].ready.broadcast()
        _ = mutex.unlock()
        var receiver = (
            retained.service._owner[].receivers[retained.slot].value()
        )
        var signal = ByteBuffer(1)
        var got = __await receiver.read(context, signal, 1, deadline=deadline)
        if got.err or got.n != 1:
            retained.abandon()
            return
        _ = mutex.lock()
        if job[].generation != retained.generation or not job[].occupied:
            _ = mutex.unlock()
            return
        var error = job[].error
        # The command reader finished before close began, and this read
        # consumed the final cleanup byte. The next session can share the pair.
        job[].cleanup_acknowledged = True
        job[].released = True
        _ = mutex.unlock()
        retained.service._owner[].notify_head()
        if error:
            raise Error(String("upload cleanup error: ", error))
