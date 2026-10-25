# Runtime-level reproduction (needs `-I <repo root>`). Resolved: this is the
# same defect as probes/p14_loop_reassign.mojo (two values modified in a
# suspending loop, one read back from an unwritten frame slot); the http-mojo
# compiler lab's patch 0005 (store all spilled results) fixes both.
# Silent corruption: a struct returned from inside a loop that awaits an
# inline awaitable which itself loops (TcpStream connect). The TcpStream's
# second field (`gen`) comes back 0, so the handle looks closed.
# Observed on Mojo 1.1.0, O3 (default):
#   a no loop           gen 1 valid True    <- correct
#   b loop, no sleep    gen 0 valid False   <- wrong
#   c loop + sleep      gen 0 valid False   <- wrong
#   d rebuilt on return gen 0 valid False   <- wrong (fields copied to locals first)
# Build from the mojo-http root:
#   pixi run mojo build -I . probes/repros/r01_connect_retry_gen.mojo -o build/r01
from mojo_http.net import ConnectResult, TcpListener, TcpStream, connect
from mojo_http.runtime import Runtime, sleep_ms, spawn, yield_now


def listen_any() -> TcpListener:
    try:
        return TcpListener.bind("127.0.0.1", 0)
    except:
        return TcpListener(0, 0)


@always_inline
__async def a_no_loop(port: Int) -> ConnectResult:
    return __await connect("127.0.0.1", port)


@always_inline
__async def b_loop_no_sleep(port: Int) -> ConnectResult:
    var attempts = 0
    while True:
        var c = __await connect("127.0.0.1", port)
        if c.ok() or attempts >= 3:
            return c
        attempts += 1


@always_inline
__async def c_loop_with_sleep(port: Int) -> ConnectResult:
    var attempts = 0
    while True:
        var c = __await connect("127.0.0.1", port)
        if c.ok() or attempts >= 3:
            return c
        attempts += 1
        _ = __await sleep_ms(2)


@always_inline
__async def d_loop_return_rebuilt(port: Int) -> ConnectResult:
    var attempts = 0
    while True:
        var c = __await connect("127.0.0.1", port)
        var src = c.stream.src
        var gen = c.stream.gen
        var err = c.err
        if err == 0 or attempts >= 3:
            return ConnectResult(TcpStream(src, gen), err)
        attempts += 1
        _ = __await sleep_ms(2)


__async def run_a(port: Int) -> Int:
    var c = __await a_no_loop(port)
    print("a no loop           gen", c.stream.gen, "valid", c.stream.is_valid(), flush=True)
    c.stream.close()
    return 0


__async def run_b(port: Int) -> Int:
    var c = __await b_loop_no_sleep(port)
    print("b loop, no sleep    gen", c.stream.gen, "valid", c.stream.is_valid(), flush=True)
    c.stream.close()
    return 0


__async def run_c(port: Int) -> Int:
    var c = __await c_loop_with_sleep(port)
    print("c loop + sleep      gen", c.stream.gen, "valid", c.stream.is_valid(), flush=True)
    c.stream.close()
    return 0


__async def run_d(port: Int) -> Int:
    var c = __await d_loop_return_rebuilt(port)
    print("d rebuilt on return gen", c.stream.gen, "valid", c.stream.is_valid(), flush=True)
    c.stream.close()
    return 0


__async def main_task() -> Int:
    var l = listen_any()
    var p = l.local_port()
    _ = __await spawn(run_a(p)).join()
    _ = __await spawn(run_b(p)).join()
    _ = __await spawn(run_c(p)).join()
    _ = __await spawn(run_d(p)).join()
    l.close()
    return 0


def main():
    var rt = Runtime()
    _ = rt.block_on(main_task())
