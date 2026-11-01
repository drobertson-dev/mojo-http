# Multi-worker execution (Milestone 3): one executor per native thread, a
# listening socket shared by all workers, cooperative stop from another thread.

from std.memory.alloc import unsafe_alloc
from std.testing import assert_equal, assert_true, TestSuite
from std.time import sleep

from mojo_http.net import ERR_CANCELLED, SharedListener, TcpStream, connect
from mojo_http.runtime import (
    Channel,
    Runtime,
    Status,
    WorkerGroup,
    current_executor,
    sleep_ms,
    spawn,
)


struct Shared(Movable):
    var fd: Int
    var counts: List[Int]  # per worker; each worker writes only its own slot
    var executors: List[Int]

    def __init__(out self, fd: Int, n: Int):
        self.fd = fd
        self.counts = List[Int](length=n, fill=0)
        self.executors = List[Int](length=n, fill=0)


comptime SharedPtr = Pointer[Shared, MutUntrackedOrigin]


def new_shared(fd: Int, n: Int) -> SharedPtr:
    var p = unsafe_alloc[Shared](1)
    p.unsafe_write(Shared(fd, n))
    return p


# The coroutines below update the shared lists through these sync helpers, not
# `sh[].counts[worker] = ...` inline: indexing a List through a pointer in
# a coroutine both before and after a suspension makes the compiler keep the
# address of a stack temporary in the frame and read it on a later resume
# (probes/p18_stack_slot_after_resume.mojo; ASAN reports
# stack-use-after-return).


@no_inline
def set_executor(arg: Int, worker: Int, value: Int):
    SharedPtr(unsafe_from_address=arg)[].executors[worker] = value


@no_inline
def set_count(arg: Int, worker: Int, value: Int):
    SharedPtr(unsafe_from_address=arg)[].counts[worker] = value


@no_inline
def add_count(arg: Int, worker: Int):
    SharedPtr(unsafe_from_address=arg)[].counts[worker] += 1


# ------------------------------------------------------------ start / stop

__async def idle_until_stopped(worker: Int, arg: Int) -> Int:
    set_executor(arg, worker, Int(current_executor()))
    var ticks = 0
    while True:
        var st = __await sleep_ms(1)
        if st == Status.CANCELLED:
            set_count(arg, worker, ticks)
            return 0
        ticks += 1


def test_workers_run_on_distinct_executors_and_stop() raises:
    var sh = new_shared(-1, 4)
    var group = WorkerGroup.start[idle_until_stopped](4, Int(sh))
    sleep(0.05)
    group.stop()
    var failures = group.join()
    var ex = sh[].executors.copy()
    var counts = sh[].counts.copy()
    sh.unsafe_deinit_pointee()
    sh.unsafe_free()
    assert_equal(failures, 0)
    var i = 0
    while i < 4:
        assert_true(ex[i] != 0, "worker never ran")
        assert_true(counts[i] > 0, String("worker ", i, " never ticked"))
        var j = i + 1
        while j < 4:
            assert_true(ex[i] != ex[j], "workers shared an executor")
            j += 1
        i += 1


# ------------------------------------------------------- shared listener

__async def echo_handler(s: TcpStream):
    var buf = unsafe_alloc[UInt8](4096)
    var done = False
    while not done:
        var r = __await s.read(Int(buf), 4096)
        if not r.ok() or r.n == 0:
            done = True
        else:
            var w = __await s.write_all(Int(buf), r.n)
            done = not w.ok()
    s.close()
    buf.unsafe_free()


__async def accept_worker(worker: Int, arg: Int) -> Int:
    var sh = SharedPtr(unsafe_from_address=arg)
    var l = SharedListener(sh[].fd).attach()
    if l.src == 0:
        return 1
    while True:
        var a = __await l.accept()
        if not a.ok():
            l.close()  # detaches this worker; the shared fd stays open
            return 0 if a.err == ERR_CANCELLED else 2
        add_count(arg, worker)
        spawn(echo_handler(a.stream)).detach()


__async def one_client(port: Int, id: Int, results: Channel[Int]):
    var c = __await connect("127.0.0.1", port, attempts=20)
    if not c.ok():
        _ = results.try_send(-1)
        return
    var out = unsafe_alloc[UInt8](64)
    var inb = unsafe_alloc[UInt8](64)
    var i = 0
    while i < 64:
        out[unsafe_offset=i] = UInt8((id + i) & 0xFF)
        i += 1
    var round = 0
    var bad = 0
    while round < 5:
        _ = __await c.stream.write_all(Int(out), 64)
        var got = 0
        var failed = False
        while got < 64 and not failed:
            var r = __await c.stream.read(Int(inb) + got, 64 - got)
            if r.ok() and r.n > 0:
                got += r.n
            else:
                failed = True
        if failed or inb[unsafe_offset=0] != out[unsafe_offset=0] or inb[unsafe_offset=63] != out[unsafe_offset=63]:
            bad += 1
        round += 1
    c.stream.close()
    out.unsafe_free()
    inb.unsafe_free()
    _ = results.try_send(1 if bad == 0 else 0)


__async def run_clients(port: Int, n: Int) -> Int:
    var results = Channel[Int].create(n)
    var i = 0
    while i < n:
        spawn(one_client(port, i, results)).detach()
        i += 1
    var ok = 0
    var k = 0
    while k < n:
        _ = __await results.ready()
        if results.pop() == 1:
            ok += 1
        k += 1
    results.free()
    return ok


def test_shared_listener_across_workers() raises:
    comptime WORKERS = 4
    comptime CLIENTS = 64
    var listener = SharedListener.bind("127.0.0.1", 0, backlog=1024)
    var sh = new_shared(listener.fd, WORKERS)
    var group = WorkerGroup.start[accept_worker](WORKERS, Int(sh))
    var rt = Runtime()
    var ok = rt.block_on(run_clients(listener.local_port(), CLIENTS))
    group.stop()
    var failures = group.join()
    listener.close()
    var counts = sh[].counts.copy()
    sh.unsafe_deinit_pointee()
    sh.unsafe_free()
    assert_equal(ok, CLIENTS)
    assert_equal(failures, 0)
    var total = 0
    var busy_workers = 0
    for c in counts:
        total += c
        if c > 0:
            busy_workers += 1
    assert_equal(total, CLIENTS)
    # How a shared socket's connections spread depends on which worker
    # wakes first: it may take them all. HttpServer gives each worker its
    # own SO_REUSEPORT socket on Linux for that reason
    # (test_app.mojo: test_workers_share_new_connections).
    assert_true(busy_workers >= 1, String("connections per worker: ", counts[0], ",", counts[1], ",", counts[2], ",", counts[3]))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
