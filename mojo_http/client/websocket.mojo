"""A WebSocket client (RFC 6455), on the outbound client's transport
(client.mojo: its pool's limits, its lookups, its TLS).

    var request = Request("ws://127.0.0.1:8080/feed")       # or wss://, http://, https://
    request.header("Sec-WebSocket-Protocol", "chat")         # to offer subprotocols
    var o = __await connect_websocket(client, request)
    if not o.is_success(): ...                               # o.error says why
    var ws = o.take_value()
    _ = __await ws.send_text("hello")
    var kind = __await ws.receive()                          # WS_TEXT, WS_BINARY, or a negative status
    use(ws.message())                                        # until the next `receive`

- **Opening.** The request goes with `Upgrade: websocket`, version 13
  and a random key; the answer must be a 101 with the key's
  `Sec-WebSocket-Accept`, no extension (none is offered), and a
  subprotocol only from those offered (`protocol()`). Anything else is a
  failure: `error.message` names the status the server answered with.
- **Receiving.** `receive(deadline_ns)` returns WS_TEXT or WS_BINARY with
  the whole message in `message_bytes()` (text is valid UTF-8;
  `message()`), fragments joined (however many: the size is the bound),
  up to `max_message` (16 MiB unless said). Pings are answered and pongs
  dropped. Otherwise a negative status:
  - ERR_CLOSED: the server closed (`close_code()`, `close_reason()`;
    1006 if the connection ended without a close frame, 1005 if its close
    carried no code), or the connection failed;
  - ERR_MALFORMED or ERR_TOO_LARGE: the server broke the protocol (a
    masked frame, a reserved bit or opcode, a bad close, text that isn't
    UTF-8), or sent a message over the limit; a close went back with
    1002, 1007 or 1009 (`end_code()`);
  - ERR_TIMED_OUT at `deadline_ns` (absolute; -1 for none): the socket is
    as it was, and `receive` may be called again; ERR_CANCELLED.
  After the end, every `receive` returns ERR_CLOSED.
- **Sending.** `send_text`, `send_binary`: one frame each, masked, copied
  before the call can wait; 0, or ERR_CLOSED once a close was sent or the
  connection failed. `ping(payload)` (125 bytes at most). `close(code,
  reason)` sends a close frame (code 0: one with no code); `receive` then
  runs on to the server's.
- **One reader and one sender** at a time: a second task may send while
  another receives (the answers to pings go out under whichever is
  writing).
- **Dropped,** it closes its connection, whatever state the closing
  handshake is in. `wait_closed(deadline_ns)` first waits for the server
  to close it, which is the order RFC 6455 asks for.

No permessage-deflate: none is offered, so a server can't use it.

The frames of the awaiting functions hold Ints only (the async envelope);
the work is in `@no_inline` helpers over a heap record.
"""

from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc

from mojo_http.http.handles import ERR_MALFORMED, ERR_TOO_LARGE
from mojo_http.http.parser import eq_ignore_case, utf8_valid
from mojo_http.http.websocket import WS_BINARY, WS_TEXT, _unmask, accept_value, base64, close_code_ok, has_token
from mojo_http.runtime.executor import current_executor
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT
from mojo_http.net.tcp import IoResult
from mojo_http.tls.crypto import random_bytes

from .client import (
    Client,
    _S_END,
    _S_FAILED,
    _S_INTERRUPTED,
    _S_PIECE,
    _S_READ,
    _UPGRADED,
    _call,
    _call_deadline,
    _call_finish,
    _call_new,
    _call_room,
    _call_room_len,
    _call_stream,
    _copy_request,
    _raw_put,
    _run,
    _stream_after,
    _stream_drop,
    _stream_piece,
    _stream_piece_len,
    _stream_step,
    _upload_code,
)
from .outcome import TaskOutcome
from .protocol import ERR_HTTP_CLIENT, Request, Response

comptime _OP_CONT = 0
comptime _OP_TEXT = 1
comptime _OP_BINARY = 2
comptime _OP_CLOSE = 8
comptime _OP_PING = 9
comptime _OP_PONG = 10

