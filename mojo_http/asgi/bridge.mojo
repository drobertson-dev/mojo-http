"""The ASGI bridge: a Python ASGI application (FastAPI, Starlette, Django
with an ASGI handler) served by mojo-http.

    serve_asgi("main:app", "0.0.0.0", 8000, workers=4)

The HTTP side runs in mojo-http's workers as usual: HTTP/1.1 and HTTP/2,
TLS, timeouts, limits, graceful shutdown. The application runs in CPython
on asyncio event loops (uvloop if it is installed): one on the main thread,
or, on a free-threaded CPython (3.14t) where the GIL is off, one per
worker, each on its own thread, so the application runs on every core.
The two sides meet in plain memory:

1. a worker's async handler reads the whole body, copies the request into
   a `_Call` record, queues it on its event loop's `_Queue`, and waits for
   the record's `Notice`; the first record into an empty queue writes a
   byte to a pipe that loop watches;
2. the event loop takes the queued records (`take`), builds each ASGI
   scope and runs the application on it;
3. when the application has sent the whole response, `respond` copies it
   into the record and posts the notice, which wakes the worker through its
   executor's inbox; the worker sends the response.

So a worker never touches a Python object or the GIL, and Python never
touches a connection. A record is freed by whichever side lets go of it
last (a cancelled request lets go first).

What an application sees follows the ASGI 3.0 HTTP and lifespan specs
(`bridge_py.mojo`): a body up to _WHOLE_BODY, or one that's all here,
comes in one `http.request`, a larger one in pieces as the application
asks (`_asgi_reader`); a response in one message goes out whole, one with
`more_body` piece by piece, with a bounded send buffer (`_OUT_HIGH`).
A WebSocket request runs its own task (`_asgi_websocket`): mojo-http's
WebSocket support checks the handshake, frames, answers pings and closes;
the application's accept, messages and close are carried out in order,
and a reader task reads one message ahead of it. `client` is the TCP
peer, or with trusted proxy headers (`ProxyHeaders`, on for 127.0.0.1 by
default, as in uvicorn) the client `X-Forwarded-For` names, with port 0;
`scheme` is "https" over TLS, or what a trusted `X-Forwarded-Proto` says;
the worker resolves both before the request reaches Python. Fields the
server owns (Content-Length, Transfer-Encoding, Connection) are set by
mojo-http, not taken from the application. On SIGTERM or SIGINT the
server drains (10 s by default) while the event loop keeps answering, then
the lifespan shutdown runs.
"""

from std.atomic import Atomic, Ordering
from std.ffi import c_int, external_call
from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.os import getenv, setenv
from std.python import Python, PythonObject
from std.python._cpython import PyObjectPtr
from std.sys import size_of, stderr

from mojo_http.http import AccessLog, App, Endpoint, HttpServer, ProxyHeaders, Request, Response, ServerConfig
from mojo_http.http.buffer import copy_bytes
from mojo_http.http.parser import is_token, sendable_value, utf8_valid
from mojo_http.http.server import ERR_TOO_LARGE
from mojo_http.http.websocket import WS_TEXT, WebSocket, close_code_ok, is_upgrade
from mojo_http.net.tcp import LISTEN_FD_ENV, bind_unix, unbind_unix, unix_path
from mojo_http.platform.socket import set_nonblocking
from mojo_http.runtime import Status, spawn
from mojo_http.runtime.executor import DRIVE_DONE, RawTask, raw_cancel
from mojo_http.runtime.io import ERR_CANCELLED
from mojo_http.runtime.notice import Notice, post_notice, post_notice_here, rearm_notice, wait_notice

from .bridge_py import BRIDGE_SOURCE
from .processes import child_ready, is_child, supervise


# ------------------------------------------------------------ C API


comptime _BytesFrom = def(Int, Int) thin abi("C") -> PyObjectPtr
comptime _BytesPtr = def(PyObjectPtr) thin abi("C") -> Int
comptime _IncRef = def(PyObjectPtr) thin abi("C") -> None
comptime _StrFrom = def(Int, Int, Int) thin abi("C") -> PyObjectPtr
comptime _StrUtf8 = def(PyObjectPtr, Int) thin abi("C") -> Int


@fieldwise_init
struct _CApi(ImplicitlyCopyable, Movable):
    """The CPython functions each request calls, looked up once.
    (`cp.lib.call[name]` looks a symbol up by name on every call.)"""

    var bytes_from: _BytesFrom
    var bytes_ptr: _BytesPtr
    var bytes_size: _BytesPtr
    var incref: _IncRef
    var str_from: _StrFrom
    """A str from UTF-8 (valid: the WebSocket's text, checked natively)."""
    var str_utf8: _StrUtf8
    """A str's UTF-8 and its length, no copy (CPython caches it)."""

    @staticmethod
    def load() raises -> Self:
        ref cp = Python().cpython()
        # The dlopen handle of the libpython in use: its symbols are local.
        var handle = Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=Int(Pointer(to=cp.lib._handle.handle)))[]
        return Self(
            _as[_BytesFrom](_symbol(handle, "PyBytes_FromStringAndSize")),
            _as[_BytesPtr](_symbol(handle, "PyBytes_AsString")),
            _as[_BytesPtr](_symbol(handle, "PyBytes_Size")),
            _as[_IncRef](_symbol(handle, "Py_IncRef")),
            _as[_StrFrom](_symbol(handle, "PyUnicode_DecodeUTF8")),
            _as[_StrUtf8](_symbol(handle, "PyUnicode_AsUTF8AndSize")),
        )


def _symbol(handle: Int, name: StringSpan) raises -> Int:
    var c = List[UInt8](capacity=name.byte_length() + 1)
    for b in name.as_bytes():
        c.append(b)
    c.append(0)
    var addr = external_call["dlsym", Int](handle, c.unsafe_ptr())
    _ = len(c)  # `c` must outlive the call
    if addr == 0:
        raise Error(String("mojo_http.asgi: libpython has no ", name))
    return addr


def _as[T: TrivialRegisterPassable](addr: Int) -> T:
    """A function address as a C function pointer."""
    var a = addr
    var f = Pointer[T, ImmUntrackedOrigin](unsafe_from_address=Int(Pointer(to=a)))[]
    _ = a
    return f


# ------------------------------------------------------------- records


struct _Call(Movable):
    """One request on its way to the application and its response back."""

    var refs: Atomic[Int]
    """2 at first: the worker and the Python side. The last to let go frees."""
    var notice: Notice
    var head: List[UInt8]
    """The method, raw path, query, then each field's lowercased name and
    value, back to back; `offs` has an offset and a length for each."""
    var offs: List[Int]
    var body: List[UInt8]
    var version: Int
    """10, 11 or 20."""
    var status: Int
    """The response status; 0 asks the worker to abort (the application
    failed after starting the response)."""
    var fields: List[UInt8]
    var field_lens: List[Int]
    """Two per response field: name length, value length."""
    var resp_body: List[UInt8]
    var inline: Bool
    """From an inline queue: the response wakes the worker directly
    (`post_notice_here`), on the same thread."""
    var queue: Int
    """Its queue (for the C API table)."""
    var peer: Int
    """The TCP peer: IPv4 address << 16 | port (0: unknown)."""
    var fwd_client: String
    """The client a trusted proxy named (empty: none)."""
    var peer6: String
    """An IPv6 peer's address (with `peer`'s port), else empty."""
    var fwd_scheme: Int
    """The scheme a trusted proxy named: 0 (none), SCHEME_HTTP or SCHEME_HTTPS."""
    var responded: Bool
    """Python has let go: it answered (`respond`, or the last `stream`
    piece); set and read with the GIL."""
    # Streams. Python's thread and the worker's share these, under `lock`
    # (inline, one thread: the lock is never contended).
    var lock: Atomic[Int]
    var max_body: Int
    var streams_in: Bool
    """The request body comes in pieces (a large or unsized one), read by
    the reader task (`_asgi_reader`) when Python asks for the next."""
    var in_notice: Notice
    """Wakes the reader: Python wants the next piece (`read`)."""
    var in_data: List[UInt8]
    var in_ready: Bool
    """A piece (`in_data`) waits for Python..."""
    var in_more: Bool
    """...and more comes after it."""
    var in_failed: Int
    """Nonzero once reading failed: 413 past max_body, else the error."""
    var in_total: Int
    var reader_rec: Int
    var reader_gen: Int
    var streaming: Bool
    """Python sends the response in pieces (`stream`), not whole."""
    var out_queue: List[UInt8]
    """Pieces Python sent that the worker hasn't taken."""
    var out_work: List[UInt8]
    """The piece the worker is writing."""
    var out_final: Bool
    var out_unsent: Int
    """Bytes Python sent that aren't written yet: Python waits for them
    to drain past _OUT_HIGH."""
    var out_waiting: Bool
    """Python waits for out_unsent to drain to _OUT_LOW."""
    var out_failed: Bool
    """A write failed (the client left): Python's next send raises."""
    var out_started: Bool
    var out_done: Bool
    var out_abort: Bool
    """Python failed after the response started: abandon it."""
    var ev_queued: Bool
    """An event for this record is on the queue, not yet taken."""
    # WebSockets (`_asgi_websocket`), under `lock` too. The reader puts a
    # message in `in_data` (`in_kind` says which kind), or the end in
    # `end_code` and `end_reason`; Python's messages queue in `out_queue`,
    # a kind and a length each in `out_kinds`.
    var ws: Bool
    var protos: List[UInt8]
    var proto_lens: List[Int]
    """The subprotocols the client offered, back to back."""
    var max_message: Int
    var in_kind: Int
    var end_code: Int
    var end_reason: List[UInt8]
    var ws_accept: Bool
    """Python accepted (the subprotocol in `ws_proto`, fields in `fields`)..."""
    var ws_accepted: Bool
    """...and the worker sent the 101."""
    var ws_proto: List[UInt8]
    var ws_ended: Bool
    """The reader saw the end (`end_code`), or the accept failed."""
    var ws_failed: Bool
    """The application failed after accepting: close with 1011."""
    var out_kinds: List[Int]
    var work_kinds: List[Int]
    var work_at: Int
    """The next message's offset in `out_work`..."""
    var work_k: Int
    """...and its pair in `work_kinds`."""
    var close_code: Int
    """Python's close (0: none asked), with `close_reason`."""
    var close_reason: List[UInt8]
    var close_done: Bool
    var done_notice: Notice
    """The reader posts it as it exits."""

    def __init__(out self):
        self.refs = Atomic[Int](2)
        self.notice = Notice()
        self.head = List[UInt8](capacity=256)
        self.offs = List[Int](capacity=32)
        self.body = List[UInt8]()
        self.version = 11
        self.status = 500
        self.fields = List[UInt8]()
        self.field_lens = List[Int]()
        self.resp_body = List[UInt8]()
        self.inline = False
        self.queue = 0
        self.peer = 0
        self.fwd_client = String()
        self.peer6 = String()
        self.fwd_scheme = 0
        self.responded = False
        self.lock = Atomic[Int](0)
        self.max_body = 0
        self.streams_in = False
        self.in_notice = Notice()
        self.in_data = List[UInt8]()
        self.in_ready = False
        self.in_more = False
        self.in_failed = 0
        self.in_total = 0
        self.reader_rec = 0
        self.reader_gen = 0
        self.streaming = False
        self.out_queue = List[UInt8]()
        self.out_work = List[UInt8]()
        self.out_final = False
        self.out_unsent = 0
        self.out_waiting = False
        self.out_failed = False
        self.out_started = False
        self.out_done = False
        self.out_abort = False
        self.ev_queued = False
        self.ws = False
        self.protos = List[UInt8]()
        self.proto_lens = List[Int]()
        self.max_message = 0
        self.in_kind = 0
        self.end_code = 0
        self.end_reason = List[UInt8]()
        self.ws_accept = False
        self.ws_accepted = False
        self.ws_proto = List[UInt8]()
        self.ws_ended = False
        self.ws_failed = False
        self.out_kinds = List[Int]()
        self.work_kinds = List[Int]()
        self.work_at = 0
        self.work_k = 0
        self.close_code = 0
        self.close_reason = List[UInt8]()
        self.close_done = False
        self.done_notice = Notice()


