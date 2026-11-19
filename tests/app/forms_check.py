"""The Forms application (examples/forms), checked as one: what
examples/forms/README.md lists under "What it has to pass", in its order.

    python forms_check.py GATEWAY_PORT API_PORT SUMMARIZER_PORT STUBS_DIR API_PID SUMMARIZER_PID PG_CONTAINER

Everything but gRPC goes through the gateway. scripts/app-check.sh starts
PostgreSQL and the three programs, and generates the gRPC stubs.
"""

import base64
import concurrent.futures
import http.client
import json
import os
import signal
import socket
import struct
import subprocess
import sys
import threading
import time

import grpc

GATEWAY, API, SUMMARIZER = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
sys.path.insert(0, sys.argv[4])
API_PID, SUMMARIZER_PID, PG = int(sys.argv[5]), int(sys.argv[6]), sys.argv[7]
import forms_pb2 as pb  # noqa: E402
import forms_pb2_grpc as rpc  # noqa: E402

failed = 0
passed = 0


def check(name, ok, got=None):
    global failed, passed
    if ok:
        passed += 1
        print("ok  ", name, flush=True)
    else:
        failed += 1
        print("FAIL", name, "" if got is None else ": %r" % (got,), flush=True)


def call(method, path, body=None, port=GATEWAY, timeout=15, headers=None):
    """A request: (status, the JSON or text of the answer)."""
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    h = dict(headers or {})
    data = None
    if body is not None:
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        h.setdefault("Content-Type", "application/json")
    try:
        conn.request(method, path, body=data, headers=h)
        r = conn.getresponse()
        text = r.read()
        try:
            return r.status, json.loads(text)
        except ValueError:
            return r.status, text.decode("utf-8", "replace")
    finally:
        conn.close()


FIELDS = [
    {"name": "dish", "kind": "choice", "choices": ["soup", "salad"]},
    {"name": "count", "kind": "number"},
    {"name": "note", "kind": "text", "required": False},
]
GOOD = {"answers": [{"name": "dish", "value": "soup"}, {"name": "count", "value": "2"}]}


def make_form(title="Lunch", limit=1000):
    status, form = call("POST", "/forms", {"title": title, "fields": FIELDS, "max_submissions": limit})
    assert status == 201, (status, form)
    return form["id"]


def submit(form_id, answers=GOOD, query=""):
    return call("POST", "/forms/%d/submissions%s" % (form_id, query), answers)


class Listener:
    """A WebSocket to a form's live feed (RFC 6455, as much as the feed needs)."""

    def __init__(self, form_id, port=GATEWAY):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=10)
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall(
            ("GET /forms/%d/live HTTP/1.1\r\nHost: forms\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
             "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n" % (form_id, key)).encode()
        )
        self.buf = b""
        while b"\r\n\r\n" not in self.buf:
            part = self.sock.recv(4096)
            if not part:
                raise ConnectionError("closed during the handshake")
            self.buf += part
        head, self.buf = self.buf.split(b"\r\n\r\n", 1)
        self.status = int(head.split(b" ")[1])

    def _need(self, n, deadline):
        while len(self.buf) < n:
            self.sock.settimeout(max(deadline - time.monotonic(), 0.01))
            part = self.sock.recv(65536)
            if not part:
                raise ConnectionError("closed")
            self.buf += part

    def frame(self, timeout=5):
        """The next frame: (opcode, payload); (None, None) at the timeout."""
        deadline = time.monotonic() + timeout
        try:
            self._need(2, deadline)
            n = self.buf[1] & 0x7F
            head = 2
            if n == 126:
                self._need(4, deadline)
                n = struct.unpack(">H", self.buf[2:4])[0]
                head = 4
            elif n == 127:
                self._need(10, deadline)
                n = struct.unpack(">Q", self.buf[2:10])[0]
                head = 10
            self._need(head + n, deadline)
        except (socket.timeout, TimeoutError):
            return None, None
        op = self.buf[0] & 0x0F
        payload = self.buf[head : head + n]
        self.buf = self.buf[head + n :]
        return op, payload

    def messages(self, count, timeout=10):
        """Up to `count` text messages, as JSON."""
        out = []
        deadline = time.monotonic() + timeout
        while len(out) < count and time.monotonic() < deadline:
            op, payload = self.frame(max(deadline - time.monotonic(), 0.01))
            if op is None or op == 8:
                break
            if op == 1:
                out.append(json.loads(payload))
        return out

    def close(self, code=1000):
        mask = os.urandom(4)
        body = struct.pack(">H", code)
        self.sock.sendall(bytes([0x88, 0x80 | len(body)]) + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(body)))
        self.frame(2)
        self.sock.close()

    def vanish(self):
        self.sock.close()


