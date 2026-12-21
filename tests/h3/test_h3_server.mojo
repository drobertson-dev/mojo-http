# A server with HTTP/3 on (`ServerConfig.h3` with `start_tls`) starts its
# UDP endpoint on every worker and ends with the server: `stop` and a
# graceful `shutdown` both return, with and without connections having
# been made. The protocol itself is checked against aioquic by
# tests/h3/h3_check.py (pixi run quic-check).

from std.testing import assert_equal, assert_true, TestSuite
from std.time import perf_counter_ns

from mojo_http.http import HttpServer, Request, Response, Router, ServerConfig
from mojo_http.platform.socket import AF_INET, SockAddrIn, sys_bind, sys_close, sys_getsockname, sys_udp_socket


def hello(req: Request, res: Response):
    res.text("hello")


def read_text(name: StringSpan) raises -> String:
    with open(String("tests/tls/data/", name), "r") as f:
        return f.read()


def start(workers: Int) raises -> HttpServer:
    var r = Router()
    r.get("/hello", hello)
    var config = ServerConfig.default()
    config.h3 = True
    return HttpServer.start_tls(
        r^, "127.0.0.1", 0, read_text("test_ecdsa_cert.pem"), read_text("test_ecdsa_key.pem"), workers, config
    )


def test_stop_returns() raises:
    var server = start(2)
    var t0 = perf_counter_ns()
    server.stop()
    _ = server.join()
    assert_true(perf_counter_ns() - t0 < 5_000_000_000, "stop took too long")


def test_shutdown_returns() raises:
    var server = start(2)
    var t0 = perf_counter_ns()
    server.shutdown(grace_ms=2000)
    _ = server.join()
    assert_true(perf_counter_ns() - t0 < 5_000_000_000, "shutdown took too long")


def test_join_releases_the_udp_port() raises:
    var server = start(2)
    var port = server.port()
    server.shutdown(grace_ms=2000)
    assert_equal(server.join(), 0)
    # Bind without sharing, before the server is destroyed. Joining a
    # second time must leave a reused descriptor alone.
    var fd = sys_udp_socket(AF_INET)
    assert_true(fd >= 0)
    var bound = sys_bind(fd, SockAddrIn.ipv4(0x7F000001, port))
    var status = server.join()
    var reopened = sys_getsockname(fd).port()
    _ = sys_close(fd)
    assert_equal(Int(bound), 0)
    assert_equal(status, 0)
    assert_equal(reopened, port)


def test_a_start_that_fails_can_be_tried_again() raises:
    # A setting the start refuses (fewer connections than workers), once the
    # certificate has been read and both TLS configurations made (HTTP/3 has
    # its own): the start raises and keeps nothing, however often.
    var failed = 0
    for _ in range(3):
        try:
            var r = Router()
            r.get("/hello", hello)
            var config = ServerConfig.default()
            config.h3 = True
            config.max_connections = 1
            var refused = HttpServer.start_tls(
                r^, "127.0.0.1", 0, read_text("test_ecdsa_cert.pem"), read_text("test_ecdsa_key.pem"), 2, config
            )
            refused.stop()
            _ = refused.join()
        except:
            failed += 1
    assert_equal(failed, 3)
    var server = start(2)
    server.stop()
    _ = server.join()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
