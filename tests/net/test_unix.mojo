# Unix-domain listeners (host "unix:/absolute/path", port ignored): requests
# over one, a peer without an address, and the socket file's life: a stale
# one replaced, one in use an error, removed when the server stops.

from std.ffi import c_int, external_call
from std.os import remove
from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.http import AccessLog, App, Endpoint, HttpServer, Request, Response
from mojo_http.platform.socket import (
    AF_UNIX,
    c_path,
    sys_bind_unix,
    sys_close,
    sys_connect_unix,
    sys_recv,
    sys_send,
    sys_socket,
    unix_address,
)

comptime PATH = "/tmp/mojo-http-test-unix.sock"
comptime REQ = "GET / HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"


struct ShowPeer(App):
    """Answers with what the request knows of its peer."""

    def __init__(out self):
        pass

    def endpoint(mut self, req: Request) -> Endpoint:
        return Endpoint.call(show_peer)


def show_peer(req: Request, res: Response):
    var six = req.peer_ipv6()
    res.text(String(req.peer_host(), "|", req.peer_ip() != 0, "|", six.hi != 0 or six.lo != 0, "|", req.peer_port() > 0))


def exists(path: StringSpan) -> Bool:
    var p = c_path(path)
    return external_call["access", c_int](p.unsafe_ptr(), c_int(0)) == 0


def fetch(path: StringSpan) -> String:
    """REQ over the socket at `path`, blocking; the answer, read until the
    server closes."""
    var addr = List[UInt8]()
    var n = unix_address(path, addr)
    var fd = sys_socket(AF_UNIX)
    if sys_connect_unix(fd, addr, n) != 0:
        _ = sys_close(fd)
        return "CONNECT-FAILED"
    _ = sys_send(fd, Int(REQ.unsafe_ptr()), REQ.byte_length())
    var out = List[UInt8]()
    var buf = List[UInt8](length=4096, fill=0)
    while True:
        var r = sys_recv(fd, Int(buf.unsafe_ptr()), 4096)
        if r <= 0:
            break
        for i in range(r):
            out.append(buf[i])
    _ = sys_close(fd)
    return String(unsafe_from_utf8=Span(unsafe_ptr=out.unsafe_ptr(), length=len(out)))


def body(resp: String) -> String:
    var at = resp.find("\r\n\r\n")
    return String(resp[byte = at + 4 :]) if at >= 0 else resp


def test_listen_on_a_unix_socket() raises:
    var server = HttpServer.start(ShowPeer(), "unix:" + PATH, 8000, workers=2)
    var port = server.port()
    var resp = fetch(PATH)
    var was = exists(PATH)
    server.stop()
    _ = server.join()
    assert_equal(port, 0)  # the port is ignored
    assert_true(resp.startswith("HTTP/1.1 200 "), resp)
    assert_equal(body(resp), "|False|False|False")  # no address
    assert_true(was)
    assert_false(exists(PATH))  # removed at the stop


def test_stale_socket_file_and_one_in_use() raises:
    # A socket file nothing listens on (a server that died): replaced.
    var addr = List[UInt8]()
    var n = unix_address(PATH, addr)
    var fd = sys_socket(AF_UNIX)
    assert_equal(Int(sys_bind_unix(fd, addr, n)), 0)
    _ = sys_close(fd)
    assert_true(exists(PATH))
    var server = HttpServer.start(ShowPeer(), "unix:" + PATH, 0, workers=1)
    var resp = fetch(PATH)
    # One a server listens on: an error, and the first one carries on.
    var refused = False
    try:
        var second = HttpServer.start(ShowPeer(), "unix:" + PATH, 0, workers=1)
        second.stop()
        _ = second.join()
    except:
        refused = True
    var again = fetch(PATH)
    server.stop()
    _ = server.join()
    assert_true(resp.startswith("HTTP/1.1 200 "), resp)
    assert_true(refused)
    assert_true(again.startswith("HTTP/1.1 200 "), again)


def test_a_file_that_isnt_a_socket_is_left_alone() raises:
    # Something else at the path (a mistyped --uds): the start fails, and
    # what was there is as it was.
    var kept = "/tmp/mojo-http-test-unix-not-a-socket"
    with open(kept, "w") as f:
        f.write("not a socket")
    var refused = False
    try:
        var server = HttpServer.start(ShowPeer(), "unix:" + kept, 0, workers=1)
        server.stop()
        _ = server.join()
    except:
        refused = True
    var still = String()
    if exists(kept):
        with open(kept, "r") as f:
            still = f.read()
        remove(kept)
    assert_true(refused)
    assert_equal(still, "not a socket")


def test_relative_path_refused() raises:
    var refused = False
    try:
        var server = HttpServer.start(ShowPeer(), "unix:relative.sock", 0, workers=1)
        server.stop()
        _ = server.join()
    except:
        refused = True
    assert_true(refused)


def test_access_log_without_address() raises:
    var log = String("/tmp/mojo-http-access-unix-test.log")
    try:
        remove(log)
    except:
        pass
    var server = HttpServer.start(AccessLog(ShowPeer(), log), "unix:" + PATH, 0, workers=1)
    _ = fetch(PATH)
    server.shutdown(grace_ms=1000)
    _ = server.join()
    var text: String
    with open(log, "r") as f:
        text = f.read()
    assert_true(text.startswith("- GET / HTTP/1.1 200 "), text)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