def listeners(form_id):
    return call("GET", "/forms/%d/listeners" % form_id)[1]


def until(what, timeout=5):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if what():
            return True
        time.sleep(0.05)
    return False


def events(path, port=GATEWAY, timeout=20, leave_after=None):
    """A server-sent event stream: [(event, data, seconds since the request)]."""
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    start = time.monotonic()
    conn.request("GET", path, headers={"Accept": "text/event-stream"})
    r = conn.getresponse()
    out = []
    if r.status != 200:
        body = r.read()
        conn.close()
        return r.status, body
    event = "message"
    data = []
    try:
        while True:
            line = r.readline()
            if not line:
                break
            line = line.rstrip(b"\r\n").decode()
            if line.startswith("event:"):
                event = line[6:].strip()
            elif line.startswith("data:"):
                data.append(line[5:].strip())
            elif line == "" and data:
                out.append((event, "\n".join(data), time.monotonic() - start))
                event, data = "message", []
                if leave_after is not None and len(out) >= leave_after:
                    break
    except (http.client.IncompleteRead, ConnectionError, socket.timeout, TimeoutError):
        pass
    conn.close()
    return 200, out


def summarizer_stats():
    return call("GET", "/stats", port=SUMMARIZER)[1]


def checksum(data):
    h = 0
    for b in data:
        h = (h * 31 + b) % 1000000007
    return h


