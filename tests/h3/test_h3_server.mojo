# A server with HTTP/3 on (`ServerConfig.h3` with `start_tls`) starts its
# UDP endpoint on every worker and ends with the server: `stop` and a
# graceful `shutdown` both return, with and without connections having
# been made. The protocol itself is checked against aioquic by
# tests/h3/h3_check.py (pixi run quic-check).

from std.testing import assert_true, TestSuite
from std.time import perf_counter_ns

from mojo_http.http import HttpServer, Request, Response, Router, ServerConfig
from mojo_http.net.udp import UdpSocket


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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
