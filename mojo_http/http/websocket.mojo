"""WebSockets (RFC 6455) over HTTP/1.1.

An async handler turns its request into a WebSocket. Any async route can
(`Router.get[h]`); the handshake is checked when the handler accepts:

    __async def echo(req: Request, res: Response) -> Int:
        var ws = res.websocket()
        if __await ws.accept() != 0:
            return 0            # not a valid upgrade: the 400 (or 426) it set goes out
        while True:
            var kind = __await ws.receive()
            if kind < 0:
                return 0        # closed (ws.close_code()), or failed
            if kind == WS_TEXT:
                if __await ws.send_text(ws.message()) != 0:
                    return 0
            elif __await ws.send_binary(ws.message_bytes()) != 0:
                return 0

- **Accepting or refusing.** `accept(protocol)` sends the 101 with the
  fields the handler set (cookies, say) and the chosen subprotocol, which
  must be one the request offered (compared exactly; else ERR_MALFORMED and
  nothing is sent; `protocol()` reports it). A handler that refuses answers
  like any other (403, say) without accepting. A request that isn't a valid
  upgrade makes `accept` set a 400 (426 for a version other than 13) and
  return ERR_MALFORMED: that includes a repeated key or version field and an
  invalid subprotocol offer (a non-token, a repeat, more than 128). While
  the server drains, `accept` sets a 503 and returns ERR_CLOSED.
- **Receiving.** `receive` returns WS_TEXT or WS_BINARY with the whole
  message in `message_bytes()` (text is valid UTF-8; `message()`), valid
  until the next `receive`. Fragments are joined, up to
  `ServerConfig.ws_max_message` and 4096 frames. A message must arrive
  whole within `ws_message_timeout_ms` of its first byte (control frames
  don't extend it); between messages a WebSocket may idle indefinitely.
  Pings are answered and pongs dropped. Otherwise a negative status:
  - ERR_CLOSED: the peer closed (`close_code()`, `close_reason()`; 1006 if
    the connection ended without a close frame), the server is draining
    (it sent 1001), or the connection failed;
  - ERR_MALFORMED or ERR_TOO_LARGE: the peer broke the protocol, or sent a
    message over a limit; the core closed with 1002, 1007, 1008 (too many
    fragments) or 1009 (too large);
  - ERR_TIMED_OUT: a message took too long; the core closed with 1008;
  - ERR_CANCELLED, ERR_BUSY.
  Every later `receive` returns ERR_CLOSED.
- **Sending.** `send_text`, `send_binary`: one frame each, copied before
  the call can wait; 0, or a negative error (ERR_TOO_LARGE past
  `ws_max_message`, with nothing sent; ERR_CLOSED once a close was sent or
  the connection failed; ERR_TIMED_OUT, `write_timeout_ms`). `ping(payload)`
  sends a ping of up to 125 bytes; `is_open()` says whether sends can still
  succeed.
  While the server drains, a send closes with 1001 and returns ERR_CLOSED.
- **Closing.** `close(code, reason)` sends a close frame. When the handler
  returns, the core finishes the closing handshake: it sends a close if
  none went out (1000 after a return of 0, 1011 otherwise), waits up to two
  seconds for the peer's, and closes the connection.
- **One reader and one sender** at a time (else ERR_BUSY): a second task
  may send while another receives.
- **For code that decides first** (the ASGI bridge): `check()` gives
  `accept`'s verdict on the handshake without sending anything, and
  `offered()` the subprotocols offered. Once `receive` has reported the
  end, `end_code()` says how it ended: the peer's code, 1006, or the
  core's own close (1001 draining; 1002, 1007, 1008, 1009).

The response hook sees status 101, the payload bytes sent, and `complete`
if the handler returned 0 and the connection didn't fail. HTTP/2 has no
WebSockets here (RFC 8441 isn't offered), so browsers use HTTP/1.1 for
them; `accept` on an HTTP/2 stream sets a 400. No extensions
(permessage-deflate) are negotiated.
"""

from std.memory import alloc, dealloc, Layout, ThinAllocation, unsafe_memcpy, unsafe_memmove

from mojo_http.net.transport import WANT_READ, WANT_WRITE
from mojo_http.runtime._coro import suspend_into
from mojo_http.runtime.executor import exec_at
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT, IO_PENDING, src_at
from mojo_http.runtime.io_wait import io_slot, io_wake_check
from mojo_http.runtime.task import WAKE_NOTIFY, WaitToken, rec_at
from .buffer import ByteBuf
from .parser import byte, eq_ignore_case, utf8_valid
from .response import reason_phrase
from .server import (
    ConnPtr,
    ERR_BUSY,
    ERR_MALFORMED,
    ERR_TOO_LARGE,
    Request,
    S_CLOSE,
    S_WS_CLOSE,
    _begin_response,
    _bytes,
    _conn,
    _ctl,
    _ctx,
    _live,
    _now_ns,
    _recv,
    _send_buf,
    _text,
)

comptime WS_TEXT = 1
"""`WebSocket.receive`: a text message (valid UTF-8)."""
comptime WS_BINARY = 2
"""`WebSocket.receive`: a binary message."""

comptime _OP_CLOSE = 8
comptime _OP_PING = 9
comptime _OP_PONG = 10
comptime _CLOSE_NS = 2_000_000_000
"""How long the core waits for the peer's close frame after its own."""
comptime _MAX_FRAGMENTS = 4096
"""Frames per message; more closes the connection with 1008."""
comptime _MAX_PROTOCOLS = 128
"""Subprotocols a client may offer."""
comptime _TIMEOUT_REASON = "message timeout"
comptime _GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
comptime _B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"


