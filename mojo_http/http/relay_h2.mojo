"""A request carried to an HTTP/2 upstream (mojo_http/client/h2.mojo), both
ways at once, with what follows the body.

`relay_h2` takes a stream the proxy has begun on its worker's HTTP/2
connections (the request's head, and its body if that was all there) and
a server's request and response. Two tasks carry it: one reads the
request's body from the client and writes it to the stream, a piece
written before the next is read, so an upstream that is slow to take it
slows the client; the handler's own reads the response and sends it to
the client, a piece sent before the next is taken, so a client that is
slow to read slows the upstream (the stream's window). Neither waits for
the other: a response may begin, or end, before the request's body has,
which is how gRPC's streaming calls go.

The response's trailers go to the client as trailers (HTTP/2's and
HTTP/3's trailing fields, HTTP/1.1's last chunk), so `grpc-status`
arrives where a gRPC client looks for it.

Ends: the client leaving, or its body failing, resets the stream, which
is how the upstream's handler learns of it. The upstream resetting the
stream, or its connection going, cuts the client's response short. A
response that ends while the body is still going up stops the body. An
upstream with no head by the deadline is a 504, one that can't be
reached or breaks off before its head a 502.

The frames of the awaiting functions hold Ints only (the async envelope);
the work is in `@no_inline` helpers.
"""

from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc

from mojo_http.client.h2 import (
    ERR_H2_CONNECT,
    H2_HEAD,
    H2_NEXT,
    H2_SENT,
    H2Wait,
    h2_buffered,
    h2_cancel,
    h2_code,
    h2_ended,
    h2_head,
    h2_hold,
    h2_length,
    h2_piece,
    h2_release,
    h2_request_ended,
    h2_send,
    h2_status,
    h2_trailers,
)
from mojo_http.runtime.executor import JoinHandle, current_executor, spawn
from mojo_http.runtime.io import ERR_CANCELLED, ERR_TIMED_OUT

from .handles import BodyRead
from .parser import eq_ignore_case
from .relay import hop_by_hop
from .server import Request, Response

comptime H2X_UNREACHED = 2
"""`relay_h2`: a 502 was answered for an upstream that couldn't be reached
(nothing of the request was sent)."""

comptime _GO = 1
"""The response's body: its next piece."""
comptime _COMMIT = 2
"""The response's head goes to the client now: its body is still to
come."""
comptime _DONE = 0
comptime _ANSWERED = 10
"""The response is set (a 502, a 504): nothing to pass on."""
comptime _GONE = 11
"""The client went away, or the response broke off."""
comptime _UNREACHED = 12
comptime _UP_STOP = -1000
"""The upstream takes no more of the body."""


@no_inline
def _until(ms: Int) -> Int:
    """A deadline that far from now (-1: none)."""
    return current_executor()[].now() + ms * 1_000_000 if ms > 0 else -1


@no_inline
def _head_by(deadline_ns: Int) -> Int:
    return deadline_ns if deadline_ns != -1 else current_executor()[].now() + 30_000_000_000


# ------------------------------------------------------- the request's body


@no_inline
def _up_piece(st: Int, h: Int, g: Int, n: Int):
    var b = Request(h, g).chunk_bytes()
    h2_send(st, Int(b.unsafe_ptr()), n, False)


@no_inline
def _up_next(st: Int, n: Int, sent: Int) -> Int:
    """The piece has gone (`sent` 0): `n`, to read the next. Or the
    upstream takes no more: `_UP_STOP` (one that has stopped taking for too
    long is given up)."""
    if sent == 0:
        return n
    if sent == ERR_TIMED_OUT:
        h2_cancel(st)
    return _UP_STOP


@no_inline
def _up_done(st: Int, n: Int):
    """The body's end (`n` 0) is the request's. A body that failed (the
    client went, or broke its framing) can't be finished: the request is
    given up. Told to stop, or stopped by the upstream: nothing more."""
    if n == 0:
        h2_send(st, 0, 0, True)
    elif n != _UP_STOP and n != ERR_CANCELLED:
        h2_cancel(st)
    h2_release(st)


__async def _pump(st: Int, h: Int, g: Int, idle_ms: Int) -> Int:
    """The request's body, from the client to the upstream."""
    var n = 1
    while n > 0:
        n = __await BodyRead(h, g, False)
        if n > 0:
            _up_piece(st, h, g, n)
            var sent = __await H2Wait(st, H2_SENT, _until(idle_ms))
            n = _up_next(st, n, sent)
    _up_done(st, n)
    return 0