def main():
    # ------------------------------------------------------------ it works
    status, made = call(
        "POST", "/forms", {"title": "Lunch", "fields": FIELDS, "max_submissions": 3, "opens_at": "09:30", "retention": "PT90M"}
    )
    check("1. a form is made", status == 201 and len(made.get("owner_token", "")) == 32 and made["title"] == "Lunch", (status, made))
    form = made["id"]
    status, read = call("GET", "/forms/%d" % form)
    check("... and read back without its token, its time and duration as Python writes them",
          status == 200 and "owner_token" not in read and read["opens_at"] == "09:30:00" and read["retention"] == "PT1H30M"
          and read["submissions"] == 0 and read["fields"][2] == {"name": "note", "kind": "text", "required": False, "choices": []},
          (status, read))
    status, doc = call("GET", "/openapi.json")
    schemas = doc.get("components", {}).get("schemas", {}) if status == 200 else {}
    check("... the document: the response model has no token, the list its bounds, the time its format",
          "owner_token" not in schemas.get("FormOut", {}).get("properties", {"owner_token": 1})
          and schemas.get("FormIn", {}).get("properties", {}).get("fields", {}).get("maxItems") == 50
          and "time" in json.dumps(schemas.get("FormIn", {}).get("properties", {}).get("opens_at", {})), sorted(schemas))
    for name, change, kind in (
        ("an empty title", {"title": ""}, "string_too_short"),
        ("fifty-one fields", {"fields": [{"name": "f%d" % i, "kind": "text"} for i in range(51)]}, "too_long"),
        ("a time that isn't one", {"opens_at": "25:00"}, "time_parsing"),
        ("a duration that isn't one", {"retention": "soon"}, "time_delta_parsing"),
        ("a kind of field there isn't", {"fields": [{"name": "a", "kind": "date"}]}, "literal_error"),
        ("a field name with a space", {"fields": [{"name": "my field", "kind": "text"}]}, "string_pattern_mismatch"),
    ):
        body = {"title": "T", "fields": FIELDS}
        body.update(change)
        status, got = call("POST", "/forms", body)
        kinds = [e.get("type") for e in got.get("detail", [])] if isinstance(got, dict) and isinstance(got.get("detail"), list) else got
        check("... refused: %s (%s)" % (name, kind), status == 422 and kinds == [kind], (status, kinds))

    status, first = submit(form)
    check("2. a submission is numbered 1", status == 201 and first["seq"] == 1 and first["form_id"] == form and first["answers"] == GOOD["answers"],
          (status, first))
    for name, answers, why in (
        ("an unknown field", [{"name": "dish", "value": "soup"}, {"name": "count", "value": "1"}, {"name": "extra", "value": "x"}], "no field 'extra'"),
        ("a missing one", [{"name": "dish", "value": "soup"}], "'count' is required"),
        ("a word for a number", [{"name": "dish", "value": "soup"}, {"name": "count", "value": "two"}], "takes a number"),
        ("a choice not offered", [{"name": "dish", "value": "pizza"}, {"name": "count", "value": "1"}], "one of its choices"),
        ("a field twice", [{"name": "dish", "value": "soup"}, {"name": "dish", "value": "salad"}, {"name": "count", "value": "1"}], "answered twice"),
    ):
        status, got = submit(form, {"answers": answers})
        check("... refused: %s" % name, status == 422 and why in str(got.get("detail")), (status, got))
    status, listed = call("GET", "/forms/%d/submissions" % form)
    check("... and nothing of those was stored", status == 200 and [s["seq"] for s in listed] == [1], listed)
    check("... a missing form is 404", submit(999999)[0] == 404)
    check("... seq 2 and 3", [submit(form)[1].get("seq"), submit(form)[1].get("seq")] == [2, 3])
    status, got = submit(form)
    check("... a full form is 409", status == 409 and "no more" in got.get("detail", ""), (status, got))

    feed = make_form("Feed")
    other = make_form("Other")
    ears = [Listener(feed) for _ in range(3)]
    stranger = Listener(other)
    check("3. the live feed: WebSockets through the gateway", all(e.status == 101 for e in ears + [stranger]), [e.status for e in ears])
    check("... counted on whichever workers they are", until(lambda: listeners(feed) == 3 and listeners(other) == 1), (listeners(feed), listeners(other)))
    for i in range(20):
        submit(feed, {"answers": [{"name": "dish", "value": "salad"}, {"name": "count", "value": str(i)}]})
    heard = [e.messages(20) for e in ears]
    check("... twenty submissions reach each listener, in order",
          all([m["seq"] for m in h] == list(range(1, 21)) and h[7]["answers"][1]["value"] == "7" for h in heard), [len(h) for h in heard])
    check("... and a listener to another form hears nothing", stranger.messages(1, timeout=0.5) == [])

    status, got = events("/forms/%d/summary?delay_ms=40" % feed)
    words = [d for e, d, _ in got if e == "token"] if status == 200 else []
    check("4. the summary, through the API and the gateway", status == 200 and " ".join(words).startswith("This form has 20 submissions") and got[-1][0] == "end",
          (status, got[-3:] if status == 200 else got))
    check("... a word at a time: the first long before the last", status == 200 and len(got) > 10 and got[0][2] + 0.3 < got[-1][2],
          (got[0][2], got[-1][2]) if status == 200 and got else got)

    blob = os.urandom(1 << 20) * 16
    # (The checksum of sixteen copies, from one copy's: Python is slow at this.)
    one = checksum(blob[: 1 << 20])
    shift = pow(31, 1 << 20, 1000000007)
    total = 0
    for _ in range(16):
        total = (total * shift + one) % 1000000007
    want = {"bytes": len(blob), "checksum": total}
    status, got = call("POST", "/forms/%d/attachments" % feed, blob, headers={"Content-Type": "application/octet-stream"}, timeout=60)
    check("5. an attachment of 16 MiB with its length", status == 200 and got == want, (status, got, want))

    def pieces():
        for i in range(0, len(blob), 300000):
            yield blob[i : i + 300000]

    conn = http.client.HTTPConnection("127.0.0.1", GATEWAY, timeout=60)
    conn.request("POST", "/forms/%d/attachments" % feed, body=pieces(), encode_chunked=True)  # (no length: chunked)
    r = conn.getresponse()
    got = json.loads(r.read())
    conn.close()
    check("... and in chunks", r.status == 200 and got == want, (r.status, got))

    channel = grpc.insecure_channel("127.0.0.1:%d" % GATEWAY)  # (gRPC goes through the gateway too)
    stub = rpc.FormsStub(channel)
    stats = stub.GetStats(pb.FormRef(form_id=feed), timeout=5)
    check("6. gRPC: GetStats", stats.title == "Feed" and stats.submissions == 20 and stats.max_submissions == 1000, stats)
    try:
        stub.GetStats(pb.FormRef(form_id=999999), timeout=5)
        check("... a missing form", False, "answered")
    except grpc.RpcError as e:
        check("... a missing form: NOT_FOUND", e.code() == grpc.StatusCode.NOT_FOUND, e.code())
    watch = stub.Watch(pb.FormRef(form_id=other), timeout=20)
    seen = []

    def read_watch():
        try:
            for ev in watch:
                seen.append(ev)
        except grpc.RpcError:
            pass

    reader = threading.Thread(target=read_watch, daemon=True)
    reader.start()
    until(lambda: listeners(other) == 2)
    for _ in range(5):
        submit(other)
    until(lambda: len(seen) >= 5)
    check("... Watch: five submissions as they are made", [e.seq for e in seen] == [1, 2, 3, 4, 5] and json.loads(seen[0].json)["form_id"] == other,
          [e.seq for e in seen])
    watch.cancel()
    reader.join(5)
    check("... and its mailbox goes when the call is cancelled", until(lambda: listeners(other) == 1), listeners(other))

    # ------------------------------------------------------------- failure
    status, got = events("/forms/%d/summary?delay_ms=20&fail_after=5" % feed)
    check("7. the summarizer breaks off: an error event ends the client's stream",
          status == 200 and 3 <= len([1 for e, _, _ in got if e == "token"]) <= 6 and got[-1][0] == "error", got[-2:] if status == 200 else got)
    start = time.monotonic()
    status, got = events("/forms/%d/summary?delay_ms=20&stall_after=4" % feed)
    took = time.monotonic() - start
    check("... it stops talking: the same, at the idle limit",
          status == 200 and got and got[-1][0] == "error" and 1.5 < took < 8, (took, got[-2:] if status == 200 else got))

    # -------------------------------------------------------- cancellation
    before = summarizer_stats()
    status, got = events("/forms/%d/summary?delay_ms=100" % feed, leave_after=3)
    check("9. a client leaves in the middle of a summary: the summarizer's stream is stopped",
          status == 200 and until(lambda: summarizer_stats()["stopped"] == before["stopped"] + 1), (before, summarizer_stats()))

    held = make_form("Held")
    submit(held)
    conn = http.client.HTTPConnection("127.0.0.1", GATEWAY, timeout=10)
    conn.request("POST", "/forms/%d/submissions?hold_ms=1500" % held, body=json.dumps(GOOD), headers={"Content-Type": "application/json"})
    time.sleep(0.4)
    conn.sock.close()  # (gone, without a word)
    time.sleep(1.6)
    status, listed = call("GET", "/forms/%d/submissions" % held)
    check("10. a client leaves with its transaction open: rolled back", [s["seq"] for s in listed] == [1], listed)
    status, got = submit(held)
    check("... its number is the next submission's", status == 201 and got["seq"] == 2, (status, got))
    oks = [submit(held)[0] for _ in range(20)]
    check("... and the pool is whole", oks == [201] * 20 and call("GET", "/forms/%d" % held)[1]["submissions"] == 22, oks)

    start = time.monotonic()
    try:
        stub.GetStats(pb.FormRef(form_id=feed, slow_ms=3000), timeout=0.3)
        check("11. a gRPC call past its deadline", False, "answered")
    except grpc.RpcError as e:
        check("11. a gRPC call past its deadline: DEADLINE_EXCEEDED, when it passed",
              e.code() == grpc.StatusCode.DEADLINE_EXCEEDED and time.monotonic() - start < 1.5, (e.code(), time.monotonic() - start))
    check("... and the next call is answered", stub.GetStats(pb.FormRef(form_id=feed), timeout=5).submissions == 20)

    ears[0].close()
    check("12. a listener closes: the count follows", until(lambda: listeners(feed) == 2), listeners(feed))
    ears[1].vanish()
    check("... another vanishes: it follows", until(lambda: listeners(feed) == 1), listeners(feed))

    # --------------------------------------------------------- concurrency
    ten = make_form("Ten", limit=10)
    with concurrent.futures.ThreadPoolExecutor(50) as pool:
        got = list(pool.map(lambda _: submit(ten), range(50)))
    codes = sorted(s for s, _ in got)
    seqs = sorted(b["seq"] for s, b in got if s == 201)
    check("13. fifty at once to a form that takes ten: ten accepted, forty 409", codes == [201] * 10 + [409] * 40, codes)
    check("... numbered 1 to 10, and counted so", seqs == list(range(1, 11)) and call("GET", "/forms/%d" % ten)[1]["submissions"] == 10, seqs)

    many = [make_form("Many %d" % i) for i in range(8)]
    hearers = [Listener(f) for f in many]
    until(lambda: all(listeners(f) == 1 for f in many))
    with concurrent.futures.ThreadPoolExecutor(40) as pool:
        got = list(pool.map(lambda i: (many[i % 8], submit(many[i % 8])), range(200)))
    check("14. two hundred at once across eight forms: all accepted", all(s == 201 for _, (s, _) in got), [s for _, (s, _) in got if s != 201][:5])
    ok = True
    for f, hearer in zip(many, hearers):
        stored = [s["seq"] for s in call("GET", "/forms/%d/submissions?limit=1000" % f)[1]]
        heard_seqs = [m["seq"] for m in hearer.messages(25)]
        if stored != list(range(1, 26)) or heard_seqs != list(range(1, 26)):
            ok = (f, stored, heard_seqs)
            break
    check("... each form's numbers run 1 to 25, and its listener heard exactly those, in order", ok is True, ok)
    for hearer in hearers:
        hearer.close()

    row = make_form("Row")
    results = {}

    def slow():
        results["slow"] = (submit(row, query="?hold_ms=800"), time.monotonic())

    t = threading.Thread(target=slow)
    start = time.monotonic()
    t.start()
    time.sleep(0.2)
    results["fast"] = (submit(row), time.monotonic())
    t.join()
    (s1, b1), _ = results["slow"]
    (s2, b2), fast_at = results["fast"]
    check("15. a submission that arrives while another holds the form's row waits, and takes the next number",
          s1 == 201 and s2 == 201 and b1["seq"] == 1 and b2["seq"] == 2 and fast_at - start > 0.7, (b1, b2, fast_at - start))

    # ------------------------------------------- failure: the database goes
    subprocess.run(["docker", "restart", "-t", "0", PG], capture_output=True, timeout=60)
    start = time.monotonic()
    status, health = call("GET", "/health")
    quick = time.monotonic() - start
    check("8. PostgreSQL restarted under the API: /health answers quickly either way", quick < 4, (quick, health))
    back = until(lambda: call("GET", "/health")[1].get("database") is True, timeout=40)
    check("... and says so when it is back", back)
    worked = until(lambda: submit(row)[0] == 201, timeout=20)
    status, listed = call("GET", "/forms/%d/submissions" % row)
    check("... submissions work again, with nothing lost", worked and [s["seq"] for s in listed][:2] == [1, 2] and len(listed) >= 3,
          (worked, [s["seq"] for s in listed]))

    # ------------------------------------------------------- the summarizer gone
    os.kill(SUMMARIZER_PID, signal.SIGKILL)
    time.sleep(0.3)
    status, got = events("/forms/%d/summary" % feed)
    check("7. ... the summarizer is gone: 502", status == 502 and b"summarizer" in got, (status, got))

    # ------------------------------------------------------------ stopping
    last = Listener(feed)
    until(lambda: listeners(feed) == 2)
    results.clear()
    t = threading.Thread(target=lambda: results.update(slow=submit(row, query="?hold_ms=700")))
    t.start()
    time.sleep(0.2)
    os.kill(API_PID, signal.SIGTERM)
    op, payload = last.frame(8)
    while op is not None and op != 8:
        op, payload = last.frame(8)
    check("16. SIGTERM: a listener's WebSocket is closed with 1001", op == 8 and struct.unpack(">H", payload[:2])[0] == 1001, (op, payload))
    t.join(10)
    check("... a submission in its transaction is answered", results.get("slow", (0,))[0] == 201, results.get("slow"))

    def gone():
        try:
            os.kill(API_PID, 0)
            with open("/proc/%d/stat" % API_PID) as f:
                return f.read().split()[2] == "Z"
        except (ProcessLookupError, FileNotFoundError):
            return True

    check("... and the API exits within its grace period", until(gone, timeout=14))
    channel.close()
    print("%d checks, %d failed" % (passed + failed, failed), flush=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