# --------------------------------------------------------------------------
# The handshake: SHA-1 and base64 for Sec-WebSocket-Accept, field tokens
# --------------------------------------------------------------------------
#
# SHA-1 here only derives the accept value from the client's key (RFC 6455,
# 4.2.2); it protects nothing, so it is written here rather than linking
# AWS-LC into servers that don't use TLS.


@always_inline
def _byte(p: Int, i: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)[unsafe_offset=i])


@always_inline
def _rotl(x: UInt32, n: Int) -> UInt32:
    return (x << UInt32(n)) | (x >> UInt32(32 - n))


def sha1(p: Int, n: Int) -> List[UInt8]:
    """SHA-1 (FIPS 180-4) of the `n` bytes at `p`: 20 bytes."""
    var m = List[UInt8](capacity=n + 72)
    for i in range(n):
        m.append(UInt8(_byte(p, i)))
    m.append(0x80)
    while len(m) % 64 != 56:
        m.append(0)
    var bits = n * 8
    for i in range(8):
        m.append(UInt8((bits >> (56 - 8 * i)) & 0xFF))
    var h0: UInt32 = 0x67452301
    var h1: UInt32 = 0xEFCDAB89
    var h2: UInt32 = 0x98BADCFE
    var h3: UInt32 = 0x10325476
    var h4: UInt32 = 0xC3D2E1F0
    var w = Array[UInt32, 80](fill=0)
    var block = 0
    while block < len(m):
        for i in range(16):
            var j = block + 4 * i
            w[i] = (UInt32(m[j]) << 24) | (UInt32(m[j + 1]) << 16) | (UInt32(m[j + 2]) << 8) | UInt32(m[j + 3])
        for i in range(16, 80):
            w[i] = _rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1)
        var a = h0
        var b = h1
        var c = h2
        var d = h3
        var e = h4
        for i in range(80):
            var f: UInt32
            var k: UInt32
            if i < 20:
                f = (b & c) | (~b & d)
                k = 0x5A827999
            elif i < 40:
                f = b ^ c ^ d
                k = 0x6ED9EBA1
            elif i < 60:
                f = (b & c) | (b & d) | (c & d)
                k = 0x8F1BBCDC
            else:
                f = b ^ c ^ d
                k = 0xCA62C1D6
            var t = _rotl(a, 5) + f + e + k + w[i]
            e = d
            d = c
            c = _rotl(b, 30)
            b = a
            a = t
        h0 += a
        h1 += b
        h2 += c
        h3 += d
        h4 += e
        block += 64
    var out = List[UInt8](capacity=20)
    for v in [h0, h1, h2, h3, h4]:
        out.append(UInt8((v >> 24) & 0xFF))
        out.append(UInt8((v >> 16) & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8(v & 0xFF))
    return out^


def base64(p: Int, n: Int) -> String:
    """Standard base64 (RFC 4648, with padding)."""
    var t = Int(_B64.ptr())
    var out = List[UInt8](capacity=(n + 2) // 3 * 4)
    var i = 0
    while i < n:
        var b0 = _byte(p, i)
        var b1 = _byte(p, i + 1) if i + 1 < n else 0
        var b2 = _byte(p, i + 2) if i + 2 < n else 0
        out.append(UInt8(_byte(t, b0 >> 2)))
        out.append(UInt8(_byte(t, ((b0 & 3) << 4) | (b1 >> 4))))
        out.append(UInt8(_byte(t, ((b1 & 15) << 2) | (b2 >> 6))) if i + 1 < n else byte["="]())
        out.append(UInt8(_byte(t, b2 & 63)) if i + 2 < n else byte["="]())
        i += 3
    return String(unsafe_from_utf8=Span(out))


def accept_value(key: StringSpan) -> String:
    """Sec-WebSocket-Accept for a client's Sec-WebSocket-Key."""
    var s = String(key, _GUID)
    var d = sha1(Int(s.unsafe_ptr()), s.byte_length())
    _ = s
    var b = base64(Int(d.unsafe_ptr()), len(d))
    _ = d^
    return b^


def _b64_char(b: Int) -> Bool:
    return (
        (b >= ord("A") and b <= ord("Z"))
        or (b >= ord("a") and b <= ord("z"))
        or (b >= ord("0") and b <= ord("9"))
        or b == ord("+")
        or b == ord("/")
    )


def _key_ok(key: StringSpan) -> Bool:
    """A Sec-WebSocket-Key: 16 bytes in base64 (24 characters, `==`)."""
    if key.byte_length() != 24:
        return False
    var p = Int(key.unsafe_ptr())
    for i in range(22):
        if not _b64_char(_byte(p, i)):
            return False
    return _byte(p, 22) == ord("=") and _byte(p, 23) == ord("=")


def has_token(value: StringSpan, token: StringSpan) -> Bool:
    """Whether a comma-separated field value lists `token` (ASCII case
    ignored; spaces and tabs around elements allowed)."""
    var p = Int(value.unsafe_ptr())
    var n = value.byte_length()
    var i = 0
    while i <= n:
        var j = i
        while j < n and _byte(p, j) != ord(","):
            j += 1
        var a = i
        var b = j
        while a < b and (_byte(p, a) == ord(" ") or _byte(p, a) == ord("\t")):
            a += 1
        while b > a and (_byte(p, b - 1) == ord(" ") or _byte(p, b - 1) == ord("\t")):
            b -= 1
        if eq_ignore_case(p + a, b - a, token):
            return True
        i = j + 1
    return False


def _fields_have(req: Request, name: StringSpan, token: StringSpan) -> Bool:
    """Whether any field `name` lists `token`."""
    for i in range(req.header_count()):
        var nm = req.header_name(i)
        if eq_ignore_case(Int(nm.unsafe_ptr()), nm.byte_length(), name) and has_token(req.header_value(i), token):
            return True
    return False


def is_upgrade(req: Request) -> Bool:
    """A GET asking for a WebSocket (Upgrade: websocket, Connection:
    upgrade) over HTTP/1.1. The rest of the handshake is checked when the
    handler accepts."""
    var m = req.method()
    return (
        not req.is_http2()
        and req.version_minor() == 1
        and eq_ignore_case(Int(m.unsafe_ptr()), m.byte_length(), "GET")
        and _fields_have(req, "upgrade", "websocket")
        and _fields_have(req, "connection", "upgrade")
    )


def _tchar(b: Int) -> Bool:
    """A token character (RFC 9110, 5.6.2)."""
    if (b >= ord("a") and b <= ord("z")) or (b >= ord("A") and b <= ord("Z")) or (b >= ord("0") and b <= ord("9")):
        return True
    for t in "!#$%&'*+-.^_`|~".as_bytes():
        if b == Int(t):
            return True
    return False


def _token_ok(p: Int, n: Int) -> Bool:
    if n <= 0:
        return False
    for i in range(n):
        if not _tchar(_byte(p, i)):
            return False
    return True


def _same_bytes(a: Int, an: Int, b: Int, bn: Int) -> Bool:
    if an != bn:
        return False
    for i in range(an):
        if _byte(a, i) != _byte(b, i):
            return False
    return True


def _field_count(req: Request, name: StringSpan) -> Int:
    var n = 0
    for i in range(req.header_count()):
        var nm = req.header_name(i)
        if eq_ignore_case(Int(nm.unsafe_ptr()), nm.byte_length(), name):
            n += 1
    return n


def _protocols(req: Request, found: Int, fn_len: Int, mut offered: List[Int]) -> Bool:
    """Collect the offered subprotocols (address, length) into `offered`.
    False for an invalid offer: an element that isn't a token, a repeated
    one, or more than _MAX_PROTOCOLS. With `fn_len` > 0, `found` names a
    protocol to look for instead, and the result says whether it was
    offered (case matters: subprotocols are compared exactly)."""
    for i in range(req.header_count()):
        var nm = req.header_name(i)
        if not eq_ignore_case(Int(nm.unsafe_ptr()), nm.byte_length(), "sec-websocket-protocol"):
            continue
        var v = req.header_value(i)
        var p = Int(v.unsafe_ptr())
        var n = v.byte_length()
        var j = 0
        while j <= n:
            var e = j
            while e < n and _byte(p, e) != ord(","):
                e += 1
            var a = j
            var b = e
            while a < b and (_byte(p, a) == ord(" ") or _byte(p, a) == ord("\t")):
                a += 1
            while b > a and (_byte(p, b - 1) == ord(" ") or _byte(p, b - 1) == ord("\t")):
                b -= 1
            if fn_len > 0:
                if _same_bytes(p + a, b - a, found, fn_len):
                    return True
            else:
                if not _token_ok(p + a, b - a) or len(offered) >= 2 * _MAX_PROTOCOLS:
                    return False
                var k = 0
                while k < len(offered):
                    if _same_bytes(p + a, b - a, offered[k], offered[k + 1]):
                        return False
                    k += 2
                offered.append(p + a)
                offered.append(b - a)
            j = e + 1
    return fn_len <= 0


def _check(c: ConnPtr, req: Request) -> Int:
    """0 if the request is a valid opening handshake, else the status to
    answer: 426 for another protocol version, 400 otherwise (also for a
    repeated key or version field, or an invalid subprotocol offer)."""
    if not is_upgrade(req) or not c[].body_done:
        return 400
    if _field_count(req, "sec-websocket-version") != 1:
        return 400 if _field_count(req, "sec-websocket-version") > 1 else 426
    var v = req.header("sec-websocket-version")
    if not eq_ignore_case(Int(v.unsafe_ptr()), v.byte_length(), "13"):
        return 426
    if _field_count(req, "sec-websocket-key") != 1 or not _key_ok(req.header("sec-websocket-key")):
        return 400
    var offered = List[Int]()
    if not _protocols(req, 0, 0, offered):
        return 400
    return 0


def _refuse(c: ConnPtr, code: Int):
    """Answer the handshake with `code` (sent when the handler returns)."""
    c[].status = code
    if code == 426:
        c[].resp_headers.append_str("Sec-WebSocket-Version: 13\r\n")
    c[].resp_headers.append_str("Content-Type: text/plain\r\n")
    c[].resp_body.clear()
    c[].resp_body.append_int(code)
    c[].resp_body.append_byte(byte[" "]())
    c[].resp_body.append_str(reason_phrase(code))
    c[].resp_body.append_str("\n")


def close_code_ok(code: Int) -> Bool:
    """A status code a close frame may carry (RFC 6455, 7.4; IANA's
    registry): 1000-1003, 1007-1014 and 3000-4999."""
    return (code >= 1000 and code <= 1003) or (code >= 1007 and code <= 1014) or (code >= 3000 and code <= 4999)


# --------------------------------------------------------------------------
# Per-connection state (allocated when the handler accepts)
# --------------------------------------------------------------------------


struct _Ws(Movable):
    var msg: ByteBuf
    """The message being joined; once `receive` returns, the message."""
    var ctl: ByteBuf
    """The control frame being read (at most 125 bytes)."""
    var reason: ByteBuf
    """The peer's close reason."""
    var opcode: Int
    """WS_TEXT or WS_BINARY while a message is incomplete, else 0."""
    var in_frame: Bool
    """A frame's header was read; `f_left` payload bytes are to come."""
    var f_op: Int
    var f_fin: Bool
    var f_left: Int
    var f_seen: Int
    """Payload bytes of the frame already unmasked (the mask's phase)."""
    var mask: Int
    """The frame's masking key, first byte lowest."""
    var max_message: Int
    var close_sent: Bool
    var close_received: Bool
    var peer_code: Int
    """The peer's close code: 1005 for a close without one, 1006 for none
    at all, 0 while open."""
    var failed: Int
    """The code the core failed the connection with (1002, 1007, 1009)."""
    var broken: Bool
    """The connection itself failed (reset, EOF, a send error or timeout)."""
    var ended: Bool
    """`receive` reported the end; later calls return ERR_CLOSED."""
    var send_deadline: Int
    var close_deadline: Int
    var msg_deadline: Int
    """When the message (or frame) under way must be complete, or 0 between
    messages."""
    var fragments: Int
    """Frames of the message under way."""
    var proto: ByteBuf
    """The subprotocol `accept` chose."""

    def __init__(out self, max_message: Int):
        self.msg = ByteBuf(4096)
        self.ctl = ByteBuf(128)
        self.reason = ByteBuf(128)
        self.opcode = 0
        self.in_frame = False
        self.f_op = 0
        self.f_fin = False
        self.f_left = 0
        self.f_seen = 0
        self.mask = 0
        self.max_message = max_message
        self.close_sent = False
        self.close_received = False
        self.peer_code = 0
        self.failed = 0
        self.broken = False
        self.ended = False
        self.send_deadline = 0
        self.close_deadline = 0
        self.msg_deadline = 0
        self.fragments = 0
        self.proto = ByteBuf(32)


comptime _WsPtr = Pointer[_Ws, MutUntrackedOrigin]


@always_inline
def _ws(c: ConnPtr) -> _WsPtr:
    return _WsPtr(unsafe_from_address=c[].ws)


def ws_free(c: ConnPtr):
    """The request is over: drop its WebSocket state."""
    if c[].ws == 0:
        return
    var w = _ws(c)
    w.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=w).unsafe_with_layout(Layout[_Ws].single()))
    c[].ws = 0