@no_inline
def _pump_begin(st: Int, req: Request, idle_ms: Int) -> Int:
    """Start the task that carries the request's body up, if there is any
    still to carry: its handle, kept on the heap for `_pump_stop` (0 for
    none)."""
    if h2_request_ended(st) or h2_code(st) != 0:
        return 0
    h2_hold(st)
    var p = unsafe_alloc[JoinHandle[Int]](1)
    p.unsafe_write(spawn(_pump(st, req._h, req._g, idle_ms)))
    return Int(p)


@no_inline
def _pump_stop(handle: Int) -> JoinHandle[Int]:
    """Ask the task to stop (it may have finished); its handle, to wait
    for it."""
    var p = Pointer[JoinHandle[Int], MutUntrackedOrigin](unsafe_from_address=handle)
    p[].cancel()
    var h = p.unsafe_take_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[JoinHandle[Int]].single()))
    return h^


# ------------------------------------------------------------- the response


@no_inline
def _down_head(st: Int, code: Int, res: Response) -> Int:
    """The upstream's head is in: the client's response is given it (the
    fields that are a connection's left out, and Date: the server writes
    its own). `_COMMIT` if more is to come, so that the client has the head
    while it waits (a gRPC call's first fields, an event stream's);
    `_GO` if the response has ended already, so that a head with nothing
    after it stays one frame (as a gRPC status sent alone must). Or there
    is no head, or the stream broke with it: the 502 or 504 that stands
    for it."""
    if code == ERR_CANCELLED:
        return _GONE
    var broke = code == 0 and h2_code(st) != 0 and not h2_ended(st) and h2_buffered(st) == 0
    if code != 0 or broke:
        var late = code == ERR_TIMED_OUT or h2_code(st) == ERR_TIMED_OUT
        res.status(504 if late else 502)
        res.header("Content-Type", "text/plain")
        res.text("504 Gateway Timeout\n" if late else "502 Bad Gateway\n")
        return _UNREACHED if h2_code(st) == ERR_H2_CONNECT else _ANSWERED
    res.status(h2_status(st))
    var f = h2_head(st)
    for i in range(f[].count()):
        var name = f[].name(i)
        var p = Int(name.unsafe_ptr())
        var n = name.byte_length()
        if hop_by_hop(p, n, "") or eq_ignore_case(p, n, "date") or eq_ignore_case(p, n, "content-length"):
            continue
        res.header_bytes(String(name), f[].value_bytes(i))
    if h2_length(st) >= 0:
        res.content_length(h2_length(st))
    return _GO if h2_ended(st) and h2_buffered(st) == 0 else _COMMIT


@no_inline
def _down_sent(sent: Int) -> Int:
    """The piece went to the client (or didn't: it has gone)."""
    return _GO if sent == 0 else _GONE


@no_inline
def _down_end(st: Int, n: Int, res: Response) -> Int:
    """The body ended (`n` 0): its trailers, for the client. Or it broke
    off, or stopped coming."""
    if n != 0:
        return _GONE
    var t = h2_trailers(st)
    for i in range(t[].count()):
        res.trailer(t[].name(i), t[].value(i))
    return _DONE


@no_inline
def _end(st: Int, step: Int) -> Int:
    """The handler's return: 0, 1 for an exchange given up part way (the
    server then cuts its client's response short), or `H2X_UNREACHED`. The
    stream is let go: reset, if it wasn't finished."""
    h2_release(st)
    if step == _UNREACHED:
        return H2X_UNREACHED
    return 0 if step == _DONE or step == _ANSWERED else 1


@always_inline
__async def relay_h2(st: Int, req: Request, res: Response, idle_ms: Int, deadline_ns: Int) -> Int:
    """Carry the exchange through on stream `st` (the HTTP/2 client's,
    begun with the request's head; never 0). `idle_ms`: how long either
    way may go without a byte moving (0: no limit); `deadline_ns`: when the
    response's head is due (-1: 30 s)."""
    var pump = _pump_begin(st, req, idle_ms)
    var code = __await H2Wait(st, H2_HEAD, _head_by(deadline_ns))
    var step = _down_head(st, code, res)
    if step == _COMMIT:
        var committed = __await res.send_bytes(0, 0)
        step = _down_sent(committed)
    while step == _GO:
        var n = __await H2Wait(st, H2_NEXT, _until(idle_ms))
        if n > 0:
            var sent = __await res.send_bytes(h2_piece(st), n)
            step = _down_sent(sent)
        else:
            step = _down_end(st, n, res)
    if pump != 0:
        var stopped = _pump_stop(pump)
        _ = __await stopped^.join()
    return _end(st, step)
