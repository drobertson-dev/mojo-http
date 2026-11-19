# The outbound client driven by mojo-native-http's wire harness
# (tests/client/outbound_check.py): its tests/outbound/client_driver.mojo's
# command line and output, on this core.
#
#   client_driver CA_FILE MAX_BODY CAPACITY IDLE_MS TIMEOUT_MS REPEATS PAUSE_MS MODE METHOD URL...
#
# MODE: sequential, concurrent (one task per URL), cancel (the task cancelled
# after 30 ms, then a recovery request), close (the client closed after
# 30 ms) or stream (this core's own: sequential, each response read as a
# stream, `Client.open` then `ResponseStream.next` to its end, each piece
# by TIMEOUT_MS). Each request prints a RESULT line; then POOL active idle; then
# CLEAN once the client is closed and every socket with it. CLIENT_CERT and
# CLIENT_KEY in the environment (PEM files) give it a client certificate
# (scripts/mtls-check.sh).

from std.os import abort, getenv
from std.sys import argv
from std.time import perf_counter_ns

from http_client import Client, ClientTlsConfig, Request, Response, ResponseStream, TaskOutcome
from mojo_http.runtime import JoinHandle, Runtime, current_executor, sleep_until, spawn


struct Config(Movable):
    var client: Client
    var urls: List[String]
    var repeats: Int
    var timeout_ms: Int
    var pause_ms: Int
    var method: String
    var mode: String
    var handle: Int
    """The run task's JoinHandle (cancel and close modes)."""

    def __init__(out self, args: List[String]) raises:
        self.client = Client(
            ClientTlsConfig(args[1], getenv("CLIENT_CERT"), getenv("CLIENT_KEY")),
            capacity=Int(args[3]),
            per_origin=Int(args[3]),
            idle_ms=Int(args[4]),
            max_body=Int(args[2]),
        )
        self.urls = List[String]()
        for i in range(10, len(args)):
            self.urls.append(args[i].copy())
        self.repeats = Int(args[6])
        self.timeout_ms = Int(args[5])
        self.pause_ms = Int(args[7])
        self.method = args[9].copy()
        self.mode = args[8].copy()
        self.handle = 0


comptime CfgPtr = Pointer[Config, MutUntrackedOrigin]


@no_inline
def config_new() -> Int:
    var args = List[String]()
    for a in argv():
        args.append(String(a))
    if len(args) < 11:
        abort("usage: client_driver CA_FILE MAX_BODY CAPACITY IDLE_MS TIMEOUT_MS REPEATS PAUSE_MS MODE METHOD URL...")
    try:
        var p = alloc_config(Config(args))
        return p
    except e:
        abort(String(e))


@no_inline
def alloc_config(var c: Config) -> Int:
    from std.memory.alloc import unsafe_alloc

    var p = unsafe_alloc[Config](1)
    p.unsafe_write(c^)
    return Int(p)


@no_inline
def request_for(cfg: Int, url: Int, recovery: Bool) -> Int:
    """A heap Request for URL `url` (its address), or 0 when it is invalid."""
    from std.memory.alloc import unsafe_alloc

    var c = CfgPtr(unsafe_from_address=cfg)
    var target = String(c[].urls[url], "?recovery=1") if recovery else c[].urls[url].copy()
    try:
        var r = Request(target, c[].method if not recovery else String("GET"), "payload" if c[].method == "POST" and not recovery else "")
        var p = unsafe_alloc[Request](1)
        p.unsafe_write(r^)
        return Int(p)
    except:
        return 0


@no_inline
def free_request(addr: Int):
    from std.memory import dealloc, Layout, ThinAllocation

    var p = Pointer[Request, MutUntrackedOrigin](unsafe_from_address=addr)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Request].single()))


@no_inline
def deadline(cfg: Int, timeout_ms: Int) -> Int:
    return Int(perf_counter_ns()) + timeout_ms * 1_000_000


@no_inline
def report(repeat: Int, url: Int, var o: TaskOutcome[Response]):
    if o.kind == TaskOutcome[Response].CANCELLED:
        print("RESULT", repeat, url, "CANCELLED", flush=True)
    elif not o.is_success():
        print("RESULT", repeat, url, "ERROR", o.error.code, flush=True)
    else:
        var r = o.take_value()
        var hash = UInt64(14695981039346656037)
        for b in r.body:
            hash = (hash ^ UInt64(b)) * UInt64(1099511628211)
        var raw = -1
        for h in r.headers:
            if h.name == "x-bytes" and len(h.value) > 0:
                raw = Int(h.value[0])
        print("RESULT", repeat, url, "OK", r.status, len(r.body), Int(r.reused), hash, raw, flush=True)


