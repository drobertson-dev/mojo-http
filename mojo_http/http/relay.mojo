"""What a reverse proxy passes through as it comes, over the outbound
client's transport (mojo_http/client/client.mojo): one exchange on a
connection of its own, nothing held but the piece in hand.

`relay_exchange` takes a call the proxy has begun on its worker's client
(the request's head, its body to follow) and a server's request and
response. The request's body goes up as its client sends it: a piece
read, written to the upstream, and only then the next read, so an
upstream that is slow to take it slows the client. The response comes
back the same way (as upstream.mojo's "a response passed on as it
comes"). Either side going away ends the other: the client's, by the
upstream connection closing; the upstream's, by the client's response
being cut short.

`relay_websocket` does the same for a WebSocket, by messages: the server
speaks WebSocket to its client over HTTP/1.1, HTTP/2 and HTTP/3 alike,
so what it passes on is each message, not a connection's bytes. The
upstream is asked first (the WebSocket client,
mojo_http/client/websocket.mojo, with the subprotocols the client
offered); if it switches, the client's handshake is answered with the
subprotocol it chose, and two tasks carry messages, one each way, each
sending one before it takes the next. A close goes across with its code
and reason; either side vanishing closes the other. An upstream that
answers the handshake with anything else has that response passed on.

The frames of the awaiting functions hold Ints only (the async envelope);
the work is in `@no_inline` helpers.
"""

from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc

from mojo_http.client.client import (
    _S_END,
    _S_PIECE,
    _S_READ,
    _call,
    _call_deadline,
    _call_finish,
    _call_room,
    _call_room_len,
    _call_stream,
    _run,
    _stream_after,
    _stream_piece,
    _stream_piece_len,
    _stream_step,
    _upload_code,
    _upload_end,
    _upload_piece,
)
from mojo_http.client.protocol import ERR_HTTP_CLIENT
from mojo_http.client.websocket import _ws, _ws_free, ws_answer, ws_call, ws_close_begin, ws_hold, ws_receive, ws_send_begin, ws_write
from mojo_http.runtime.executor import JoinHandle, current_executor, spawn
from mojo_http.runtime.io import ERR_TIMED_OUT

from .parser import eq_ignore_case
from .server import Request, Response
from mojo_http.platform.clock import deadline_after, ms_to_ns
from .websocket import WS_TEXT, WebSocket, WsOp, close_code_ok

comptime _X_ANSWERED = 10
"""The response is set (a 502, a 504): nothing to pass on."""
comptime _X_GONE = 11
"""The client went away, or its request's body failed: the server deals
with its client."""
comptime _UP_FAILED = -1000
"""The upstream stopped taking the body."""


def hop_by_hop(p: Int, n: Int, connection: StringSpan) -> Bool:
    """A field that is the connection's, not the message's: never
    forwarded either way."""
    if (
        eq_ignore_case(p, n, "connection")
        or eq_ignore_case(p, n, "keep-alive")
        or eq_ignore_case(p, n, "proxy-connection")
        or eq_ignore_case(p, n, "te")
        or eq_ignore_case(p, n, "trailer")
        or eq_ignore_case(p, n, "transfer-encoding")
        or eq_ignore_case(p, n, "upgrade")
        or eq_ignore_case(p, n, "http2-settings")
    ):
        return True
    # The fields Connection names.
    var b = connection.as_bytes()
    var i = 0
    while i < len(b):
        while i < len(b) and (b[i] == 32 or b[i] == 44 or b[i] == 9):
            i += 1
        var start = i
        while i < len(b) and b[i] != 44 and b[i] != 32 and b[i] != 9:
            i += 1
        if i > start and eq_ignore_case(p, n, connection[byte=start:i]):
            return True
    return False


@no_inline
def _until(idle_ms: Int) -> Int:
    """A deadline that far from now (-1: none)."""
    return deadline_after(current_executor()[].now(), ms_to_ns(idle_ms)) if idle_ms > 0 else -1


@no_inline
def _x_start(call: Int) -> Int:
    """The head has gone up (or hasn't): 1 to read the request's body, or
    `_UP_FAILED`."""
    return 1 if _upload_code(call) == 0 else _UP_FAILED


@no_inline
def _x_write(call: Int, req: Request, n: Int, idle_ms: Int):
    var b = req.chunk_bytes()
    _upload_piece(call, Int(b.unsafe_ptr()), n, _until(idle_ms))


@no_inline
def _x_wrote(call: Int, n: Int) -> Int:
    return n if _upload_code(call) == 0 else _UP_FAILED


