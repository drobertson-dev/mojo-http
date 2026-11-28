# Stop signals (`mojo_http/platform/signal.mojo`, `HttpServer.wait_for_signal`):
# a helper thread sends the process SIGTERM, then SIGINT, while the main
# thread waits. If either signal took its default action instead, this test
# process would end there and the run would fail, so a pass can't be an
# accident.

from std.ffi import external_call, c_int
from std.testing import assert_equal, TestSuite
from std.time import sleep

from mojo_http.http import HttpServer, Request, Response
from mojo_http.platform.signal import SIGINT, SIGTERM
from mojo_http.platform.thread import spawn_thread


def hello(req: Request, res: Response):
    res.text("hi")


def send_after(sig: Int):
    """Thread body: wait 200 ms, then signal this process."""
    sleep(0.2)
    var pid = external_call["getpid", c_int]()
    _ = external_call["kill", c_int](pid, c_int(sig))


def wait_once(sig: Int) raises -> Int:
    var server = HttpServer.start(hello, "127.0.0.1", 0, workers=2)
    var t = spawn_thread(send_after, sig)
    var got = server.wait_for_signal()
    t.join()
    server.shutdown(grace_ms=1000)
    _ = server.join()
    return got


def test_sigterm_reaches_wait_for_signal() raises:
    assert_equal(wait_once(SIGTERM), SIGTERM)


def test_sigint_reaches_wait_for_signal() raises:
    assert_equal(wait_once(SIGINT), SIGINT)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