comptime _CallPtr = Pointer[_Call, MutUntrackedOrigin]

comptime _GONE = 1
"""Set in a queued record's address (records are aligned): the worker let
go of that request before its response."""
comptime _EVENT = 2
"""Set in a queued record's address: a stream moved (a piece of the body
is in, the response drained or failed). The entry holds a reference."""
comptime _WHOLE_BODY = 64 * 1024
"""A body up to this long (by Content-Length), or one that's all here, is
read whole first and given to the application in one message; others
stream."""
comptime _OUT_HIGH = 64 * 1024
"""Python's send waits once this much of the response isn't written yet..."""
comptime _OUT_LOW = 16 * 1024
"""...until it's down to this."""


def _release(addr: Int):
    var c = _CallPtr(unsafe_from_address=addr)
    var before = c[].refs.load[ordering=Ordering.acquire]()
    while True:
        var expected = before
        if c[].refs.compare_exchange[
            success_ordering=Ordering.acquire_release, failure_ordering=Ordering.acquire
        ](expected, before - 1):
            break
        before = expected
    if before == 1:
        c.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=c).unsafe_with_layout(Layout[_Call].single()))


def _notice_addr(addr: Int) -> Int:
    return Int(Pointer(to=_CallPtr(unsafe_from_address=addr)[].notice))


@always_inline
def _span(addr: Int, n: Int) -> StringSpan[ImmUntrackedOrigin]:
    return StringSpan[ImmUntrackedOrigin](
        unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
            length=n,
        )
    )


def _bytes_at(addr: Int, n: Int) -> Span[UInt8, ImmUntrackedOrigin]:
    return Span[UInt8, ImmUntrackedOrigin](
        unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
        length=n,
    )


def _append(mut out: List[UInt8], addr: Int, n: Int):
    """Append `n` bytes at `addr` to `out`, in one copy."""
    if n <= 0:
        return
    var at = len(out)
    out.resize(at + n, 0)
    copy_bytes(Int(out.unsafe_ptr()) + at, addr, n)


def _put(mut buf: List[UInt8], mut offs: List[Int], s: StringSpan, lower: Bool):
    _put(buf, offs, s.as_bytes(), lower)


def _put(mut buf: List[UInt8], mut offs: List[Int], s: Span[UInt8, _], lower: Bool):
    offs.append(len(buf))
    offs.append(len(s))
    for b in s:
        buf.append(b + 32 if lower and b >= 65 and b <= 90 else b)


# --------------------------------------------------------------- bridge


struct _Queue(Movable):
    """One event loop's queue of records, and the pipe that wakes it."""

    var lock: Atomic[Int]
    var calls: List[Int]
    var read_fd: Int
    var write_fd: Int
    var inline: Bool
    """The worker runs on the event loop's thread (inline mode): the loop
    takes calls after each drive, so no pipe is written."""
    var capi: _CApi
    var proxy: Int
    """The trusted proxies (a ProxyHeaders, shared and immutable)."""
    var max_body: Int
    var max_message: Int

    def __init__(out self, read_fd: Int, write_fd: Int, inline: Bool, capi: _CApi, proxy: Int):
        self.lock = Atomic[Int](0)
        self.calls = List[Int]()
        self.read_fd = read_fd
        self.write_fd = write_fd
        self.inline = inline
        self.capi = capi
        self.proxy = proxy
        self.max_body = 0
        self.max_message = 0


comptime _QueuePtr = Pointer[_Queue, MutUntrackedOrigin]


def _queues(count: Int, inline: Bool, capi: _CApi, proxy: Int) raises -> Int:
    """`count` queues side by side, each with a nonblocking pipe."""
    var fds = List[c_int](length=2 * count, fill=0)
    for i in range(count):
        if external_call["pipe", c_int](fds.unsafe_ptr().unsafe_offset(2 * i)) != 0:
            raise Error("mojo_http.asgi: pipe failed")
        _ = set_nonblocking(fds[2 * i])
        _ = set_nonblocking(fds[2 * i + 1])
    var m = alloc(Layout[_Queue](length=count))
    for i in range(count):
        m.unsafe_ptr().unsafe_offset(i).unsafe_write(_Queue(Int(fds[2 * i]), Int(fds[2 * i + 1]), inline, capi, proxy))
    return Int(m^.unsafe_leak())


@always_inline
def _lock(mut a: Atomic[Int]):
    while True:
        var expected = 0
        if a.compare_exchange[success_ordering=Ordering.acquire, failure_ordering=Ordering.relaxed](expected, 1):
            return


@always_inline
def _unlock(mut a: Atomic[Int]):
    a.store[ordering=Ordering.release](0)


def _queue_call(queue: Int, call: Int):
    var q = _QueuePtr(unsafe_from_address=queue)
    _lock(q[].lock)
    q[].calls.append(call)
    var first = len(q[].calls) == 1
    _unlock(q[].lock)
    if first and not q[].inline:
        # A full pipe is fine: the loop has a wake pending already.
        var one = UInt8(1)
        _ = external_call["write", Int](c_int(q[].write_fd), Pointer(to=one), 1)


# ---------------------------------------------------- the worker's side


@no_inline
def _begin_call(req: Request, streams_in: Bool) -> Int:
    """Copy the request into a new record and queue it; the record. With
    `streams_in`, its body comes later, in pieces (`_asgi_reader`)."""
    var addr = _new_call(req, streams_in)
    _queue_call(_CallPtr(unsafe_from_address=addr)[].queue, addr)
    return addr


def _new_call(req: Request, streams_in: Bool) -> Int:
    var m = alloc(Layout[_Call].single())
    m.unsafe_ptr().unsafe_write(_Call())
    var addr = Int(m^.unsafe_leak())
    var c = _CallPtr(unsafe_from_address=addr)
    _put(c[].head, c[].offs, req.method(), False)
    _put(c[].head, c[].offs, req.path(), False)
    _put(c[].head, c[].offs, req.query(), False)
    for i in range(req.header_count()):
        _put(c[].head, c[].offs, req.header_name(i), True)
        _put(c[].head, c[].offs, req.header_value_bytes(i), False)  # obs-text kept
    if not streams_in:
        var body = req.body_bytes()
        _append(c[].body, Int(body.unsafe_ptr()), len(body))
    c[].streams_in = streams_in
    c[].version = 20 if req.is_http2() else (10 if req.version_minor() == 0 else 11)
    var queue = Int(req.param("*asgi").unsafe_ptr())
    var q = _QueuePtr(unsafe_from_address=queue)
    c[].inline = q[].inline
    c[].queue = queue
    c[].max_body = q[].max_body
    c[].peer = (Int(req.peer_ip()) << 16) | req.peer_port()
    if c[].peer >> 16 == 0 and c[].peer != 0:
        c[].peer6 = req.peer_host()
    ref proxy = Pointer[ProxyHeaders, ImmUntrackedOrigin](unsafe_from_address=q[].proxy)[]
    if proxy.active():
        var said = proxy.resolve(req)
        c[].fwd_client = said.client.copy()
        c[].fwd_scheme = said.scheme
    return addr


def _byte(addr: Int, i: Int) -> UInt8:
    return Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr + i)[]