# --------------------------------------------------------------------------
# Frames
# --------------------------------------------------------------------------


def _frame(c: ConnPtr, op: Int, data: Int, n: Int):
    """Queue an unmasked, unfragmented frame. Frames go into `stream_out`
    whole and in order, so one appended while another is half sent can't
    interleave with it."""
    var o = Pointer(to=c[].stream_out)
    o[].append_byte(UInt8(0x80 | op))
    if n < 126:
        o[].append_byte(UInt8(n))
    elif n < 65536:
        o[].append_byte(126)
        o[].append_byte(UInt8(n >> 8))
        o[].append_byte(UInt8(n & 0xFF))
    else:
        o[].append_byte(127)
        for i in range(8):
            o[].append_byte(UInt8((n >> (56 - 8 * i)) & 0xFF))
    if n > 0:
        o[].append(data, n)


def _queue_close(c: ConnPtr, w: _WsPtr, code: Int, reason: Int, n: Int):
    """Queue our close frame (code, then up to 123 bytes of reason)."""
    var o = Pointer(to=c[].stream_out)
    o[].append_byte(UInt8(0x80 | _OP_CLOSE))
    o[].append_byte(UInt8(2 + n))
    o[].append_byte(UInt8(code >> 8))
    o[].append_byte(UInt8(code & 0xFF))
    if n > 0:
        o[].append(reason, n)
    w[].close_sent = True


