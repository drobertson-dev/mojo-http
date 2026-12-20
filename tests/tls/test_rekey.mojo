# KeyUpdate (RFC 8446 4.6.3) between the outbound TLS client
# (mojo_http/tls/client.mojo) and a server session
# (mojo_http/tls/session.mojo), in memory, the records carried here: the
# records a write has been given stay where they are while the server asks
# for new keys, and the answer waits behind them; one answer waits at a
# time, on either side, however often the peer asks before it reads; each
# request is answered when the answers are read; and a run of KeyUpdates
# with no application data between them ends at the 33rd. Then a server
# session on a socket whose send is waiting for room when the client asks
# for new keys: its read does not wait for room in the send's place. The
# client's side with sockets and two tasks is in
# tests/client/test_websocket.mojo.

from std.memory import alloc, Layout, unsafe_memcpy
from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.http.buffer import ByteBuf
from mojo_http.net import TcpListener, connect
from mojo_http.net.transport import WANT_READ, WANT_WRITE
from mojo_http.platform.socket import SO_RCVBUF, SO_SNDBUF, SOL_SOCKET, sys_setsockopt_int
from mojo_http.runtime import Runtime, now_ns, sleep_ms, spawn
from mojo_http.runtime.io import src_at
from mojo_http.tls.client import (
    ERR_TLS_CLIENT,
    VERIFY_NONE,
    _tls as _client,
    _update_write,
    tls_client_free,
    tls_client_new,
    tls_code,
    tls_open,
    tls_out,
    tls_out_len,
    tls_out_take,
    tls_received,
    tls_reusable,
    tls_room,
    tls_room_len,
    tls_seal,
    tls_sent,
    tls_sent_part,
    tls_taken,
    tls_taken_len,
    tls_taken_sent,
    tls_why,
)
from mojo_http.tls.keys import MAX_HASH
from mojo_http.tls.record import CT_APPLICATION_DATA, HEADER_LEN, MAX_CIPHERTEXT, sealed_len
from mojo_http.tls.session import (
    TlsConfig,
    TlsTransport,
    _FAILED,
    _fail,
    _process_record,
    _tls,
    quic_free,
    tls_is_open,
    tls_key_update,
)
from mojo_http.tls.x509 import TrustStore

comptime D = "tests/tls/data/"
comptime ANSWER = 27
"""A KeyUpdate as a record: 5 bytes, their type, the header and the tag."""


def read_text(name: StringSpan) raises -> String:
    with open(String(D, name), "r") as f:
        return f.read()