comptime _WRITE_NS = 30_000_000_000
"""How long a write may wait for the server to take it."""

comptime _W_DONE = 0
"""`receive` has its answer (`_Ws.result`)."""
comptime _W_READ = 1
comptime _W_FLUSH = 2
"""What is queued (a pong, a close) is to be written first."""

comptime _P_MORE = 0
comptime _P_MESSAGE = 1
comptime _P_ENDED = 2

comptime _NONE = -1


struct _Ws(Movable):
    var call: Int
    """The upgraded connection (client.mojo's call)."""
    var accept: String
    """The Sec-WebSocket-Accept the server must answer with."""
    var offered: String
    var protocol: String
    var max_message: Int
    var deadline: Int
    var rx: List[UInt8]
    """What has arrived and isn't parsed yet, from `rx_at`."""
    var rx_at: Int
    var in_frame: Bool
    """A data frame's payload is being taken (`frame_left` of it to come)."""
    var frame_left: Int
    var frame_fin: Bool
    var in_message: Bool
    var msg_op: Int
    var building: List[UInt8]
    var message: List[UInt8]
    """The message `receive` last gave."""
    var pending: List[UInt8]
    """Frames queued to write."""
    var writing: Bool
    """A task is writing: what is queued meanwhile goes out under it."""
    var close_sent: Bool
    var ended: Bool
    """No more messages: the server closed, the protocol was broken, or
    the connection went."""
    var close_code: Int
    var close_reason: String
    var end_code: Int
    var result: Int
    var send_result: Int
    var broken: Bool
    """The connection failed under a write."""
    var holders: Int
    """Who keeps the record: its `ClientWebSocket`, or the tasks of a
    relay (`ws_hold`). The last to let go frees it."""

    def __init__(out self, max_message: Int):
        self.holders = 1
        self.call = 0
        self.accept = String()
        self.offered = String()
        self.protocol = String()
        self.max_message = max_message
        self.deadline = -1
        self.rx = List[UInt8]()
        self.rx_at = 0
        self.in_frame = False
        self.frame_left = 0
        self.frame_fin = False
        self.in_message = False
        self.msg_op = 0
        self.building = List[UInt8]()
        self.message = List[UInt8]()
        self.pending = List[UInt8]()
        self.writing = False
        self.close_sent = False
        self.ended = False
        self.close_code = 0
        self.close_reason = String()
        self.end_code = 0
        self.result = 0
        self.send_result = 0
        self.broken = False


comptime _WsPtr = Pointer[_Ws, MutUntrackedOrigin]


def _ws(addr: Int) -> _WsPtr:
    return _WsPtr(unsafe_from_address=addr)


def ws_hold(addr: Int):
    if addr != 0:
        _ws(addr)[].holders += 1


def _ws_free(addr: Int):
    """A holder lets go: with the last, the record is freed and its
    connection closes."""
    if addr == 0:
        return
    var w = _ws(addr)
    w[].holders -= 1
    if w[].holders > 0:
        return
    _stream_drop(w[].call)
    w.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=w).unsafe_with_layout(Layout[_Ws].single()))


# ----------------------------------------------------------------- opening


@no_inline
def ws_begin(pool: Int, request: Request, deadline_ns: Int, max_message: Int) -> Int:
    """The opening handshake begun on the client whose pool is `pool`: the
    record's address (`ws_call` is what `_run` drives)."""
    var mem = unsafe_alloc[_Ws](1)
    mem.unsafe_write(_Ws(max_message))
    var addr = Int(mem)
    var w = _ws(addr)
    var nonce = List[UInt8](length=16, fill=0)
    var random = random_bytes(Int(nonce.unsafe_ptr()), 16)
    var key = base64(Int(nonce.unsafe_ptr()), 16)
    _ = nonce^
    w[].accept = accept_value(key)
    var r = _copy_request(request)
    for i in range(len(r.headers)):
        if r.headers[i].name == "sec-websocket-protocol":
            if w[].offered.byte_length() > 0:
                w[].offered += ", "
            w[].offered += StringSpan(unsafe_from_utf8=Span(r.headers[i].value))
    r.header("Sec-WebSocket-Version", "13")
    r.header("Sec-WebSocket-Key", key)
    w[].call = _call_new(pool, r, deadline_ns, _UPGRADED, -1, "websocket")
    if not random:
        _call(w[].call)[].fail(ERR_HTTP_CLIENT, "no randomness for the WebSocket key")
    return addr


