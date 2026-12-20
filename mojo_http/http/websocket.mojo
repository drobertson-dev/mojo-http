"""WebSockets (RFC 6455) over HTTP/1.1, HTTP/2 (RFC 8441) and HTTP/3 (RFC
9220).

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
  until the next `receive` (which gives back the room of one over 16 KiB:
  an idle WebSocket doesn't hold its largest message). Fragments are
  joined, however many, up to `ServerConfig.ws_max_message`. A message
  must arrive whole within `ws_message_timeout_ms` of its first byte
  (control frames don't extend it); between messages a WebSocket may idle
  indefinitely.
  Pings are answered and pongs dropped; over HTTP/1.1 a ping that arrives
  while 16 KiB of output waits for the client to read it goes unanswered
  (RFC 6455, 5.5.3), so pongs nobody reads can't pile up. Otherwise a
  negative status:
  - ERR_CLOSED: the peer closed (`close_code()`, `close_reason()`; 1006 if
    the connection ended without a close frame), the server is draining
    (it sent 1001), or the connection failed;
  - ERR_MALFORMED or ERR_TOO_LARGE: the peer broke the protocol, or sent a
    message over the limit; the core closed with 1002, 1007 or 1009 (too
    large);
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
  seconds for the peer's, and closes the connection. A connection the core
  failed (1002, 1007, 1009) is not waited on: once the close frame is out
  the server ends its side, and drops what the peer still sends until the
  peer closes or a second has passed.
- **One reader and one sender** at a time (else ERR_BUSY): a second task
  may send while another receives. Each waits in a place of its own on the
  connection's source, also when both wait for room (over TLS a receive may
  have a record to write first): room wakes both, and the client's going
  away wakes both.
- **For code that decides first** (the ASGI bridge): `check()` gives
  `accept`'s verdict on the handshake without sending anything, and
  `offered()` the subprotocols offered. Once `receive` has reported the
  end, `end_code()` says how it ended: the peer's code, 1006, or the
  core's own close (1001 draining; 1002, 1007, 1008, 1009).

**Compression (permessage-deflate, RFC 7692)**, when
`ServerConfig.ws_deflate` is set: `accept` takes the first
permessage-deflate offer it can and answers it in
Sec-WebSocket-Extensions; nothing changes for the handler.
- **Negotiation.** An offer with an unknown parameter, a repeated one or
  an invalid value is declined, and the next one considered. The answer
  always says server_no_context_takeover: each message is coded on its
  own, by the worker's coder, so a WebSocket holds no compressor state.
  server_max_window_bits is honoured as offered (8 to 15: matches stay
  within it), client_no_context_takeover agreed to. client_max_window_bits
  isn't answered, so the decoder keeps the full 32 KiB window, which fits
  any client.
- **Receiving.** A message whose first frame sets RSV1 is compressed (RSV1
  on a later fragment or a control frame closes with 1002). Its payload is
  joined, up to `ws_max_message`, and decoded once whole, up to
  `ws_max_message` again: past that the decoder stops and the core closes
  with 1009, so a small payload can't make a large allocation. A payload
  that isn't valid deflate closes with 1002. Unless the client agreed to
  client_no_context_takeover, the decoder keeps the last 32 KiB of what the
  client's compressed messages decoded to, in a 64 KiB buffer.
- **Sending.** Text and binary messages are compressed (at level 1), and
  sent as they are when that doesn't make them smaller; control frames
  never are.

**Over HTTP/2 and HTTP/3** (RFC 8441, RFC 9220) the same handler serves
the WebSocket on a stream. The server's SETTINGS always offer the extended
CONNECT (SETTINGS_ENABLE_CONNECT_PROTOCOL), since any async handler may
accept, as over HTTP/1.1.
- **The request.** An extended CONNECT with `:protocol websocket` is shown
  as the GET it stands for: method GET, `:path` the target, `:authority`
  the Host; `is_websocket()` is true, a GET route takes it, and
  `is_http2()` or `is_http3()` tells the protocols apart. Another
  `:protocol` is answered 501 (RFC 9220 3), and a malformed one (no
  `:scheme` or `:path`, `:protocol` on another method) is a stream error.
- **Accepting.** `accept` answers 200 with the same fields (no
  Sec-WebSocket-Accept: no key is sent). It refuses as over HTTP/1.1 (400,
  426, 503), and with a 400 a stream the client already ended or that
  brought content before the answer. A 2xx answer made without `accept`
  becomes a 501: a 2xx would tell the client its WebSocket was accepted.
- **Frames** go in DATA both ways, within the stream's flow control. A
  send waits while 64 KiB (HTTP/2) or 256 KiB (HTTP/3) of the stream is
  unsent. The client's frames are taken as the reader decodes them, and
  not while that much of the server's output waits, so a client that sends
  pings without reading the pongs can't pile them up. An HTTP/2 stream
  stalled past `write_timeout_ms` is reset, and its sends return
  ERR_CLOSED.
- **The end.** The client's END_STREAM (FIN) without a close is the end of
  input, as TCP's (1006); a reset ends it too (ERR_CLOSED). When the
  handler returns, our close and END_STREAM (FIN) go. HTTP/2 then waits up
  to two seconds for the client's close or END_STREAM: its close with its
  side still open is answered with RST_STREAM(NO_ERROR), nothing at all
  with RST_STREAM(CANCEL) (RFC 8441 5). HTTP/3 reads and drops what the
  client still sends, until its FIN.

The response hook sees status 101 (200 over HTTP/2 and HTTP/3), the
payload bytes sent (compressed, if they were), and `complete` if the
handler returned 0 and the connection (the stream) didn't fail.
"""

