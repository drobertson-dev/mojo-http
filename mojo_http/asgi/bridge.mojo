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
(`bridge_py.mojo`): `http.request` delivers the whole body at once, a
response is sent when its last body message arrives (buffered, not
streamed), and WebSocket scopes aren't offered yet. `client` is the TCP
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
from std.memory import alloc, dealloc, Layout, ThinAllocation, unsafe_memcpy
from std.os import getenv
from std.python import Python, PythonObject
from std.python._cpython import PyObjectPtr
from std.sys import size_of, stderr

from mojo_http.http import AccessLog, App, Endpoint, HttpServer, ProxyHeaders, Request, Response, ServerConfig
from mojo_http.http.server import ERR_TOO_LARGE
from mojo_http.platform.socket import set_nonblocking
from mojo_http.runtime import Status
from mojo_http.runtime.executor import DRIVE_DONE
from mojo_http.runtime.notice import Notice, post_notice, post_notice_here, wait_notice

from .bridge_py import BRIDGE_SOURCE
from .processes import is_child, supervise


# ------------------------------------------------------------ C API


comptime _BytesFrom = def(Int, Int) thin abi("C") -> PyObjectPtr
comptime _BytesPtr = def(PyObjectPtr) thin abi("C") -> Int
comptime _IncRef = def(PyObjectPtr) thin abi("C") -> None


@fieldwise_init
struct _CApi(ImplicitlyCopyable, Movable):
    """The CPython functions each request calls, looked up once.
    (`cp.lib.call[name]` looks a symbol up by name on every call.)"""

    var bytes_from: _BytesFrom
    var bytes_ptr: _BytesPtr
    var bytes_size: _BytesPtr
    var incref: _IncRef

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
    var fwd_scheme: Int
    """The scheme a trusted proxy named: 0 (none), SCHEME_HTTP or SCHEME_HTTPS."""
    var responded: Bool
    """Python has answered (`respond`); set and read with the GIL."""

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
        self.fwd_scheme = 0
        self.responded = False


comptime _CallPtr = Pointer[_Call, MutUntrackedOrigin]

comptime _GONE = 1
"""Set in a queued record's address (records are aligned): the worker let
go of that request before its response."""


def _release(addr: Int):
    var c = _CallPtr(unsafe_from_address=addr)
    var before = c[].refs.load[ordering=Ordering.ACQUIRE]()
    while True:
        var expected = before
        if c[].refs.compare_exchange[
            success_ordering=Ordering.ACQUIRE_RELEASE, failure_ordering=Ordering.ACQUIRE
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


def _append(mut out: List[UInt8], addr: Int, n: Int):
    """Append `n` bytes at `addr` to `out`, in one copy."""
    if n <= 0:
        return
    var at = len(out)
    out.resize(at + n, 0)
    unsafe_memcpy(
        dest=out.unsafe_ptr().unsafe_offset(at),
        src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr),
        count=n,
    )


def _put(mut buf: List[UInt8], mut offs: List[Int], s: StringSpan, lower: Bool):
    offs.append(len(buf))
    offs.append(s.byte_length())
    for b in s.as_bytes():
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

    def __init__(out self, read_fd: Int, write_fd: Int, inline: Bool, capi: _CApi, proxy: Int):
        self.lock = Atomic[Int](0)
        self.calls = List[Int]()
        self.read_fd = read_fd
        self.write_fd = write_fd
        self.inline = inline
        self.capi = capi
        self.proxy = proxy


comptime _QueuePtr = Pointer[_Queue, MutUntrackedOrigin]


def _queues(count: Int, inline: Bool, capi: _CApi, proxy: Int) raises -> Int:
    """`count` queues side by side, each with a nonblocking pipe."""
    var fds = List[c_int](length=2 * count, fill=0)
    for i in range(count):
        if external_call["pipe", c_int](fds.unsafe_ptr().unsafe_offset(2 * i)) != 0:
            raise Error("mojo_http.asgi: pipe failed")
        _ = set_nonblocking(fds[2 * i])
        _ = set_nonblocking(fds[2 * i + 1])
    var m = alloc(Layout[_Queue](count=count))
    for i in range(count):
        m.unsafe_ptr().unsafe_offset(i).unsafe_write(_Queue(Int(fds[2 * i]), Int(fds[2 * i + 1]), inline, capi, proxy))
    return Int(m^.unsafe_leak())


@always_inline
def _lock(mut a: Atomic[Int]):
    while True:
        var expected = 0
        if a.compare_exchange[success_ordering=Ordering.ACQUIRE, failure_ordering=Ordering.RELAXED](expected, 1):
            return