@no_inline
def ws_call(addr: Int) -> Int:
    return _ws(addr)[].call if addr != 0 else 0


def _field(r: Response, name: StringSpan) -> String:
    for i in range(len(r.headers)):
        if r.headers[i].name == name:
            return String(StringSpan(unsafe_from_utf8=Span(r.headers[i].value)))
    return String()


@no_inline
def ws_answer(addr: Int) -> Int:
    """What the handshake came to: 101 (a WebSocket: go on), another
    status (the server's ordinary response, there to be read from
    `ws_call`), or 0 (it failed: the call says why)."""
    if addr == 0:
        return 0
    var w = _ws(addr)
    var c = _call(w[].call)
    if c[].code != 0 or c[].cancelled:
        return 0
    ref r = c[].response
    if not c[].upgraded:
        return r.status
    var upgrade = _field(r, "upgrade")
    var is_websocket = eq_ignore_case(Int(upgrade.unsafe_ptr()), upgrade.byte_length(), "websocket")
    _ = upgrade^  # keep alive: the Int address does not extend its lifetime
    if not is_websocket:
        c[].fail(ERR_HTTP_CLIENT, "the server switched to something other than a WebSocket")
        return 0
    if _field(r, "sec-websocket-accept") != w[].accept:
        c[].fail(ERR_HTTP_CLIENT, "the server's Sec-WebSocket-Accept isn't this handshake's")
        return 0
    if _field(r, "sec-websocket-extensions").byte_length() > 0:
        c[].fail(ERR_HTTP_CLIENT, "the server chose a WebSocket extension that wasn't offered")
        return 0
    var chosen = _field(r, "sec-websocket-protocol")
    if chosen.byte_length() > 0 and not has_token(w[].offered, chosen):
        c[].fail(ERR_HTTP_CLIENT, "the server chose a subprotocol that wasn't offered")
        return 0
    w[].protocol = chosen^
    return 101


@no_inline
def _ws_opened(addr: Int) -> TaskOutcome[ClientWebSocket]:
    var status = ws_answer(addr)
    if status == 101:
        return TaskOutcome[ClientWebSocket].success(ClientWebSocket(addr))
    var w = _ws(addr)
    var call = w[].call
    w[].call = 0
    if status != 0:
        _call(call)[].fail(ERR_HTTP_CLIENT, String("the server answered the WebSocket handshake with ", status))
    var o = _call_finish(call)
    _ws_free(addr)
    if o.kind == TaskOutcome[Response].CANCELLED:
        return TaskOutcome[ClientWebSocket].cancelled()
    return TaskOutcome[ClientWebSocket].failed(o.error.code, o.error.message.copy())


# ------------------------------------------------------------------ frames


def _queue(w: _WsPtr, op: Int, data: Int, n: Int):
    """A frame for the server (FIN set, masked: RFC 6455 5.3), queued."""
    ref out = w[].pending
    out.append(UInt8(0x80 | op))
    if n < 126:
        out.append(UInt8(0x80 | n))
    elif n < 65536:
        out.append(UInt8(0x80 | 126))
        out.append(UInt8(n >> 8))
        out.append(UInt8(n & 0xFF))
    else:
        out.append(UInt8(0x80 | 127))
        for k in range(8):
            out.append(UInt8((n >> (56 - 8 * k)) & 0xFF))
    var key = List[UInt8](length=4, fill=0)
    _ = random_bytes(Int(key.unsafe_ptr()), 4)
    var mask = Int(key[0]) | (Int(key[1]) << 8) | (Int(key[2]) << 16) | (Int(key[3]) << 24)
    for k in range(4):
        out.append(key[k])
    if n > 0:  # (no bytes may come as address 0, which is no pointer)
        var at = len(out)
        out.extend(Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=data), length=n))
        _unmask(Int(out.unsafe_ptr()) + at, n, mask, 0)


