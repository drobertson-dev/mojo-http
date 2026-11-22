# A client that leaves a TLS connection while its request's async handler
# waits. Over TLS a client that leaves sends a record, close_notify, and may
# keep its side of the TCP connection open: the socket shows bytes, not an
# end. The handler runs in the connection's own task, so nothing is reading
# the socket meanwhile; the socket's guard asks the connection's transport
# what came (`guard_with_check`, mojo_http/http/server.mojo's
# `_guard_records`), and a close_notify cancels the handler.
#
# The client here is the TLS client session driven by hand, so that it can
# send the close_notify alone.

from std.pathlib import Path
from std.testing import assert_true, TestSuite

from mojo_http.http import HttpServer, Request, Response, Router
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns, sleep_ms
from mojo_http.tls.client import (
    VERIFY_NONE,
    tls_client_free,
    tls_client_new,
    tls_close_notify,
    tls_code,
    tls_open,
    tls_out,
    tls_out_len,
    tls_received,
    tls_room,
    tls_room_len,
    tls_seal,
    tls_sent,
)

comptime DATA = "tests/client/data/"


__async def forever(req: Request, res: Response) -> Int:
    var st = __await sleep_ms(30_000)
    res.text("woke")
    return 0 if st.ok() else 1


def start() raises -> HttpServer:
    var r = Router()
    r.get[forever]("/forever")
    var cert = Path(String(DATA, "server_cert.pem")).read_text()
    var key = Path(String(DATA, "server_key.pem")).read_text()
    return HttpServer.start_tls(r^, "127.0.0.1", 0, cert, key, workers=1)


__async def leave(port: Int, request: Int, n: Int, pipelined: Bool) -> Int:
    """Handshake, send the request, and once the server has gone quiet (its
    handler waiting) a close_notify alone; with `pipelined`, a second
    request's bytes went with the first.
    How many milliseconds until the server answered the close_notify with
    anything at all (its own, or the end of the connection); 3000 or more if
    it did not within three seconds; negative if the exchange failed
    before."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return -1
    var t = tls_client_new(0, String("localhost"), List[UInt8](), verify=VERIFY_NONE)
    var plain = List[UInt8]()
    var filled = 0
    var deadline = now_ns() + 5_000_000_000
    var result = -2
    while tls_code(t) == 0 and not tls_open(t):
        if tls_out_len(t) > 0:
            _ = __await c.stream.write_all(tls_out(t), tls_out_len(t))
            tls_sent(t)
        var r = __await c.stream.read_until(tls_room(t), tls_room_len(t), deadline)
        if not r.ok() or r.n == 0:
            break
        _ = tls_received(t, r.n, plain, filled)
    if tls_open(t):
        result = -3
        var sealed = tls_seal(t, request, n)
        if pipelined:
            sealed = sealed and tls_seal(t, request, n)
        if sealed:
            _ = __await c.stream.write_all(tls_out(t), tls_out_len(t))
            tls_sent(t)
            # What the server sends by itself after the handshake (its
            # session tickets) is read first, until it has been quiet for
            # 150 ms: only what comes after the close_notify is an answer
            # to it. The handler is waiting by then.
            var quiet = False
            while not quiet:
                var early = __await c.stream.read_until(tls_room(t), tls_room_len(t), now_ns() + 150_000_000)
                if early.ok() and early.n > 0:
                    _ = tls_received(t, early.n, plain, filled)
                else:
                    quiet = True
            if filled == 0 and tls_close_notify(t):
                var t0 = now_ns()
                _ = __await c.stream.write_all(tls_out(t), tls_out_len(t))
                tls_sent(t)
                # Whatever comes next is the server's answer to it: the
                # handler says nothing for thirty seconds.
                var r = __await c.stream.read_until(tls_room(t), tls_room_len(t), now_ns() + 3_000_000_000)
                result = (now_ns() - t0) // 1_000_000
                if not r.ok():
                    result = max(result, 3000)
    c.stream.close()
    tls_client_free(t)
    return result


def after_close_notify(pipelined: Bool) raises -> Int:
    var server = start()
    var request = String("GET /forever HTTP/1.1\r\nHost: t\r\n\r\n")
    var rt = Runtime()
    var ms = rt.block_on(leave(server.port(), Int(request.unsafe_ptr()), request.byte_length(), pipelined))
    _ = rt^
    _ = request
    server.shutdown(grace_ms=1000)
    _ = server.join()
    return ms


def test_a_close_notify_alone_cancels_the_handler() raises:
    var ms = after_close_notify(False)
    assert_true(ms >= 0, String("the exchange failed before the close_notify: ", ms))
    assert_true(ms < 1000, String("the server took ", ms, " ms to notice a client that left by close_notify"))


def test_a_close_notify_after_a_further_request_cancels_nothing() raises:
    """Bytes of a further request come first: the guard goes off, the
    requests are answered in turn, and the first one's handler is left to
    its thirty seconds (the client is gone long before; the stop ends it)."""
    var ms = after_close_notify(True)
    assert_true(ms >= 3000, String("a pipelined request's handler was cancelled, or the exchange failed: ", ms))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