@no_inline
def invalid(repeat: Int, url: Int):
    print("RESULT", repeat, url, "INVALID", flush=True)


@no_inline
def pause_ns(cfg: Int) -> Int:
    return CfgPtr(unsafe_from_address=cfg)[].pause_ms * 1_000_000


@no_inline
def timeout_of(cfg: Int) -> Int:
    return CfgPtr(unsafe_from_address=cfg)[].timeout_ms


__async def run(cfg: Int, first: Int, count: Int, repeats: Int, recovery: Bool, timeout_ms: Int) -> Int:
    """`repeats` passes over URLs [first, first + count)."""
    var k = 0
    while k < repeats * count:
        var repeat = k // count
        var url = first + k % count
        var req = request_for(cfg, url, recovery)
        if req == 0:
            invalid(repeat, url)
        else:
            var o = __await CfgPtr(unsafe_from_address=cfg)[].client.request(
                Pointer[Request, MutUntrackedOrigin](unsafe_from_address=req)[], deadline(cfg, timeout_ms)
            )
            report(repeat, url, o^)
            free_request(req)
        if pause_ns(cfg) > 0:
            _ = __await sleep_until(Int(perf_counter_ns()) + pause_ns(cfg))
        k += 1
    return 0


@no_inline
def opened(repeat: Int, url: Int, var o: TaskOutcome[ResponseStream]) -> ResponseStream:
    """The stream, or (its failure reported) one that never opened."""
    if o.is_success():
        return o.take_value()
    if o.kind == TaskOutcome[ResponseStream].CANCELLED:
        print("RESULT", repeat, url, "CANCELLED", flush=True)
    else:
        print("RESULT", repeat, url, "ERROR", o.error.code, flush=True)
    return ResponseStream(0)


@no_inline
def gather_new() -> Int:
    from std.memory.alloc import unsafe_alloc

    var p = unsafe_alloc[List[UInt8]](1)
    p.unsafe_write(List[UInt8]())
    return Int(p)


@no_inline
def gather(body: Int, stream: ResponseStream):
    Pointer[List[UInt8], MutUntrackedOrigin](unsafe_from_address=body)[].extend(stream.piece())


@no_inline
def report_stream(repeat: Int, url: Int, stream: ResponseStream, body: Int, code: Int):
    """A stream read to its end, as `report` says a response; one that
    failed on the way, as an error; nothing for one that never opened."""
    from std.memory import dealloc, Layout, ThinAllocation

    var p = Pointer[List[UInt8], MutUntrackedOrigin](unsafe_from_address=body)
    if stream.status() != 0:
        if code != 0:
            print("RESULT", repeat, url, "ERROR", code, flush=True)
        else:
            var hash = UInt64(14695981039346656037)
            for b in p[]:
                hash = (hash ^ UInt64(b)) * UInt64(1099511628211)
            var raw = -1
            for h in stream.headers():
                if h.name == "x-bytes" and len(h.value) > 0:
                    raw = Int(h.value[0])
            print("RESULT", repeat, url, "OK", stream.status(), len(p[]), Int(stream.reused()), hash, raw, flush=True)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[List[UInt8]].single()))


__async def run_streams(cfg: Int, count: Int, repeats: Int, timeout_ms: Int) -> Int:
    """`run`, each response read as a stream."""
    var k = 0
    while k < repeats * count:
        var repeat = k // count
        var url = k % count
        var req = request_for(cfg, url, False)
        if req == 0:
            invalid(repeat, url)
        else:
            var o = __await CfgPtr(unsafe_from_address=cfg)[].client.open(
                Pointer[Request, MutUntrackedOrigin](unsafe_from_address=req)[], deadline(cfg, timeout_ms)
            )
            var stream = opened(repeat, url, o^)
            var body = gather_new()
            var code = __await stream.next(deadline(cfg, timeout_ms))
            while code == 1:
                gather(body, stream)
                code = __await stream.next(deadline(cfg, timeout_ms))
            report_stream(repeat, url, stream, body, code)
            _ = stream^
            free_request(req)
        if pause_ns(cfg) > 0:
            _ = __await sleep_until(Int(perf_counter_ns()) + pause_ns(cfg))
        k += 1
    return 0


__async def interrupt(cfg: Int, close: Bool) -> Int:
    """After 30 ms: close the client, or cancel the run task."""
    _ = __await sleep_until(Int(perf_counter_ns()) + 30_000_000)
    stop(cfg, close)
    return 0