def _queue_close(w: _WsPtr, code: Int, reason: StringSpan):
    """A close frame, once: `code` 0 for one with no code."""
    if w[].close_sent:
        return
    w[].close_sent = True
    var body = List[UInt8]()
    if code != 0:
        body.append(UInt8(code >> 8))
        body.append(UInt8(code & 0xFF))
        var r = reason.as_bytes()
        for i in range(min(len(r), 123)):
            body.append(r[i])
    _queue(w, _OP_CLOSE, Int(body.unsafe_ptr()), len(body))
    _ = body^


def _begin_write(w: _WsPtr) -> Bool:
    """Hand what is queued to the connection, unless a task is writing
    already (it takes it when it is done). True: write it (`_run`)."""
    if w[].writing or w[].broken or len(w[].pending) == 0:
        return False
    _raw_put(w[].call, Int(w[].pending.unsafe_ptr()), len(w[].pending), current_executor()[].now() + _WRITE_NS)
    w[].pending.clear()
    w[].writing = True
    return True


def _end_write(w: _WsPtr):
    w[].writing = False
    if _upload_code(w[].call) != 0:
        w[].broken = True
        w[].pending.clear()


def _fail(w: _WsPtr, code: Int, status: Int) -> Int:
    """The server broke the protocol: a close goes back, and `receive`
    reports `status`."""
    _queue_close(w, code, "")
    w[].ended = True
    w[].end_code = code
    w[].result = status
    return _P_ENDED


def _rx(w: _WsPtr, i: Int) -> Int:
    return Int(w[].rx[w[].rx_at + i])


def _parse(w: _WsPtr) -> Int:
    """Take frames from what has arrived: a message is whole, the socket
    has ended, or more is needed."""
    while True:
        var have = len(w[].rx) - w[].rx_at
        if w[].in_frame:
            # A data frame's payload, as much as is here.
            var n = min(have, w[].frame_left)
            for i in range(n):
                w[].building.append(w[].rx[w[].rx_at + i])
            w[].rx_at += n
            w[].frame_left -= n
            if w[].frame_left > 0:
                return _P_MORE
            w[].in_frame = False
            if not w[].frame_fin:
                continue
            w[].in_message = False
            if w[].msg_op == _OP_TEXT and not utf8_valid(Int(w[].building.unsafe_ptr()), len(w[].building)):
                return _fail(w, 1007, ERR_MALFORMED)
            swap(w[].message, w[].building)
            w[].building.clear()
            w[].result = WS_TEXT if w[].msg_op == _OP_TEXT else WS_BINARY
            return _P_MESSAGE
        if have < 2:
            return _P_MORE
        var b0 = _rx(w, 0)
        var b1 = _rx(w, 1)
        var fin = (b0 & 0x80) != 0
        var op = b0 & 0x0F
        if (b0 & 0x70) != 0 or (b1 & 0x80) != 0:
            return _fail(w, 1002, ERR_MALFORMED)  # a reserved bit (no extension), or a masked frame
        var n = b1 & 0x7F
        var head = 2
        if n == 126:
            if have < 4:
                return _P_MORE
            n = (_rx(w, 2) << 8) | _rx(w, 3)
            head = 4
        elif n == 127:
            if have < 10:
                return _P_MORE
            if _rx(w, 2) >= 0x80:
                return _fail(w, 1002, ERR_MALFORMED)
            n = 0
            for k in range(8):
                n = (n << 8) | _rx(w, 2 + k)
            head = 10
        if op >= 8:
            if not fin or head != 2 or (op != _OP_CLOSE and op != _OP_PING and op != _OP_PONG):
                return _fail(w, 1002, ERR_MALFORMED)
            if have < head + n:
                return _P_MORE
            var at = Int(w[].rx.unsafe_ptr()) + w[].rx_at + head
            w[].rx_at += head + n
            if op == _OP_PING:
                if not w[].close_sent:
                    _queue(w, _OP_PONG, at, n)
            elif op == _OP_CLOSE:
                return _closed(w, at, n)
            continue
        if op > _OP_BINARY or (op == _OP_CONT) != w[].in_message:
            return _fail(w, 1002, ERR_MALFORMED)  # a reserved opcode; a continuation of nothing, or a message inside one
        if op != _OP_CONT:
            w[].in_message = True
            w[].msg_op = op
            w[].building.clear()
        # Not `len + n > max`: n is the server's, up to 2^63 - 1, and the sum
        # wraps negative from one byte joined.
        if n > w[].max_message - len(w[].building):
            return _fail(w, 1009, ERR_TOO_LARGE)
        w[].rx_at += head
        w[].in_frame = True
        w[].frame_left = n
        w[].frame_fin = fin