def _declared_length(c: _CallPtr) -> Int:
    """The application's Content-Length: -1 if it gave none, -2 if one is
    malformed or two differ."""
    var base = Int(c[].fields.unsafe_ptr())
    var at = 0
    var n = -1
    for k in range(0, len(c[].field_lens), 2):
        var nl = c[].field_lens[k]
        var vl = c[].field_lens[k + 1]
        if nl == 14 and String(_span(base + at, nl)).lower() == "content-length":
            var v = 0
            if vl == 0 or vl > 18:
                return -2
            for i in range(vl):
                var b = _byte(base + at + nl, i)
                if b < 48 or b > 57:
                    return -2
                v = v * 10 + Int(b - 48)
            if n >= 0 and v != n:
                return -2
            n = v
        at += nl + vl
    return n


@no_inline
def _finish_call(call: Int, req: Request, res: Response) -> Bool:
    """Hand the application's response to `res`; False to abort.

    The application's Content-Length is the server's to send, but it is
    checked: a buffered body of another length is the application's error,
    a 500. A HEAD response carries it without a body (RFC 9110, 8.6); 204,
    304 and 1xx responses send none."""
    var c = _CallPtr(unsafe_from_address=call)
    if c[].status == 0:
        return False
    var declared = _declared_length(c)
    var n = len(c[].resp_body)
    var bodyless = c[].status < 200 or c[].status == 204 or c[].status == 304
    var head = req.method() == "HEAD"
    if declared == -2 or (declared >= 0 and not bodyless and not head and declared != n):
        print(
            "mojo_http: the application's response to", req.method(), req.path(),
            "has a malformed Content-Length" if declared == -2 else String(
                "declares Content-Length ", declared, " for a body of ", n, " bytes"
            ),
            "- sent a 500 instead",
            file=stderr,
        )
        res.status(500)
        res.text("Internal Server Error")
        return True
    res.status(c[].status)
    if head and declared >= 0:
        res.content_length(declared)
    var base = Int(c[].fields.unsafe_ptr())
    var at = 0
    for k in range(0, len(c[].field_lens), 2):
        var nl = c[].field_lens[k]
        var vl = c[].field_lens[k + 1]
        # Refused here: unsafe bytes, and the fields the server owns.
        res.header_bytes(_span(base + at, nl), _bytes_at(base + at + nl, vl))
        at += nl + vl
    if not (head and declared >= 0):
        res.write_bytes(Int(c[].resp_body.unsafe_ptr()), n)
    return True


@no_inline
def _end_call(call: Int, req: Request, res: Response, answered: Bool) -> Int:
    var c = _CallPtr(unsafe_from_address=call)
    _stop_reader(c)
    if not answered:
        # Cancelled: the client left, a timeout, or the stop. The event loop
        # hears of it (its receive() then says http.disconnect), and this
        # side's reference goes with the notice (`_take` lets go of it).
        _queue_call(c[].queue, call | _GONE)
        return 1
    var ok = _finish_call(call, req, res)
    _release(call)
    return 0 if ok else 1


def _stop_reader(c: _CallPtr):
    """The response is over: a reader still waiting for the body stops (it
    lets go of its reference itself)."""
    if c[].reader_rec != 0:
        raw_cancel(RawTask(c[].reader_rec, c[].reader_gen))
        c[].reader_rec = 0


comptime _IN_WHOLE = 0
comptime _IN_STREAM = 1
comptime _IN_TOO_LARGE = 2


def _input_mode(req: Request) -> Int:
    """How the body reaches the application: _IN_WHOLE (read first, one
    message) when it's all here or its Content-Length is at most
    _WHOLE_BODY; _IN_TOO_LARGE when its Content-Length is past max_body (a
    413, before the application); _IN_STREAM otherwise (pieces, and a 413
    past max_body)."""
    if req.body_complete():
        return _IN_WHOLE
    var cl = req.header("content-length")
    if cl.byte_length() == 0 or cl.byte_length() > 18:
        return _IN_STREAM
    var n = 0
    for b in cl.as_bytes():
        if b < 48 or b > 57:
            return _IN_STREAM
        n = n * 10 + Int(b - 48)
    var max_body = _QueuePtr(unsafe_from_address=Int(req.param("*asgi").unsafe_ptr()))[].max_body
    if max_body > 0 and n > max_body:
        return _IN_TOO_LARGE
    return _IN_STREAM if n > _WHOLE_BODY else _IN_WHOLE


comptime _OUT_NONE = 0
comptime _OUT_RESPOND = 1
comptime _OUT_SEND = 2
comptime _OUT_ABORT = 3


@no_inline
def _out_step(call: Int, res: Response) -> Int:
    """After a wake: what Python asked of the response. _OUT_RESPOND: the
    whole response is here (`respond`); _OUT_SEND: write `out_work` (the
    first time with the head); _OUT_NONE: nothing yet."""
    var c = _CallPtr(unsafe_from_address=call)
    _lock(c[].lock)
    if c[].out_abort:
        _unlock(c[].lock)
        return _OUT_ABORT
    var streaming = c[].streaming
    var answered = c[].responded and not streaming
    var send = False
    if streaming and not c[].out_done and len(c[].out_work) == 0 and (len(c[].out_queue) > 0 or c[].out_final):
        swap(c[].out_work, c[].out_queue)
        send = True
    var first = send and not c[].out_started
    if first:
        c[].out_started = True
    _unlock(c[].lock)
    if answered:
        return _OUT_RESPOND
    if not send:
        return _OUT_NONE
    if first:
        # The head goes with the first piece: status, fields, and a declared
        # length (the server then frames it, and checks it).
        res.status(c[].status)
        var declared = _declared_length(c)
        if declared >= 0:
            res.content_length(declared)
        var base = Int(c[].fields.unsafe_ptr())
        var at = 0
        for k in range(0, len(c[].field_lens), 2):
            var nl = c[].field_lens[k]
            var vl = c[].field_lens[k + 1]
            res.header_bytes(_span(base + at, nl), _bytes_at(base + at + nl, vl))
            at += nl + vl
    return _OUT_SEND


def _out_addr(call: Int) -> Int:
    return Int(_CallPtr(unsafe_from_address=call)[].out_work.unsafe_ptr())


def _out_len(call: Int) -> Int:
    return len(_CallPtr(unsafe_from_address=call)[].out_work)


@no_inline
def _out_sent(call: Int, code: Int) -> Bool:
    """A piece was written (`code` 0) or wasn't: account for it, tell
    Python if it waits (or must hear of the failure). True when the
    response is over: its last piece is out, or writing failed."""
    var c = _CallPtr(unsafe_from_address=call)
    _lock(c[].lock)
    c[].out_unsent -= len(c[].out_work)
    c[].out_work.clear()
    if code != 0:
        c[].out_failed = True
    var over = code != 0 or (c[].out_final and len(c[].out_queue) == 0)
    if over:
        c[].out_done = True
    var tell = code != 0 or (c[].out_waiting and c[].out_unsent <= _OUT_LOW)
    if tell:
        c[].out_waiting = False
    var queue_it = tell and _claim_event(c)
    _unlock(c[].lock)
    if queue_it:
        _queue_call(c[].queue, call | _EVENT)
    return over


def _claim_event(c: _CallPtr) -> Bool:
    """Under the lock: whether to queue an event entry (one at a time; it
    holds a reference until `_take`)."""
    if c[].ev_queued or c[].responded:
        return False
    c[].ev_queued = True
    _ = c[].refs.fetch_add[ordering=Ordering.acquire_release](1)
    return True


@no_inline
def _end_stream(call: Int, code: Int) -> Int:
    var c = _CallPtr(unsafe_from_address=call)
    _stop_reader(c)
    _release(call)
    return 0 if code == 0 else 1


__async def _asgi_endpoint(req: Request, res: Response) -> Int:
    var mode = _input_mode(req)
    if mode == _IN_TOO_LARGE:
        res.status(413)
        res.text("Content Too Large\n")
        return 0
    var streams_in = mode == _IN_STREAM
    if not streams_in:
        var got = __await req.read_body()
        if got == ERR_TOO_LARGE:
            res.status(413)
            res.text("Content Too Large\n")
            return 0
        if got < 0:
            return 1
    var call = _begin_call(req, streams_in)
    if streams_in:
        _start_reader(call, req)
    # Python's commands, each with the notice: the whole response, or the
    # next piece to write. Exits are inside the loop (docs/ASYNC-ENVELOPE.md).
    while True:
        var st = __await wait_notice(_notice_addr(call))
        if st != Status.OK:
            return _end_call(call, req, res, False)
        rearm_notice(_notice_addr(call))
        var step = _out_step(call, res)
        if step == _OUT_RESPOND:
            return _end_call(call, req, res, True)
        if step == _OUT_ABORT:
            return _end_stream(call, 1)
        if step == _OUT_SEND:
            var code = __await res.send_bytes(_out_addr(call), _out_len(call))
            if _out_sent(call, code):
                return _end_stream(call, code)


def _start_reader(call: Int, req: Request):
    var c = _CallPtr(unsafe_from_address=call)
    _ = c[].refs.fetch_add[ordering=Ordering.acquire_release](1)  # the reader's
    var h = spawn(_asgi_reader(call, req))
    c[].reader_rec = h.rec
    c[].reader_gen = h.gen
    h^.detach()


def _in_notice_addr(call: Int) -> Int:
    return Int(Pointer(to=_CallPtr(unsafe_from_address=call)[].in_notice))


