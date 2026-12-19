"""Worker groups: one executor per native thread, shared-nothing.

    __async def serve(worker: Int, arg: Int) -> Int: ...

    var group = WorkerGroup.start[serve](4, arg)
    ...
    group.stop()          # from any thread: cancel every worker's tasks
    group.drain()         # or: wake their tasks waiting in wait_drain()
    var failures = group.join()

Each worker thread runs `serve(worker_id, arg)` as the root task of its own
`Runtime`; tasks it spawns stay on that worker. The group owns the runtimes
(allocated before the threads start and freed only after they are joined), so
`stop()` can never reach a destroyed executor.
"""

from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.os import abort

from mojo_http.platform.thread import Thread, spawn_thread
from mojo_http.platform.tls import current_executor_addr
from .executor import DRIVE_DONE, JoinHandle, Runtime, drive_executor, exec_at, request_drain, request_stop, wind_down

comptime WorkerMain = __async def(Int, Int) thin -> Int
"""A worker's root task: `(worker_id, arg) -> exit code` (0 = success)."""


struct _Group(Movable):
    var n: Int
    var arg: Int
    var runtimes: Int  # address of `n` Runtimes
    var threads: List[UInt64]
    var results: List[Int]
    var root: List[JoinHandle[Int]]
    """A driven group's root task (`start_driven`), until it finishes."""

    def __init__(out self, n: Int, arg: Int):
        self.n = n
        self.arg = arg
        var a = alloc(Layout[Runtime](length=n))
        var p = a.unsafe_ptr()
        var i = 0
        while i < n:
            p.unsafe_offset(i).unsafe_write(Runtime())
            i += 1
        self.runtimes = Int(a^.unsafe_leak())
        self.threads = List[UInt64](capacity=n)
        self.results = List[Int](length=n, fill=0)
        self.root = List[JoinHandle[Int]]()

    @always_inline
    def runtime(self, i: Int) -> Pointer[Runtime, MutUntrackedOrigin]:
        return Pointer[Runtime, MutUntrackedOrigin](
            unsafe_from_address=self.runtimes
        ).unsafe_offset(i)

    def free_runtimes(mut self):
        if self.runtimes == 0:
            return
        var i = 0
        while i < self.n:
            self.runtime(i).unsafe_deinit_pointee()
            i += 1
        var p = Pointer[Runtime, MutUntrackedOrigin](unsafe_from_address=self.runtimes)
        dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Runtime](length=self.n)))
        self.runtimes = 0


comptime _GroupPtr = Pointer[_Group, MutUntrackedOrigin]


struct _Slot(Movable):
    var group: Int
    var id: Int

    def __init__(out self, group: Int, id: Int):
        self.group = group
        self.id = id


def _worker_thread[main: WorkerMain](slot_addr: Int):
    var slot = Pointer[_Slot, MutUntrackedOrigin](unsafe_from_address=slot_addr)
    var g = _GroupPtr(unsafe_from_address=slot[].group)
    var id = slot[].id
    slot.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=slot).unsafe_with_layout(Layout[_Slot].single()))
    var code = g[].runtime(id)[].block_on(main(id, g[].arg))
    # Tasks the root left behind (its run stalled with them parked) are
    # stopped here, on the thread they ran on: the group frees the runtime
    # from another, where this thread's own state isn't.
    wind_down(g[].runtime(id)[].executor())
    g[].results[id] = code


struct WorkerGroup(Movable):
    var _g: Int
    var _joined: Bool

    def __init__(out self, *, _g: Int):
        self._g = _g
        self._joined = False

    @staticmethod
    def start[main: WorkerMain](n: Int, arg: Int) -> WorkerGroup:
        """Start `n` worker threads, each running `main(worker_id, arg)`."""
        if n < 1:
            abort("mojo_http: WorkerGroup needs at least one worker")
        # Create the thread-local key on this thread before any worker races
        # to initialize it.
        _ = current_executor_addr()
        var a = alloc(Layout[_Group].single())
        a.unsafe_ptr().unsafe_write(_Group(n, arg))
        var g_addr = Int(a^.unsafe_leak())
        var g = _GroupPtr(unsafe_from_address=g_addr)
        var i = 0
        while i < n:
            var s = alloc(Layout[_Slot].single())
            s.unsafe_ptr().unsafe_write(_Slot(g_addr, i))
            var t = spawn_thread(_worker_thread[main], Int(s^.unsafe_leak()))
            g[].threads.append(t.handle)
            i += 1
        return WorkerGroup(_g=g_addr)

    @staticmethod
    def start_driven[main: WorkerMain](arg: Int) -> WorkerGroup:
        """One worker on the calling thread, which drives it (`drive`) from
        its own event loop instead of giving it a thread. `main(0, arg)` is
        started; nothing runs until the first `drive`."""
        _ = current_executor_addr()
        var a = alloc(Layout[_Group].single())
        a.unsafe_ptr().unsafe_write(_Group(1, arg))
        var g_addr = Int(a^.unsafe_leak())
        var g = _GroupPtr(unsafe_from_address=g_addr)
        g[].root.append(g[].runtime(0)[].spawn(main(0, arg)))
        return WorkerGroup(_g=g_addr)

    def drive(self) -> Int:
        """Run a driven group's worker without blocking (`drive_executor`);
        the nanoseconds until its next timer, -1 (none) or -2 (finished)."""
        var g = _GroupPtr(unsafe_from_address=self._g)
        var r = drive_executor(g[].runtime(0)[].executor())
        if r == DRIVE_DONE and len(g[].root) > 0 and g[].root[0].is_finished():
            g[].results[0] = g[].root.pop()._take()
        return r

    def poll_fd(self) -> Int:
        """The worker's poller: readable when `drive` has work."""
        return _GroupPtr(unsafe_from_address=self._g)[].runtime(0)[].executor()[].io.poller.native_fd()

    def size(self) -> Int:
        return _GroupPtr(unsafe_from_address=self._g)[].n

    def stop(self):
        """Cancel every worker's tasks (safe from any thread, repeatable)."""
        var g = _GroupPtr(unsafe_from_address=self._g)
        var i = 0
        while i < g[].n:
            request_stop(g[].runtime(i)[].executor())
            i += 1

    def drain(self):
        """Ask every worker to stop gracefully: their tasks waiting in
        `wait_drain` return OK (safe from any thread, repeatable)."""
        var g = _GroupPtr(unsafe_from_address=self._g)
        var i = 0
        while i < g[].n:
            request_drain(g[].runtime(i)[].executor())
            i += 1

    def join(mut self) -> Int:
        """Wait for every worker; returns how many exited with a nonzero code.
        """
        var g = _GroupPtr(unsafe_from_address=self._g)
        if not self._joined:
            for t in g[].threads:
                Thread(t).join()
            self._joined = True
        var failures = 0
        for r in g[].results:
            if r != 0:
                failures += 1
        return failures

    def __deinit__(deinit self):
        var g = _GroupPtr(unsafe_from_address=self._g)
        if not self._joined:
            for t in g[].threads:
                Thread(t).join()
        g[].free_runtimes()
        g.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=g).unsafe_with_layout(Layout[_Group].single()))
