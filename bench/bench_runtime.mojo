# Runtime microbenchmarks (Milestone 1). Run: pixi run bench-runtime
# Each number is wall time / operation for one executor on one thread.

from std.time import perf_counter_ns
from std.memory import alloc, dealloc, Layout

from mojo_http.runtime import (
    Channel,
    Runtime,
    sleep_until,
    now_ns,
    spawn,
    yield_now,
)


__async def nothing() -> Int:
    return 1


__async def spawn_detached(n: Int) -> Int:
    var i = 0
    while i < n:
        spawn(nothing()).detach()
        i += 1
    return n


__async def spawn_join(n: Int) -> Int:
    var total = 0
    var i = 0
    while i < n:
        total += __await spawn(nothing()).join()
        i += 1
    return total


__async def yielder(n: Int) -> Int:
    var i = 0
    while i < n:
        _ = __await yield_now()
        i += 1
    return i


__async def two_yielders(n: Int) -> Int:
    var a = spawn(yielder(n))
    var b = spawn(yielder(n))
    return __await a^.join() + __await b^.join()


__async def echo_side(inbox: Channel[Int], outbox: Channel[Int], n: Int) -> Int:
    var i = 0
    while i < n:
        _ = __await inbox.ready()
        var v = inbox.pop()
        _ = __await outbox.reserve()
        outbox.push(v + 1)
        i += 1
    return i


__async def ping_pong(n: Int) -> Int:
    var a = Channel[Int].create(1)
    var b = Channel[Int].create(1)
    var peer = spawn(echo_side(a, b, n))
    var v = 0
    var i = 0
    while i < n:
        _ = __await a.reserve()
        a.push(v)
        _ = __await b.ready()
        v = b.pop()
        i += 1
    _ = __await peer^.join()
    a.free()
    b.free()
    return v


__async def producer(ch: Channel[Int], n: Int) -> Int:
    var i = 0
    while i < n:
        _ = __await ch.reserve()
        ch.push(i)
        i += 1
    ch.close()
    return n


__async def consumer(ch: Channel[Int]) -> Int:
    var total = 0
    var done = False
    while not done:
        var st = __await ch.ready()
        if st.ok():
            _ = ch.pop()
            total += 1
        else:
            done = True
    return total


__async def stream(n: Int, cap: Int) -> Int:
    var ch = Channel[Int].create(cap)
    var c = spawn(consumer(ch))
    var p = spawn(producer(ch, n))
    _ = __await p^.join()
    var got = __await c^.join()
    ch.free()
    return got


__async def timer_task(deadline: Int):
    _ = __await sleep_until(deadline)


__async def many_timers(n: Int) -> Int:
    var base = now_ns()
    var i = 0
    while i < n:
        # Pseudo-random spread over 1s of virtual time.
        spawn(timer_task(base + ((i * 7919) % 1_000_003) * 1000)).detach()
        i += 1
    return n


def report(name: StaticString, ns: Int, ops: Int):
    var per = Float64(ns) / Float64(ops)
    print(name, ":", per, "ns/op  (", ops, "ops,", Float64(ns) / 1e6, "ms)")


def main():
    comptime N = 1_000_000

    var rt = Runtime()
    var t0 = perf_counter_ns()
    _ = rt.block_on(spawn_detached(N))
    report("spawn + run + reclaim (detached)", perf_counter_ns() - t0, N)

    var rt2 = Runtime()
    t0 = perf_counter_ns()
    _ = rt2.block_on(spawn_join(N))
    report("spawn + join (sequential)       ", perf_counter_ns() - t0, N)

    var rt3 = Runtime()
    t0 = perf_counter_ns()
    _ = rt3.block_on(two_yielders(N))
    report("yield (task switch)             ", perf_counter_ns() - t0, 2 * N)

    var rt4 = Runtime()
    t0 = perf_counter_ns()
    _ = rt4.block_on(ping_pong(N))
    report("channel ping-pong round trip    ", perf_counter_ns() - t0, N)

    var rt5 = Runtime()
    t0 = perf_counter_ns()
    _ = rt5.block_on(stream(N, 128))
    report("channel stream (cap 128)        ", perf_counter_ns() - t0, N)

    var rt6 = Runtime(manual_clock=True)
    t0 = perf_counter_ns()
    _ = rt6.block_on(many_timers(N))
    report("timer insert + fire (1M live)   ", perf_counter_ns() - t0, N)