@no_inline
def _reader_got(call: Int, req: Request, n: Int) -> Bool:
    """The reader's read gave `n` (bytes, 0 at the end, or an error): hand
    the piece to Python. True when there's no more to read."""
    var c = _CallPtr(unsafe_from_address=call)
    _lock(c[].lock)
    if n > 0:
        var piece = req.chunk_bytes()
        _append(c[].in_data, Int(piece.unsafe_ptr()), len(piece))
        c[].in_total += n
        if c[].max_body > 0 and c[].in_total > c[].max_body:
            c[].in_failed = 413
    elif n < 0:
        c[].in_failed = n
    c[].in_ready = True
    c[].in_more = n > 0 and c[].in_failed == 0
    var more = c[].in_more
    var queue_it = _claim_event(c)
    _unlock(c[].lock)
    if queue_it:
        _queue_call(c[].queue, call | _EVENT)
    return not more


@no_inline
def _reader_done(call: Int) -> Int:
    _release(call)
    return 0


__async def _asgi_reader(call: Int, req: Request) -> Int:
    """A streamed request body, a piece each time Python asks (`read`), so
    the client is read no faster than the application takes it. The
    response's end cancels it."""
    while True:
        var st = __await wait_notice(_in_notice_addr(call))
        if st != Status.OK:
            return _reader_done(call)
        rearm_notice(_in_notice_addr(call))
        var n = __await req.read()
        if _reader_got(call, req, n):
            return _reader_done(call)


# ------------------------------------------------------------ WebSockets


comptime _WS_IDLE = 0
comptime _WS_DENY = 1
comptime _WS_ACCEPT = 2
comptime _WS_SEND = 3
comptime _WS_CLOSE = 4
comptime _WS_DONE = 5


@no_inline
def _begin_ws_call(req: Request, ws: WebSocket) -> Int:
    """A record for a WebSocket request, queued, with its reader task
    (waiting until the accept)."""
    var addr = _new_call(req, False)
    var c = _CallPtr(unsafe_from_address=addr)
    c[].ws = True
    ws.offered(c[].protos, c[].proto_lens)
    c[].max_message = _QueuePtr(unsafe_from_address=c[].queue)[].max_message
    _ = c[].refs.fetch_add[ordering=Ordering.acquire_release](1)  # the reader's
    var h = spawn(_asgi_ws_reader(addr, ws))
    c[].reader_rec = h.rec
    c[].reader_gen = h.gen
    h^.detach()
    _queue_call(c[].queue, addr)
    return addr


@no_inline
def _ws_next(call: Int) -> Int:
    """After a wake: what to do next, in order: the accept (or the answer
    instead of one, `respond`), each message, the close, and the end
    (Python let go, the reader saw the end, or writing failed). For
    _WS_SEND the message is at `work_at` in `out_work`."""
    var c = _CallPtr(unsafe_from_address=call)
    _lock(c[].lock)
    var step = _WS_IDLE
    if not c[].ws_accepted:
        if c[].ws_ended:
            step = _WS_DONE
        elif c[].ws_accept:
            step = _WS_ACCEPT
        elif c[].responded:
            step = _WS_DENY
    elif c[].ws_ended or c[].out_failed:
        step = _WS_DONE
    else:
        if c[].work_k >= len(c[].work_kinds) and len(c[].out_kinds) > 0:
            c[].out_work.clear()
            c[].work_kinds.clear()
            swap(c[].out_work, c[].out_queue)
            swap(c[].work_kinds, c[].out_kinds)
            c[].work_at = 0
            c[].work_k = 0
        if c[].work_k < len(c[].work_kinds):
            step = _WS_SEND
        elif c[].close_code != 0 and not c[].close_done:
            step = _WS_CLOSE
        elif c[].responded:
            step = _WS_DONE
    _unlock(c[].lock)
    return step


def _ws_fields(call: Int, res: Response):
    """The application's fields for the 101 (set before `ws_accept`)."""
    var c = _CallPtr(unsafe_from_address=call)
    var base = Int(c[].fields.unsafe_ptr())
    var at = 0
    for k in range(0, len(c[].field_lens), 2):
        var nl = c[].field_lens[k]
        var vl = c[].field_lens[k + 1]
        res.header_bytes(_span(base + at, nl), _bytes_at(base + at + nl, vl))
        at += nl + vl


def _ws_proto(call: Int) -> StringSpan[ImmUntrackedOrigin]:
    var c = _CallPtr(unsafe_from_address=call)
    return _span(Int(c[].ws_proto.unsafe_ptr()), len(c[].ws_proto))


@no_inline
def _ws_accepted(call: Int, code: Int):
    """The 101 went out (`code` 0), or it didn't (the client left): then
    the WebSocket is over before it began, and Python hears so."""
    var c = _CallPtr(unsafe_from_address=call)
    if code == 0:
        _lock(c[].lock)
        c[].ws_accepted = True
        _unlock(c[].lock)
        post_notice_here(_in_notice_addr(call))  # the reader reads ahead
        return
    _ws_end_input(call, 1006, 0, 0)


def _ws_kind(call: Int) -> Int:
    var c = _CallPtr(unsafe_from_address=call)
    return c[].work_kinds[c[].work_k]


def _ws_addr(call: Int) -> Int:
    var c = _CallPtr(unsafe_from_address=call)
    return Int(c[].out_work.unsafe_ptr()) + c[].work_at


def _ws_len(call: Int) -> Int:
    var c = _CallPtr(unsafe_from_address=call)
    return c[].work_kinds[c[].work_k + 1]


@no_inline
def _ws_sent(call: Int, code: Int):
    """A message was written (`code` 0) or wasn't: account for it, and tell
    Python if it waits for the send buffer to drain, or must hear that
    sends fail from now on."""
    var c = _CallPtr(unsafe_from_address=call)
    _lock(c[].lock)
    var n = c[].work_kinds[c[].work_k + 1]
    c[].work_at += n
    c[].work_k += 2
    c[].out_unsent -= n
    if code != 0:
        c[].out_failed = True
    var tell = code != 0 or (c[].out_waiting and c[].out_unsent <= _OUT_LOW)
    if tell:
        c[].out_waiting = False
    var queue_it = tell and _claim_event(c)
    _unlock(c[].lock)
    if queue_it:
        _queue_call(c[].queue, call | _EVENT)


def _ws_reason(call: Int) -> StringSpan[ImmUntrackedOrigin]:
    var c = _CallPtr(unsafe_from_address=call)
    return _span(Int(c[].close_reason.unsafe_ptr()), len(c[].close_reason))


def _ws_close_code(call: Int) -> Int:
    return _CallPtr(unsafe_from_address=call)[].close_code


@no_inline
def _ws_closed(call: Int, code: Int):
    var c = _CallPtr(unsafe_from_address=call)
    _lock(c[].lock)
    c[].close_done = True
    if code != 0:
        c[].out_failed = True
    _unlock(c[].lock)


def _stop_ws_reader(call: Int) -> Int:
    """Stop the reader (it may be waiting for the accept, for Python, or
    for a message); the notice to await for it to have exited, so the core
    reads the connection alone afterwards (its closing handshake)."""
    var c = _CallPtr(unsafe_from_address=call)
    _stop_reader(c)
    return Int(Pointer(to=c[].done_notice))


@no_inline
def _ws_end(call: Int, req: Request, res: Response) -> Int:
    """The WebSocket request is over on this side. Before an accept, the
    answer Python gave instead goes out (`respond`: a 403 for a close, a
    500 for a failure). After one, the core finishes the closing handshake:
    a close if none went out, 1000, or 1011 if the application failed (a
    nonzero return). Later sends from Python fail."""
    var c = _CallPtr(unsafe_from_address=call)
    var code: Int
    if not c[].ws_accepted:
        if c[].responded:
            code = 0 if _finish_call(call, req, res) else 1
        else:
            code = 1  # the accept failed: the client left
    else:
        _lock(c[].lock)
        var broke = c[].out_failed and not c[].ws_ended
        code = 1 if c[].ws_failed or broke else 0
        var tell = not c[].ws_ended
        _unlock(c[].lock)
        if tell:
            _ws_end_input(call, 1006, 0, 0)  # a receive waiting in Python ends
    _release(call)
    return code


__async def _asgi_websocket(req: Request, res: Response) -> Int:
    """A WebSocket request. The handshake is checked first, natively (a
    400, 426 or 503 never reaches the application); then Python's accept,
    messages and close are carried out in order, one per turn of the loop,
    while the reader task reads a message ahead."""
    var ws = res.websocket()
    if ws.check() != 0:
        return 0  # the answer it set goes out
    var call = _begin_ws_call(req, ws)
    var busy = False
    while True:
        if not busy:
            var st = __await wait_notice(_notice_addr(call))
            if st != Status.OK:
                return _end_call(call, req, res, False)
            rearm_notice(_notice_addr(call))
        var step = _ws_next(call)
        busy = step != _WS_IDLE
        if step == _WS_ACCEPT:
            _ws_fields(call, res)
            var code = __await ws.accept(_ws_proto(call))
            _ws_accepted(call, code)
        elif step == _WS_SEND:
            var code: Int
            if _ws_kind(call) == WS_TEXT:
                code = __await ws.send_text(_span(_ws_addr(call), _ws_len(call)))
            else:
                code = __await ws.send_binary(_ws_addr(call), _ws_len(call))
            _ws_sent(call, code)
        elif step == _WS_CLOSE:
            var code = __await ws.close(_ws_close_code(call), _ws_reason(call))
            _ws_closed(call, code)
        elif step == _WS_DENY or step == _WS_DONE:
            _ = __await wait_notice(_stop_ws_reader(call))
            return _ws_end(call, req, res)


@no_inline
def _ws_end_input(call: Int, code: Int, reason: Int, n: Int):
    """The WebSocket's input is over (`code`, the `n`-byte `reason`): Python
    hears it as websocket.disconnect, its sends fail, and the worker
    finishes."""
    var c = _CallPtr(unsafe_from_address=call)
    _lock(c[].lock)
    c[].ws_ended = True
    c[].out_failed = True
    c[].in_ready = True
    c[].in_more = False
    c[].end_code = code
    c[].end_reason.clear()
    _append(c[].end_reason, reason, n)
    var queue_it = _claim_event(c)
    _unlock(c[].lock)
    if queue_it:
        _queue_call(c[].queue, call | _EVENT)
    post_notice_here(_notice_addr(call))