struct Pair(Movable):
    """A client session and a server session, and what each has said."""

    var client: Int
    var server: Int
    var alert: Int
    """The server's alert (0: none)."""
    var app: List[UInt8]
    """Application data the client received."""
    var filled: Int
    var got: List[UInt8]
    """Application data the server received."""
    var secret: List[UInt8]
    var moves: Int
    """The times the client's traffic secret has moved on, as the server
    has it: the client's KeyUpdates."""

    def __init__(out self, cfg: TlsConfig, store: TrustStore):
        self.client = tls_client_new(store.store, "example.test", List[UInt8]())
        self.server = TlsTransport.open(0, 0, Int(Pointer(to=cfg)))
        self.alert = 0
        self.app = List[UInt8]()
        self.filled = 0
        self.got = List[UInt8]()
        self.secret = List[UInt8](length=MAX_HASH, fill=0)
        self.moves = 0

    def __deinit__(deinit self):
        tls_client_free(self.client)
        quic_free(self.server)

    def give_server(mut self, at: Int, n: Int):
        """`n` bytes of the client's to the server, each record handled."""
        var t = _tls(self.server)
        t[].rx.append(at, n)
        while t[].state != _FAILED:
            var step = _process_record(t)
            if step < 0:
                _fail(t, -step)
                self.alert = -step
                break
            if step == 0:
                break
            var moved = False
            for i in range(MAX_HASH):
                if self.secret[i] != t[].client_secret[i]:
                    moved = True
                self.secret[i] = t[].client_secret[i]
            if moved:
                self.moves += 1
            for i in range(t[].plain_left):
                self.got.append(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=t[].rx.read_ptr() + i)[])
            t[].consume_plain(t[].plain_left)

    def to_server(mut self) -> Bool:
        """The client's records to the server: whether there were any."""
        var n = tls_out_len(self.client)
        if n == 0:
            return False
        self.give_server(tls_out(self.client), n)
        tls_sent(self.client)
        return True

    def to_client(mut self) -> Bool:
        var t = _tls(self.server)
        var n = t[].tx.readable()
        if n == 0:
            return False
        var at = 0
        while at < n and tls_code(self.client) == 0:
            var k = min(n - at, tls_room_len(self.client))
            unsafe_memcpy(
                dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=tls_room(self.client)),
                src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=t[].tx.read_ptr() + at),
                count=k,
            )
            _ = tls_received(self.client, k, self.app, self.filled)
            at += k
        t[].tx.clear()
        t[].answer_waits = False
        return True

    def handshake(mut self):
        for _ in range(8):
            var moved = self.to_server()
            moved = self.to_client() or moved
            if not moved:
                break
        self.moves = 0
        self.got.clear()

    # Queries as methods: `self` lives through each call.
    def code(self) -> Int:
        return tls_code(self.client)

    def why(self) -> String:
        return tls_why(self.client)

    def is_open(self) -> Bool:
        return tls_open(self.client)

    def unsent(self) -> Int:
        return tls_out_len(self.client)

    def server_unsent(self) -> Int:
        return _tls(self.server)[].tx.readable()

    def asks(mut self, times: Int) -> Bool:
        """The server asks for new keys `times` times (and moves its own)."""
        var ok = True
        for _ in range(times):
            ok = tls_key_update(self.server, True) and ok
        return ok

    def says(mut self, text: StringSpan) -> Bool:
        """Application data from the server, sealed behind what waits."""
        var t = _tls(self.server)
        return t[].write.seal(t[].tx, CT_APPLICATION_DATA, Int(text.unsafe_ptr()), text.byte_length())

    def client_asks(mut self, times: Int) -> Bool:
        var ok = True
        for _ in range(times):
            ok = _update_write(_client(self.client), request=True) and ok
        return ok

    def seals(mut self, data: List[UInt8]) -> Bool:
        return tls_seal(self.client, Int(data.unsafe_ptr()), len(data))

    def takes(mut self) -> Int:
        return tls_out_take(self.client)

    def taken(self) -> Int:
        return tls_taken(self.client)

    def taken_len(self) -> Int:
        return tls_taken_len(self.client)

    def taken_to_server(mut self):
        """What was set aside, written whole."""
        self.give_server(tls_taken(self.client), tls_taken_len(self.client))
        tls_taken_sent(self.client)

    def reusable(self) -> Bool:
        return tls_reusable(self.client)

    def part_sent(mut self, n: Int):
        tls_sent_part(self.client, n)


def config() raises -> TlsConfig:
    return TlsConfig(read_text("test_ecdsa_cert.pem"), read_text("test_ecdsa_key.pem"))


def store() raises -> TrustStore:
    return TrustStore(String(D, "test_ecdsa_cert.pem"))


def pair(cfg: TlsConfig, roots: TrustStore) raises -> Pair:
    """A pair past its handshake. The sessions hold the addresses of `cfg`
    and of the roots: both outlive the pair."""
    var p = Pair(cfg, roots)
    p.handshake()
    assert_equal(p.code(), 0, p.why())
    assert_true(p.is_open())
    return p^


def message(n: Int) -> List[UInt8]:
    var m = List[UInt8](length=n, fill=0)
    for i in range(n):
        m[i] = UInt8((i * 7 + (i >> 9)) & 0xFF)
    return m^


def copy_at(at: Int, n: Int) -> List[UInt8]:
    var out = List[UInt8](length=n, fill=0)
    unsafe_memcpy(dest=out.unsafe_ptr(), src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=at), count=n)
    return out^