@no_inline
def _x_body_done(call: Int, n: Int, deadline_ns: Int):
    """The request's body is through (`n` 0): from here the upstream's
    response is read, its head by `deadline_ns`. Or it wasn't to be had:
    the call does nothing more."""
    if n == 0:
        _upload_end(call, deadline_ns, True)
    elif call != 0:
        _call(call)[].fail(ERR_HTTP_CLIENT, "the request's body didn't come")


def relay_head(call: Int, res: Response):
    """The upstream's status and fields, as this server's (the fields
    that are the connection's left out, and Date: the server writes its
    own)."""
    var c = _call(call)
    ref r = c[].response
    res.status(r.status)
    for i in range(len(r.headers)):
        ref h = r.headers[i]
        var p = Int(h.name.unsafe_ptr())
        var n = h.name.byte_length()
        if hop_by_hop(p, n, "") or eq_ignore_case(p, n, "date") or eq_ignore_case(p, n, "content-length"):
            continue
        res.header_bytes(h.name, Span(h.value))
    if r.length >= 0:
        res.content_length(r.length)


@no_inline
def _x_head(call: Int, n: Int, res: Response, idle_ms: Int) -> Int:
    """The upstream's head is in (or isn't): passed to the client, and the
    first step of its body; or the 502 or 504 that stands for it."""
    if n < 0 and n != _UP_FAILED:
        return _X_GONE
    var failed = call == 0
    var late = False
    if not failed:
        var c = _call(call)
        if c[].cancelled:
            return _X_GONE
        failed = c[].code != 0
        late = c[].code == ERR_TIMED_OUT
    if failed:
        res.status(504 if late else 502)
        res.header("Content-Type", "text/plain")
        res.text("504 Gateway Timeout\n" if late else "502 Bad Gateway\n")
        return _X_ANSWERED
    relay_head(call, res)
    return _stream_step(call, _until(idle_ms))


@no_inline
def _x_sent(call: Int, sent: Int, idle_ms: Int) -> Int:
    """The piece went to the client (or didn't: it has gone)."""
    if sent != 0:
        return _X_GONE
    return _stream_step(call, _until(idle_ms))


@no_inline
def _x_end(call: Int, step: Int) -> Int:
    """The handler's return: 0, or 1 for an exchange given up part way.
    The call is done with: its connection pooled if the exchange was
    whole, else closed."""
    if call != 0:
        _ = _call_finish(call)
    return 0 if step == _S_END or step == _X_ANSWERED else 1


@always_inline
__async def relay_exchange(call: Int, req: Request, res: Response, idle_ms: Int, deadline_ns: Int) -> Int:
    """Carry the exchange through: the request's body up, the response
    back. `idle_ms`: how long either may go without a byte moving (0: no
    limit); `deadline_ns`: when the response's head is due once the body
    has gone (-1: 30 s)."""
    _ = __await _run(call)  # the connection, and the head
    var n = _x_start(call)
    while n > 0:
        n = __await req.read()
        if n > 0:
            _x_write(call, req, n, idle_ms)
            _ = __await _run(call)
            n = _x_wrote(call, n)
    _x_body_done(call, n, deadline_ns)
    _ = __await _run(call)  # the response's head
    var step = _x_head(call, n, res, idle_ms)
    while step == _S_PIECE or step == _S_READ:
        if step == _S_PIECE:
            var sent = __await res.send_bytes(_stream_piece(call), _stream_piece_len(call))
            step = _x_sent(call, sent, idle_ms)
        else:
            var r = __await _call_stream(call).read_until(_call_room(call), _call_room_len(call), _call_deadline(call))
            step = _stream_after(call, r)
    return _x_end(call, step)


# -------------------------------------------------------------- WebSockets

comptime _WSX_OPEN = 20
"""The upstream switched: a WebSocket to carry."""


@no_inline
def _wsx_answer(up: Int, res: Response, idle_ms: Int) -> Int:
    """The upstream's answer to the handshake: `_WSX_OPEN`; or an ordinary
    response, its head passed on and its body's first step; or
    `_X_ANSWERED`, a 502 or 504 standing for an answer that didn't come."""
    if ws_answer(up) == 101:
        return _WSX_OPEN
    return _x_head(ws_call(up), 0, res, idle_ms)


@no_inline
def _wsx_accept(res: Response, up: Int) -> WsOp:
    """Answer the client's handshake, with the subprotocol the upstream
    chose (the record keeps the text the wait reads)."""
    return res.websocket().accept(_ws(up)[].protocol)


@no_inline
def _wsx_from_client(res: Response) -> WsOp:
    return res.websocket().receive()