@no_inline
def _ws_got(call: Int, ws: WebSocket, kind: Int) -> Bool:
    """The reader's receive gave `kind`: a message for Python, or the end.
    True when there's no more to read."""
    if kind == ERR_CANCELLED:
        return True  # stopped by the worker
    var c = _CallPtr(unsafe_from_address=call)
    if kind < 0:
        var code = ws.end_code()
        var reason = ws.close_reason()
        _ws_end_input(call, code if code != 0 else 1006, Int(reason.unsafe_ptr()), reason.byte_length())
        return True
    var m = ws.message_bytes()
    _lock(c[].lock)
    _append(c[].in_data, Int(m.unsafe_ptr()), len(m))
    c[].in_kind = kind
    c[].in_ready = True
    c[].in_more = True
    var queue_it = _claim_event(c)
    _unlock(c[].lock)
    if queue_it:
        _queue_call(c[].queue, call | _EVENT)
    return False


@no_inline
def _ws_reader_done(call: Int) -> Int:
    post_notice_here(Int(Pointer(to=_CallPtr(unsafe_from_address=call)[].done_notice)))
    _release(call)
    return 0


__async def _asgi_ws_reader(call: Int, ws: WebSocket) -> Int:
    """A WebSocket's messages, one ahead of the application: one is read
    after the accept, and another each time Python takes one (`read`)."""
    while True:
        var st = __await wait_notice(_in_notice_addr(call))
        if st != Status.OK:
            return _ws_reader_done(call)
        rearm_notice(_in_notice_addr(call))
        var kind = __await ws.receive()
        if _ws_got(call, ws, kind):
            return _ws_reader_done(call)


struct AsgiApp(App):
    """Every request goes to the Python application (see the module docs):
    worker `w` hands its requests to event loop `w % loops`."""

    var queues: Int
    var loops: Int
    var mine: Int

    def __init__(out self, queues: Int, loops: Int):
        self.queues = queues
        self.loops = loops
        self.mine = queues

    def start(mut self, worker: Int):
        self.mine = self.queues + (worker % self.loops) * size_of[_Queue]()

    def endpoint(mut self, req: Request) -> Endpoint:
        req.add_param("*asgi", _span(self.mine, 0))
        if is_upgrade(req):
            return Endpoint.task[_asgi_websocket]()
        return Endpoint.task[_asgi_endpoint]()


# ---------------------------------------------- what Python calls (GIL held)


def _py_bytes(api: _CApi, addr: Int, n: Int) raises -> PythonObject:
    return PythonObject(from_owned=api.bytes_from(addr, n))


def _copy_bytes(api: _CApi, obj: PythonObject, mut out: List[UInt8]) raises:
    """Append a `bytes` object's contents to `out`."""
    var p = api.bytes_ptr(obj._obj_ptr)
    var n = api.bytes_size(obj._obj_ptr)
    if p == 0 or n < 0:
        raise Error("mojo_http.asgi: expected bytes")
    _append(out, p, n)


def _py_take(queue: PythonObject) raises -> PythonObject:
    """The queued requests, as tuples: (call, method, raw_path, query_string,
    headers, body, http_version, client, scheme, streams, subprotocols).
    `client` is the TCP peer's IPv4 address << 16 | port (0: unknown), an
    IPv6 peer's (host, port), or (host, 0) from a trusted proxy; `scheme` 0 (the connection's), 1 (http)
    or 2 (https); `subprotocols`, the list a WebSocket request offered, or
    None for HTTP."""
    return _take(Int(py=queue))


def _take(queue: Int) raises -> PythonObject:
    var q = _QueuePtr(unsafe_from_address=queue)
    ref api = q[].capi
    var taken = List[Int]()
    _lock(q[].lock)
    swap(taken, q[].calls)
    _unlock(q[].lock)
    var out = Python.list()
    for call in taken:
        if call & _EVENT:
            var ev = call & ~_EVENT
            var e = _event(api, ev)
            if e:
                out.append(e)
            _release(ev)
            continue
        if call & _GONE:
            # Only for a request Python hasn't answered: once it has, its
            # address may be reused.
            var gone = call & ~_GONE
            if not _CallPtr(unsafe_from_address=gone)[].responded:
                out.append(PythonObject(gone))
            _release(gone)
            continue
        var c = _CallPtr(unsafe_from_address=call)
        var base = Int(c[].head.unsafe_ptr())
        var headers = Python.list()
        for k in range(6, len(c[].offs), 4):
            headers.append(Python.tuple(
                _py_bytes(api, base + c[].offs[k], c[].offs[k + 1]),
                _py_bytes(api, base + c[].offs[k + 2], c[].offs[k + 3]),
            ))
        var version = "2" if c[].version == 20 else ("1.0" if c[].version == 10 else "1.1")
        var client = PythonObject(c[].peer)
        if c[].fwd_client.byte_length() > 0:
            client = Python.tuple(PythonObject(c[].fwd_client), 0)
        elif c[].peer6.byte_length() > 0:
            client = Python.tuple(PythonObject(c[].peer6), c[].peer & 0xFFFF)
        var protocols = PythonObject(None)
        if c[].ws:
            protocols = Python.list()
            var pb = Int(c[].protos.unsafe_ptr())
            var at = 0
            for n in c[].proto_lens:
                protocols.append(PythonObject(from_owned=api.str_from(pb + at, n, 0)))
                at += n
        out.append(Python.tuple(
            call,
            PythonObject(String(_span(base + c[].offs[0], c[].offs[1]))),
            _py_bytes(api, base + c[].offs[2], c[].offs[3]),
            _py_bytes(api, base + c[].offs[4], c[].offs[5]),
            headers,
            _py_bytes(api, Int(c[].body.unsafe_ptr()), len(c[].body)),
            PythonObject(version),
            client,
            c[].fwd_scheme,
            PythonObject(c[].streams_in),
            protocols,
        ))
    return out


def _event(api: _CApi, call: Int) raises -> PythonObject:
    """A stream's news for Python, as (call, piece, more, input_failed,
    unsent, output_failed): `piece` is a body piece's bytes, or None. None
    if Python has let go of the request. A WebSocket's (`_ws_event`) has
    seven items."""
    var c = _CallPtr(unsafe_from_address=call)
    _lock(c[].lock)
    c[].ev_queued = False
    if c[].responded:
        _unlock(c[].lock)
        return PythonObject(None)
    if c[].ws:
        return _ws_event(api, call)
    var ready = c[].in_ready
    var more = c[].in_more
    var failed = c[].in_failed
    var piece = List[UInt8]()
    if ready:
        swap(piece, c[].in_data)
        c[].in_ready = False
    var unsent = c[].out_unsent
    var out_failed = c[].out_failed
    _unlock(c[].lock)
    var data = _py_bytes(api, Int(piece.unsafe_ptr()), len(piece)) if ready else PythonObject(None)
    _ = len(piece)  # an Int address doesn't keep it alive: it must outlive the copy
    return Python.tuple(call, data, more, failed, unsent, out_failed)


def _ws_event(api: _CApi, call: Int) raises -> PythonObject:
    """A WebSocket's news, as (call, message, ended, code, reason, unsent,
    output_failed): `message` a str (text) or bytes, or None; `ended` with
    the close code and reason for websocket.disconnect. Called locked."""
    var c = _CallPtr(unsafe_from_address=call)
    var ready = c[].in_ready
    var more = c[].in_more
    var kind = c[].in_kind
    var code = c[].end_code
    var piece = List[UInt8]()
    var reason = List[UInt8]()
    if ready:
        swap(piece, c[].in_data)
        c[].in_ready = False
        if not more:
            reason = c[].end_reason.copy()
    var unsent = c[].out_unsent
    var out_failed = c[].out_failed
    _unlock(c[].lock)
    var message = PythonObject(None)
    if ready and more:
        var p = Int(piece.unsafe_ptr())
        if kind == WS_TEXT:
            message = PythonObject(from_owned=api.str_from(p, len(piece), 0))
        else:
            message = _py_bytes(api, p, len(piece))
    _ = len(piece)  # an Int address doesn't keep it alive: it must outlive the copy
    var why = PythonObject(from_owned=api.str_from(Int(reason.unsafe_ptr()), len(reason), 0))
    _ = len(reason)
    return Python.tuple(call, message, ready and not more, code, why, unsent, out_failed)


def _py_respond(call: PythonObject, status: PythonObject, headers: PythonObject, body: PythonObject) raises -> PythonObject:
    """The application's whole response: wake the worker. `headers` is a
    list of (name, value) bytes pairs; status 0 aborts."""
    var addr = Int(py=call)
    var c = _CallPtr(unsafe_from_address=addr)
    ref api = _QueuePtr(unsafe_from_address=c[].queue)[].capi
    _lock(c[].lock)
    c[].responded = True
    if c[].streaming:
        # Once the response streams, only an abort comes this way.
        c[].out_abort = True
        _unlock(c[].lock)
        _post(c, addr)
        _release(addr)
        return PythonObject(None)
    _unlock(c[].lock)
    c[].status = Int(py=status)
    for i in range(len(headers)):
        var pair = headers[i]
        var before = len(c[].fields)
        _copy_bytes(api, pair[0], c[].fields)
        var nl = len(c[].fields) - before
        _copy_bytes(api, pair[1], c[].fields)
        c[].field_lens.append(nl)
        c[].field_lens.append(len(c[].fields) - before - nl)
    _copy_bytes(api, body, c[].resp_body)
    _post(c, addr)
    _release(addr)
    return PythonObject(None)