def test_the_last_record_lends_its_storage_until_the_reader_finishes() raises:
    var cfg = config()
    var roots = store()
    var p = pair(cfg, roots)
    var t = _tls(p.server)
    var data = message(8193)
    assert_true(p.seals(data))
    var n = p.takes()
    t[].rx.append(p.taken(), n)
    tls_taken_sent(p.client)
    var start = t[].rx.read_ptr()
    assert_equal(_process_record(t), 1)
    assert_equal(t[].rx.read_ptr(), start + HEADER_LEN)
    assert_equal(t[].plain_left, len(data))
    var output = List[UInt8](length=len(data), fill=0)
    var ptr = Int(output.unsafe_ptr())
    assert_equal(TlsTransport.recv(0, 0, p.server, ptr, len(data)), len(data))
    assert_true(output == data)
    assert_equal(t[].rx.read_ptr(), start)
    assert_equal(t[].rx.readable(), 0)

    # The integer handles and raw pointers above do not borrow their owners.
    _ = p^
    _ = roots^
    _ = cfg^


def test_buffered_application_data_across_partial_reads_and_coalesced_records() raises:
    var cfg = config()
    var roots = store()
    var p = pair(cfg, roots)
    var t = _tls(p.server)
    var first = message(91)
    var last = message(4109)
    for size in [91, 4109]:
        var body = message(size)
        assert_true(p.seals(body))
        var n = p.takes()
        assert_equal(n, sealed_len(size))
        t[].rx.append(p.taken(), n)
        tls_taken_sent(p.client)

    # Never touch a socket. The second encrypted record must stay in rx
    # while the first is consumed, including across a partial read.
    assert_equal(TlsTransport.queued(0, 0, p.server), -1)
    var base = t[].rx.read_ptr()
    assert_equal(_process_record(t), 1)
    assert_equal(t[].rx.read_ptr(), base + HEADER_LEN)
    assert_equal(t[].rx.readable(), sealed_len(len(first)) - HEADER_LEN + sealed_len(len(last)))
    assert_equal(_process_record(t), 0)
    var output = List[UInt8](length=len(last), fill=0)
    var ptr = Int(output.unsafe_ptr())
    assert_equal(TlsTransport.recv(0, 0, p.server, ptr, 1), 1)
    assert_equal(TlsTransport.queued(0, 0, p.server), len(first) - 1)
    assert_equal(TlsTransport.recv(0, 0, p.server, ptr + 1, len(last) - 1), len(first) - 1)
    assert_true(copy_at(ptr, len(first)) == first)
    assert_equal(t[].rx.readable(), sealed_len(len(last)))
    assert_equal(_process_record(t), 1)
    assert_equal(t[].rx.read_ptr(), base + sealed_len(len(first)) + HEADER_LEN)
    assert_equal(t[].rx.readable(), sealed_len(len(last)) - HEADER_LEN)
    assert_equal(TlsTransport.queued(0, 0, p.server), len(last))
    assert_equal(TlsTransport.recv(0, 0, p.server, ptr, 512), 512)
    assert_equal(TlsTransport.recv(0, 0, p.server, ptr + 512, len(last) - 512), len(last) - 512)
    assert_true(output == last)
    assert_equal(t[].plain_left, 0)
    assert_equal(t[].rx.readable(), 0)

    # The integer handles and raw pointers above do not borrow their owners.
    _ = p^
    _ = roots^
    _ = cfg^