@no_inline
def stop(cfg: Int, close: Bool):
    var c = CfgPtr(unsafe_from_address=cfg)
    if close:
        c[].client.close()
    else:
        Pointer[JoinHandle[Int], MutUntrackedOrigin](unsafe_from_address=c[].handle)[].cancel()


@no_inline
def keep_handle(cfg: Int, var h: JoinHandle[Int]) -> Int:
    from std.memory.alloc import unsafe_alloc

    var p = unsafe_alloc[JoinHandle[Int]](1)
    p.unsafe_write(h^)
    CfgPtr(unsafe_from_address=cfg)[].handle = Int(p)
    return Int(p)


@no_inline
def take_handle(addr: Int) -> JoinHandle[Int]:
    from std.memory import dealloc, Layout, ThinAllocation

    var p = Pointer[JoinHandle[Int], MutUntrackedOrigin](unsafe_from_address=addr)
    var h = p.unsafe_take_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[JoinHandle[Int]].single()))
    return h^


@no_inline
def mode_is(cfg: Int, m: StaticString) -> Bool:
    return CfgPtr(unsafe_from_address=cfg)[].mode == m


@no_inline
def url_count(cfg: Int) -> Int:
    return len(CfgPtr(unsafe_from_address=cfg)[].urls)


@no_inline
def repeats_of(cfg: Int) -> Int:
    return CfgPtr(unsafe_from_address=cfg)[].repeats


@no_inline
def spawn_one(cfg: Int, url: Int) -> Int:
    return keep_handle_free(spawn(run(cfg, url, 1, 1, False, timeout_of(cfg))))


@no_inline
def keep_handle_free(var h: JoinHandle[Int]) -> Int:
    from std.memory.alloc import unsafe_alloc

    var p = unsafe_alloc[JoinHandle[Int]](1)
    p.unsafe_write(h^)
    return Int(p)


@no_inline
def finish(cfg: Int):
    """POOL active idle; the client closed; CLEAN once no socket is open."""
    from std.memory import dealloc, Layout, ThinAllocation

    var c = CfgPtr(unsafe_from_address=cfg)
    if c[].client.active_count() != 0:
        abort(String("active connections left: ", c[].client.active_count()))
    print("POOL", c[].client.active_count(), c[].client.idle_count(), flush=True)
    c[].client.close()
    if c[].client.idle_count() != 0:
        abort("idle connections left after close")
    c.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[Config].single()))
    var open = current_executor()[].io.open_sources
    if open != 0:
        abort(String("sockets left open: ", open))
    print("CLEAN", flush=True)


@no_inline
def spawn_all(cfg: Int) -> Int:
    """One task per URL (concurrent mode): their handles, kept on the
    heap; the list's address."""
    from std.memory.alloc import unsafe_alloc

    var p = unsafe_alloc[List[Int]](1)
    p.unsafe_write(List[Int]())
    for i in range(url_count(cfg)):
        p[].append(spawn_one(cfg, i))
    return Int(p)


@no_inline
def handle_at(list: Int, j: Int) -> Int:
    var l = Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=list)
    return l[][j] if j < len(l[]) else 0


__async def root() -> Int:
    var cfg = config_new()
    if mode_is(cfg, "concurrent"):
        var handles = spawn_all(cfg)
        var j = 0
        while handle_at(handles, j) != 0:
            var h = take_handle(handle_at(handles, j))
            _ = __await h^.join()
            j += 1
    elif mode_is(cfg, "stream"):
        var streams = spawn(run_streams(cfg, url_count(cfg), repeats_of(cfg), timeout_of(cfg)))
        _ = __await streams^.join()
    else:
        var main = keep_handle(cfg, spawn(run(cfg, 0, url_count(cfg), repeats_of(cfg), False, timeout_of(cfg))))
        var stopper = 0
        if mode_is(cfg, "cancel") or mode_is(cfg, "close"):
            stopper = keep_handle_free(spawn(interrupt(cfg, mode_is(cfg, "close"))))
        if stopper != 0:
            # The interrupter cancels through the run task's handle: it
            # stays in place until the interrupter is done.
            var s = take_handle(stopper)
            _ = __await s^.join()
        var h = take_handle(main)
        _ = __await h^.join()
        if mode_is(cfg, "cancel"):
            var r = spawn(run(cfg, 0, 1, 1, True, 2000))
            _ = __await r^.join()
    finish(cfg)
    return 0


def main():
    var rt = Runtime()
    _ = rt.block_on(root())