def _field_ok(api: _CApi, name: PythonObject, value: PythonObject) raises -> Bool:
    """A response field the core sends (RFC 9110 5.5): a token, and a value
    without control bytes but HTAB, nor DEL, nor a space or tab at either
    end (Response.header's rule)."""
    var np = api.bytes_ptr(name._obj_ptr)
    var vp = api.bytes_ptr(value._obj_ptr)
    if np == 0 or vp == 0:
        raise Error("mojo_http.asgi: expected bytes")
    return is_token(np, api.bytes_size(name._obj_ptr)) and sendable_value(vp, api.bytes_size(value._obj_ptr))


def _py_fields_ok(call: PythonObject, headers: PythonObject) raises -> PythonObject:
    """The index of the first of an http.response.start's (name, value)
    bytes pairs the core would refuse, or -1: the application's send()
    raises ValueError for it."""
    var c = _CallPtr(unsafe_from_address=Int(py=call))
    ref api = _QueuePtr(unsafe_from_address=c[].queue)[].capi
    for i in range(len(headers)):
        var pair = headers[i]
        if not _field_ok(api, pair[0], pair[1]):
            return PythonObject(i)
    return PythonObject(-1)


def _post(c: _CallPtr, addr: Int):
    """Wake the request's worker task: directly inline, through its
    executor's inbox from another thread."""
    if c[].inline:
        post_notice_here(_notice_addr(addr))
    else:
        post_notice(_notice_addr(addr))


def _py_stream(call: PythonObject, status: PythonObject, headers: PythonObject, body: PythonObject,
               final: PythonObject) raises -> PythonObject:
    """A piece of a streamed response (the first one also brings `status`
    and `headers`); `final` for the last. Returns the bytes not yet written
    (Python waits past _OUT_HIGH for the event that says they drained), or
    -1 if the response failed (the client left). The last piece lets go of
    Python's reference."""
    var addr = Int(py=call)
    var c = _CallPtr(unsafe_from_address=addr)
    ref api = _QueuePtr(unsafe_from_address=c[].queue)[].capi
    var last = Bool(final)
    _lock(c[].lock)
    if c[].out_failed:
        if last:
            c[].responded = True
        _unlock(c[].lock)
        if last:
            _release(addr)
        return PythonObject(-1)
    if not c[].streaming:
        c[].status = Int(py=status)
        for i in range(len(headers)):
            var pair = headers[i]
            var before = len(c[].fields)
            _copy_bytes(api, pair[0], c[].fields)
            var nl = len(c[].fields) - before
            _copy_bytes(api, pair[1], c[].fields)
            c[].field_lens.append(nl)
            c[].field_lens.append(len(c[].fields) - before - nl)
        c[].streaming = True
    var before_body = len(c[].out_queue)
    _copy_bytes(api, body, c[].out_queue)
    c[].out_unsent += len(c[].out_queue) - before_body
    var unsent = c[].out_unsent
    if last:
        c[].out_final = True
        c[].responded = True
    elif unsent > _OUT_HIGH:
        c[].out_waiting = True
    _unlock(c[].lock)
    _post(c, addr)
    if last:
        _release(addr)
    return PythonObject(unsent)


def _py_read(call: PythonObject) raises -> PythonObject:
    """Python wants the next piece of a streamed request body: wake the
    reader."""
    var addr = Int(py=call)
    var c = _CallPtr(unsafe_from_address=addr)
    if c[].inline:
        post_notice_here(_in_notice_addr(addr))
    else:
        post_notice(_in_notice_addr(addr))
    return PythonObject(None)


def _str_bytes(api: _CApi, obj: PythonObject, mut out: List[UInt8]) raises:
    """Append a str's UTF-8 to `out`."""
    var n = 0
    var p = api.str_utf8(obj._obj_ptr, Int(Pointer(to=n)))
    if p == 0:
        raise Error("mojo_http.asgi: expected a str encodable as UTF-8")
    _append(out, p, n)


def _py_ws_accept(call: PythonObject, protocol: PythonObject, headers: PythonObject) raises -> PythonObject:
    """The application accepts the WebSocket: 0, or why not: 1, the
    subprotocol (a str) isn't one the client offered (compared
    exactly; "" for none); 2, the fields name sec-websocket-protocol (the subprotocol
    says it); 3, too late (it was answered, or the client left); 4, a field
    the core would refuse (`_field_ok`)."""
    var addr = Int(py=call)
    var c = _CallPtr(unsafe_from_address=addr)
    ref api = _QueuePtr(unsafe_from_address=c[].queue)[].capi
    _lock(c[].lock)
    var late = c[].ws_accept or c[].responded or c[].ws_ended
    _unlock(c[].lock)
    if late:
        return PythonObject(3)
    var proto = List[UInt8]()
    _str_bytes(api, protocol, proto)
    if len(proto) > 0:
        var found = False
        var pb = Int(c[].protos.unsafe_ptr())
        var at = 0
        for n in c[].proto_lens:
            if n == len(proto):
                var same = True
                for i in range(n):
                    if _byte(pb + at, i) != proto[i]:
                        same = False
                        break
                found = found or same
            at += n
        if not found:
            return PythonObject(1)
    var fields = List[UInt8]()
    var lens = List[Int]()
    for i in range(len(headers)):
        var pair = headers[i]
        if not _field_ok(api, pair[0], pair[1]):
            return PythonObject(4)
        var before = len(fields)
        _copy_bytes(api, pair[0], fields)
        var nl = len(fields) - before
        if nl == 22 and String(_span(Int(fields.unsafe_ptr()) + before, nl)).lower() == "sec-websocket-protocol":
            return PythonObject(2)
        _copy_bytes(api, pair[1], fields)
        lens.append(nl)
        lens.append(len(fields) - before - nl)
    _lock(c[].lock)
    c[].ws_proto = proto^
    c[].fields = fields^
    c[].field_lens = lens^
    c[].ws_accept = True
    _unlock(c[].lock)
    _post(c, addr)
    return PythonObject(0)


def _py_ws_send(call: PythonObject, text: PythonObject, data: PythonObject) raises -> PythonObject:
    """A message (`data`, a str if `text`, else bytes): the bytes not yet
    written (Python waits past _OUT_HIGH for the event that says they
    drained), -1 if the WebSocket closed or failed (nothing sent), -2 if
    it's larger than the server's message limit (nothing sent)."""
    var addr = Int(py=call)
    var c = _CallPtr(unsafe_from_address=addr)
    ref api = _QueuePtr(unsafe_from_address=c[].queue)[].capi
    var kind = WS_TEXT if Bool(text) else 2
    var p: Int
    var n = 0
    if kind == WS_TEXT:
        p = api.str_utf8(data._obj_ptr, Int(Pointer(to=n)))
        if p == 0:
            raise Error("mojo_http.asgi: WebSocket text must be a str encodable as UTF-8")
    else:
        p = api.bytes_ptr(data._obj_ptr)
        n = api.bytes_size(data._obj_ptr)
        if p == 0 or n < 0:
            raise Error("mojo_http.asgi: expected bytes")
    if c[].max_message > 0 and n > c[].max_message:
        return PythonObject(-2)
    _lock(c[].lock)
    if c[].out_failed or c[].close_code != 0 or c[].responded or not c[].ws_accept:
        _unlock(c[].lock)
        return PythonObject(-1)
    _append(c[].out_queue, p, n)
    c[].out_kinds.append(kind)
    c[].out_kinds.append(n)
    c[].out_unsent += n
    var unsent = c[].out_unsent
    if unsent > _OUT_HIGH:
        c[].out_waiting = True
    _unlock(c[].lock)
    _post(c, addr)
    return PythonObject(unsent)


def _py_ws_close(call: PythonObject, code: PythonObject, reason: PythonObject) raises -> PythonObject:
    """The application closes an accepted WebSocket: 0, -1 if it closed or
    failed already, -2 for a code no close frame may carry (RFC 6455, 7.4)
    or a reason past 123 bytes of UTF-8."""
    var addr = Int(py=call)
    var c = _CallPtr(unsafe_from_address=addr)
    ref api = _QueuePtr(unsafe_from_address=c[].queue)[].capi
    var close = Int(py=code)
    var why = List[UInt8]()
    _str_bytes(api, reason, why)
    if not close_code_ok(close) or len(why) > 123:
        return PythonObject(-2)
    _lock(c[].lock)
    if c[].out_failed or c[].close_code != 0 or c[].responded:
        _unlock(c[].lock)
        return PythonObject(-1)
    c[].close_code = close
    c[].close_reason = why^
    _unlock(c[].lock)
    _post(c, addr)
    return PythonObject(0)


def _py_ws_done(call: PythonObject, failed: PythonObject) raises -> PythonObject:
    """The application returned after accepting (`failed`: it raised):
    Python lets go, and the worker finishes the WebSocket (a close with
    1000, or 1011, unless one went out)."""
    var addr = Int(py=call)
    var c = _CallPtr(unsafe_from_address=addr)
    _lock(c[].lock)
    c[].responded = True
    c[].ws_failed = Bool(failed)
    _unlock(c[].lock)
    _post(c, addr)
    _release(addr)
    return PythonObject(None)


def _py_shutdown(server: PythonObject, grace_ms: PythonObject) raises -> PythonObject:
    Pointer[HttpServer, MutUntrackedOrigin](unsafe_from_address=Int(py=server))[].shutdown(Int(py=grace_ms))
    return PythonObject(None)


def _py_connections(server: PythonObject) raises -> PythonObject:
    return PythonObject(Pointer[HttpServer, MutUntrackedOrigin](unsafe_from_address=Int(py=server))[].stats().connections)


