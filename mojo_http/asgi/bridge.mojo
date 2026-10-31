"""The ASGI bridge: a Python ASGI application (FastAPI, Starlette, Django
with an ASGI handler) served by mojo-http.

    serve_asgi("main:app", "0.0.0.0", 8000, workers=4)

The HTTP side runs in mojo-http's workers as usual: HTTP/1.1 and HTTP/2,
TLS, timeouts, limits, graceful shutdown. The application runs on the main
thread, in CPython, on an asyncio event loop (uvloop if it is installed).
The two sides meet in plain memory:

1. a worker's async handler reads the whole body, copies the request into
   a `_Call` record, queues it, and waits for the record's `Notice`; the
   first record into an empty queue writes a byte to a pipe the event loop
   watches;
2. the event loop takes the queued records (`take`, under the GIL), builds
   each ASGI scope and runs the application on it;
3. when the application has sent the whole response, `respond` copies it
   into the record and posts the notice, which wakes the worker through its
   executor's inbox; the worker sends the response.

So a worker never touches a Python object or the GIL, and Python never
touches a connection. A record is freed by whichever side lets go of it
last (a cancelled request lets go first).

What an application sees follows the ASGI 3.0 HTTP and lifespan specs
(`bridge_py.mojo`): `http.request` delivers the whole body at once, a
response is sent when its last body message arrives (buffered, not
streamed), WebSocket scopes aren't offered yet, `client` is None, and
`scheme` is "http". Fields the server owns (Content-Length,
Transfer-Encoding, Connection) are set by mojo-http, not taken from the
application. On SIGTERM or SIGINT the server drains (10 s by default)
while the event loop keeps answering, then the lifespan shutdown runs.
"""

from std.atomic import Atomic, Ordering
from std.ffi import c_int, external_call
from std.memory import alloc, dealloc, Layout, ThinAllocation, unsafe_memcpy
from std.python import Python, PythonObject
from std.python._cpython import PyObjectPtr
from std.python.bindings import PythonModuleBuilder
from std.sys import CompilationTarget

from mojo_http.http import App, Endpoint, HttpServer, Request, Response, ServerConfig
from mojo_http.http.server import ERR_TOO_LARGE
from mojo_http.platform.socket import set_nonblocking
from mojo_http.runtime import Status
from mojo_http.runtime.notice import Notice, post_notice, wait_notice

from .bridge_py import BRIDGE_SOURCE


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


comptime _CallPtr = Pointer[_Call, MutUntrackedOrigin]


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


struct _Bridge(Movable):
    """The queue of records for the event loop, and the pipe that wakes it."""

    var lock: Atomic[Int]
    var queue: List[Int]
    var read_fd: Int
    var write_fd: Int
    var server: Int
    """The running `HttpServer` (on `serve_asgi`'s stack)."""

    def __init__(out self) raises:
        self.lock = Atomic[Int](0)
        self.queue = List[Int]()
        var fds = List[c_int](length=2, fill=0)
        if external_call["pipe", c_int](fds.unsafe_ptr()) != 0:
            raise Error("mojo_http.asgi: pipe failed")
        self.read_fd = Int(fds[0])
        self.write_fd = Int(fds[1])
        _ = set_nonblocking(fds[0])
        _ = set_nonblocking(fds[1])
        self.server = 0


comptime _BridgePtr = Pointer[_Bridge, MutUntrackedOrigin]


@always_inline
def _lock(mut a: Atomic[Int]):
    while True:
        var expected = 0
        if a.compare_exchange[success_ordering=Ordering.ACQUIRE, failure_ordering=Ordering.RELAXED](expected, 1):
            return


@always_inline
def _unlock(mut a: Atomic[Int]):
    a.store[ordering=Ordering.RELEASE](0)


def _queue_call(bridge: Int, call: Int):
    var b = _BridgePtr(unsafe_from_address=bridge)
    _lock(b[].lock)
    b[].queue.append(call)
    var first = len(b[].queue) == 1
    _unlock(b[].lock)
    if first:
        # A full pipe is fine: the loop has a wake pending already.
        var one = UInt8(1)
        _ = external_call["write", Int](c_int(b[].write_fd), Pointer(to=one), 1)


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
    _queue_call(Int(req.param("*asgi").unsafe_ptr()), addr)
    return addr


@no_inline
def _finish_call(call: Int, res: Response) -> Bool:
    """Hand the application's response to `res`; False to abort."""
    var c = _CallPtr(unsafe_from_address=call)
    if c[].status == 0:
        return False
    res.status(c[].status)
    var base = Int(c[].fields.unsafe_ptr())
    var at = 0
    for k in range(0, len(c[].field_lens), 2):
        var nl = c[].field_lens[k]
        var vl = c[].field_lens[k + 1]
        # Refused here: unsafe bytes, and the fields the server owns.
        res.header(_span(base + at, nl), _span(base + at + nl, vl))
        at += nl + vl
    res.write_bytes(Int(c[].resp_body.unsafe_ptr()), len(c[].resp_body))
    return True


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
    var ok = st == Status.OK and _finish_call(call, res)
    _release(call)
    return 0 if ok else 1


struct AsgiApp(App):
    """Every request goes to the Python application (see the module docs)."""

    var bridge: Int

    def __init__(out self, bridge: Int):
        self.bridge = bridge

    def endpoint(mut self, req: Request) -> Endpoint:
        req.add_param("*asgi", _span(self.bridge, 0))
        return Endpoint.task[_asgi_endpoint]()


# ---------------------------------------------- what Python calls (GIL held)


