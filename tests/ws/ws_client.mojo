# The WebSocket client (mojo_http/client/websocket.mojo) as the Autobahn
# testsuite's fuzzing server wants one (scripts/ws-client-autobahn.sh):
# ask how many cases there are, run each (echo every message until the
# server closes), then have the reports written.
#
#   ws_client PORT [FIRST LAST]

from std.os import abort
from std.sys import argv

from mojo_http.client.client import Client, ClientTlsConfig
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import Request
from mojo_http.client.websocket import ClientWebSocket, connect_websocket
from mojo_http.http.websocket import WS_TEXT
from mojo_http.runtime import Runtime, now_ns

comptime AGENT = "mojo-http-client"


@no_inline
def make_client() -> Client:
    try:
        return Client(ClientTlsConfig(), capacity=4, per_origin=0)
    except e:
        abort(String(e))


@no_inline
def make(port: Int, path: String) -> Request:
    try:
        return Request(String("ws://127.0.0.1:", port, path))
    except e:
        abort(String(e))


@no_inline
def connected(var o: TaskOutcome[ClientWebSocket]) -> ClientWebSocket:
    if o.is_success():
        return o.take_value()
    print("connect failed:", o.error.message, flush=True)
    return ClientWebSocket(0)


@no_inline
def count_of(ws: ClientWebSocket, kind: Int) -> Int:
    if kind != WS_TEXT:
        abort("no case count from the fuzzing server")
    try:
        return Int(String(ws.message()))
    except:
        abort("the case count isn't a number")


@no_inline
def message_at(ws: ClientWebSocket) -> Int:
    return Int(ws.message_bytes().unsafe_ptr())


@no_inline
def message_len(ws: ClientWebSocket) -> Int:
    return len(ws.message_bytes())


@no_inline
def soon() -> Int:
    return now_ns() + 2_000_000_000


@no_inline
def progress(i: Int, n: Int):
    if i % 50 == 0 or i == n:
        print("case", i, "of", n, flush=True)


__async def run(port: Int, first: Int, last: Int) -> Int:
    var client = make_client()
    var count_req = make(port, "/getCaseCount")
    var o = __await connect_websocket(client, count_req)
    var counter = connected(o^)
    var kind = __await counter.receive()
    var n = count_of(counter, kind)
    _ = __await counter.close()
    _ = __await counter.wait_closed(soon())
    _ = counter^
    var i = max(first, 1)
    var stop = min(last, n) if last > 0 else n
    while i <= stop:
        var req = make(port, String("/runCase?case=", i, "&agent=", AGENT))
        var oc = __await connect_websocket(client, req, max_message=67108864)
        var ws = connected(oc^)
        var k = __await ws.receive()
        while k > 0:
            _ = __await ws.send_bytes(message_at(ws), message_len(ws), k == WS_TEXT)
            k = __await ws.receive()
        _ = __await ws.wait_closed(soon())
        _ = ws^
        progress(i, stop)
        i += 1
    var report_req = make(port, String("/updateReports?agent=", AGENT))
    var orp = __await connect_websocket(client, report_req)
    var reporter = connected(orp^)
    _ = __await reporter.receive()
    _ = __await reporter.wait_closed(soon())
    return 0


def main() raises:
    var args = argv()
    if len(args) < 2:
        abort("usage: ws_client PORT [FIRST LAST]")
    var first = Int(String(args[2])) if len(args) > 3 else 1
    var last = Int(String(args[3])) if len(args) > 3 else 0
    var rt = Runtime()
    _ = rt.block_on(run(Int(String(args[1])), first, last))