def _try_flush(c: ConnPtr, w: _WsPtr):
    """Send what is queued without waiting (control frames the reader
    queued while no sender is active). What doesn't fit stays queued for
    the next send, receive or the closing handshake."""
    while c[].stream_out.readable() > 0:
        var n = c[].tx.send(c[].src, c[].gen, c[].tx_state, c[].stream_out.read_ptr(), c[].stream_out.readable())
        if n > 0:
            c[].stream_out.consume(n)
        elif n == 0 or n == WANT_WRITE or n == WANT_READ:
            return
        else:
            w[].broken = True
            c[].stream_out.clear()
            return


def _fail(c: ConnPtr, w: _WsPtr, code: Int) -> Int:
    """The peer broke the protocol: close with `code` (RFC 6455, 7.1.7)."""
    if w[].failed == 0:
        w[].failed = code
    if not w[].close_sent:
        _queue_close(c, w, code, 0, 0)
    return ERR_TOO_LARGE if code == 1009 else ERR_MALFORMED


@always_inline
def _xor8(addr: Int, key: UInt64):
    """XOR the eight bytes at `addr` (any alignment) with `key`."""
    var w = UInt64(0)
    var wp = Int(Pointer(to=w))
    unsafe_memcpy(
        dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=wp),
        src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
        count=8,
    )
    w ^= key
    unsafe_memcpy(
        dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=addr),
        src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=wp),
        count=8,
    )
    _ = w  # read through an Int address: keep it alive to here (envelope rule 8)


def _unmask(p: Int, n: Int, mask: Int, phase: Int):
    """XOR `n` bytes at `p` with the masking key (first byte lowest),
    starting `phase` bytes into it: eight at a time, then the rest one by
    one. The key word assumes a little-endian machine (ARM64, x86-64)."""
    var b = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p)
    var i = 0
    if n >= 8:
        var rot = UInt32(8 * (phase & 3))
        var m = UInt32(mask & 0xFFFFFFFF)
        var k = m if rot == 0 else (m >> rot) | (m << (32 - rot))
        var key = UInt64(k) | (UInt64(k) << 32)
        while i + 8 <= n:
            _xor8(p + i, key)
            i += 8
    while i < n:
        b[unsafe_offset=i] ^= UInt8((mask >> (8 * ((phase + i) & 3))) & 0xFF)
        i += 1


