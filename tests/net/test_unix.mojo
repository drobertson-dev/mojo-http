# Unix-domain listeners (host "unix:/absolute/path", port ignored): requests
# over one, a peer without an address, and the socket file's life: a stale
# one replaced, one in use an error, removed when the server stops. Servers
# starting at once on one path: one has it. A stop leaves alone a socket
# that isn't its own, and a lock file a crashed server left is reused.

from std.atomic import Atomic, Ordering
from std.ffi import c_int, external_call
from std.memory.alloc import unsafe_alloc
from std.os import remove
from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.http import AccessLog, App, Endpoint, HttpServer, Request, Response
from mojo_http.net.tcp import UNIX_LOCK_SUFFIX, bind_unix, unbind_unix
from mojo_http.platform.fs import FileInfo, link_info
from mojo_http.platform.thread import Thread, spawn_thread
from mojo_http.platform.socket import (
    AF_UNIX,
    c_path,
    sys_bind_unix,
    sys_close,
    sys_connect_unix,
    sys_recv,
    sys_send,
    sys_socket,
    sys_unlink,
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
    _ = sys_send(fd, Int(REQ.ptr()), REQ.byte_length())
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
    var at = resp.find("\r\n\r\n").or_else(-1)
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


comptime RACERS = 8


struct _Race(Movable):
    var ready: Atomic[Int]
    var go: Atomic[Int]
    var won: Atomic[Int]
    var fds: List[Int]

    def __init__(out self):
        self.ready = Atomic[Int](0)
        self.go = Atomic[Int](0)
        self.won = Atomic[Int](0)
        self.fds = List[Int](length=RACERS, fill=-1)


def _racer(arg: Int):
    var r = Pointer[_Race, MutUntrackedOrigin](unsafe_from_address=arg)
    var me = r[].ready.fetch_add(1)
    while r[].go.load[ordering=Ordering.acquire]() == 0:
        pass
    try:
        r[].fds[me] = Int(bind_unix(PATH, 16))
        _ = r[].won.fetch_add(1)
    except:
        pass


@no_inline
def stale_socket(path: StringSpan):
    """A socket file nothing listens on: a server that died."""
    _ = sys_unlink(path)
    var addr = List[UInt8]()
    var n = unix_address(path, addr)
    var fd = sys_socket(AF_UNIX)
    _ = sys_bind_unix(fd, addr, n)
    _ = sys_close(fd)


@no_inline
def race_round() -> Int:
    """Eight threads take the path at once, a stale socket there: how many
    came away with a listener."""
    stale_socket(PATH)
    var p = unsafe_alloc[_Race](1)
    p.unsafe_write(_Race())
    var threads = List[Thread]()
    for _ in range(RACERS):
        threads.append(spawn_thread(_racer, Int(p)))
    while p[].ready.load() < RACERS:
        pass
    p[].go.store[ordering=Ordering.release](1)
    for t in threads:
        t.join()
    var won = p[].won.load()
    for fd in p[].fds:
        if fd >= 0:
            _ = sys_close(c_int(fd))
    unbind_unix(PATH)
    p.unsafe_deinit_pointee()
    return won


def test_servers_starting_at_once_on_one_path() raises:
    # Each one used to find nobody listening, remove the file and bind: most
    # rounds ended with several, each sure the path was its own.
    var other = 0
    for _ in range(200):
        if race_round() != 1:
            other += 1
    assert_equal(other, 0)
    assert_false(exists(PATH))
    assert_false(exists(PATH + UNIX_LOCK_SUFFIX))


@no_inline
def ino_of(path: StringSpan) -> Int:
    var info = FileInfo(0, 0, 0, 0, 0, 0)
    return info.ino if link_info(path, info) else -1


def test_a_stop_leaves_a_socket_that_isnt_its_own() raises:
    # The server's file is removed while it runs and something else binds a
    # socket there: the server's stop removes nothing of it.
    var server = HttpServer.start(ShowPeer(), "unix:" + PATH, 0, workers=1)
    assert_true(exists(PATH + UNIX_LOCK_SUFFIX))
    _ = sys_unlink(PATH)
    stale_socket(PATH)
    var theirs = ino_of(PATH)
    server.stop()
    _ = server.join()
    var after = ino_of(PATH)
    var lock_left = exists(PATH + UNIX_LOCK_SUFFIX)
    _ = sys_unlink(PATH)
    assert_true(theirs > 0)
    assert_equal(after, theirs)
    assert_false(lock_left)


def test_a_lock_file_left_by_a_crash_is_reused() raises:
    # A server that died left its lock file (nothing holds it now) and its
    # socket file: the next one starts, and both go at its stop.
    with open(PATH + UNIX_LOCK_SUFFIX, "w") as f:
        f.write("")
    stale_socket(PATH)
    var server = HttpServer.start(ShowPeer(), "unix:" + PATH, 0, workers=1)
    var resp = fetch(PATH)
    server.stop()
    _ = server.join()
    assert_true(resp.startswith("HTTP/1.1 200 "), resp)
    assert_false(exists(PATH))
    assert_false(exists(PATH + UNIX_LOCK_SUFFIX))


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
