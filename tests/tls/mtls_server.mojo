# A TLS server that asks for client certificates, for scripts/mtls-check.sh:
#
#   mtls_server MODE CERT KEY CLIENT_CA [WORKERS [signals]]
#
# MODE is none, optional or required. HTTP/1.1, HTTP/2 and HTTP/3 (QUIC on
# the same port, 127.0.0.1). Prints "ready PORT" once listening. Each line
# "reload CERT KEY" on standard input replaces the certificate and key
# (`HttpServer.reload_tls`) and answers "reloaded" or "refused: <why>"; the
# end of standard input stops the server. With `signals`, standard input
# is left alone and SIGTERM stops it (scripts/tlsfuzzer.sh).
#
#   GET /        Hello, World!
#   GET /whoami  what the handler sees of the client certificate, a line
#                each: present, proto, subject, issuer, dns, email, uri,
#                sha256 (lists comma-separated)

from std.ffi import c_int, external_call
from std.sys import argv

from mojo_http.http import (
    CLIENT_AUTH_NONE,
    CLIENT_AUTH_OPTIONAL,
    CLIENT_AUTH_REQUIRED,
    ClientAuth,
    HttpServer,
    Request,
    Response,
    Router,
    ServerConfig,
)


def _joined(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += items[i]
    return out^


def hello(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.text("Hello, World!")


def whoami(req: Request, res: Response):
    var cert = req.client_certificate()
    var proto = "h3" if req.is_http3() else ("h2" if req.is_http2() else "h1")
    var body = String("present=", 1 if cert.present() else 0, "\n")
    body += String("proto=", proto, "\n")
    body += String("subject=", cert.subject, "\n")
    body += String("issuer=", cert.issuer, "\n")
    body += String("dns=", _joined(cert.dns_names), "\n")
    body += String("email=", _joined(cert.emails), "\n")
    body += String("uri=", _joined(cert.uris), "\n")
    body += String("sha256=", cert.fingerprint, "\n")
    res.header("Content-Type", "text/plain")
    res.text(body)


def read_file(path: StringSpan) raises -> String:
    with open(path, "r") as f:
        return f.read()


def read_line() -> String:
    """A line from standard input without its newline; "\\x00" at the end."""
    var line = List[UInt8]()
    var b = List[UInt8](length=1, fill=0)
    while True:
        var n = external_call["read", Int](c_int(0), b.unsafe_ptr(), 1)
        if n <= 0:
            if len(line) == 0:
                return String("\x00")
            break
        if b[0] == 10:
            break
        line.append(b[0])
    _ = b^
    return String(unsafe_from_utf8=line^)


def main() raises:
    var args = argv()
    var mode_name = String(args[1])
    var mode = CLIENT_AUTH_NONE
    if mode_name == "optional":
        mode = CLIENT_AUTH_OPTIONAL
    elif mode_name == "required":
        mode = CLIENT_AUTH_REQUIRED
    var workers = Int(String(args[5])) if len(args) > 5 else 2
    var config = ServerConfig.default()
    config.h3 = True
    var r = Router()
    r.get("/", hello)
    r.get("/whoami", whoami)
    var server = HttpServer.start_tls(
        r^,
        "127.0.0.1",
        0,
        read_file(args[2]),
        read_file(args[3]),
        workers,
        config,
        client_auth=ClientAuth(mode, read_file(args[4])),
    )
    print("ready", server.port(), flush=True)
    if len(args) > 6 and String(args[6]) == "signals":
        _ = server.wait_for_signal()
        server.shutdown(grace_ms=1000)
        _ = server.join()
        return
    while True:
        var line = read_line()
        if line == "\x00":
            break
        var words = line.split(" ")
        if len(words) == 3 and words[0] == "reload":
            try:
                server.reload_tls(read_file(words[1]), read_file(words[2]))
                print("reloaded", flush=True)
            except e:
                print("refused:", e, flush=True)
    server.shutdown(grace_ms=1000)
    _ = server.join()