def _control(c: ConnPtr, w: _WsPtr, discard: Bool) -> Int:
    """A control frame was read whole: 0, or ERR_CLOSED for a close."""
    var op = w[].f_op
    if op == _OP_PING:
        if not discard and not w[].close_sent:
            _frame(c, _OP_PONG, w[].ctl.read_ptr(), w[].ctl.readable())
        return 0
    if op == _OP_PONG:
        return 0
    var p = w[].ctl.read_ptr()
    var n = w[].ctl.readable()
    if n == 1:
        return _fail(c, w, 1002)
    var code = 1005
    if n >= 2:
        code = (_byte(p, 0) << 8) | _byte(p, 1)
        if not close_code_ok(code):
            return _fail(c, w, 1002)
        if not utf8_valid(p + 2, n - 2):
            return _fail(c, w, 1007)
    w[].peer_code = code
    w[].reason.clear()
    if n > 2:
        w[].reason.append(p + 2, n - 2)
    w[].close_received = True
    if not w[].close_sent:
        if n >= 2:
            _queue_close(c, w, code, 0, 0)  # echo the code (RFC 6455, 5.5.1)
        else:
            _frame(c, _OP_CLOSE, 0, 0)
            w[].close_sent = True
    return ERR_CLOSED


def _compact(c: ConnPtr):
    """Move undecoded bytes down to the end of the request head, whose
    views stay valid for the whole session."""
    var hl = c[].head.head_len
    var gap = c[].raw_pos - hl
    if gap <= 0:
        return
    var base = c[].inbuf.ptr()
    var n = c[].inbuf.end - c[].raw_pos
    if n > 0:
        unsafe_memmove(
            dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=base + hl),
            src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=base + c[].raw_pos),
            count=n,
        )
    c[].inbuf.end -= gap
    c[].raw_pos = hl


def _take(c: ConnPtr, w: _WsPtr, discard: Bool) -> Int:
    """Decode the frames buffered after the head. Returns WS_TEXT or
    WS_BINARY when a message is complete (in `msg`), ERR_CLOSED when a
    close frame came, ERR_MALFORMED or ERR_TOO_LARGE when the peer broke
    the protocol (our close is queued), or 0 when more input is needed.
    `discard` (closing): data is dropped and pings go unanswered."""
    var base = c[].inbuf.ptr()
    var end = c[].inbuf.end
    var pos = c[].raw_pos
    var r = 0
    while True:
        if not w[].in_frame:
            var avail = end - pos
            if avail < 2:
                break
            var b0 = _byte(base, pos)
            var b1 = _byte(base, pos + 1)
            var op = b0 & 0x0F
            var fin = (b0 & 0x80) != 0
            var n7 = b1 & 0x7F
            if (b0 & 0x70) != 0 or (b1 & 0x80) == 0:
                r = _fail(c, w, 1002)  # reserved bits (no extensions), or an unmasked client frame
                break
            if op >= 8:
                if op > _OP_PONG or not fin or n7 > 125:
                    r = _fail(c, w, 1002)
                    break
            elif op > WS_BINARY or (op == 0) == (w[].opcode == 0):
                r = _fail(c, w, 1002)  # reserved opcode, or fragments out of order
                break
            var hl = 2
            if n7 == 126:
                hl = 4
            elif n7 == 127:
                hl = 10
            if avail < hl + 4:
                break
            var length = n7
            if n7 == 126:
                length = (_byte(base, pos + 2) << 8) | _byte(base, pos + 3)
            elif n7 == 127:
                if _byte(base, pos + 2) >= 0x80:
                    r = _fail(c, w, 1002)
                    break
                length = 0
                for i in range(8):
                    length = (length << 8) | _byte(base, pos + 2 + i)
            if op < 8:
                var have = w[].msg.readable() if op == 0 else 0
                if length > w[].max_message - have:
                    r = _fail(c, w, 1009)
                    break
                w[].fragments = 1 if op != 0 else w[].fragments + 1
                if w[].fragments > _MAX_FRAGMENTS:
                    r = _fail(c, w, 1008)
                    break
                if op != 0:
                    w[].msg.clear()
                    w[].opcode = op
            else:
                w[].ctl.clear()
            var k = pos + hl
            w[].mask = _byte(base, k) | (_byte(base, k + 1) << 8) | (_byte(base, k + 2) << 16) | (_byte(base, k + 3) << 24)
            pos += hl + 4
            w[].in_frame = True
            w[].f_op = op
            w[].f_fin = fin
            w[].f_left = length
            w[].f_seen = 0
        var take = min(end - pos, w[].f_left)
        if take > 0:
            if w[].f_op >= 8:
                var off = w[].ctl.end
                w[].ctl.append(base + pos, take)
                _unmask(w[].ctl.ptr() + off, take, w[].mask, w[].f_seen)
            elif not discard:
                var off = w[].msg.end
                w[].msg.append(base + pos, take)
                _unmask(w[].msg.ptr() + off, take, w[].mask, w[].f_seen)
            pos += take
            w[].f_left -= take
            w[].f_seen += take
        if w[].f_left > 0:
            break
        w[].in_frame = False
        if w[].f_op >= 8:
            r = _control(c, w, discard)
            if r != 0:
                break
            continue
        if not w[].f_fin:
            continue
        var kind = w[].opcode
        w[].opcode = 0
        if discard:
            w[].msg.clear()
            continue
        if kind == WS_TEXT and not utf8_valid(w[].msg.read_ptr(), w[].msg.readable()):
            r = _fail(c, w, 1007)
            break
        r = kind
        break
    c[].raw_pos = pos
    _compact(c)
    return r


# --------------------------------------------------------------------------
# Operation steps (synchronous; the awaitables loop step / suspend)
# --------------------------------------------------------------------------