@always_inline
def _unlock(mut a: Atomic[Int]):
    a.store[ordering=Ordering.RELEASE](0)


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
def _begin_call(req: Request) -> Int:
    """Copy the request into a new record and queue it; the record."""
    var m = alloc(Layout[_Call].single())
    m.unsafe_ptr().unsafe_write(_Call())
    var addr = Int(m^.unsafe_leak())
    var c = _CallPtr(unsafe_from_address=addr)
    _put(c[].head, c[].offs, req.method(), False)
    _put(c[].head, c[].offs, req.path(), False)
    _put(c[].head, c[].offs, req.query(), False)
    for i in range(req.header_count()):
        _put(c[].head, c[].offs, req.header_name(i), True)
        _put(c[].head, c[].offs, req.header_value(i), False)
    var body = req.body_bytes()
    _append(c[].body, Int(body.unsafe_ptr()), len(body))
    c[].version = 20 if req.is_http2() else (10 if req.version_minor() == 0 else 11)
    var queue = Int(req.param("*asgi").unsafe_ptr())
    var q = _QueuePtr(unsafe_from_address=queue)
    c[].inline = q[].inline
    c[].queue = queue
    c[].peer = (Int(req.peer_ip()) << 16) | req.peer_port()
    ref proxy = Pointer[ProxyHeaders, ImmUntrackedOrigin](unsafe_from_address=q[].proxy)[]
    if proxy.active():
        var said = proxy.resolve(req)
        c[].fwd_client = said.client.copy()
        c[].fwd_scheme = said.scheme
    _queue_call(queue, addr)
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
        res.header(_span(base + at, nl), _span(base + at + nl, vl))
        at += nl + vl
    if not (head and declared >= 0):
        res.write_bytes(Int(c[].resp_body.unsafe_ptr()), n)
    return True


@no_inline
def _end_call(call: Int, req: Request, res: Response, answered: Bool) -> Int:
    if not answered:
        # Cancelled: the client left, a timeout, or the stop. The event loop
        # hears of it (its receive() then says http.disconnect), and this
        # side's reference goes with the notice (`_take` lets go of it).
        _queue_call(_CallPtr(unsafe_from_address=call)[].queue, call | _GONE)
        return 1
    var ok = _finish_call(call, req, res)
    _release(call)
    return 0 if ok else 1


__async def _asgi_endpoint(req: Request, res: Response) -> Int:
    var got = __await req.read_body()
    if got == ERR_TOO_LARGE:
        res.status(413)
        res.text("Content Too Large\n")
        return 0
    if got < 0:
        return 1
    var call = _begin_call(req)
    var st = __await wait_notice(_notice_addr(call))
    return _end_call(call, req, res, st == Status.OK)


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
    headers, body, http_version, client, scheme). `client` is the TCP
    peer's address << 16 | port (0: unknown), or (host, 0) from a trusted
    proxy; `scheme` 0 (the connection's), 1 (http) or 2 (https)."""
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
        ))
    return out


def _py_respond(call: PythonObject, status: PythonObject, headers: PythonObject, body: PythonObject) raises -> PythonObject:
    """The application's whole response: wake the worker. `headers` is a
    list of (name, value) bytes pairs; status 0 aborts."""
    var addr = Int(py=call)
    var c = _CallPtr(unsafe_from_address=addr)
    ref api = _QueuePtr(unsafe_from_address=c[].queue)[].capi
    c[].responded = True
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
    if c[].inline:
        post_notice_here(_notice_addr(addr))
    else:
        post_notice(_notice_addr(addr))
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
    var m = alloc(Layout[UInt8](count=s.byte_length() + 1))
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
    grace_ms: Int = 10_000,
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
    SIGINT, then drain for up to `grace_ms`. `loops` is the number of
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
    var asgi = AsgiApp(queues, 1 if on_loop else count)
    var server: HttpServer
    if access_log:
        # A line at once: a quiet server's lines would otherwise wait.
        server = _start_server(AccessLog(asgi^, flush_bytes=0, proxy=proxy), host, port, workers, cfg, on_loop, cert_pem, key_pem)
    else:
        server = _start_server(asgi^, host, port, workers, cfg, on_loop, cert_pem, key_pem)
    var tls = " (TLS)" if cert_pem.byte_length() > 0 else ""
    if on_loop:
        print("mojo_http listening on", host, "port", String(server.port()) + tls, "on the event loop's thread, serving", app, flush=True)
    else:
        print(
            "mojo_http listening on", host, "port", String(server.port()) + tls, "with", workers, "worker(s) and", count,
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
            grace_ms,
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