def test_reader_finishes_a_record_before_a_partial_next_header() raises:
    var cfg = config()
    var roots = store()
    var p = pair(cfg, roots)
    var t = _tls(p.server)
    var capacity = HEADER_LEN + MAX_CIPHERTEXT
    t[].rx = ByteBuf(capacity)
    var first = message(4097)
    var second = message(763)
    var out = List[UInt8](length=len(first), fill=0)
    var dst = Int(out.unsafe_ptr())
    for cut in range(1, HEADER_LEN):
        assert_true(p.seals(first))
        var a = p.takes()
        t[].rx.append(p.taken(), a)
        tls_taken_sent(p.client)
        assert_true(p.seals(second))
        var b = p.takes()
        t[].rx.append(p.taken(), cut)
        assert_equal(_process_record(t), 1)
        var done = 0
        while done < len(first):
            var k = min(len(first) - done, 83)
            assert_equal(TlsTransport.recv(0, 0, p.server, dst + done, k), k)
            done += k
        assert_true(out == first)
        assert_equal(t[].plain_left, 0)
        assert_equal(t[].plain_tail, 0)
        assert_equal(t[].rx.readable(), cut)
        assert_equal(_process_record(t), 0)
        t[].reserve_record()
        assert_equal(t[].rx.cap, capacity)
        assert_equal(t[].rx.writable(), capacity - cut)
        t[].rx.append(p.taken() + cut, b - cut)
        tls_taken_sent(p.client)
        assert_equal(TlsTransport.recv(0, 0, p.server, dst, len(first)), len(second))
        assert_true(copy_at(dst, len(second)) == second)
        assert_equal(t[].rx.readable(), 0)
    _ = out^
    _ = p^
    _ = roots^
    _ = cfg^


def test_records_set_aside_for_a_write_stay_while_the_server_asks_for_new_keys() raises:
    var cfg = config()
    var roots = store()
    var p = pair(cfg, roots)
    # 1,000 bytes sealed leave the session's output 2 bytes of room: an
    # answer sealed behind them would have moved them.
    var m = message(1000)
    assert_true(p.seals(m))
    var n = p.takes()
    assert_equal(n, sealed_len(1000))
    var at = p.taken()
    var records = copy_at(at, n)
    assert_equal(p.unsent(), 0)
    assert_true(p.asks(3))
    assert_true(p.to_client())
    assert_equal(p.code(), 0, p.why())
    assert_equal(p.taken(), at, "the records are where the write was told")
    assert_equal(p.taken_len(), n)
    assert_true(copy_at(p.taken(), n) == records, "and as they were sealed")
    assert_equal(p.unsent(), ANSWER, "one answer waits behind them, for three requests")
    assert_false(p.reusable())
    # The write ends; the answer is the next thing written, and what is
    # sealed after it is under the new key.
    p.taken_to_server()
    assert_equal(p.alert, 0)
    assert_equal(p.moves, 0)
    assert_equal(p.takes(), ANSWER)
    p.taken_to_server()
    assert_equal(p.moves, 1)
    var after = message(300)
    assert_true(p.seals(after))
    assert_equal(p.takes(), sealed_len(300))
    p.taken_to_server()
    assert_equal(p.alert, 0, "the server opened every record")
    assert_equal(len(p.got), 1300)
    assert_true(p.got[:1000] == m[:], "the message, as it was sealed")
    assert_true(p.got[1000:] == after[:], "and what came after the answer")
    assert_true(p.reusable())
    _ = roots^
    _ = cfg^



def test_each_request_is_answered_once_the_answer_before_it_has_gone() raises:
    var cfg = config()
    var roots = store()
    var p = pair(cfg, roots)
    for i in range(5):
        assert_true(p.asks(1))
        assert_true(p.to_client())
        assert_equal(p.unsent(), ANSWER)
        assert_true(p.says("x"))  # (application data: the run of KeyUpdates ends)
        assert_true(p.to_client())
        assert_true(p.to_server())
        assert_equal(p.moves, i + 1)
    assert_equal(p.code(), 0, p.why())
    assert_equal(p.alert, 0)
    _ = roots^
    _ = cfg^



def test_an_answer_partly_written_still_answers() raises:
    # A link's write took some of the answer: it is still the one that
    # waits, and a request that arrives now adds no second.
    var cfg = config()
    var roots = store()
    var p = pair(cfg, roots)
    assert_true(p.asks(1))
    assert_true(p.to_client())
    assert_equal(p.unsent(), ANSWER)
    p.part_sent(0)
    assert_true(p.asks(1))
    assert_true(p.to_client())
    assert_equal(p.unsent(), ANSWER)
    assert_true(p.to_server())
    assert_equal(p.moves, 1)
    assert_true(p.asks(1))
    assert_true(p.to_client())
    assert_equal(p.unsent(), ANSWER, "written, the next request has its own")
    assert_equal(p.code(), 0, p.why())
    _ = roots^
    _ = cfg^