@no_inline
def _accept_step(h: Int, g: Int, proto: Int, pn: Int, resumed: Bool) -> Int:
    var ca = _live(h, g)
    if ca == 0:
        return ERR_CLOSED
    var c = _conn(ca)
    var cx = _ctx(c[].ctx)
    if resumed:
        var x = io_wake_check(cx[].executor)
        if x != 0:
            _ws(c)[].broken = True
            c[].send_busy = False
            return x
    else:
        if c[].ws != 0:
            return 0  # already accepted
        if c[].head_out or c[].send_busy:
            return ERR_BUSY  # the response was already committed
        var bad = 400 if c[].h2_slot >= 0 or c[].h3 != 0 else _check(c, Request(h, g))
        if bad != 0:
            _refuse(c, bad)
            return ERR_MALFORMED
        if cx[].draining:
            _refuse(c, 503)
            return ERR_CLOSED
        var none = List[Int]()
        if pn > 0 and not (_token_ok(proto, pn) and _protocols(Request(h, g), proto, pn, none)):
            return ERR_MALFORMED  # not a protocol the client offered
        var mem = alloc(Layout[_Ws].single())
        mem.unsafe_ptr().unsafe_write(_Ws(cx[].config.ws_max_message))
        c[].ws = Int(mem^.unsafe_leak())
        var w = _ws(c)
        if pn > 0:
            w[].proto.append(proto, pn)
        c[].status = 101
        c[].keep_alive = False
        c[].head_out = True
        _begin_response(c, 101)
        c[].out.append_str("Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ")
        c[].out.append_str(accept_value(Request(h, g).header("sec-websocket-key")))
        c[].out.append_str("\r\n")
        if pn > 0:
            c[].out.append_str("Sec-WebSocket-Protocol: ")
            c[].out.append(proto, pn)
            c[].out.append_str("\r\n")
        c[].out.append(c[].resp_headers.read_ptr(), c[].resp_headers.readable())
        c[].out.append_str("\r\n")
        c[].stream_out.clear()
        c[].stream_out.append(c[].out.read_ptr(), c[].out.readable())
        c[].out.clear()
        w[].send_deadline = _now_ns(c) + cx[].config.write_timeout_ms * 1_000_000
    c[].deadline = _ws(c)[].send_deadline
    var r = _send_buf(c, Pointer(to=c[].stream_out).unsafe_origin_cast[MutUntrackedOrigin]())
    if r == IO_PENDING:
        c[].send_busy = True
        return r
    c[].send_busy = False
    if r == 1:
        return 0
    _ws(c)[].broken = True
    return ERR_CLOSED


@no_inline
def _receive_step(h: Int, g: Int, resumed: Bool) -> Int:
    var ca = _live(h, g)
    if ca == 0:
        return ERR_CLOSED
    var c = _conn(ca)
    if c[].ws == 0:
        return ERR_CLOSED  # not accepted
    var w = _ws(c)
    if resumed:
        var x = io_wake_check(_ctx(c[].ctx)[].executor)
        if x == ERR_TIMED_OUT:
            c[].read_busy = False
            w[].ended = True
            return _message_timeout(c, w)
        if x != 0:
            c[].read_busy = False
            return x
    else:
        if c[].read_busy:
            return ERR_BUSY
        if w[].opcode == 0 and not w[].in_frame:
            w[].msg.clear()  # the last message (not a message half joined)
    var r = _receive(c, w)
    c[].read_busy = r == IO_PENDING
    if r < 0 and r != IO_PENDING and r != ERR_BUSY and r != ERR_CANCELLED:
        w[].ended = True
    return r


def _receive(c: ConnPtr, w: _WsPtr) -> Int:
    while True:
        if w[].ended or w[].failed != 0 or w[].broken or w[].close_received:
            return ERR_CLOSED
        if _ctx(c[].ctx)[].draining and not w[].close_sent:
            _queue_close(c, w, 1001, 0, 0)  # going away
            if not c[].send_busy:
                _try_flush(c, w)
            return ERR_CLOSED
        var r = _take(c, w, False)
        if c[].stream_out.readable() > 0 and not c[].send_busy:
            _try_flush(c, w)  # pongs, our close
        if r != 0:
            w[].msg_deadline = 0
            return r
        # A message under way must arrive whole within ws_message_timeout_ms
        # of its first byte (control frames don't extend that); between
        # messages a WebSocket may idle indefinitely.
        if w[].in_frame or w[].opcode != 0 or c[].raw_pos < c[].inbuf.end:
            if w[].msg_deadline == 0:
                w[].msg_deadline = _now_ns(c) + _ctx(c[].ctx)[].config.ws_message_timeout_ms * 1_000_000
        else:
            w[].msg_deadline = 0
        c[].deadline = w[].msg_deadline if w[].msg_deadline > 0 else -1
        var got = _recv(c, 4096)
        if got == IO_PENDING:
            return IO_PENDING
        if got == ERR_TIMED_OUT:
            return _message_timeout(c, w)
        if got <= 0:
            if got == ERR_CANCELLED:
                return got
            w[].broken = True
            w[].peer_code = 1006
            return ERR_CLOSED


def _message_timeout(c: ConnPtr, w: _WsPtr) -> Int:
    """A message took longer than ws_message_timeout_ms: close with 1008."""
    if w[].failed == 0:
        w[].failed = 1008
    if not w[].close_sent:
        _queue_close(c, w, 1008, Int(_TIMEOUT_REASON.ptr()), _TIMEOUT_REASON.byte_length())
    if not c[].send_busy:
        _try_flush(c, w)
    return ERR_TIMED_OUT