def _closed(w: _WsPtr, at: Int, n: Int) -> Int:
    """The server's close frame: its code and reason kept, and answered."""
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=at)
    if n == 1:
        return _fail(w, 1002, ERR_MALFORMED)
    var code = 1005  # (no status: RFC 6455 7.1.5)
    if n >= 2:
        code = (Int(p[unsafe_offset=0]) << 8) | Int(p[unsafe_offset=1])
        if not close_code_ok(code) or not utf8_valid(at + 2, n - 2):
            return _fail(w, 1002 if not close_code_ok(code) else 1007, ERR_MALFORMED)
        w[].close_reason = String(StringSpan(unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=p.unsafe_offset(2), length=n - 2)))
    w[].close_code = code
    w[].end_code = code
    _queue_close(w, code if n >= 2 else 0, "")
    w[].ended = True
    w[].result = ERR_CLOSED
    return _P_ENDED


def _gone(w: _WsPtr) -> Int:
    """The connection ended with no close frame."""
    w[].ended = True
    if w[].close_code == 0:
        w[].close_code = 1006
        w[].end_code = 1006
    w[].result = ERR_CLOSED
    return _W_DONE


def _advance(w: _WsPtr, first: Int) -> Int:
    """Go on from what the connection said last (`first`: a stream step,
    or `_NONE`): parse, ask it for more, until `receive` has its answer or
    must wait."""
    var s = first
    while True:
        if s == _S_PIECE:
            if w[].rx_at == len(w[].rx):
                w[].rx.clear()
                w[].rx_at = 0
            elif w[].rx_at > 0:
                # What is left is a frame's header or a control frame cut by
                # the read (under 140 bytes): moved down, so that what was
                # parsed isn't kept for as long as reads end inside a header.
                var left = len(w[].rx) - w[].rx_at
                for i in range(left):
                    w[].rx[i] = w[].rx[w[].rx_at + i]
                w[].rx.shrink(left)
                w[].rx_at = 0
            w[].rx.extend(
                Span[UInt8, ImmUntrackedOrigin](
                    unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=_stream_piece(w[].call)), length=_stream_piece_len(w[].call)
                )
            )
        elif s == _S_READ:
            # Before it waits: what it has to say (a pong) goes first.
            return _W_FLUSH if _begin_write(w) else _W_READ
        elif s == _S_INTERRUPTED:
            w[].result = _call(w[].call)[].interrupted
            return _W_DONE
        elif s == _S_END or s == _S_FAILED:
            return _gone(w)
        var p = _parse(w)
        if p == _P_MESSAGE:
            return _W_DONE
        if p == _P_ENDED:
            return _W_FLUSH if _begin_write(w) else _W_DONE
        s = _stream_step(w[].call, w[].deadline)


@no_inline
def ws_receive_step(addr: Int, deadline_ns: Int) -> Int:
    if addr == 0:
        return _W_DONE  # never opened: `ws_result` says closed
    var w = _ws(addr)
    if w[].ended:
        w[].result = ERR_CLOSED
        return _W_DONE
    w[].deadline = deadline_ns
    w[].result = 0
    return _advance(w, _NONE)


@no_inline
def ws_received(addr: Int, result: IoResult) -> Int:
    """A read's result, then on."""
    var w = _ws(addr)
    return _advance(w, _stream_after(w[].call, result))