def test_a_server_that_asks_without_reading_gets_one_answer() raises:
    var cfg = config()
    var roots = store()
    var p = pair(cfg, roots)
    for _ in range(4):
        assert_true(p.asks(8))
        assert_true(p.says("x"))
        assert_true(p.to_client())
    assert_equal(p.code(), 0, p.why())
    assert_equal(p.unsent(), ANSWER, "32 requests, none of the answers read")
    assert_true(p.to_server())
    assert_equal(p.moves, 1)
    var m = message(100)
    assert_true(p.seals(m))
    assert_true(p.to_server())
    assert_equal(p.alert, 0)
    assert_equal(len(p.got), 100)
    _ = roots^
    _ = cfg^



def test_a_run_of_key_updates_ends_at_the_33rd() raises:
    var cfg = config()
    var roots = store()
    var p = pair(cfg, roots)
    assert_true(p.asks(32))
    assert_true(p.to_client())
    assert_equal(p.code(), 0, p.why())
    # Application data ends the run.
    assert_true(p.says("x"))
    assert_true(p.asks(32))
    assert_true(p.to_client())
    assert_equal(p.code(), 0, p.why())
    assert_true(p.asks(1))
    assert_true(p.to_client())
    assert_equal(p.code(), ERR_TLS_CLIENT)
    assert_equal(p.why(), "more than 32 TLS KeyUpdates in a row")
    _ = roots^
    _ = cfg^



def test_a_client_that_asks_without_reading_gets_one_answer() raises:
    var cfg = config()
    var roots = store()
    var p = pair(cfg, roots)
    assert_true(p.client_asks(3))
    assert_true(p.to_server())
    assert_equal(p.alert, 0)
    assert_equal(p.moves, 3)
    assert_equal(p.server_unsent(), ANSWER, "one answer waits, for three requests")
    assert_true(p.says("after"))
    assert_true(p.to_client())
    assert_equal(p.code(), 0, p.why())
    assert_equal(p.filled, 5, "the client opened what came after the answer")
    # Read, the next request has an answer of its own.
    assert_true(p.client_asks(1))
    assert_true(p.to_server())
    assert_equal(p.server_unsent(), ANSWER)
    assert_true(p.says("more"))
    assert_true(p.to_client())
    assert_equal(p.code(), 0, p.why())
    assert_equal(p.filled, 9)
    _ = roots^
    _ = cfg^

# ------------------------------------ a send that waits, and a read meanwhile

comptime CHUNK = 16384
comptime MORE = 16
"""Chunks sent after the one that waited."""
comptime ASKED = 3
comptime H_HELD = 0
"""Chunks the server sent before one had to wait (-1: none did)."""
comptime H_SEEN = 1
"""The server has the client's KeyUpdates."""
comptime H_CLAIMED = 2
"""The times a read was told to wait for room while the send waited."""
comptime H_TOTAL = 3
"""Bytes the server sent in all, once it has."""
comptime H_GOT = 4
comptime H_WRONG = 5
"""Bytes the client opened that are not the byte their place says."""
comptime H_ANSWERS = 6
"""The times the server's key moved on, as the client has it."""
comptime H_FAILED = 7
comptime H_CELLS = 8


@no_inline
def cell(cells: Int, k: Int) -> Int:
    return Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=cells)[][k]


@no_inline
def set_cell(cells: Int, k: Int, v: Int):
    Pointer[List[Int], MutUntrackedOrigin](unsafe_from_address=cells)[][k] = v


@no_inline
def listen_small() -> TcpListener:
    """A listener whose connections hold little that isn't read."""
    try:
        var l = TcpListener.bind("127.0.0.1", 0)
        _ = sys_setsockopt_int(Int32(src_at(l.src)[].fd), SOL_SOCKET, SO_SNDBUF, 65536)
        return l
    except:
        return TcpListener(0, 0)


@no_inline
def small_input(src: Int):
    _ = sys_setsockopt_int(Int32(src_at(src)[].fd), SOL_SOCKET, SO_RCVBUF, 65536)