def _py_drive(server: PythonObject, queue: PythonObject) raises -> PythonObject:
    """Inline mode's turn: drive the worker, then take what it queued.
    Returns (delay, calls): `drive`'s delay, and the requests taken (None
    if none)."""
    var delay = Pointer[HttpServer, MutUntrackedOrigin](unsafe_from_address=Int(py=server))[].drive()
    var q = _QueuePtr(unsafe_from_address=Int(py=queue))
    _lock(q[].lock)
    var empty = len(q[].calls) == 0
    _unlock(q[].lock)
    if empty:
        return Python.tuple(delay, None)
    return Python.tuple(delay, _take(Int(py=queue)))


def _py_poll_fd(server: PythonObject) raises -> PythonObject:
    return PythonObject(Pointer[HttpServer, MutUntrackedOrigin](unsafe_from_address=Int(py=server))[].poll_fd())


# -------------------------------------- functions for Python, without a module
#
# Mojo 1.2's PythonModuleBuilder lays out CPython's module struct with the
# default build's object header, so it crashes on a free-threaded CPython,
# whose header is larger. A PyMethodDef has no object header and the same
# layout in both builds: these functions are made from one each
# (PyCMethod_New), and set on a plain `types.ModuleType`.

comptime _METH_VARARGS = Int32(1)
comptime _CFunction = def(PyObjectPtr, PyObjectPtr) thin abi("C") -> PyObjectPtr


@fieldwise_init
struct _MethodDef(ImplicitlyCopyable, Movable):
    """CPython's PyMethodDef."""

    var name: Int
    var meth: _CFunction
    var flags: Int32
    var doc: Int


def _cstr(s: StringSpan) -> Int:
    """A NUL-terminated copy of `s`, kept for the process's life."""
    var m = alloc(Layout[UInt8](length=s.byte_length() + 1))
    var p = m.unsafe_ptr()
    for i in range(s.byte_length()):
        p[unsafe_offset=i] = s.as_bytes()[i]
    p[unsafe_offset=s.byte_length()] = 0
    return Int(m^.unsafe_leak())


def _function(name: StringSpan, f: _CFunction) raises -> PythonObject:
    var m = alloc(Layout[_MethodDef].single())
    m.unsafe_ptr().unsafe_write(_MethodDef(_cstr(name), f, _METH_VARARGS, 0))
    var definition = Int(m^.unsafe_leak())
    ref cp = Python().cpython()
    var raw = cp.lib.call["PyCMethod_New", PyObjectPtr](definition, 0, 0, 0)
    if not raw:
        raise Error("mojo_http.asgi: PyCMethod_New failed")
    return PythonObject(from_owned=raw)


def _new_ref(var obj: PythonObject) raises -> PyObjectPtr:
    """`obj` as the new reference a C function returns."""
    ref cp = Python().cpython()
    _ = cp.lib.call["Py_IncRef", Int](obj._obj_ptr)
    return obj._obj_ptr


def _new_ref(api: _CApi, var obj: PythonObject) -> PyObjectPtr:
    api.incref(obj._obj_ptr)
    return obj._obj_ptr


def _set_error(var message: String):
    """Raise RuntimeError(message) in Python; the C function returns NULL."""
    try:
        ref cp = Python().cpython()
        var error = Python.import_module("builtins").RuntimeError
        _ = cp.lib.call["PyErr_SetString", Int](error._obj_ptr, _cstr(message))
    except:
        pass


def _c_take(module: PyObjectPtr, args: PyObjectPtr) abi("C") -> PyObjectPtr:
    try:
        var a = PythonObject(from_borrowed=args)
        var queue = a[0]
        return _new_ref(_QueuePtr(unsafe_from_address=Int(py=queue))[].capi, _py_take(queue))
    except e:
        _set_error(String(e))
        return PyObjectPtr()


def _c_stream(module: PyObjectPtr, args: PyObjectPtr) abi("C") -> PyObjectPtr:
    try:
        var a = PythonObject(from_borrowed=args)
        var call = a[0]
        var api = _QueuePtr(unsafe_from_address=_CallPtr(unsafe_from_address=Int(py=call))[].queue)[].capi
        return _new_ref(api, _py_stream(call, a[1], a[2], a[3], a[4]))
    except e:
        _set_error(String(e))
        return PyObjectPtr()


def _c_read(module: PyObjectPtr, args: PyObjectPtr) abi("C") -> PyObjectPtr:
    try:
        var a = PythonObject(from_borrowed=args)
        var call = a[0]
        var api = _QueuePtr(unsafe_from_address=_CallPtr(unsafe_from_address=Int(py=call))[].queue)[].capi
        return _new_ref(api, _py_read(call))
    except e:
        _set_error(String(e))
        return PyObjectPtr()


def _c_ws_accept(module: PyObjectPtr, args: PyObjectPtr) abi("C") -> PyObjectPtr:
    try:
        var a = PythonObject(from_borrowed=args)
        var call = a[0]
        var api = _QueuePtr(unsafe_from_address=_CallPtr(unsafe_from_address=Int(py=call))[].queue)[].capi
        return _new_ref(api, _py_ws_accept(call, a[1], a[2]))
    except e:
        _set_error(String(e))
        return PyObjectPtr()


def _c_ws_send(module: PyObjectPtr, args: PyObjectPtr) abi("C") -> PyObjectPtr:
    try:
        var a = PythonObject(from_borrowed=args)
        var call = a[0]
        var api = _QueuePtr(unsafe_from_address=_CallPtr(unsafe_from_address=Int(py=call))[].queue)[].capi
        return _new_ref(api, _py_ws_send(call, a[1], a[2]))
    except e:
        _set_error(String(e))
        return PyObjectPtr()


def _c_ws_close(module: PyObjectPtr, args: PyObjectPtr) abi("C") -> PyObjectPtr:
    try:
        var a = PythonObject(from_borrowed=args)
        var call = a[0]
        var api = _QueuePtr(unsafe_from_address=_CallPtr(unsafe_from_address=Int(py=call))[].queue)[].capi
        return _new_ref(api, _py_ws_close(call, a[1], a[2]))
    except e:
        _set_error(String(e))
        return PyObjectPtr()


def _c_ws_done(module: PyObjectPtr, args: PyObjectPtr) abi("C") -> PyObjectPtr:
    try:
        var a = PythonObject(from_borrowed=args)
        var call = a[0]
        var api = _QueuePtr(unsafe_from_address=_CallPtr(unsafe_from_address=Int(py=call))[].queue)[].capi
        return _new_ref(api, _py_ws_done(call, a[1]))
    except e:
        _set_error(String(e))
        return PyObjectPtr()


def _c_fields_ok(module: PyObjectPtr, args: PyObjectPtr) abi("C") -> PyObjectPtr:
    try:
        var a = PythonObject(from_borrowed=args)
        var call = a[0]
        var api = _QueuePtr(unsafe_from_address=_CallPtr(unsafe_from_address=Int(py=call))[].queue)[].capi
        return _new_ref(api, _py_fields_ok(call, a[1]))
    except e:
        _set_error(String(e))
        return PyObjectPtr()


def _c_ready(module: PyObjectPtr, args: PyObjectPtr) abi("C") -> PyObjectPtr:
    """Python has started the application and admitted requests: a
    supervised child says it is serving (`child_ready`)."""
    try:
        child_ready()
        return _new_ref(PythonObject(None))
    except e:
        _set_error(String(e))
        return PyObjectPtr()


def _c_respond(module: PyObjectPtr, args: PyObjectPtr) abi("C") -> PyObjectPtr:
    try:
        var a = PythonObject(from_borrowed=args)
        var call = a[0]
        var api = _QueuePtr(unsafe_from_address=_CallPtr(unsafe_from_address=Int(py=call))[].queue)[].capi
        return _new_ref(api, _py_respond(call, a[1], a[2], a[3]))
    except e:
        _set_error(String(e))
        return PyObjectPtr()


def _c_shutdown(module: PyObjectPtr, args: PyObjectPtr) abi("C") -> PyObjectPtr:
    try:
        var a = PythonObject(from_borrowed=args)
        return _new_ref(_py_shutdown(a[0], a[1]))
    except e:
        _set_error(String(e))
        return PyObjectPtr()


def _c_connections(module: PyObjectPtr, args: PyObjectPtr) abi("C") -> PyObjectPtr:
    try:
        var a = PythonObject(from_borrowed=args)
        return _new_ref(_py_connections(a[0]))
    except e:
        _set_error(String(e))
        return PyObjectPtr()


def _c_drive(module: PyObjectPtr, args: PyObjectPtr) abi("C") -> PyObjectPtr:
    try:
        var a = PythonObject(from_borrowed=args)
        var queue = a[1]
        return _new_ref(_QueuePtr(unsafe_from_address=Int(py=queue))[].capi, _py_drive(a[0], queue))
    except e:
        _set_error(String(e))
        return PyObjectPtr()


def _c_poll_fd(module: PyObjectPtr, args: PyObjectPtr) abi("C") -> PyObjectPtr:
    try:
        var a = PythonObject(from_borrowed=args)
        return _new_ref(_py_poll_fd(a[0]))
    except e:
        _set_error(String(e))
        return PyObjectPtr()


# ------------------------------------------------------------------ host


def _read_file(path: StringSpan, what: StringSpan) raises -> String:
    try:
        with open(String(path), "r") as f:
            return f.read()
    except e:
        raise Error(String("can't read the ", what, " file ", path, ": ", e))


def _start_server[A: App](
    var app: A,
    host: StringSpan,
    port: Int,
    workers: Int,
    cfg: ServerConfig,
    on_loop: Bool,
    cert_pem: StringSpan,
    key_pem: StringSpan,
) raises -> HttpServer:
    if cert_pem.byte_length() > 0:
        if on_loop:
            return HttpServer.start_driven_tls(app^, host, port, cert_pem, key_pem, cfg)
        return HttpServer.start_tls(app^, host, port, cert_pem, key_pem, workers, cfg)
    if on_loop:
        return HttpServer.start_driven(app^, host, port, cfg)
    return HttpServer.start(app^, host, port, workers, cfg)