from std.ffi import external_call
from std.sys import get_defined_int
from std.memory import alloc, dealloc, Layout, ThinAllocation, unsafe_memcpy, unsafe_memmove

from mojo_http.net.transport import WANT_READ, WANT_WRITE
from mojo_http.platform.clock import deadline_after
from mojo_http.runtime._coro import suspend_into
from mojo_http.runtime.executor import exec_at
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT, IO_PENDING, src_at
from mojo_http.runtime.io_wait import io_budget_yield, io_slot, io_wake_check
from mojo_http.runtime.task import WAKE_NOTIFY, WaitToken, rec_at
from mojo_http.compress import INFLATE_OK, INFLATE_TOO_LARGE
from mojo_http.h2.server import h2_ws_accept, h2_ws_input, h2_ws_out
from mojo_http.h3.server import h3_ws_accept, h3_ws_input, h3_ws_out
from .buffer import ByteBuf
from .compress import ws_deflate, ws_inflate
from .parser import eq_ignore_case, utf8_valid
from .response import reason_phrase
from .server import (
    ConnPtr,
    conn_tx,
    ERR_BUSY,
    ERR_MALFORMED,
    EXT_WEBSOCKET,
    ERR_TOO_LARGE,
    Request,
    S_CLOSE,
    S_WS_CLOSE,
    _ack_partial,
    _begin_response,
    _conn,
    _ctl,
    _ctx,
    _live,
    _now_ns,
    _recv,
    _send_buf,
)
from .handles import _bytes, _text, _view

comptime WS_TEXT = 1
"""`WebSocket.receive`: a text message (valid UTF-8)."""
comptime WS_BINARY = 2
"""`WebSocket.receive`: a binary message."""

comptime _OP_CLOSE = 8
comptime _OP_PING = 9
comptime _OP_PONG = 10
comptime _CLOSE_NS = 2_000_000_000
"""How long the core waits for the peer's close frame after its own."""
comptime _MAX_PROTOCOLS = 128
"""Subprotocols a client may offer."""
comptime _TIMEOUT_REASON = "message timeout"
comptime _GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
comptime _WINDOW = 32768
"""How far back a deflate match may reach: the decoder's dictionary."""
comptime _B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"


# --------------------------------------------------------------------------
# The handshake: SHA-1 and base64 for Sec-WebSocket-Accept, field tokens
# --------------------------------------------------------------------------
#
# SHA-1 here only derives the accept value from the client's key (RFC 6455,
# 4.2.2); it protects nothing, so it is written here rather than linking
# AWS-LC into servers that don't use TLS. Builds already linked with
# AWS-LC can select its hardware-accelerated digest for the handshake
# with -D MOJO_HTTP_AWSLC_SHA1=1. Both paths hash the key and the GUID.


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
        out.append(UInt8(_byte(t, ((b1 & 15) << 2) | (b2 >> 6))) if i + 1 < n else UInt8(ord("=")))
        out.append(UInt8(_byte(t, b2 & 63)) if i + 2 < n else UInt8(ord("=")))
        i += 3
    return String(unsafe_from_utf8=Span(out))