@no_inline
def server_reads(src: Int, gen: Int, st: Int) -> Int:
    """One `recv` of the server session's (what it opens is dropped)."""
    var room = List[UInt8](length=4096, fill=0)
    var n = TlsTransport.recv(src, gen, st, Int(room.unsafe_ptr()), len(room))
    _ = room^
    return n


@no_inline
def server_sends(src: Int, gen: Int, st: Int, i: Int) -> Int:
    """One `send` of chunk `i`: every byte of it is `i % 251`."""
    var chunk = List[UInt8](length=CHUNK, fill=UInt8(i % 251))
    var n = TlsTransport.send(src, gen, st, Int(chunk.unsafe_ptr()), len(chunk))
    _ = chunk^
    return n


@no_inline
def key_updates_in_a_row(st: Int) -> Int:
    """The KeyUpdates the session has taken since the last application
    data."""
    return _tls(st)[].idle


@no_inline
def fresh_secret() -> Int:
    var p = alloc(Layout[List[UInt8]].single())
    p.unsafe_ptr().unsafe_write(List[UInt8](length=MAX_HASH, fill=0))
    return Int(p^.unsafe_leak())


__async def holds(l: TcpListener, cfg: Int, cells: Int) -> Int:
    """The server: sends chunks until one must wait for room, then reads
    (the client's KeyUpdates arrive) while it waits, then sends on."""
    var a = __await l.accept()
    if not a.ok():
        return -1
    var src = a.stream.src
    var gen = a.stream.gen
    var st = TlsTransport.open(src, gen, cfg)
    var deadline = now_ns() + 60_000_000_000
    while not tls_is_open(st) and now_ns() < deadline:
        var r = server_reads(src, gen, st)
        if r != WANT_READ and r != WANT_WRITE:
            set_cell(cells, H_FAILED, 1)
            break
        _ = __await sleep_ms(1)
    var i = 0
    var sent = server_sends(src, gen, st, i)
    while sent == CHUNK and i < 4096:
        i += 1
        sent = server_sends(src, gen, st, i)
    set_cell(cells, H_HELD, i if sent == WANT_WRITE else -1)
    # The send waits. Reads meanwhile, until the client's requests are in.
    while key_updates_in_a_row(st) < ASKED and now_ns() < deadline:
        var r = server_reads(src, gen, st)
        if r == WANT_WRITE:
            set_cell(cells, H_CLAIMED, cell(cells, H_CLAIMED) + 1)
        elif r != WANT_READ:
            set_cell(cells, H_FAILED, 2)
            break
        if key_updates_in_a_row(st) < ASKED:
            _ = __await sleep_ms(1)
    if server_reads(src, gen, st) == WANT_WRITE:  # (and with nothing new to read)
        set_cell(cells, H_CLAIMED, cell(cells, H_CLAIMED) + 1)
    set_cell(cells, H_SEEN, 1)
    # The client reads now: the send that waited, called again, and more.
    var last = i + MORE
    while i <= last and now_ns() < deadline:
        sent = server_sends(src, gen, st, i)
        if sent == CHUNK:
            i += 1
        elif sent == WANT_WRITE:
            _ = __await sleep_ms(1)
        else:
            set_cell(cells, H_FAILED, 3)
            break
    set_cell(cells, H_TOTAL, i * CHUNK)
    while cell(cells, H_GOT) < i * CHUNK and cell(cells, H_FAILED) == 0 and now_ns() < deadline:
        _ = __await sleep_ms(1)
    TlsTransport.close(src, gen, st)
    return 0


@no_inline
def client_asks(t: Int) -> Bool:
    var ok = True
    for _ in range(ASKED):
        ok = _update_write(_client(t), request=True) and ok
    return ok