def _py_bytes(addr: Int, n: Int) raises -> PythonObject:
    ref cp = Python().cpython()
    return PythonObject(from_owned=cp.lib.call["PyBytes_FromStringAndSize", PyObjectPtr](addr, n))


def _copy_bytes(obj: PythonObject, mut out: List[UInt8]) raises:
    """Append a `bytes` object's contents to `out`."""
    ref cp = Python().cpython()
    var p = cp.lib.call["PyBytes_AsString", Int](obj._obj_ptr)
    var n = cp.lib.call["PyBytes_Size", Int](obj._obj_ptr)
    if p == 0 or n < 0:
        raise Error("mojo_http.asgi: expected bytes")
    _append(out, p, n)


def _py_take(bridge: PythonObject) raises -> PythonObject:
    """The queued requests, as tuples: (call, method, raw_path, query_string,
    headers, body, http_version)."""
    var b = _BridgePtr(unsafe_from_address=Int(py=bridge))
    var taken = List[Int]()
    _lock(b[].lock)
    swap(taken, b[].queue)
    _unlock(b[].lock)
    var out = Python.list()
    for call in taken:
        var c = _CallPtr(unsafe_from_address=call)
        var base = Int(c[].head.unsafe_ptr())
        var headers = Python.list()
        for k in range(6, len(c[].offs), 4):
            headers.append(Python.tuple(
                _py_bytes(base + c[].offs[k], c[].offs[k + 1]),
                _py_bytes(base + c[].offs[k + 2], c[].offs[k + 3]),
            ))
        var version = "2" if c[].version == 20 else ("1.0" if c[].version == 10 else "1.1")
        out.append(Python.tuple(
            call,
            PythonObject(String(_span(base + c[].offs[0], c[].offs[1]))),
            _py_bytes(base + c[].offs[2], c[].offs[3]),
            _py_bytes(base + c[].offs[4], c[].offs[5]),
            headers,
            _py_bytes(Int(c[].body.unsafe_ptr()), len(c[].body)),
            PythonObject(version),
        ))
    return out


def _py_respond(call: PythonObject, status: PythonObject, headers: PythonObject, body: PythonObject) raises -> PythonObject:
    """The application's whole response: wake the worker. `headers` is a
    list of (name, value) bytes pairs; status 0 aborts."""
    var addr = Int(py=call)
    var c = _CallPtr(unsafe_from_address=addr)
    c[].status = Int(py=status)
    for i in range(len(headers)):
        var pair = headers[i]
        var before = len(c[].fields)
        _copy_bytes(pair[0], c[].fields)
        var nl = len(c[].fields) - before
        _copy_bytes(pair[1], c[].fields)
        c[].field_lens.append(nl)
        c[].field_lens.append(len(c[].fields) - before - nl)
    _copy_bytes(body, c[].resp_body)
    post_notice(_notice_addr(addr))
    _release(addr)
    return PythonObject(None)


def _py_shutdown(bridge: PythonObject, grace_ms: PythonObject) raises -> PythonObject:
    var b = _BridgePtr(unsafe_from_address=Int(py=bridge))
    Pointer[HttpServer, MutUntrackedOrigin](unsafe_from_address=b[].server)[].shutdown(Int(py=grace_ms))
    return PythonObject(None)


def _py_connections(bridge: PythonObject) raises -> PythonObject:
    var b = _BridgePtr(unsafe_from_address=Int(py=bridge))
    return PythonObject(Pointer[HttpServer, MutUntrackedOrigin](unsafe_from_address=b[].server)[].stats().connections)


# ------------------------------------------------------------------ host


def serve_asgi(
    app: StringSpan,
    host: StringSpan,
    port: Int,
    workers: Int = 1,
    app_dir: StringSpan = "",
    config: ServerConfig = ServerConfig.default(),
    grace_ms: Int = 10_000,
) raises:
    """Serve the ASGI application `app` ("module:attribute", imported with
    the current directory and `app_dir` on `sys.path`) until SIGTERM or
    SIGINT, then drain for up to `grace_ms`. CPython comes from the
    environment, as for any Mojo program that uses Python (set
    `MOJO_PYTHON_LIBRARY` to choose one); the application's packages must
    be importable by it."""
    var mb = PythonModuleBuilder("_mojo_http_asgi")
    mb.def_function[_py_take]("take")
    mb.def_function[_py_respond]("respond")
    mb.def_function[_py_shutdown]("shutdown")
    mb.def_function[_py_connections]("connections")
    var module = mb.finalize()
    var sys = Python.import_module("sys")
    sys.modules["_mojo_http_asgi"] = module
    var ns = Python.dict()
    _ = Python.import_module("builtins").exec(PythonObject(BRIDGE_SOURCE), ns)
    var application = ns["load"](PythonObject(String(app)), PythonObject(String(app_dir)))

    var made = _Bridge()  # may raise: before anything is allocated
    var bm = alloc(Layout[_Bridge].single())
    bm.unsafe_ptr().unsafe_write(made^)
    var bridge = Int(bm^.unsafe_leak())
    var server = HttpServer.start(AsgiApp(bridge), host, port, workers, config)
    _BridgePtr(unsafe_from_address=bridge)[].server = Int(Pointer(to=server))
    print("mojo_http listening on", host, "port", server.port(), "with", workers, "worker(s), serving", app, flush=True)
    _ = ns["serve"](
        application,
        bridge,
        _BridgePtr(unsafe_from_address=bridge)[].read_fd,
        PythonObject(String(host)),
        server.port(),
        grace_ms,
    )
    _ = server.join()
    print("mojo_http: stopped", flush=True)