def accept_value(key: StringSpan) -> String:
    """Sec-WebSocket-Accept for a client's Sec-WebSocket-Key."""
    var s = String(key, _GUID)
    comptime if get_defined_int["MOJO_HTTP_AWSLC_SHA1", 0]() != 0:
        var digest = Array[UInt8, 20](fill=0)
        _ = external_call["SHA1", Int](Int(s.unsafe_ptr()), s.byte_length(), Int(digest.unsafe_ptr()))
        _ = s
        var value = base64(Int(digest.unsafe_ptr()), 20)
        _ = digest
        return value^
    else:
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
    """Whether the request asks for a WebSocket: over HTTP/1.1 a GET with
    Upgrade: websocket and Connection: upgrade; over HTTP/2 and HTTP/3 an
    extended CONNECT with :protocol websocket (RFC 8441 5, RFC 9220), which
    the request shows as the GET it stands for. The rest of the handshake
    is checked when the handler accepts."""
    var a = _live(req._h, req._g)
    if a != 0 and _tunnel(_conn(a)):
        return _conn(a)[].ext_connect == EXT_WEBSOCKET
    if a == 0 or not _conn(a)[].head.upgrade_field:
        return False  # most requests: no Upgrade field to look through the fields for
    var m = req.method()
    return (
        req.version_minor() == 1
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


@always_inline
def _tunnel(c: ConnPtr) -> Bool:
    """The request is an HTTP/2 or HTTP/3 stream's: a WebSocket there is the
    stream itself (RFC 8441, RFC 9220), its frames in DATA."""
    return c[].h2_slot >= 0 or c[].h3 != 0


def _check(c: ConnPtr, req: Request, mut key: Int) -> Int:
    """0 if the request is a valid opening handshake, else the status to
    answer: 426 for another protocol version, 400 otherwise (also for a
    repeated key or version field, or an invalid subprotocol offer). Over
    HTTP/2 and HTTP/3 the handshake is an extended CONNECT (RFC 8441 5),
    without Sec-WebSocket-Key, on a stream that stays open: one the client
    ended, or that brought content before the answer, is refused."""
    var tunnel = _tunnel(c)
    if tunnel:
        if (
            c[].ext_connect != EXT_WEBSOCKET
            or c[].body_done
            or c[].head.content_length >= 0
            or c[].inbuf.end > c[].head.head_len
            or c[].body_len > 0
            or c[].chunk_len > 0
        ):
            return 400
    elif not is_upgrade(req) or not c[].body_done:
        return 400
    # Find the mandatory singleton fields together. Remember the key's
    # index for the response. Parse offers only when one is present.
    var version = -1
    var protocols = False
    for i in range(req.header_count()):
        var name = req.header_name(i)
        var p = Int(name.unsafe_ptr())
        var n = name.byte_length()
        if eq_ignore_case(p, n, "sec-websocket-version"):
            if version >= 0:
                return 400
            version = i
        elif not tunnel and eq_ignore_case(p, n, "sec-websocket-key"):
            key = i if key == -1 else -2
        elif eq_ignore_case(p, n, "sec-websocket-protocol"):
            protocols = True
    if version < 0:
        return 426
    var v = req.header_value(version)
    if not eq_ignore_case(Int(v.unsafe_ptr()), v.byte_length(), "13"):
        return 426
    if not tunnel and (key < 0 or not _key_ok(req.header_value(key))):
        return 400
    if protocols:
        var offered = List[Int]()
        if not _protocols(req, 0, 0, offered):
            return 400
    return 0


# --------------------------------------------------------------------------
# permessage-deflate's offer (RFC 7692, 5 and 7.1)
# --------------------------------------------------------------------------


@fieldwise_init
struct DeflateOffer(ImplicitlyCopyable, TrivialRegisterPassable):
    """A permessage-deflate offer's parameters (RFC 7692, 7.1)."""

    var server_no_context_takeover: Bool
    var client_no_context_takeover: Bool
    var server_max_window_bits: Int
    """8 to 15, or 0 if not offered."""
    var client_max_window_bits: Int
    """8 to 15; 0 offered without a value; -1 not offered."""

    @staticmethod
    def none() -> Self:
        return Self(False, False, 0, -1)


@always_inline
def _ows(p: Int, n: Int, i: Int) -> Int:
    var k = i
    while k < n and (_byte(p, k) == ord(" ") or _byte(p, k) == ord("\t")):
        k += 1
    return k


@always_inline
def _token_end(p: Int, n: Int, i: Int) -> Int:
    var k = i
    while k < n and _tchar(_byte(p, k)):
        k += 1
    return k


def _is(p: Int, n: Int, name: StringSpan) -> Bool:
    """Whether the `n` bytes at `p` are `name` (exactly: extension and
    parameter names are compared as sent)."""
    return _same_bytes(p, n, Int(name.unsafe_ptr()), name.byte_length())


def _window_bits(v: List[UInt8]) -> Int:
    """A window-bits value: 8 to 15 in decimal, no leading zero; else -1."""
    if len(v) == 1 and v[0] >= UInt8(ord("8")) and v[0] <= UInt8(ord("9")):
        return Int(v[0]) - ord("0")
    if len(v) == 2 and v[0] == UInt8(ord("1")) and v[1] >= UInt8(ord("0")) and v[1] <= UInt8(ord("5")):
        return 10 + Int(v[1]) - ord("0")
    return -1


def _deflate_element(p: Int, n: Int, mut offer: DeflateOffer) -> Bool:
    """Whether the extension element in [p, p + n) is a permessage-deflate
    offer the server can take, its parameters into `offer`. Declined
    (7.1): a parameter not defined for an offer, one given twice, an
    invalid value (a window outside 8-15, a value where none belongs), or
    a malformed element."""
    var i = _ows(p, n, 0)
    var e = _token_end(p, n, i)
    if not _is(p + i, e - i, "permessage-deflate"):
        return False
    var got = DeflateOffer.none()
    var seen = 0
    i = _ows(p, n, e)
    while i < n:
        if _byte(p, i) != ord(";"):
            return False
        i = _ows(p, n, i + 1)
        var na = i
        var ne = _token_end(p, n, i)
        if ne == na:
            return False
        i = _ows(p, n, ne)
        var has_value = False
        var value = List[UInt8]()
        if i < n and _byte(p, i) == ord("="):
            has_value = True
            i = _ows(p, n, i + 1)
            if i < n and _byte(p, i) == ord('"'):
                i += 1  # a quoted-string: its value is what it holds, unescaped
                var closed = False
                while i < n:
                    var b = _byte(p, i)
                    if b == ord("\\") and i + 1 < n:
                        value.append(UInt8(_byte(p, i + 1)))
                        i += 2
                        continue
                    i += 1
                    if b == ord('"'):
                        closed = True
                        break
                    value.append(UInt8(b))
                if not closed:
                    return False
            else:
                var ve = _token_end(p, n, i)
                if ve == i:
                    return False
                for k in range(i, ve):
                    value.append(UInt8(_byte(p, k)))
                i = ve
            i = _ows(p, n, i)
        var k = -1
        if _is(p + na, ne - na, "server_no_context_takeover"):
            k = 0
        elif _is(p + na, ne - na, "client_no_context_takeover"):
            k = 1
        elif _is(p + na, ne - na, "server_max_window_bits"):
            k = 2
        elif _is(p + na, ne - na, "client_max_window_bits"):
            k = 3
        if k < 0 or (seen >> k) & 1 != 0:
            return False  # unknown, or repeated
        seen |= 1 << k
        if k == 0 or k == 1:
            if has_value:
                return False
            if k == 0:
                got.server_no_context_takeover = True
            else:
                got.client_no_context_takeover = True
        elif k == 2:
            got.server_max_window_bits = _window_bits(value) if has_value else -1
            if got.server_max_window_bits < 0:
                return False
        else:
            got.client_max_window_bits = _window_bits(value) if has_value else 0
            if got.client_max_window_bits < 0:
                return False
    offer = got
    return True


def deflate_offer(p: Int, n: Int, mut offer: DeflateOffer) -> Bool:
    """The first permessage-deflate offer the server can take among the
    extensions a Sec-WebSocket-Extensions value lists (RFC 6455, 9.1;
    commas inside a quoted-string don't separate): True, and its
    parameters in `offer`; False if there's none."""
    var i = 0
    while i <= n:
        var a = i
        var quoted = False
        while i < n:
            var b = _byte(p, i)
            if quoted:
                if b == ord("\\"):
                    i += 1
                elif b == ord('"'):
                    quoted = False
            elif b == ord('"'):
                quoted = True
            elif b == ord(","):
                break
            i += 1
        var e = min(i, n)
        if _deflate_element(p + a, e - a, offer):
            return True
        i = e + 1
    return False


def _negotiate(req: Request, mut offer: DeflateOffer) -> Bool:
    """The first permessage-deflate offer the server can take, across the
    Sec-WebSocket-Extensions fields in order."""
    for i in range(req.header_count()):
        var nm = req.header_name(i)
        if not eq_ignore_case(Int(nm.unsafe_ptr()), nm.byte_length(), "sec-websocket-extensions"):
            continue
        var v = req.header_value(i)
        if deflate_offer(Int(v.unsafe_ptr()), v.byte_length(), offer):
            return True
    return False


def _refuse(c: ConnPtr, code: Int):
    """Answer the handshake with `code` (sent when the handler returns)."""
    c[].status = code
    if code == 426:
        c[].resp_headers.append_str("Sec-WebSocket-Version: 13\r\n")
    c[].resp_headers.append_str("Content-Type: text/plain\r\n")
    c[].resp_body.clear()
    c[].resp_body.append_int(code)
    c[].resp_body.append_byte(UInt8(ord(" ")))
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
    var text_ready: Bool
    """`msg` is a complete text message already checked for UTF-8."""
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
    var flush_queued: Bool
    """A `before_poll` flush is pending for what `stream_out` holds."""
    var ended: Bool
    """`receive` reported the end; later calls return ERR_CLOSED."""
    var send_deadline: Int
    var close_deadline: Int
    var msg_deadline: Int
    """When the message (or frame) under way must be complete, or 0 between
    messages."""
    var proto: ByteBuf
    """The subprotocol `accept` chose."""
    var deflate: Bool
    """permessage-deflate was agreed: a data message's first frame may set
    RSV1 (compressed), and sends are compressed."""
    var keep_window: Bool
    """The client keeps its window between messages (it didn't offer
    client_no_context_takeover), so the decoder keeps one too, in
    `window`."""
    var send_bits: Int
    """The window our messages are coded for: the client's
    server_max_window_bits, else 15."""
    var zmsg: Bool
    """The message being joined is compressed: its payload goes to `zin`."""
    var zin: ByteBuf
    """A compressed message's payload, decoded into `msg` once whole."""
    var window: ByteBuf
    """The end of what the client's compressed messages decoded to: up to
    2 * _WINDOW bytes, the last _WINDOW the dictionary for the next."""

    def __init__(out self, max_message: Int):
        # All four from nothing: a connection that echoes short messages then
        # holds 64 bytes for them, not a page, and none for a close or a ping
        # it never gets.
        self.msg = ByteBuf(0)
        self.ctl = ByteBuf(0)
        self.reason = ByteBuf(0)
        self.opcode = 0
        self.in_frame = False
        self.text_ready = False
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
        self.flush_queued = False
        self.ended = False
        self.send_deadline = 0
        self.close_deadline = 0
        self.msg_deadline = 0
        self.proto = ByteBuf(0)
        self.deflate = False
        self.keep_window = False
        self.send_bits = 15
        self.zmsg = False
        self.zin = ByteBuf(0)
        self.window = ByteBuf(0)


comptime _WsPtr = Pointer[_Ws, MutUntrackedOrigin]


@always_inline
def _ws(c: ConnPtr) -> _WsPtr:
    return _WsPtr(unsafe_from_address=c[].ws)


def ws_held(c: ConnPtr) -> Int:
    """The bytes a connection's WebSocket holds: the message being joined, above all.
    For choosing which connections to shed when memory runs short."""
    if c[].ws == 0:
        return 0
    var w = _WsPtr(unsafe_from_address=c[].ws)
    return w[].msg.readable() + w[].ctl.readable() + w[].reason.readable() + w[].zin.readable() + w[].window.readable()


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


def _frame(c: ConnPtr, op: Int, data: Int, n: Int, compressed: Bool = False):
    """Queue an unmasked, unfragmented frame (RSV1 set if `compressed`).
    Frames go into `stream_out` whole and in order, so one appended while
    another is half sent can't interleave with it."""
    var o = Pointer(to=c[].stream_out)
    o[].append_byte(UInt8(0xC0 | op) if compressed else UInt8(0x80 | op))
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


def _frame_deflated(c: ConnPtr, w: _WsPtr, op: Int, data: Int, n: Int) -> Int:
    """Queue a data message compressed (RFC 7692, 7.2.1; RSV1 set), or as
    it is (RSV1 clear, which a message may always be) when coding doesn't
    make it smaller. The payload's length, as sent."""
    var size = 0
    var coded = ws_deflate(c, data, n, w[].send_bits, size)
    if size < n:
        _frame(c, op, coded, size, True)
        return size
    _frame(c, op, data, n)
    return n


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


comptime _DEFER_MAX = 64 * 1024
"""Over HTTP/1.1, a message sent waits (in `stream_out`) to go out with
the others its task and the worker's other tasks send before the worker
next polls (`_defer_flush`), up to this many bytes; past it, the send
writes and waits for the socket as before."""


def _defer_flush(c: ConnPtr, w: _WsPtr, h: Int, g: Int):
    """Have what `stream_out` holds written once the worker's ready tasks
    have run, before it polls: a burst's replies (pipelined messages, each
    answered in turn) go in one write rather than one each."""
    if w[].flush_queued:
        return
    w[].flush_queued = True
    exec_at(_ctx(c[].ctx)[].executor)[].before_poll(_deferred_flush, h, g)


def _deferred_flush(h: Int, g: Int):
    """`_defer_flush`'s hook: write what the socket takes now. If it takes
    only part while the handler waits to read, wake it for room as well:
    its receive writes the rest before it reads."""
    var ca = _live(h, g)
    if ca == 0:
        return
    var c = _conn(ca)
    if c[].ws == 0:
        return
    var w = _ws(c)
    w[].flush_queued = False
    if c[].send_busy or c[].stream_out.readable() == 0:
        return  # a send under way writes it all
    _try_flush(c, w)
    if c[].stream_out.readable() > 0:
        _wake_for_room(c)


def _wake_for_room(c: ConnPtr):
    """The task waiting to read (if any) is woken when the socket has room
    too: it then writes what's queued first. (Without this, what was queued
    stayed queued until the peer sent something more: a client that stopped
    reading for a moment while it was sending never got the rest.) It is
    registered as the reading side waiting for room, its own place on the
    source: the sender's place may hold another task's wait (a second
    sender, a proxy's other direction), and so does the reader's own once
    it waits for room over TLS. Only a wait still on is registered: the
    reader's place may hold one that ended at its deadline."""
    var s = src_at(c[].src)
    var t = s[].reader_waits()
    if t.rec != 0:
        s[].set_reader_room(t)


def _try_flush(c: ConnPtr, w: _WsPtr):
    """Send what is queued without waiting (control frames the reader
    queued while no sender is active). What doesn't fit stays queued for
    the next send, receive or the closing handshake. Over HTTP/2 and
    HTTP/3 it all goes to the stream at once."""
    if _tunnel(c):
        var r = h2_ws_out(Int(c), False) if c[].h2_slot >= 0 else h3_ws_out(Int(c), False)
        if r < 0:
            w[].broken = True
        return
    while c[].stream_out.readable() > 0:
        var n = conn_tx(c)[].send(c[].src, c[].gen, c[].tx_state, c[].stream_out.read_ptr(), c[].stream_out.readable())
        if n > 0:
            c[].stream_out.consume(n)
        elif n == 0 or n == WANT_WRITE or n == WANT_READ:
            return
        else:
            w[].broken = True
            c[].stream_out.clear()
            return


def _send(c: ConnPtr) -> Int:
    """Send what is queued, waiting as needed: 1 once it has gone (over
    HTTP/2 and HTTP/3: once it is on the stream, with room for more),
    IO_PENDING, or an error."""
    if c[].h2_slot >= 0:
        return h2_ws_out(Int(c), True)
    if c[].h3 != 0:
        return h3_ws_out(Int(c), True)
    return _send_buf(c, Pointer(to=c[].stream_out).unsafe_origin_cast[MutUntrackedOrigin]())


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


comptime _PONG_MAX = 16 * 1024
"""Over HTTP/1.1, pings go unanswered while this much output waits for the
peer to read."""


def _control(c: ConnPtr, w: _WsPtr, discard: Bool) -> Int:
    """A control frame was read whole: 0, or ERR_CLOSED for a close."""
    var op = w[].f_op
    if op == _OP_PING:
        # Over HTTP/1.1 a pong is queued only while little is waiting to go
        # out. A peer that sends pings and doesn't read fills the socket, and
        # then every pong would stay here, byte for byte what it sent, for as
        # long as it kept the connection. RFC 6455 5.5.3 lets a pong answer
        # only the latest ping; one that isn't read is owed nothing. (Over
        # HTTP/2 and HTTP/3 the stream's window holds the pings back instead.)
        if not discard and not w[].close_sent and (_tunnel(c) or c[].stream_out.readable() < _PONG_MAX):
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


comptime _KEEP_MAX = 16 * 1024
"""A message buffer larger than this is freed once its message is done with,
not kept for the next."""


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
            # A whole short message is already here. The first byte checks
            # FIN, RSV and opcode together. Copy into the message buffer
            # while unmasking, without setting up a partial frame.
            if (
                not discard
                and (b0 == 0x81 or b0 == 0x82)
                and b1 >= 128
                and n7 <= 125
                and avail >= 6 + n7
                and w[].opcode == 0
                and n7 <= w[].max_message
                and not w[].deflate
            ):
                var key_at = base + pos + 2
                var src = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=key_at + 4)
                var key = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=key_at)
                w[].msg.clear()
                w[].msg.reserve(n7)
                var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=w[].msg.write_ptr())
                for j in range(n7):
                    dst[unsafe_offset=j] = src[unsafe_offset=j] ^ key[unsafe_offset=j & 3]
                w[].msg.commit(n7)
                pos += 6 + n7
                if op == WS_TEXT and not utf8_valid(w[].msg.read_ptr(), n7):
                    r = _fail(c, w, 1007)
                else:
                    r = op
                break
            var rsv = b0 & 0x70
            # RSV1 marks a compressed message, on its first frame only
            # (RFC 7692, 6): never on a continuation or a control frame.
            var compressed = rsv == 0x40 and w[].deflate and (op == WS_TEXT or op == WS_BINARY)
            if (rsv != 0 and not compressed) or (b1 & 0x80) == 0:
                r = _fail(c, w, 1002)  # reserved bits, or an unmasked client frame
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
                # A compressed message's payload is held to the limit too,
                # and so is what it decodes to (`_inflate`).
                var have = 0
                if op == 0:
                    have = w[].zin.readable() if w[].zmsg else w[].msg.readable()
                if length > w[].max_message - have:
                    r = _fail(c, w, 1009)
                    break
                if op != 0:
                    w[].msg.clear()
                    w[].opcode = op
                    w[].zmsg = compressed
                    if compressed:
                        w[].zin.clear()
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
            elif not discard and w[].zmsg:
                var off = w[].zin.end
                w[].zin.append(base + pos, take)
                _unmask(w[].zin.ptr() + off, take, w[].mask, w[].f_seen)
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
            w[].zin.clear()
            continue
        if w[].zmsg:
            var code = _inflate(c, w)
            if code != 0:
                r = _fail(c, w, code)
                break
        if kind == WS_TEXT and not utf8_valid(w[].msg.read_ptr(), w[].msg.readable()):
            r = _fail(c, w, 1007)
            break
        r = kind
        break
    w[].text_ready = r == WS_TEXT
    c[].raw_pos = pos
    # A burst of messages can share a read. Leave the tail where the
    # next receive will find it instead of moving it after every message.
    # Make room before refilling. Tunnels can get DATA between receives.
    if r <= 0 or _tunnel(c) or pos == end:
        _compact(c)
    return r