@no_inline
def _send_step(h: Int, g: Int, op: Int, code: Int, data: Int, n: Int, resumed: Bool) -> Int:
    var ca = _live(h, g)
    if ca == 0:
        return ERR_CLOSED
    var c = _conn(ca)
    if c[].ws == 0:
        return ERR_CLOSED  # not accepted
    var w = _ws(c)
    var cx = _ctx(c[].ctx)
    if resumed:
        var x = io_wake_check(cx[].executor)
        if x != 0:
            w[].broken = True  # a frame may be half sent
            c[].send_busy = False
            return x
    else:
        if c[].send_busy:
            return ERR_BUSY
        if w[].broken:
            return ERR_CLOSED
        if op == _OP_CLOSE:
            if w[].close_sent:
                return 0
            if not close_code_ok(code) or n > 123 or not utf8_valid(data, n):
                return ERR_MALFORMED
            _queue_close(c, w, code, data, n)
        else:
            if n < 0 or n > (125 if op == _OP_PING else cx[].config.ws_max_message):
                return ERR_TOO_LARGE  # nothing sent
            if w[].close_sent:
                return ERR_CLOSED
            if cx[].draining:
                _queue_close(c, w, 1001, 0, 0)
                _try_flush(c, w)
                return ERR_CLOSED
            _frame(c, op, data, n)
            if op != _OP_PING:
                c[].resp_bytes += n
        w[].send_deadline = _now_ns(c) + cx[].config.write_timeout_ms * 1_000_000
    c[].deadline = w[].send_deadline
    var r = _send_buf(c, Pointer(to=c[].stream_out).unsafe_origin_cast[MutUntrackedOrigin]())
    if r == IO_PENDING:
        c[].send_busy = True
        return r
    c[].send_busy = False
    if r == 1:
        return 0
    w[].broken = True
    return ERR_CLOSED


# --------------------------------------------------------------------------
# The core's side: after the handler, and while draining
# --------------------------------------------------------------------------


def ws_finish(c: ConnPtr, ok: Bool):
    """The handler returned: start the closing handshake (S_WS_CLOSE), or
    close at once if the connection failed or is being cancelled."""
    var w = _ws(c)
    c[].keep_alive = False
    c[].streaming = False
    c[].resp_done = ok and w[].failed == 0 and not w[].broken
    var ex = exec_at(_ctx(c[].ctx)[].executor)
    if w[].broken or rec_at(ex[].current)[].cancel_requested:
        c[].state = S_CLOSE
        return
    if not w[].close_sent:
        _queue_close(c, w, 1000 if ok else 1011, 0, 0)
    w[].close_deadline = _now_ns(c) + _CLOSE_NS
    c[].state = S_WS_CLOSE


def ws_closing_step(c: ConnPtr) -> Int:
    """S_WS_CLOSE: send our close, then read (and drop) until the peer's
    close, its EOF or the deadline. IO_PENDING, or 0 to close the
    connection (the server closes first, RFC 6455, 7.1.1)."""
    var w = _ws(c)
    c[].deadline = w[].close_deadline
    if c[].stream_out.readable() > 0:
        var r = _send_buf(c, Pointer(to=c[].stream_out).unsafe_origin_cast[MutUntrackedOrigin]())
        if r == IO_PENDING:
            return r
        if r != 1:
            return 0
    while not (w[].close_received or w[].broken):
        if w[].failed == 0:
            _ = _take(c, w, True)
            if w[].close_received:
                return 0
        if w[].failed != 0:
            # After a protocol failure the frames can't be trusted: drop
            # input until the peer closes, so closing doesn't reset the
            # connection and lose our close frame.
            c[].inbuf.end = c[].head.head_len
            c[].raw_pos = c[].head.head_len
        var got = _recv(c, 4096)
        if got == IO_PENDING:
            return got
        if got <= 0:
            return 0
    return 0


def ws_drain(c: ConnPtr):
    """The server drains: wake a receive waiting for frames, which then
    closes with 1001. (A handler busy elsewhere notices at its next send or
    receive, or is cancelled at the grace deadline.)"""
    var src = src_at(c[].src)
    if src[].r_rec != 0:
        _ = exec_at(_ctx(c[].ctx)[].executor)[].wake(WaitToken(src[].r_rec, src[].r_gen, src[].r_seq), WAKE_NOTIFY)


# --------------------------------------------------------------------------
# The handle
# --------------------------------------------------------------------------


