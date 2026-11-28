# TCP echo server on the mojo_http runtime.
#
#   pixi run mojo build -I . examples/echo_server.mojo -o build/echo_server
#   ./build/echo_server 9000          # one worker thread
#   ./build/echo_server 9000 4        # four workers sharing the listener
#   ./build/echo_server 9000 4 20     # ...doing 20 checksum passes over each
#                                     # read before echoing (CPU-bound mode,
#                                     # to measure multi-worker scaling)
#
# Each worker thread runs its own executor; one long-lived task per
# connection, on the worker that accepted it.

from std.memory.alloc import unsafe_alloc
from std.sys import argv

from mojo_http.net import ERR_CANCELLED, SharedListener, TcpStream
from mojo_http.runtime import WorkerGroup, sleep_ms, spawn

comptime BUF_SIZE = 16384


@no_inline
def burn(buf: Int, n: Int, passes: Int) -> UInt64:
    """Synthetic per-request CPU work: `passes` FNV-1a passes over the data.
    Runs directly on the worker, like any ordinary handler computation."""
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=buf)
    var h: UInt64 = 0xCBF29CE484222325
    var k = 0
    while k < passes:
        var i = 0
        while i < n:
            h = (h ^ UInt64(p[unsafe_offset=i])) * 0x100000001B3
            i += 1
        k += 1
    return h


__async def handle(s: TcpStream, passes: Int):
    var buf = unsafe_alloc[UInt8](BUF_SIZE)
    var done = False
    while not done:
        var r = __await s.read(Int(buf), BUF_SIZE)
        if not r.ok() or r.n == 0:
            done = True
        else:
            if passes > 0 and burn(Int(buf), r.n, passes) == 1:
                done = True  # (never: keeps the work from being optimized out)
            var w = __await s.write_all(Int(buf), r.n)
            done = done or not w.ok()
    s.close()
    buf.unsafe_free()


__async def worker(id: Int, arg: Int) -> Int:
    # arg packs the listener fd (low 32 bits) and the CPU passes (high bits).
    var listener_fd = arg & 0xFFFFFFFF
    var passes = arg >> 32
    var l = SharedListener(listener_fd).attach()
    if l.src == 0:
        return 1
    while True:
        var a = __await l.accept()
        if a.ok():
            spawn(handle(a.stream, passes)).detach()
        elif a.err == ERR_CANCELLED:
            l.close()
            return 0
        else:
            # EMFILE etc.: back off instead of spinning.
            _ = __await sleep_ms(10)


def arg_int(i: Int, default: Int) -> Int:
    var args = argv()
    if len(args) > i:
        try:
            return Int(String(args[i]))
        except:
            pass
    return default


def main() raises:
    var port = arg_int(1, 9000)
    var workers = arg_int(2, 1)
    var passes = arg_int(3, 0)
    var listener = SharedListener.bind("0.0.0.0", port, backlog=4096)
    print(
        "echo server listening on port", listener.local_port(), "with", workers,
        "worker(s)", "cpu passes", passes, flush=True,
    )
    var group = WorkerGroup.start[worker](workers, listener.fd | (passes << 32))
    _ = group.join()
    listener.close()