def _inflate(c: ConnPtr, w: _WsPtr) -> Int:
    """A compressed message's payload is whole in `zin`: decode it into
    `msg` (RFC 7692, 7.2.2), at most `ws_max_message` bytes. 0, or the code
    to close with: 1009 for a message that decodes past the limit (the
    decoder stops there: a small payload can't make a large allocation),
    1002 for a payload that isn't valid deflate."""
    w[].msg.clear()
    var n = w[].zin.readable()
    if n == 0:
        return 0  # no blocks at all: an empty message, as zlib's decoders take it
    w[].zin.append_byte(0x00)
    w[].zin.append_byte(0x00)
    w[].zin.append_byte(0xFF)
    w[].zin.append_byte(0xFF)
    var dict = 0
    var dict_len = 0
    if w[].keep_window:
        dict_len = min(w[].window.readable(), _WINDOW)
        dict = w[].window.read_ptr() + w[].window.readable() - dict_len
    var err = ws_inflate(c, w[].zin.read_ptr(), n + 4, w[].msg, w[].max_message, dict, dict_len)
    if w[].zin.cap > _KEEP_MAX:
        w[].zin = ByteBuf(0)
    else:
        w[].zin.clear()
    if err == INFLATE_TOO_LARGE:
        return 1009
    if err != INFLATE_OK:
        return 1002
    if w[].keep_window:
        _remember(w)
    return 0


