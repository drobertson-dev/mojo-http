# A QUIC echo endpoint for tests/quic/quic_check.py: ALPN "echo"; each
# bidirectional stream the client opens gets its bytes back, then FIN once
# the client's side ends. Prints "ready <port>" once listening.
#
#   quic_echo_server <port> <cert.pem> <key.pem>

from std.memory import alloc, Layout
from std.sys import argv

from mojo_http.net.udp import UdpSocket
from mojo_http.quic.server import ConnPtr, QuicServer, serve_quic
from mojo_http.runtime import Runtime
from mojo_http.tls.session import TlsConfig


def echo(app_ctx: Int, conn: Int):
    var c = ConnPtr(unsafe_from_address=conn)
    c[].events.clear()
    for i in range(len(c[].streams)):
        if (c[].streams[i].id & 3) != 0:
            continue  # only the client's bidirectional streams
        var n = c[].stream_readable(i)
        if n > 0:
            c[].stream_write(i, c[].stream_read_ptr(i), n)
            c[].stream_consume(i, n)
        if c[].stream_finished(i) and not c[].streams[i].send.fin:
            c[].stream_finish(i)


@no_inline
def setup(config: Int, port: Int) -> Int:
    try:
        var sock = UdpSocket.bind("127.0.0.1", port)
        var mem = alloc(Layout[QuicServer].single())
        mem.unsafe_ptr().unsafe_write(QuicServer(sock, config, echo))
        print("ready", sock.local_port(), flush=True)
        return Int(mem^.unsafe_leak())
    except e:
        print("setup failed:", e)
        return 0


__async def run(config: Int, port: Int) -> Int:
    var server = setup(config, port)
    if server == 0:
        return 1
    return __await serve_quic(server)


def read_file(path: StringSpan) raises -> String:
    with open(path, "r") as f:
        return f.read()


def main() raises:
    var args = argv()
    var port = Int(String(args[1])) if len(args) > 1 else 0
    var cert = String(args[2]) if len(args) > 2 else String("tests/tls/data/test_ecdsa_cert.pem")
    var key = String(args[3]) if len(args) > 3 else String("tests/tls/data/test_ecdsa_key.pem")
    var cfg = TlsConfig(read_file(cert), read_file(key), "\x04echo")
    var rt = Runtime()
    var code = rt.block_on(run(Int(Pointer(to=cfg)), port))
    _ = cfg^
    print("stopped", code)
