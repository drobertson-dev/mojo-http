# A server for the QUIC Interop Runner (tests/quic/interop), which serves a
# directory's files: over HTTP/0.9 on ALPN `hq-interop` (`GET /path` on a stream,
# answered with the file and FIN), which most of its test cases use, or over
# HTTP/3 with the whole server, for its `http3` case. Prints "ready <port>".
#
#   interop_server hq|retry|h3 <port> <www> <cert.pem> <key.pem> [workers]

from std.memory import alloc, Layout
from std.sys import argv

from mojo_http.http import HttpServer, Router, ServerConfig, Static
from mojo_http.net.udp import UdpSocket
from mojo_http.quic.server import ConnPtr, QuicServer, serve_quic
from mojo_http.runtime import Runtime
from mojo_http.tls.session import TlsConfig


comptime _StringPtr = Pointer[String, MutUntrackedOrigin]


def _byte(addr: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr)[])


def _line_end(addr: Int, n: Int) -> Int:
    """Where the request's line ends in these `n` bytes, or -1."""
    for i in range(n):
        if _byte(addr + i) == 10:
            return i
    return -1


def _file_path(www: StringSpan, addr: Int, n: Int) -> String:
    """The file `GET /path` names, or empty: nothing above the directory."""
    if n < 5 or _byte(addr) != 71 or _byte(addr + 1) != 69 or _byte(addr + 2) != 84 or _byte(addr + 3) != 32:
        return String()  # not "GET "
    var path = String(www)
    var last = 0
    for i in range(4, n):
        var b = _byte(addr + i)
        if b == 13 or b == 10 or b == 32:
            break
        if b == 46 and last == 46:
            return String()  # ".."
        path += chr(b)
        last = b
    return path^


def _answer(c: ConnPtr, i: Int, path: StringSpan):
    """The file and FIN; just FIN if there's no such file."""
    try:
        with open(path, "r") as f:
            var data = f.read_bytes()
            c[].stream_write(i, Int(data.unsafe_ptr()), len(data))
            _ = data^  # alive through the call (rule 8)
    except:
        pass
    c[].stream_finish(i)


def hq(app_ctx: Int, conn: Int):
    var www = _StringPtr(unsafe_from_address=app_ctx)
    var c = ConnPtr(unsafe_from_address=conn)
    for i in range(len(c[].streams)):
        if (c[].streams[i].id & 3) != 0:
            continue  # only the client's bidirectional streams
        var n = c[].stream_readable(i)
        if n == 0:
            continue
        var at = c[].stream_read_ptr(i)
        var fin = c[].streams[i].recv.final_size >= 0 and c[].streams[i].recv.read_offset + n == c[].streams[i].recv.final_size
        if _line_end(at, n) < 0 and not fin:
            continue  # the rest of the line is on its way
        var path = _file_path(www[], at, n)
        c[].stream_consume(i, n)
        _answer(c, i, path)


@no_inline
def setup(config: Int, port: Int, www: Int, retry: Bool) -> Int:
    try:
        var sock = UdpSocket.bind("::", port)
        var mem = alloc(Layout[QuicServer].single())
        mem.unsafe_ptr().unsafe_write(QuicServer(sock, config, hq, app_ctx=www, retry=retry))
        print("ready", sock.local_port(), flush=True)
        return Int(mem^.unsafe_leak())
    except e:
        print("setup failed:", e)
        return 0


__async def run(config: Int, port: Int, www: Int, retry: Bool) -> Int:
    var server = setup(config, port, www, retry)
    if server == 0:
        return 1
    return __await serve_quic(server)


def read_file(path: StringSpan) raises -> String:
    with open(path, "r") as f:
        return f.read()


def serve_h3(port: Int, www: StringSpan, cert: StringSpan, key: StringSpan, workers: Int) raises:
    var config = ServerConfig.default()
    config.h3 = True
    var files = Static(Router(), www, prefix="/", cache_bytes=0)
    var server = HttpServer.start_tls(files^, "::", port, read_file(cert), read_file(key), workers, config)
    print("ready", server.port(), flush=True)
    if server.wait_for_signal() != 0:
        server.shutdown(grace_ms=1000)
    _ = server.join()


def main() raises:
    var args = argv()
    if len(args) < 6:
        raise Error("usage: interop_server hq|retry|h3 <port> <www> <cert.pem> <key.pem> [workers]")
    var mode = String(args[1])
    var port = Int(String(args[2]))
    var www = String(args[3])
    var cert = String(args[4])
    var key = String(args[5])
    var workers = Int(String(args[6])) if len(args) > 6 else 1
    if mode == "h3":
        serve_h3(port, www, cert, key, workers)
        return
    var cfg = TlsConfig(read_file(cert), read_file(key), "\x0ahq-interop")
    var rt = Runtime()
    var code = rt.block_on(run(Int(Pointer(to=cfg)), port, Int(Pointer(to=www)), mode == "retry"))
    _ = cfg^
    _ = www^
    print("stopped", code)