def _remember(w: _WsPtr):
    """Add the message just decoded to the window. It holds up to twice
    _WINDOW, so that the bytes still in reach move down only once per
    _WINDOW or so of messages."""
    var m = w[].msg.readable()
    var p = w[].msg.read_ptr()
    if m >= _WINDOW:
        w[].window.clear()
        w[].window.append(p + m - _WINDOW, _WINDOW)
        return
    var keep = _WINDOW - m  # earlier bytes still in reach after this message
    var have = w[].window.readable()
    if have + m > 2 * _WINDOW and have > keep:
        w[].window.consume(have - keep)
    w[].window.append(p, m)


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
        var key = -1
        var bad = _check(c, Request(h, g), key)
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
        var offer = DeflateOffer.none()
        if cx[].config.ws_deflate and _negotiate(Request(h, g), offer):
            w[].deflate = True
            w[].keep_window = not offer.client_no_context_takeover
            if offer.server_max_window_bits > 0:
                w[].send_bits = offer.server_max_window_bits
        if _tunnel(c):
            # RFC 8441 5: a 200 (no Upgrade, no Sec-WebSocket-Accept) after
            # the handler's fields, then frames in DATA on the stream.
            _answer_fields(Pointer(to=c[].resp_headers).unsafe_origin_cast[MutUntrackedOrigin](), proto, pn, w, offer)
            c[].status = 200
            c[].raw_pos = c[].head.head_len  # frames arrive behind the head
            var r = h2_ws_accept(Int(c)) if c[].h2_slot >= 0 else h3_ws_accept(Int(c))
            if r != 0:
                w[].broken = True
                return ERR_CLOSED
            return 0
        c[].status = 101
        c[].keep_alive = False
        c[].head_hook = False  # (a handshake is not a response for `on_head`)
        c[].head_out = True
        # The 101 becomes stream_out for the life of this socket. Start
        # small for the usual handshake and grow for extra fields or frames.
        if c[].out.cap == 0:
            exec_at(cx[].executor)[].io.bufs.take(c[].out, 256, reach=0)
        _begin_response(c, 101)
        c[].out.append_str("Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ")
        c[].out.append_str(accept_value(Request(h, g).header_value(key)))
        c[].out.append_str("\r\n")
        _answer_fields(Pointer(to=c[].out).unsafe_origin_cast[MutUntrackedOrigin](), proto, pn, w, offer)
        c[].out.append(c[].resp_headers.read_ptr(), c[].resp_headers.readable())
        c[].out.append_str("\r\n")
        c[].stream_out.clear()
        swap(c[].stream_out, c[].out)
        w[].send_deadline = deadline_after(_now_ns(c), cx[].write_ns)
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


