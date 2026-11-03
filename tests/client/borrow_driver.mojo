# mojo-native-http's borrowed-request check (their
# tests/outbound/borrow_driver.mojo, handoff 57's reply), on this core's
# runtime, for the wire harness's --borrow-binary:
#
#   borrow_driver CA_FILE URL
#
# - A call from another worker's task fails with ERR_WRONG_WORKER.
# - Deadlines 0, -2 and the least Int fail at once with ERR_TIMED_OUT,
#   holding no connection. Only -1 means the default.
# - One borrowed request is sent twice, its body grown between the
#   calls, on one pooled connection. It is still the caller's afterwards.
# - A temporary request lives through the awaited call.
# - A closed client fails with ERR_CLOSED, and no socket is left open.
#
# It prints PASS and exits 0, or aborts with what failed.

from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort
from std.sys import argv

from http_client import (
    ERR_CLOSED,
    ERR_TIMED_OUT,
    ERR_WRONG_WORKER,
    Client,
    ClientTlsConfig,
    Request,
    Response,
    TaskOutcome,
)
from mojo_http.runtime import Runtime, current_executor

comptime ClientPtr = Pointer[Client, MutUntrackedOrigin]
comptime RequestPtr = Pointer[Request, MutUntrackedOrigin]
comptime ArgsPtr = Pointer[List[String], MutUntrackedOrigin]


@no_inline
def check(ok: Bool, what: String):
    if not ok:
        abort(String("FAIL ", what))


@no_inline
def new_client(args: Int) -> Int:
    try:
        var p = unsafe_alloc[Client](1)
        p.unsafe_write(Client(ClientTlsConfig(ArgsPtr(unsafe_from_address=args)[][1])))
        return Int(p)
    except e:
        abort(String(e))


@no_inline
def free_client(addr: Int):
    var p = ClientPtr(unsafe_from_address=addr)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Client].single()))


@no_inline
def new_request(url: String, method: StaticString, body: StaticString) -> Int:
    try:
        var p = unsafe_alloc[Request](1)
        p.unsafe_write(Request(url, method, body))
        return Int(p)
    except e:
        abort(String(e))


@no_inline
def free_request(addr: Int):
    var p = RequestPtr(unsafe_from_address=addr)
    p.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Request].single()))


@no_inline
def url_of(args: Int) -> String:
    return ArgsPtr(unsafe_from_address=args)[][2].copy()


@no_inline
def temporary(args: Int) -> Request:
    try:
        return Request(url_of(args))
    except e:
        abort(String(e))


@no_inline
def expect_failure(var o: TaskOutcome[Response], code: Int, what: String):
    check(o.kind == TaskOutcome[Response].FAILED and o.error.code == code, String(what, ": ", o.error.code, " ", o.error.message))


@no_inline
def expect_counts(client: Int, active: Int, idle: Int, what: String):
    var c = ClientPtr(unsafe_from_address=client)
    check(c[].active_count() == active and c[].idle_count() == idle, String(what, ": active ", c[].active_count(), ", idle ", c[].idle_count()))


@no_inline
def expired(k: Int) -> Int:
    """The k-th deadline that has passed: 0, -2, the least Int."""
    return 0 if k == 0 else (-2 if k == 1 else -(1 << 63))


@no_inline
def grow(request: Int, b: Int):
    RequestPtr(unsafe_from_address=request)[].body.append(UInt8(b))


@no_inline
def expect_echo(var o: TaskOutcome[Response], request: Int, i: Int):
    check(o.is_success(), String("send ", i, ": ", o.error.message))
    var response = o.take_value()
    ref r = RequestPtr(unsafe_from_address=request)[]
    check(response.status == 200, String("send ", i, ": status ", response.status))
    check(response.reused == (i > 0), String("send ", i, ": reused ", response.reused))
    check(response.body == r.body, String("send ", i, ": the body echoed"))
    check(r.method == "POST" and len(r.body) == 10 + i, String("send ", i, ": the request kept"))


@no_inline
def expect_empty(var o: TaskOutcome[Response]):
    check(o.is_success(), String("temporary: ", o.error.message))
    check(len(o.take_value().body) == 0, "temporary: an empty body")


@no_inline
def expect_closed_clean(client: Int):
    free_client(client)
    var open = current_executor()[].io.open_sources
    check(open == 0, String("sockets left open: ", open))


__async def make(args: Int) -> Int:
    return new_client(args)


__async def foreign(client: Int) -> Int:
    var request = new_request("http://127.0.0.1:1/", "GET", "")
    var o = __await ClientPtr(unsafe_from_address=client)[].request(RequestPtr(unsafe_from_address=request)[], 0)
    expect_failure(o^, ERR_WRONG_WORKER, "another worker")
    free_request(request)
    return 0


__async def borrowed(client: Int, args: Int) -> Int:
    var request = new_request(url_of(args), "POST", "owned-雪")
    var k = 0
    while k < 3:
        var o = __await ClientPtr(unsafe_from_address=client)[].request(RequestPtr(unsafe_from_address=request)[], expired(k))
        expect_failure(o^, ERR_TIMED_OUT, String("deadline ", expired(k)))
        expect_counts(client, 0, 0, "after a passed deadline")
        k += 1
    var i = 0
    while i < 2:
        grow(request, 255 - i)
        var o = __await ClientPtr(unsafe_from_address=client)[].request(RequestPtr(unsafe_from_address=request)[])
        expect_echo(o^, request, i)
        i += 1
    var t = __await ClientPtr(unsafe_from_address=client)[].request(temporary(args))
    expect_empty(t^)
    ClientPtr(unsafe_from_address=client)[].close()
    var c = __await ClientPtr(unsafe_from_address=client)[].request(RequestPtr(unsafe_from_address=request)[])
    expect_failure(c^, ERR_CLOSED, "a closed client")
    expect_counts(client, 0, 0, "after close")
    free_request(request)
    expect_closed_clean(client)
    return 0


def main():
    var args = List[String]()
    for a in argv():
        args.append(String(a))
    if len(args) != 3:
        abort("usage: borrow_driver CA_FILE URL")
    var at = Int(Pointer(to=args))
    var rt = Runtime()
    var client = rt.block_on(make(at))
    var other = Runtime()
    _ = other.block_on(foreign(client))
    _ = rt.block_on(borrowed(client, at))
    _ = args^
    print("PASS borrowed request reuse, integer deadlines, temporary lifetime, foreign worker and close")