@no_inline
def _wsx_up(up: Int, res: Response, kind: Int) -> Bool:
    """The client's message, queued for the upstream."""
    var m = res.websocket().message_bytes()
    return ws_send_begin(up, 1 if kind == WS_TEXT else 2, Int(m.unsafe_ptr()), len(m))


@no_inline
def _wsx_up_close(up: Int, res: Response) -> Bool:
    """The client's side has ended: its close, for the upstream (1001, if
    it went without one that can be passed on)."""
    var ws = res.websocket()
    var code = ws.close_code()
    if code == 1005:
        return ws_close_begin(up, 0, 0, 0)
    if not close_code_ok(code):
        return ws_close_begin(up, 1001, 0, 0)
    var reason = ws.close_reason()
    return ws_close_begin(up, code, Int(reason.unsafe_ptr()), reason.byte_length())


@no_inline
def _wsx_down(h: Int, g: Int, up: Int, kind: Int) -> WsOp:
    """The upstream's message, for the client."""
    var ws = WebSocket(h, g)
    var w = _ws(up)
    if kind == WS_TEXT:
        return ws.send_text(StringSlice(unsafe_from_utf8=Span(w[].message)))
    return ws.send_binary(Int(w[].message.unsafe_ptr()), len(w[].message))


@no_inline
def _wsx_down_close(h: Int, g: Int, up: Int) -> WsOp:
    """The upstream's side has ended: its close, for the client (1011, if
    it went without one that can be passed on)."""
    var w = _ws(up)
    var code = w[].close_code
    if code == 1005:
        return WebSocket(h, g).close(1000, "")
    if not close_code_ok(code):
        return WebSocket(h, g).close(1011, "")
    return WebSocket(h, g).close(code, w[].close_reason)


@no_inline
def _wsx_h(res: Response) -> Int:
    return res._h


@no_inline
def _wsx_g(res: Response) -> Int:
    return res._g


@no_inline
def _wsx_let_go(up: Int):
    _ws_free(up)


__async def _wsx_pump(up: Int, h: Int, g: Int) -> Int:
    """The upstream's messages to the client, then its close."""
    var kind = __await ws_receive(up, -1)
    while kind > 0:
        _ = __await _wsx_down(h, g, up, kind)
        kind = __await ws_receive(up, -1)
    _ = __await _wsx_down_close(h, g, up)
    _wsx_let_go(up)
    return 0


@no_inline
def _wsx_pump_begin(up: Int, res: Response) -> Int:
    """Start the task that carries the upstream's messages down; its
    handle, kept on the heap for `_wsx_pump_stop`."""
    ws_hold(up)
    var p = unsafe_alloc[JoinHandle[Int]](1)
    p.unsafe_write(spawn(_wsx_pump(up, res._h, res._g)))
    return Int(p)


@no_inline
def _wsx_pump_stop(handle: Int) -> JoinHandle[Int]:
    """Ask the task to stop; its handle, to wait for it."""
    var p = Pointer[JoinHandle[Int], MutUntrackedOrigin](unsafe_from_address=handle)
    p[].cancel()
    var h = p.unsafe_take_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[JoinHandle[Int]].single()))
    return h^


@no_inline
def _wsx_end(up: Int, step: Int) -> Int:
    """The handler's return; this task lets go of the upstream's record."""
    _ws_free(up)
    return 0 if step == _S_END or step == _X_ANSWERED or step == _WSX_OPEN else 1


@always_inline
__async def relay_websocket(up: Int, req: Request, res: Response, idle_ms: Int) -> Int:
    """Carry a WebSocket through: `up` is the handshake begun with the
    upstream (the client's `ws_begin`; 0 if it couldn't be: a 502)."""
    var call = ws_call(up)
    _ = __await _run(call)
    var step = _wsx_answer(up, res, idle_ms)
    while step == _S_PIECE or step == _S_READ:  # (an ordinary response instead: passed on)
        if step == _S_PIECE:
            var sent = __await res.send_bytes(_stream_piece(call), _stream_piece_len(call))
            step = _x_sent(call, sent, idle_ms)
        else:
            var r = __await _call_stream(call).read_until(_call_room(call), _call_room_len(call), _call_deadline(call))
            step = _stream_after(call, r)
    if step == _WSX_OPEN:
        var accepted = __await _wsx_accept(res, up)
        if accepted == 0:
            var pump = _wsx_pump_begin(up, res)
            var kind = __await _wsx_from_client(res)
            while kind > 0:
                _ = __await ws_write(up, _wsx_up(up, res, kind))
                kind = __await _wsx_from_client(res)
            _ = __await ws_write(up, _wsx_up_close(up, res))
            var stopped = _wsx_pump_stop(pump)
            _ = __await stopped^.join()
    return _wsx_end(up, step)