def _answer_fields(dst: Pointer[ByteBuf, MutUntrackedOrigin], proto: Int, pn: Int, w: _WsPtr, offer: DeflateOffer):
    """The accept's Sec-WebSocket-Protocol and Sec-WebSocket-Extensions."""
    if pn > 0:
        dst[].append_str("Sec-WebSocket-Protocol: ")
        dst[].append(proto, pn)
        dst[].append_str("\r\n")
    if w[].deflate:
        # Our messages are each coded on their own, whatever the client
        # asked (7.1.1.1 lets the server say so unasked). Its
        # client_no_context_takeover is agreed to (the decoder then keeps no
        # window), its server_max_window_bits honoured as offered.
        # client_max_window_bits isn't answered: the decoder keeps the whole
        # 32 KiB window, which suits any client (7.2.2).
        dst[].append_str("Sec-WebSocket-Extensions: permessage-deflate; server_no_context_takeover")
        if offer.client_no_context_takeover:
            dst[].append_str("; client_no_context_takeover")
        if offer.server_max_window_bits > 0:
            dst[].append_str("; server_max_window_bits=")
            dst[].append_int(offer.server_max_window_bits)
        dst[].append_str("\r\n")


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
            # The last message (not a message half joined). A large one's room
            # goes back too: kept, a WebSocket that idles after one message at
            # the limit would hold the limit for as long as it stayed, and a
            # compressed one takes a thousandth of that to send.
            w[].text_ready = False
            if w[].msg.cap > _KEEP_MAX:
                w[].msg = ByteBuf(0)
            else:
                w[].msg.clear()
    var r = _receive(c, w, h, g)
    c[].read_busy = r == IO_PENDING
    if r < 0 and r != IO_PENDING and r != ERR_BUSY and r != ERR_CANCELLED:
        w[].ended = True
    return r