@no_inline
def client_checks(t: Int, cells: Int, plain: List[UInt8], filled: Int, secret: Int):
    """What the client has opened so far: each new byte against its place,
    and whether the server's key has moved on."""
    var got = cell(cells, H_GOT)
    var wrong = 0
    for at in range(got, filled):
        if Int(plain[at]) != (at // CHUNK) % 251:
            wrong += 1
    set_cell(cells, H_WRONG, cell(cells, H_WRONG) + wrong)
    set_cell(cells, H_GOT, filled)
    ref was = Pointer[List[UInt8], MutUntrackedOrigin](unsafe_from_address=secret)[]
    var c = _client(t)
    var moved = 0
    for i in range(MAX_HASH):
        if was[i] != c[].server_secret[i]:
            moved = 1
        was[i] = c[].server_secret[i]
    set_cell(cells, H_ANSWERS, cell(cells, H_ANSWERS) + moved)


__async def held(cfg: Int, cells: Int) -> Int:
    var l = listen_small()
    if l.src == 0:
        return -1
    var server = spawn(holds(l, cfg, cells))
    var c = __await connect("127.0.0.1", l.local_port(), attempts=5)
    if not c.ok():
        return -2
    small_input(c.stream.src)
    var t = tls_client_new(0, String("localhost"), List[UInt8](), verify=VERIFY_NONE)
    var plain = List[UInt8]()
    var filled = 0
    var deadline = now_ns() + 60_000_000_000
    while tls_code(t) == 0 and not tls_open(t):
        if tls_out_len(t) > 0:
            _ = __await c.stream.write_all(tls_out(t), tls_out_len(t))
            tls_sent(t)
        var r = __await c.stream.read_until(tls_room(t), tls_room_len(t), deadline)
        if not r.ok() or r.n == 0:
            break
        _ = tls_received(t, r.n, plain, filled)
    if tls_out_len(t) > 0:
        _ = __await c.stream.write_all(tls_out(t), tls_out_len(t))
        tls_sent(t)
    var secret = fresh_secret()
    client_checks(t, cells, plain, filled, secret)
    set_cell(cells, H_ANSWERS, 0)
    # Nothing is read until the server's send waits; then the requests.
    while cell(cells, H_HELD) == 0 and now_ns() < deadline:
        _ = __await sleep_ms(1)
    if client_asks(t):
        _ = __await c.stream.write_all(tls_out(t), tls_out_len(t))
        tls_sent(t)
    while cell(cells, H_SEEN) == 0 and now_ns() < deadline:
        _ = __await sleep_ms(1)
    while tls_code(t) == 0 and (cell(cells, H_TOTAL) == 0 or filled < cell(cells, H_TOTAL)):
        var r = __await c.stream.read_until(tls_room(t), tls_room_len(t), deadline)
        if not r.ok() or r.n == 0:
            break
        _ = tls_received(t, r.n, plain, filled)
        client_checks(t, cells, plain, filled, secret)
    if tls_code(t) != 0:
        set_cell(cells, H_FAILED, 10)
    var served = __await server^.join()
    c.stream.close()
    tls_client_free(t)
    l.close()
    return served


def test_a_read_does_not_wait_for_room_in_place_of_a_send_that_does() raises:
    # A connection has one wait for room. The session's read, with the
    # answer to a KeyUpdate to write and no room, used to ask for it while
    # a send was already waiting: the send then waited until its deadline.
    # The answer goes out under the send instead, behind the record that
    # waited and before the next, which is under the new key.
    var cfg = config()
    var cells = List[Int](length=H_CELLS, fill=0)
    var rt = Runtime()
    var served = rt.block_on(held(Int(Pointer(to=cfg)), Int(Pointer(to=cells))))
    assert_equal(served, 0)
    assert_equal(cells[H_FAILED], 0)
    assert_true(cells[H_HELD] > 0, "a send had to wait for room")
    assert_equal(cells[H_CLAIMED], 0, "reads that asked to wait for room while the send did")
    assert_equal(cells[H_TOTAL], (cells[H_HELD] + MORE + 1) * CHUNK)
    assert_equal(cells[H_GOT], cells[H_TOTAL], "the client opened all of it")
    assert_equal(cells[H_WRONG], 0, "every byte in its place")
    assert_equal(cells[H_ANSWERS], 1, "one answer for the three requests")
    _ = cfg^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