def serve_asgi(
    app: StringSpan,
    host: StringSpan,
    port: Int,
    workers: Int = 1,
    app_dir: StringSpan = "",
    config: ServerConfig = ServerConfig.default(),
    grace_ms: Int = -1,
    loops: Int = 0,
    processes: Int = 1,
    inline: Int = -1,
    require_free_threaded: Bool = False,
    certfile: StringSpan = "",
    keyfile: StringSpan = "",
    root_path: StringSpan = "",
    proxy_headers: Bool = True,
    forwarded_allow_ips: StringSpan = "",
    access_log: Bool = False,
    loop: StringSpan = "auto",
) raises:
    """Serve the ASGI application `app` ("module:attribute", imported with
    the current directory and `app_dir` on `sys.path`) until SIGTERM or
    SIGINT, then drain for up to `grace_ms` (`config.shutdown_grace_ms`,
    10 s, unless a figure is given). `loops` is the number of
    event loops; 0 picks one per worker when the GIL is off (free-threaded
    CPython), else one. CPython comes from the environment, as for any Mojo
    program that uses Python (set `MOJO_PYTHON_LIBRARY` to choose one); the
    application's packages must be importable by it.

    With `processes` above 1, this program runs that many times over, each
    a complete server (with `workers` workers and its own CPython) on the
    same port through SO_REUSEPORT, under a supervisor that passes signals
    on (`processes.mojo`): uvicorn's `--workers`, for the GIL.

    `inline` (1) runs the HTTP side on Python's own thread, driven by its
    event loop: one worker, no thread hand-off per request, and the fastest
    use of a core (16.3k FastAPI requests a second on one Graviton core,
    against 10.7k with a worker thread and 12.1k for uvicorn). 0 gives the
    HTTP side worker threads of its own, which free-threaded CPython's
    event loops need, one each. -1, the default, is inline unless the GIL
    is off and there are several workers.

    On a free-threaded CPython, an extension module that doesn't declare it
    can run without the GIL turns it on when imported. The GIL is checked
    once the application is imported and once its lifespan startup is done;
    if it's on, a message names the modules that turned it on. With
    `require_free_threaded`, the server refuses to start instead (and on a
    CPython with a GIL, at once).

    With `certfile` and `keyfile` (PEM: the certificate chain, and its
    unencrypted key), it serves HTTPS: TLS 1.3, with HTTP/2 offered in ALPN
    unless `config.h2` is off (which also turns off cleartext HTTP/2 with
    prior knowledge). `root_path` is the path the application is mounted
    at behind a proxy, as uvicorn's `--root-path`: it starts `path` and
    `raw_path`, and is the scope's `root_path`.

    `proxy_headers` trusts `X-Forwarded-For` and `X-Forwarded-Proto` from
    the peers in `forwarded_allow_ips` (addresses and networks, or `*`;
    empty: `$FORWARDED_ALLOW_IPS`, else 127.0.0.1), as uvicorn does by
    default. `access_log` writes a line per request to standard output
    (`AccessLog`). `loop` is uvicorn's: "auto" (uvloop if it is installed),
    "asyncio" or "uvloop"."""
    if (certfile.byte_length() > 0) != (keyfile.byte_length() > 0):
        raise Error("TLS needs both a certificate file and a key file")
    var loop_kind = String(loop)
    if loop_kind != "auto" and loop_kind != "asyncio" and loop_kind != "uvloop":
        raise Error("the event loop is auto, asyncio or uvloop, not " + loop_kind)
    if root_path.byte_length() > 0 and (not root_path.startswith("/") or root_path.endswith("/")):
        raise Error("the root path must start with / and not end with one: " + String(root_path))
    var cert_pem = _read_file(certfile, "certificate") if certfile.byte_length() > 0 else String()
    var key_pem = _read_file(keyfile, "key") if keyfile.byte_length() > 0 else String()
    var allowed = String(forwarded_allow_ips)
    if allowed.byte_length() == 0:
        allowed = getenv("FORWARDED_ALLOW_IPS", "127.0.0.1")
    var proxy = ProxyHeaders(allowed) if proxy_headers else ProxyHeaders()
    if processes > 1 and not is_child():
        var upath = unix_path(host)
        if upath.byte_length() > 0:
            # A Unix-domain socket has no SO_REUSEPORT: bound once here, and
            # every process (a replacement too) inherits it.
            var fd = bind_unix(upath, 4096)
            _ = setenv(LISTEN_FD_ENV, String(Int(fd)))
            try:
                supervise(processes)
            except e:
                unbind_unix(upath)
                raise e^
            unbind_unix(upath)
            return
        supervise(processes)
        return
    var cfg = config
    if is_child():
        cfg.reuse_port = True
    var builtins = Python.import_module("builtins")
    var sys = Python.import_module("sys")
    var module = Python.import_module("types").ModuleType("_mojo_http_asgi")
    _ = builtins.setattr(module, "take", _function("take", _c_take))
    _ = builtins.setattr(module, "respond", _function("respond", _c_respond))
    _ = builtins.setattr(module, "fields_ok", _function("fields_ok", _c_fields_ok))
    _ = builtins.setattr(module, "ready", _function("ready", _c_ready))
    _ = builtins.setattr(module, "stream", _function("stream", _c_stream))
    _ = builtins.setattr(module, "read", _function("read", _c_read))
    _ = builtins.setattr(module, "ws_accept", _function("ws_accept", _c_ws_accept))
    _ = builtins.setattr(module, "ws_send", _function("ws_send", _c_ws_send))
    _ = builtins.setattr(module, "ws_close", _function("ws_close", _c_ws_close))
    _ = builtins.setattr(module, "ws_done", _function("ws_done", _c_ws_done))
    _ = builtins.setattr(module, "shutdown", _function("shutdown", _c_shutdown))
    _ = builtins.setattr(module, "connections", _function("connections", _c_connections))
    _ = builtins.setattr(module, "drive", _function("drive", _c_drive))
    _ = builtins.setattr(module, "poll_fd", _function("poll_fd", _c_poll_fd))
    sys.modules["_mojo_http_asgi"] = module
    var ns = Python.dict()
    _ = builtins.exec(PythonObject(BRIDGE_SOURCE), ns)
    var application = ns["load"](PythonObject(String(app)), PythonObject(String(app_dir)), PythonObject(require_free_threaded))

    var free_threaded = Bool(builtins.hasattr(sys, "_is_gil_enabled")) and not Bool(sys._is_gil_enabled())
    var on_loop = inline == 1 or (inline == -1 and not (free_threaded and workers > 1))
    var count = 1 if on_loop else (loops if loops > 0 else (workers if free_threaded else 1))
    count = max(1, min(count, workers))
    # Read by every worker for the life of the process, like the queues.
    var pm = alloc(Layout[ProxyHeaders].single())
    pm.unsafe_ptr().unsafe_write(proxy.copy())
    var proxy_addr = Int(pm^.unsafe_leak())
    var queues = _queues(count, on_loop, _CApi.load(), proxy_addr)
    for i in range(count):
        _QueuePtr(unsafe_from_address=queues + i * size_of[_Queue]())[].max_body = cfg.max_body
        _QueuePtr(unsafe_from_address=queues + i * size_of[_Queue]())[].max_message = cfg.ws_max_message
    var asgi = AsgiApp(queues, 1 if on_loop else count)
    var server: HttpServer
    if access_log:
        # A line at once: a quiet server's lines would otherwise wait.
        server = _start_server(AccessLog(asgi^, flush_bytes=0, proxy=proxy), host, port, workers, cfg, on_loop, cert_pem, key_pem)
    else:
        server = _start_server(asgi^, host, port, workers, cfg, on_loop, cert_pem, key_pem)
    var tls = " (TLS)" if cert_pem.byte_length() > 0 else ""
    var where = String(host) if unix_path(host).byte_length() > 0 else String(host, " port ", server.port())
    if on_loop:
        print("mojo_http listening on", where + tls, "on the event loop's thread, serving", app, flush=True)
    else:
        print(
            "mojo_http listening on", where + tls, "with", workers, "worker(s) and", count,
            "event loop(s)" + (" (free-threaded CPython)" if free_threaded else "") + ", serving", app,
            flush=True,
        )
    var options = Python.dict()
    options["scheme"] = PythonObject("https" if cert_pem.byte_length() > 0 else "http")
    options["root_path"] = PythonObject(String(root_path))
    options["loop"] = PythonObject(loop_kind)
    var handles = Python.list()
    for i in range(count):
        var q = _QueuePtr(unsafe_from_address=queues + i * size_of[_Queue]())
        handles.append(Python.tuple(queues + i * size_of[_Queue](), q[].read_fd))
    try:
        _ = ns["serve"](
            application,
            handles,
            Int(Pointer(to=server)),
            PythonObject(String(host)),
            server.port(),
            grace_ms if grace_ms >= 0 else config.shutdown_grace_ms,
            on_loop,
            options,
        )
    except e:
        # The Python side failed, usually because the application didn't
        # start (its lifespan startup failed, or the GIL check did): stop
        # the workers, which would otherwise wait for requests, and pass the
        # error on. An inline worker may not have run yet: its root task
        # starts the tasks a stop must reach, so it runs until it waits,
        # then until the stop has finished it.
        if on_loop:
            for _ in range(1000):
                if server.drive() != 0:
                    break
        server.stop()
        if on_loop:
            for _ in range(1000):
                if server.drive() == DRIVE_DONE:
                    break
        _ = server.join()
        raise e^
    _ = server.join()
    print("mojo_http: stopped", flush=True)