def _receive(c: ConnPtr, w: _WsPtr, h: Int, g: Int) -> Int:
    while True:
        if w[].ended or w[].failed != 0 or w[].broken or w[].close_received:
            return ERR_CLOSED
        if _ctx(c[].ctx)[].draining and not w[].close_sent:
            _queue_close(c, w, 1001, 0, 0)  # going away
            if not c[].send_busy:
                _try_flush(c, w)
            return ERR_CLOSED
        var r = 0
        if c[].raw_pos < c[].inbuf.end:
            r = _take(c, w, False)
        else:
            # Nothing to decode, but the read below still needs the room `_take`
            # leaves: a handshake that came with a body its handler read in pieces
            # can reach here with the buffer full to its end.
            _compact(c)
        if c[].stream_out.readable() > 0 and not c[].send_busy:
            if r == 0 or _tunnel(c):
                _try_flush(c, w)  # before reading again: replies, pongs, our close
            else:
                _defer_flush(c, w, h, g)  # with the rest of the burst's replies
        if r != 0:
            w[].msg_deadline = 0
            return r
        # A message under way must arrive whole within ws_message_timeout_ms
        # of its first byte (control frames don't extend that); between
        # messages a WebSocket may idle indefinitely.
        if w[].in_frame or w[].opcode != 0 or c[].raw_pos < c[].inbuf.end:
            if w[].msg_deadline == 0:
                w[].msg_deadline = deadline_after(_now_ns(c), _ctx(c[].ctx)[].ws_message_ns)
        else:
            w[].msg_deadline = 0
        c[].deadline = w[].msg_deadline if w[].msg_deadline > 0 else -1
        var got: Int
        if c[].h2_slot >= 0:
            got = h2_ws_input(Int(c), w[].msg_deadline)  # waits for DATA, never reads
        elif c[].h3 != 0:
            got = h3_ws_input(Int(c), w[].msg_deadline)
        else:
            # _compact left space behind the handshake. _recv uses the
            # whole free tail, so the bytes queued need no separate probe.
            got = _recv(c, c[].inbuf.writable())
            if got == IO_PENDING and w[].msg_deadline > 0:
                _ack_partial(c)
            if got == IO_PENDING and c[].stream_out.readable() > 0 and not c[].send_busy:
                _wake_for_room(c)  # what the socket didn't take goes once it can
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
            if w[].deflate and op != _OP_PING:
                c[].resp_bytes += _frame_deflated(c, w, op, data, n)
            else:
                _frame(c, op, data, n)
                if op != _OP_PING:
                    c[].resp_bytes += n
            if op != _OP_PING and not _tunnel(c) and c[].stream_out.readable() < _DEFER_MAX:
                _defer_flush(c, w, h, g)  # out with the others, before the worker polls
                return 0
        w[].send_deadline = deadline_after(_now_ns(c), cx[].write_ns)
    c[].deadline = w[].send_deadline
    var r = _send(c)
    if r == IO_PENDING:
        c[].send_busy = True
        return r
    c[].send_busy = False
    if r == 1:
        return 0
    w[].broken = True
    return ERR_CANCELLED if r == ERR_CANCELLED else ERR_CLOSED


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


