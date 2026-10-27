"""An access log: one line per request, for any application.

    serve(AccessLog(app^), "0.0.0.0", 8080)            # to stdout
    serve(AccessLog(app^, "access.log"), "0.0.0.0", 8080)

    GET /users/42 HTTP/1.1 200 8B 0.214ms
    POST /upload HTTP/2 200 14B 31.5ms
    GET /events HTTP/1.1 200 70B 1001.2ms aborted

Each worker keeps its own buffer and writes it out once it holds 16 kB, a
second after the last write, and when the worker stops, so logging costs a
memory copy per request, not a system call. Lines from different workers
interleave whole (each write is a whole number of lines, appended).
"""

from mojo_http.platform.file import close_fd, open_append, write_all

from .app import App, Endpoint, ResponseInfo
from .server import Request

comptime _FLUSH_BYTES = 16 * 1024
comptime _FLUSH_NS = 1_000_000_000


struct AccessLog[A: App](App):
    var app: Self.A
    var path: String
    """The file to append to; empty: standard output."""
    var fd: Int
    var buf: List[UInt8]
    var flushed_at: Int

    def __init__(out self, var app: Self.A, path: StringSpan = ""):
        self.app = app^
        self.path = String(path)
        self.fd = 1
        self.buf = List[UInt8]()
        self.flushed_at = 0

    def endpoint(mut self, req: Request) -> Endpoint:
        return self.app.endpoint(req)

    def start(mut self, worker: Int):
        if self.path.byte_length() > 0:
            self.fd = open_append(self.path)
        self.buf = List[UInt8](capacity=_FLUSH_BYTES + 512)
        self.app.start(worker)

    def stop(mut self):
        self._flush()
        if self.path.byte_length() > 0 and self.fd >= 0:
            close_fd(self.fd)
            self.fd = -1
        self.app.stop()

    def on_response(mut self, req: Request, info: ResponseInfo):
        self._add(req.method())
        self._add(" ")
        self._add(req.target())
        self._add(" HTTP/2 " if req.is_http2() else (" HTTP/1.1 " if req.version_minor() == 1 else " HTTP/1.0 "))
        self._add(String(info.status, " ", info.body_bytes, "B ", _ms(info.duration_ns), "ms"))
        if not info.complete:
            self._add(" aborted")
        self.buf.append(10)
        var now = req.context().now_ns()
        if len(self.buf) >= _FLUSH_BYTES or now - self.flushed_at >= _FLUSH_NS:
            self._flush()
            self.flushed_at = now
        self.app.on_response(req, info)

    def _add(mut self, s: StringSpan):
        for b in s.as_bytes():
            self.buf.append(b)

    def _flush(mut self):
        if len(self.buf) > 0 and self.fd >= 0:
            _ = write_all(self.fd, Int(self.buf.unsafe_ptr()), len(self.buf))
        self.buf.clear()


def _ms(ns: Int) -> String:
    """Milliseconds with three decimals."""
    var us = ns // 1000
    var frac = String(us % 1000)
    while frac.byte_length() < 3:
        frac = "0" + frac
    return String(us // 1000, ".", frac)