@no_inline
def ws_flushed(addr: Int) -> Int:
    """What was queued is written (or the connection failed), then on."""
    var w = _ws(addr)
    _end_write(w)
    if w[].ended:
        return _W_FLUSH if _begin_write(w) else _W_DONE
    if w[].broken:
        return _gone(w)
    return _advance(w, _NONE)


@no_inline
def ws_result(addr: Int) -> Int:
    return _ws(addr)[].result if addr != 0 else ERR_CLOSED


@no_inline
def ws_send_begin(addr: Int, op: Int, data: Int, n: Int) -> Bool:
    """Queue a frame; True if this task is the one to write it."""
    if addr == 0:
        return False
    var w = _ws(addr)
    if w[].close_sent or w[].broken or (op == _OP_PING and n > 125):
        w[].send_result = ERR_TOO_LARGE if op == _OP_PING and n > 125 else ERR_CLOSED
        return False
    w[].send_result = 0
    _queue(w, op, data, n)
    return _begin_write(w)


@no_inline
def ws_close_begin(addr: Int, code: Int, reason: Int, n: Int) -> Bool:
    if addr == 0:
        return False
    var w = _ws(addr)
    w[].send_result = 0
    if w[].broken:
        w[].send_result = ERR_CLOSED
        return False
    if code != 0 and (not close_code_ok(code) or n > 123 or not utf8_valid(reason, n)):
        w[].send_result = ERR_MALFORMED
        return False
    if n == 0:
        _queue_close(w, code, "")  # (no reason comes as address 0, which is no pointer)
    else:
        _queue_close(
            w, code, StringSpan(unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=reason), length=n))
        )
    return _begin_write(w)


@no_inline
def ws_wrote(addr: Int) -> Bool:
    """A write is done: True if more was queued meanwhile, to write too."""
    var w = _ws(addr)
    _end_write(w)
    if w[].broken:
        w[].send_result = ERR_CLOSED
    return _begin_write(w)


@no_inline
def ws_send_result(addr: Int) -> Int:
    return _ws(addr)[].send_result if addr != 0 else ERR_CLOSED


@always_inline
__async def ws_receive(addr: Int, deadline_ns: Int) -> Int:
    """`ClientWebSocket.receive`, over the record's address."""
    var call = ws_call(addr)
    var step = ws_receive_step(addr, deadline_ns)
    while step != _W_DONE:
        if step == _W_READ:
            var r = __await _call_stream(call).read_until(_call_room(call), _call_room_len(call), _call_deadline(call))
            step = ws_received(addr, r)
        else:
            _ = __await _run(call)
            step = ws_flushed(addr)
    return ws_result(addr)


@no_inline
def ws_linger_step(addr: Int, deadline_ns: Int) -> Bool:
    """Whether to read on for the server's end of the connection: not
    once it has come, the deadline has passed, or there is nothing open."""
    if addr == 0:
        return False
    var w = _ws(addr)
    var s = _stream_step(w[].call, deadline_ns)
    while s == _S_PIECE:
        s = _stream_step(w[].call, deadline_ns)  # (what comes after a close is dropped)
    return s == _S_READ


@no_inline
def ws_lingered(addr: Int, result: IoResult) -> Bool:
    var w = _ws(addr)
    var s = _stream_after(w[].call, result)
    while s == _S_PIECE:
        s = _stream_step(w[].call, w[].deadline)
    return s == _S_READ


@always_inline
__async def ws_write(addr: Int, go: Bool) -> Int:
    """Write what a `ws_send_begin` queued, if it said to."""
    var call = ws_call(addr)
    var more = go
    while more:
        _ = __await _run(call)
        more = ws_wrote(addr)
    return ws_send_result(addr)


# ------------------------------------------------------------------ the API