comptime WS_LINGER = 1
"""`ws_closing_step`: the connection was failed and our close frame is out.
The server ends its side now and drops what the peer still sends until it
closes (the core's lingering close)."""


def ws_closing_step(c: ConnPtr) -> Int:
    """S_WS_CLOSE: send our close, then read (and drop) until the peer's
    close, its EOF or the deadline. IO_PENDING; 0 to close the connection
    (the server closes first, RFC 6455, 7.1.1); or WS_LINGER after a
    protocol failure. A failed connection is not waited on for the peer's
    close frame: its frames can't be trusted, and the peer is told at once,
    by the end of our side, that nothing more is coming (7.1.7). The input
    is still dropped until the peer closes, since a close with input unread
    would reset the connection and could lose our close frame."""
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
            return WS_LINGER
        var got = _recv(c, c[].inbuf.writable())
        if got == IO_PENDING:
            return got
        if got <= 0:
            return 0
    return 0


def ws_drain(c: ConnPtr):
    """The server drains: wake a receive waiting for frames, which then
    closes with 1001. (A handler busy elsewhere notices at its next send or
    receive, or is cancelled at the grace deadline.)"""
    var t = src_at(c[].src)[].reader_waits()  # for frames, or for room to write first
    if t.rec != 0:
        _ = exec_at(_ctx(c[].ctx)[].executor)[].wake(t, WAKE_NOTIFY)


# --------------------------------------------------------------------------
# The core's side over HTTP/2 and HTTP/3 (the streams' code calls these)
# --------------------------------------------------------------------------


def ws_end(ca: Int, ok: Bool):
    """An HTTP/2 or HTTP/3 WebSocket's handler returned (`ok`: it returned
    0): our close frame goes on the stream unless one went out or the
    stream failed, 1000 after a return of 0 and 1011 otherwise; the stream's
    end follows it (END_STREAM, FIN)."""
    var c = _conn(ca)
    var w = _ws(c)
    c[].streaming = False
    c[].resp_done = ok and w[].failed == 0 and not w[].broken
    if not w[].broken and not w[].close_sent:
        _queue_close(c, w, 1000 if ok else 1011, 0, 0)
    _try_flush(c, w)


def ws_open_input(ca: Int) -> Bool:
    """Whether the client may still send its close: none came, and its side
    of the stream hasn't ended."""
    var w = _ws(_conn(ca))
    return not (w[].close_received or w[].broken)


def ws_closing_input(ca: Int) -> Bool:
    """After the handler returned, while an HTTP/2 stream waits for the
    client's close: decode what came, dropping it. True once its close
    frame is in. After a protocol failure the frames can't be trusted:
    they're dropped, and the stream waits for its end (or gives up)."""
    var c = _conn(ca)
    var w = _ws(c)
    if w[].failed == 0:
        _ = _take(c, w, True)
    if w[].failed != 0:
        c[].inbuf.end = c[].head.head_len
        c[].raw_pos = c[].head.head_len
    return w[].close_received


def ws_unaccepted(c: ConnPtr):
    """An extended CONNECT for a WebSocket is answered without `accept` (by
    a handler that refused it, or one that doesn't take WebSockets): a 2xx
    would tell the client its WebSocket was accepted (RFC 9110 9.3.6), so
    it becomes a 501, as RFC 9220 answers a protocol not supported."""
    if c[].ext_connect != EXT_WEBSOCKET or c[].ws != 0 or c[].status < 200 or c[].status >= 300:
        return
    c[].resp_headers.clear()
    _refuse(c, 501)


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
        var key = -1
        var bad = _check(c, Request(self._h, self._g), key)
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
        var a = _live(self._h, self._g)
        if a == 0 or _conn(a)[].ws == 0:
            return _view(Int("".ptr()), 0)
        var w = _ws(_conn(a))
        if w[].text_ready:
            return _view(w[].msg.read_ptr(), w[].msg.readable())
        return _text(w[].msg.read_ptr(), w[].msg.readable())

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
    before the await (runtime finding R3), so this must not wait for it.
    An operation that is done at once is charged to the task's budget when
    it is awaited (`io_budget_yield`), as a read that finds its socket
    ready is: after 128 of them in one turn the task lets the others run."""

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
        # Done without waiting, it still counts against the task's budget:
        # a handler whose operations are always ready (a client sending
        # small frames faster than they are read) would otherwise never
        # give way to its worker's other connections. With the budget used
        # up the task takes a turn at the back of the queue, then goes on
        # with the result it has.
        if code != IO_PENDING and _op_ready_yield(self.h):
            suspend_into(io_slot(_ctl(self.h)[].ex))
        while code == IO_PENDING:
            suspend_into(io_slot(_ctl(self.h)[].ex))
            code = _op_step(self.h, self.g, self.op, self.code, self.data, self.n, True)
        return code


@no_inline
def _op_ready_yield(h: Int) -> Bool:
    """An operation finished at once: True when the task has used its budget
    and has been requeued (the caller then suspends, and goes on when its
    turn comes)."""
    return io_budget_yield(_ctl(h)[].ex)


@no_inline
def _op_step(h: Int, g: Int, op: Int, code: Int, data: Int, n: Int, resumed: Bool) -> Int:
    if op < 0:
        return _accept_step(h, g, data, n, resumed)
    if op == 0:
        return _receive_step(h, g, resumed)
    return _send_step(h, g, op, code, data, n, resumed)
