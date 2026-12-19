# A TLS session that rests between its requests. A server session that waits
# for its peer a second or more after it last did so frees what its record
# keys can be made again from (mojo_http/tls/session.mojo's `_rest`,
# `RecordKeys.park`), and the next record makes it again. Seen from the
# client nothing changes: requests after a rest are answered as the ones
# that follow each other are, in order and whole, and the records keep their
# sequence. (What parked keys do record by record is tests/tls/test_record.mojo;
# that a held connection is smaller for it is measured, bench/README.md.)
#
# The client is the TLS client session driven by hand, over a real socket.

from std.pathlib import Path
from std.testing import assert_equal, TestSuite

from mojo_http.http import HttpServer, Request, Response, Router
from mojo_http.net import connect
from mojo_http.runtime import Runtime, now_ns, sleep_ms
from mojo_http.tls.client import (
    VERIFY_NONE,
    tls_client_free,
    tls_client_new,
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
comptime BODY = 3000
"""Bytes in a response's body: the response is a record of its own size, and
`/big` is several."""


def hello(req: Request, res: Response):
    res.text(String("x") * BODY)


def big(req: Request, res: Response):
    res.text(String("y") * (20 * BODY))


def start() raises -> HttpServer:
    var r = Router()
    r.get("/hello", hello)
    r.get("/big", big)
    var cert = Path(String(DATA, "server_cert.pem")).read_text()
    var key = Path(String(DATA, "server_key.pem")).read_text()
    return HttpServer.start_tls(r^, "127.0.0.1", 0, cert, key, workers=1)


def answers(plain: List[UInt8], filled: Int) -> Int:
    """Whole 200 responses in the first `filled` bytes of `plain`, each with
    the body its Content-Length gives, all of one letter: how many, or -1 if
    what is there is not that."""
    var text = String()
    for i in range(filled):
        text += chr(Int(plain[i]))
    var count = 0
    var at = 0
    while at < text.byte_length():
        var rest = String(text[byte=at:])
        if not rest.startswith("HTTP/1.1 200 OK\r\n"):
            return -1 if rest.byte_length() >= 17 else count
        var end = rest.find("\r\n\r\n").or_else(-1)
        if end < 0:
            return count
        var mark = rest.find("Content-Length: ").or_else(-1)
        if mark < 0 or mark > end:
            return -1
        var digits = String(rest[byte=mark + 16 : rest.find("\r\n", mark).or_else(-1)])
        var n = 0
        try:
            n = Int(digits)
        except:
            return -1
        if n != BODY and n != 20 * BODY:
            return -1
        if rest.byte_length() < end + 4 + n:
            return count
        var body = String(rest[byte=end + 4 : end + 4 + n])
        var letter = "x" if n == BODY else "y"
        if body != String(letter) * n:
            return -1
        count += 1
        at += end + 4 + n
    return count


__async def rests(port: Int) -> Int:
    """One session: requests after rests of over a second, requests that
    follow each other, and a large answer after a rest. The number of whole
    answers read (19 if all went well), or a negative number for where it
    failed."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return -1
    var t = tls_client_new(0, String("localhost"), List[UInt8](), verify=VERIFY_NONE)
    var plain = List[UInt8]()
    var filled = 0
    var deadline = now_ns() + 5_000_000_000
    while tls_code(t) == 0 and not tls_open(t):
        if tls_out_len(t) > 0:
            _ = __await c.stream.write_all(tls_out(t), tls_out_len(t))
            tls_sent(t)
        var r = __await c.stream.read_until(tls_room(t), tls_room_len(t), deadline)
        if not r.ok() or r.n == 0:
            break
        _ = tls_received(t, r.n, plain, filled)
    var result = -2
    if tls_open(t):
        var small = String("GET /hello HTTP/1.1\r\nHost: t\r\n\r\n")
        var large = String("GET /big HTTP/1.1\r\nHost: t\r\n\r\n")
        var want = 0
        result = 0
        # Each step: rest this long, then this many requests at once (0: the
        # large one). After a rest come several requests one by one, each
        # answered in a record of its own before the next is sent: a sealing
        # context that was made again where it must not be (AES-GCM's, which
        # keeps its nonces in order) seals the first record or two after the
        # rest and refuses one soon after, so it is such a run that shows it.
        var steps: List[Int] = [
            1100, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 3,
            1100, 1, 0, 1, 0, 1, 0, 1, 0, 1,
            1100, 0, 0, 1, 0, 1,
            1100, 2, 30, 1,
        ]
        var k = 0
        while k < len(steps) and result >= 0:
            if steps[k] > 0:
                _ = __await sleep_ms(steps[k])
            var n = steps[k + 1]
            var sealed = True
            if n == 0:
                sealed = tls_seal(t, Int(large.unsafe_ptr()), large.byte_length())
                want += 1
            for _ in range(n):
                sealed = sealed and tls_seal(t, Int(small.unsafe_ptr()), small.byte_length())
                want += 1
            if not sealed:
                result = -3
                break
            _ = __await c.stream.write_all(tls_out(t), tls_out_len(t))
            tls_sent(t)
            var until = now_ns() + 5_000_000_000
            while answers(plain, filled) >= 0 and answers(plain, filled) < want:
                var r = __await c.stream.read_until(tls_room(t), tls_room_len(t), until)
                if not r.ok() or r.n == 0:
                    result = -4
                    break
                if tls_received(t, r.n, plain, filled) != 0:
                    result = -5
                    break
                if tls_out_len(t) > 0:  # an answer of the session's own (a KeyUpdate asked of us)
                    _ = __await c.stream.write_all(tls_out(t), tls_out_len(t))
                    tls_sent(t)
            if result >= 0:
                result = answers(plain, filled)
                if result != want:
                    result = -6 if result >= 0 else -7
            k += 2
        _ = small
        _ = large
    c.stream.close()
    tls_client_free(t)
    return result


def test_a_session_that_rests_between_requests_is_answered_as_before() raises:
    var server = start()
    var rt = Runtime()
    var got = rt.block_on(rests(server.port()))
    _ = rt^
    server.shutdown(grace_ms=1000)
    _ = server.join()
    assert_equal(got, 19)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