@fieldwise_init
struct WebSocket(TrivialRegisterPassable):
    """A request's WebSocket (`Response.websocket()`; see the module docs).
    A handle like `Request`: kept past its request, it fails safely."""

    var _h: Int
    var _g: Int

    def check(self) -> Int:
        """`accept`'s verdict on the handshake, without sending anything: 0
        for a valid upgrade; else the answer is set as `accept` sets it (a
        400 or 426, or a 503 while draining) and ERR_MALFORMED or ERR_CLOSED
        is returned. For code that decides before accepting (the ASGI
        bridge, before the application sees the request)."""
        var a = _live(self._h, self._g)
        if a == 0:
            return ERR_CLOSED
        var c = _conn(a)
        var bad = 400 if c[].h2_slot >= 0 or c[].h3 != 0 else _check(c, Request(self._h, self._g))
        if bad != 0:
            _refuse(c, bad)
            return ERR_MALFORMED
        if _ctx(c[].ctx)[].draining:
            _refuse(c, 503)
            return ERR_CLOSED
        return 0

    def offered(self, mut names: List[UInt8], mut lens: List[Int]):
        """Append the subprotocols the client offered, in order: their bytes
        back to back in `names`, a length each in `lens` (valid once `check`
        has passed)."""
        var found = List[Int]()
        if _protocols(Request(self._h, self._g), 0, 0, found):
            var k = 0
            while k < len(found):
                for i in range(found[k + 1]):
                    names.append(UInt8(_byte(found[k], i)))
                lens.append(found[k + 1])
                k += 2

    def end_code(self) -> Int:
        """How the WebSocket ended, as a close code: the peer's (1005 if its
        close carried none), the core's own when it closed first (1002,
        1007, 1008 or 1009 for what the peer sent, 1001 while the server
        drains), or 1006 if the connection ended without a close frame; 0
        while it's open."""
        var a = _live(self._h, self._g)
        if a == 0 or _conn(a)[].ws == 0:
            return 0
        var c = _conn(a)
        var w = _ws(c)
        if w[].peer_code != 0:
            return w[].peer_code
        if w[].failed != 0:
            return w[].failed
        if w[].close_sent and _ctx(c[].ctx)[].draining:
            return 1001
        if w[].broken or w[].ended:
            return 1006
        return 0

    def accept(self, protocol: StringSpan = "") -> WsOp:
        """Awaitable: send the 101 (with `protocol` as the subprotocol, if
        given). 0, ERR_MALFORMED (not a valid upgrade: a 400 or 426 was
        set; return 0 to send it), ERR_CLOSED (draining: a 503 was set),
        ERR_BUSY (the response was already committed), or a send error."""
        return WsOp(self._h, self._g, -1, 0, Int(protocol.unsafe_ptr()), protocol.byte_length())

    def receive(self) -> WsOp:
        """Awaitable: WS_TEXT or WS_BINARY with the next message, or a
        negative status (see the module docs)."""
        return WsOp(self._h, self._g, 0, 0, 0, 0)

    def message_bytes(self) -> Span[UInt8, ImmUntrackedOrigin]:
        """The last message received (until the next `receive`)."""
        var a = _live(self._h, self._g)
        if a == 0 or _conn(a)[].ws == 0:
            return _bytes(Int("".ptr()), 0)
        var w = _ws(_conn(a))
        return _bytes(w[].msg.read_ptr(), w[].msg.readable())

    def message(self) -> StringSpan[ImmUntrackedOrigin]:
        """The last message as text (empty unless it is valid UTF-8, which
        every text message is)."""
        var b = self.message_bytes()
        return _text(Int(b.unsafe_ptr()), len(b))

    def send_text(self, text: StringSpan) -> WsOp:
        """Awaitable: send a text message (one frame)."""
        return WsOp(self._h, self._g, WS_TEXT, 0, Int(text.unsafe_ptr()), text.byte_length())

    def send_binary(self, b: Span[UInt8, _]) -> WsOp:
        """Awaitable: send a binary message (one frame)."""
        return WsOp(self._h, self._g, WS_BINARY, 0, Int(b.unsafe_ptr()), len(b))

    def send_binary(self, addr: Int, n: Int) -> WsOp:
        return WsOp(self._h, self._g, WS_BINARY, 0, addr, n)

    def ping(self, payload: StringSpan = "") -> WsOp:
        """Awaitable: send a ping (`payload` at most 125 bytes, else
        ERR_TOO_LARGE). The peer's pong is dropped, like any pong."""
        return WsOp(self._h, self._g, _OP_PING, 0, Int(payload.unsafe_ptr()), payload.byte_length())

    def close(self, code: Int = 1000, reason: StringSpan = "") -> WsOp:
        """Awaitable: send a close frame (`reason` at most 123 bytes of
        UTF-8). 0 (also if a close already went out), ERR_MALFORMED for a
        code no close may carry, or a send error. Return afterwards: the
        core waits for the peer's close."""
        return WsOp(self._h, self._g, _OP_CLOSE, code, Int(reason.unsafe_ptr()), reason.byte_length())

    def close_code(self) -> Int:
        """The peer's close code once it closed: 1005 if its close carried
        none, 1006 if the connection ended without a close frame; else 0."""
        var a = _live(self._h, self._g)
        if a == 0 or _conn(a)[].ws == 0:
            return 0
        return _ws(_conn(a))[].peer_code

    def close_reason(self) -> StringSpan[ImmUntrackedOrigin]:
        var a = _live(self._h, self._g)
        if a == 0 or _conn(a)[].ws == 0:
            return _text(Int("".ptr()), 0)
        var w = _ws(_conn(a))
        return _text(w[].reason.read_ptr(), w[].reason.readable())

    def protocol(self) -> StringSpan[ImmUntrackedOrigin]:
        """The subprotocol `accept` chose, or empty."""
        var a = _live(self._h, self._g)
        if a == 0 or _conn(a)[].ws == 0:
            return _text(Int("".ptr()), 0)
        var w = _ws(_conn(a))
        return _text(w[].proto.read_ptr(), w[].proto.readable())

    def is_open(self) -> Bool:
        """Whether messages can still be sent: accepted, no close sent, and
        the connection hasn't failed."""
        var a = _live(self._h, self._g)
        if a == 0 or _conn(a)[].ws == 0:
            return False
        var w = _ws(_conn(a))
        return not (w[].close_sent or w[].broken or w[].failed != 0)

    def request(self) -> Request:
        return Request(self._h, self._g)


struct WsOp:
    """One WebSocket operation (accept, receive, a send or close). Its first
    step runs when it's made, so a send's bytes are copied while the
    caller's surely live: a temporary passed to `send_text` is destroyed
    before the await (runtime finding R3), so this must not wait for it."""

    var h: Int
    var g: Int
    var op: Int
    """-1 accept, 0 receive, else the frame's opcode."""
    var code: Int
    var data: Int
    var n: Int
    var first: Int
    """The first step's result."""

    def __init__(out self, h: Int, g: Int, op: Int, code: Int, data: Int, n: Int):
        self.h = h
        self.g = g
        self.op = op
        self.code = code
        self.data = data
        self.n = n
        self.first = _op_step(h, g, op, code, data, n, False)

    @always_inline
    def __await__(self) -> Int:
        var code = self.first
        while code == IO_PENDING:
            suspend_into(io_slot(_ctl(self.h)[].ex))
            code = _op_step(self.h, self.g, self.op, self.code, self.data, self.n, True)
        return code


@no_inline
def _op_step(h: Int, g: Int, op: Int, code: Int, data: Int, n: Int, resumed: Bool) -> Int:
    if op < 0:
        return _accept_step(h, g, data, n, resumed)
    if op == 0:
        return _receive_step(h, g, resumed)
    return _send_step(h, g, op, code, data, n, resumed)