struct ClientWebSocket(Movable):
    """An open WebSocket (`connect_websocket`), on the worker that opened
    it. Dropped, its connection closes. (`ClientWebSocket(0)` is one that
    never opened: closed, and nothing else.)"""

    var _state: Int

    def __init__(out self, state: Int):
        self._state = state

    def __deinit__(deinit self):
        _ws_free(self._state)

    def protocol(self) -> String:
        """The subprotocol the server chose ("" for none)."""
        return _ws(self._state)[].protocol.copy() if self._state != 0 else String()

    def message_bytes(self) -> Span[UInt8, ImmUntrackedOrigin]:
        """The message `receive` gave, until the next `receive`."""
        if self._state == 0:
            return Span[UInt8, ImmUntrackedOrigin](unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=8), length=0)
        var w = _ws(self._state)
        return Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(w[].message.unsafe_ptr())), length=len(w[].message)
        )

    def message(self) -> StringSpan[ImmUntrackedOrigin]:
        return StringSpan[ImmUntrackedOrigin](unsafe_from_utf8=self.message_bytes())

    def close_code(self) -> Int:
        """The server's close code (1005: its close had none; 1006: the
        connection ended without one), or 0 while it hasn't closed."""
        return _ws(self._state)[].close_code if self._state != 0 else 1006

    def close_reason(self) -> String:
        return _ws(self._state)[].close_reason.copy() if self._state != 0 else String()

    def end_code(self) -> Int:
        """How it ended: the server's code, 1006, or this client's own
        close (1002, 1007, 1009); 0 while it hasn't."""
        return _ws(self._state)[].end_code if self._state != 0 else 1006

    def is_open(self) -> Bool:
        """Whether a send can still succeed."""
        if self._state == 0:
            return False
        var w = _ws(self._state)
        return not (w[].close_sent or w[].broken or w[].ended)

    @always_inline
    __async def receive(self, deadline_ns: Int = -1) -> Int:
        """The next message: WS_TEXT or WS_BINARY, or a negative status
        (module docs)."""
        return __await ws_receive(self._state, deadline_ns)

    @always_inline
    __async def send_text(self, text: StringSpan) -> Int:
        var ws = self._state
        return __await ws_write(ws, ws_send_begin(ws, _OP_TEXT, Int(text.unsafe_ptr()), text.byte_length()))

    @always_inline
    __async def send_binary(self, data: Span[UInt8, _]) -> Int:
        var ws = self._state
        return __await ws_write(ws, ws_send_begin(ws, _OP_BINARY, Int(data.unsafe_ptr()), len(data)))

    @always_inline
    __async def send_bytes(self, addr: Int, n: Int, text: Bool = False) -> Int:
        """`send_binary` (or `send_text`) of `n` bytes at an address."""
        var ws = self._state
        return __await ws_write(ws, ws_send_begin(ws, _OP_TEXT if text else _OP_BINARY, addr, n))

    @always_inline
    __async def ping(self, payload: StringSpan = "") -> Int:
        var ws = self._state
        return __await ws_write(ws, ws_send_begin(ws, _OP_PING, Int(payload.unsafe_ptr()), payload.byte_length()))

    @always_inline
    __async def wait_closed(self, deadline_ns: Int) -> Int:
        """After the closing handshake: wait, until `deadline_ns`, for the
        server to close the connection, as RFC 6455 7.1.1 asks a client to
        (it closes its own when it is dropped, either way). 0."""
        var ws = self._state
        var call = ws_call(ws)
        var more = ws_linger_step(ws, deadline_ns)
        while more:
            var r = __await _call_stream(call).read_until(_call_room(call), _call_room_len(call), _call_deadline(call))
            more = ws_lingered(ws, r)
        return 0

    @always_inline
    __async def close(self, code: Int = 1000, reason: StringSpan = "") -> Int:
        """Send a close frame (once; `code` 0: one with no code). 0,
        ERR_MALFORMED for a code or reason a close can't carry, ERR_CLOSED
        if the connection has failed."""
        var ws = self._state
        return __await ws_write(ws, ws_close_begin(ws, code, Int(reason.unsafe_ptr()), reason.byte_length()))


@always_inline
__async def connect_websocket(
    client: Client, request: Request, deadline_ns: Int = -1, max_message: Int = 16777216
) -> TaskOutcome[ClientWebSocket]:
    """Open a WebSocket to `request`'s URL by `deadline_ns` (absolute; -1
    for 30 s from now), on `client`'s worker and within its limits."""
    var ws = ws_begin(client._state, request, deadline_ns, max_message)
    _ = __await _run(ws_call(ws))
    return _ws_opened(ws)
