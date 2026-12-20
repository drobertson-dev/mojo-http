# A connection's streams (mojo_http/quic/conn.mojo): looked up by ID through a list of
# their IDs kept in step as streams come and go; retired in one pass that keeps the rest
# in order; the MAX_STREAM_DATA and RESET_STREAM frames they owe sent only while some
# are owed; a RESET_STREAM's final size counted against the stream's and the
# connection's flow control, and what the stream had left to read returned to the
# connection's window; a one-way stream of ours kept until we end it; and a timeout's
# probe carrying a response still unacknowledged.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.net.udp import PEER_SIZE
from mojo_http.quic.conn import _ITEM_STREAM, _ITEM_STREAM_FIN, _ITEM_MAX_DATA, CONN_WINDOW, STREAM_WINDOW, QuicConn
from mojo_http.quic.frames import (
    FINAL_SIZE_ERROR,
    FLOW_CONTROL_ERROR,
    MAX_STREAM_DATA,
    RESET_STREAM,
    STOP_SENDING,
    STREAM,
    STREAM_DATA_BLOCKED,
    STREAM_STATE_ERROR,
    Frame,
    read_frame,
)
from mojo_http.quic.packet import ONE_RTT
from mojo_http.quic.recovery import APP_SPACE, SentPacket
from mojo_http.tls.session import QUIC_APP, TlsConfig, quic_output

comptime _CERT = "tests/tls/data/test_ecdsa_cert.pem"
comptime _KEY = "tests/tls/data/test_ecdsa_key.pem"


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _open(mut c: QuicConn, id: Int) raises -> Int:
    var index = -1
    assert_equal(c._open_client_stream(id, index), 0)
    assert_true(index >= 0)
    return index


def _incoming(mut c: QuicConn, kind: Int, id: Int) -> Int:
    var frame = List[UInt8]()
    frame.append(UInt8(kind))
    frame.append(UInt8(id))
    frame.append(7)  # one byte of data, a limit, or an error code
    if kind == RESET_STREAM:
        frame.append(0)  # final size
    var eliciting = False
    var moving = False
    var code = c._frames(Int(frame.unsafe_ptr()), len(frame), ONE_RTT, QUIC_APP, 0, eliciting, moving)
    _ = frame^
    return code


def test_stream_control_respects_direction_and_initiator() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    c.have_peer_params = True
    c.peer_params.initial_max_streams_uni = 1
    var ours = c.open_uni_stream()
    assert_equal(ours, 0)
    assert_equal(c.streams[ours].id, 3)
    for kind in [STREAM, RESET_STREAM, STREAM_DATA_BLOCKED]:
        assert_equal(_incoming(c, kind, 3), STREAM_STATE_ERROR)  # send-only, even once opened
        assert_equal(_incoming(c, kind, 1), STREAM_STATE_ERROR)  # ours, never opened
    assert_false(c.streams[ours].reset)
    assert_equal(len(c.streams), 1)
    var theirs = _open(c, 2)
    for kind in [MAX_STREAM_DATA, STOP_SENDING]:
        assert_equal(_incoming(c, kind, 2), STREAM_STATE_ERROR)  # receive-only
        assert_equal(_incoming(c, kind, 1), STREAM_STATE_ERROR)
        assert_equal(_incoming(c, kind, 7), STREAM_STATE_ERROR)
    assert_false(c.streams[theirs].stopped)
    assert_equal(len(c.streams), 2)
    assert_equal(_incoming(c, MAX_STREAM_DATA, 3), 0)
    assert_equal(c.streams[ours].send_limit, 7)
    # These can precede the client's first STREAM frame (RFC 9000 3.2).
    assert_equal(_incoming(c, MAX_STREAM_DATA, 4), 0)
    assert_equal(c.streams[c.find_stream(4)].send_limit, 7)
    assert_equal(_incoming(c, STOP_SENDING, 0), 0)
    assert_true(c.streams[c.find_stream(0)].reset_pending)
    assert_equal(c.streams[c.find_stream(0)].reset_code, 7)
    assert_equal(_incoming(c, STREAM_DATA_BLOCKED, 6), 0)
    assert_true(c.find_stream(6) >= 0)
    _ = config^


def test_retiring_keeps_the_rest_findable_and_in_order() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    # Requests (bidirectional, 0 4 8 12) and the client's unidirectional streams (2 6 10).
    for sid in [0, 2, 4, 6, 8, 10, 12]:
        _ = _open(c, sid)
    assert_equal(c.find_stream(6), 3)
    assert_equal(c.find_stream(14), -1)
    # The client ends streams 2 and 10 (theirs and one-way: over once read to the end).
    c.streams[c.find_stream(2)].reset = True
    c.streams[c.find_stream(10)].reset = True
    c.retire_done_streams()
    assert_equal(len(c.streams), 5)
    assert_equal(len(c.stream_ids), 5)
    var want = [0, 4, 6, 8, 12]
    for i in range(len(want)):
        assert_equal(c.streams[i].id, want[i])
        assert_equal(c.stream_ids[i], want[i])
        assert_equal(c.find_stream(want[i]), i)
    assert_equal(c.find_stream(2), -1)
    assert_equal(c.find_stream(10), -1)
    assert_true(c.retired_uni.contains(0) and c.retired_uni.contains(2))
    # A stream opened after: found too, and a retired one isn't opened again.
    assert_equal(_open(c, 16), 5)
    assert_equal(c.find_stream(16), 5)
    var index = -1
    assert_equal(c._open_client_stream(10, index), 0)
    assert_equal(index, -1)
    _ = config^


def test_owed_frames_go_and_stay_owed_until_they_fit() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    var i = _open(c, 0)
    assert_false(c.stream_frames_due)
    c.stream_reset(i, 7)
    assert_true(c.stream_frames_due)
    var items = List[Int]()
    var eliciting = False
    # No room in this packet: still owed.
    c._stream_frames(16, items, eliciting)
    assert_true(c.stream_frames_due)
    assert_true(c.streams[i].reset_pending)
    assert_false(eliciting)
    # Room: sent, and nothing more is owed.
    c._stream_frames(1200, items, eliciting)
    assert_false(c.stream_frames_due)
    assert_false(c.streams[i].reset_pending)
    assert_true(eliciting)
    _ = config^


def _reset(id: Int, final_size: Int) -> Frame:
    var f = Frame.empty()
    f.type = RESET_STREAM
    f.a = id
    f.c = final_size
    return f


def test_a_reset_final_size_is_held_to_the_stream_limit() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    # As far as the stream's window goes: counted, as the bytes would have been.
    assert_equal(c._on_reset(_reset(0, STREAM_WINDOW)), 0)
    assert_equal(c.recv_data, STREAM_WINDOW)
    assert_equal(c.consumed_data, STREAM_WINDOW)  # and returned: none of it will be read
    assert_true(c.streams[c.find_stream(0)].reset)
    # The same again changes nothing; another final size is an error of its own.
    assert_equal(c._on_reset(_reset(0, STREAM_WINDOW)), 0)
    assert_equal(c.recv_data, STREAM_WINDOW)
    assert_equal(c.consumed_data, STREAM_WINDOW)
    assert_equal(c._on_reset(_reset(0, STREAM_WINDOW - 1)), FINAL_SIZE_ERROR)
    # One byte past the window, and the largest there is (three of those wrapped the
    # connection's count, and its limit was gone): refused, and not counted.
    assert_equal(c._on_reset(_reset(4, STREAM_WINDOW + 1)), FLOW_CONTROL_ERROR)
    for sid in [8, 12, 16]:
        assert_equal(c._on_reset(_reset(sid, (1 << 62) - 1)), FLOW_CONTROL_ERROR)
    assert_equal(c.recv_data, STREAM_WINDOW)
    _ = config^


def _data(id: Int, offset: Int, n: Int) -> Frame:
    var f = Frame.empty()
    f.type = STREAM
    f.a = id
    f.b = offset
    f.data_len = n
    return f


def test_reset_final_sizes_are_held_to_the_connection_limit() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    # Streams whose bytes wait unread, each within its own window, together the
    # connection's whole window.
    var bytes = List[UInt8](length=STREAM_WINDOW, fill=65)
    var streams = CONN_WINDOW // STREAM_WINDOW
    for k in range(streams):
        assert_equal(c._on_stream(Int(bytes.unsafe_ptr()), _data(4 * k, 0, STREAM_WINDOW)), 0)
    assert_equal(c.recv_data, c.max_data_local)
    # One byte more, by a reset or in a STREAM frame.
    assert_equal(c._on_reset(_reset(4 * streams, 1)), FLOW_CONTROL_ERROR)
    assert_equal(c._on_stream(Int(bytes.unsafe_ptr()), _data(4 * (streams + 1), 0, 1)), FLOW_CONTROL_ERROR)
    _ = bytes^
    _ = config^


def test_a_reset_returns_what_was_left_to_read() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    var bytes = List[UInt8](length=100, fill=65)
    # 100 bytes of a stream arrive and 40 are read; the client then resets it at 300.
    assert_equal(c._on_stream(Int(bytes.unsafe_ptr()), _data(0, 0, 100)), 0)
    c.stream_consume(c.find_stream(0), 40)
    assert_equal(c.consumed_data, 40)
    assert_equal(c._on_reset(_reset(0, 300)), 0)
    assert_equal(c.recv_data, 300)
    assert_equal(c.consumed_data, 300)  # the 60 unread and the 200 that never came
    # Reading on (what was buffered is still there) is not counted a second time.
    assert_equal(c.stream_readable(c.find_stream(0)), 60)
    c.stream_consume(c.find_stream(0), 60)
    assert_equal(c.consumed_data, 300)
    # So streams reset unread, a whole window's worth and more, leave the connection's
    # window open: the client is told of the room, and goes on.
    c.max_data_pending = False
    var streams = 2 * CONN_WINDOW // STREAM_WINDOW
    for k in range(1, streams + 1):
        assert_equal(c._on_reset(_reset(4 * k, STREAM_WINDOW)), 0)
    assert_true(c.max_data_pending)
    assert_true(c.max_data_local - c.recv_data >= CONN_WINDOW // 2)
    _ = bytes^
    _ = config^


def test_a_one_way_stream_of_ours_stays_until_we_end_it() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    c.have_peer_params = True
    c.peer_params.initial_max_streams_uni = 1
    var ours = c.open_uni_stream()
    # Nothing of it unacknowledged (nothing written, here), and no end to it yet: it is
    # HTTP/3's control stream, with a GOAWAY still to carry one day.
    assert_true(c.streams[ours].send.all_acked())
    c.retire_done_streams()
    assert_equal(c.find_stream(3), 0)
    # A client's stream that is over both ways goes, as before.
    _ = _open(c, 0)
    c.streams[c.find_stream(0)].reset = True
    c.retire_done_streams()
    assert_equal(c.find_stream(0), -1)
    assert_equal(c.find_stream(3), 0)
    # The client refusing to read it is told to the application before it goes.
    assert_equal(_incoming(c, STOP_SENDING, 3), 0)
    assert_true(c.streams[c.find_stream(3)].stopped)
    _ = config^


def test_a_full_packet_leaves_the_next_stream_for_later() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    var a = _open(c, 0)
    var b = _open(c, 4)
    var d = _open(c, 8)
    var body = List[UInt8](length=300, fill=65)
    for i in range(len(body)):
        body[i] = UInt8(i & 255)
    c.max_data_peer = 301
    c.streams[a].send_limit = 0
    c.stream_write(a, Int(body.unsafe_ptr()), 1)
    c.streams[b].send_limit = 300
    c.stream_write(b, Int(body.unsafe_ptr()), len(body))
    c.stream_finish(b)
    c.stream_finish(d)  # only a FIN
    var items = List[Int]()
    var eliciting = False
    # A pending control frame precedes the STREAM data. The writer
    # leaves its space alone until the control frames are copied in.
    c.payload.append_byte(1)
    var packet = List[UInt8](length=1202, fill=42)
    var dest = Int(packet.unsafe_ptr()) + 1
    var n = c._app_frames(dest, 128, items, eliciting, 0)
    var prefix = c.payload.readable()
    assert_true(prefix > 0 and n > 0 and n + prefix <= 128)
    assert_equal(Int(packet[prefix]), 42)
    assert_equal(Int(packet[129]), 42)
    var f = Frame.empty()
    assert_equal(read_frame(dest, prefix + n, prefix, f), prefix + n)
    assert_true(f.type == STREAM and f.a == 4 and f.b == 0 and not f.fin)
    var first = f.data_len
    for i in range(first):
        assert_equal(packet[1 + f.data + i], body[i])
    assert_true(eliciting)
    assert_equal(c.streams[a].send.next_new, 0)
    assert_true(0 < c.streams[b].send.next_new < 300)
    assert_false(c.streams[d].send.fin_sent)
    c.payload.clear()
    n = c._app_frames(dest, 1200, items, eliciting, b)
    var k = read_frame(dest, c.payload.readable() + n, c.payload.readable(), f)
    assert_true(k > 0 and f.type == STREAM and f.a == 4 and f.b == first and f.fin)
    assert_equal(first + f.data_len, len(body))
    for i in range(f.data_len):
        assert_equal(packet[1 + f.data + i], body[first + i])
    assert_equal(read_frame(dest, c.payload.readable() + n, k, f), c.payload.readable() + n)
    assert_true(f.type == STREAM and f.a == 8 and f.b == 0 and f.data_len == 0 and f.fin)
    assert_true(c.streams[b].send.fin_sent)
    assert_true(c.streams[d].send.fin_sent)
    assert_equal(c.sent_data, 300)
    # The next flush has new credit for the first stream and lost
    # bytes on the second. Only new data consumes credit.
    c.streams[a].send_limit = 1
    c.streams[b].send.on_lost(7, 17, False)
    c.payload.clear()
    n = c._app_frames(dest, 1200, items, eliciting, 0)
    k = read_frame(dest, c.payload.readable() + n, c.payload.readable(), f)
    assert_true(k > 0 and f.type == STREAM and f.a == 0 and f.b == 0 and f.data_len == 1)
    assert_equal(read_frame(dest, c.payload.readable() + n, k, f), c.payload.readable() + n)
    assert_true(f.type == STREAM and f.a == 4 and f.b == 7 and f.data_len == 17 and not f.fin)
    for i in range(f.data_len):
        assert_equal(packet[1 + f.data + i], body[7 + i])
    assert_equal(Int(packet[0]), 42)
    assert_equal(Int(packet[1201]), 42)
    assert_equal(c.streams[a].send.next_new, 1)
    assert_true(c.streams[b].send.lost.is_empty())
    assert_equal(c.sent_data, 301)
    _ = body^
    _ = packet^
    _ = config^


def test_a_probe_carries_the_response_again() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    c.handshake_done = True
    c.recovery.handshake_confirmed = True
    var i = _open(c, 0)
    # A 1,000-byte response, sent whole in one packet and not acknowledged.
    var body = List[UInt8](length=1000, fill=65)
    c.stream_write(i, Int(body.unsafe_ptr()), len(body))
    c.streams[i].send.finish()
    var off = 0
    var n = 0
    assert_true(c.streams[i].send.next_chunk(1200, off, n))
    c.streams[i].send.sent(off, n)
    var pn = c.recovery.take_pn(APP_SPACE)
    c.recovery.on_packet_sent(APP_SPACE, pn, 0, 1100, True, [_ITEM_STREAM_FIN, 0, off, n])
    assert_false(c.streams[i].send.has_data())
    # Nothing came back: the timer's probe has the response to send again.
    c.on_timer(c.recovery.timer_deadline())
    assert_true(c.probe_ping)
    assert_true(c.streams[i].send.has_data())
    _ = body^
    _ = config^


def test_held_counts_handshake_output_once_as_it_moves() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    var b = quic_output(c.tls, QUIC_APP)
    assert_equal(c.held(), 0)
    b[].append_str("abc")
    _ = _open(c, 0)
    _ = _open(c, 4)
    assert_equal(c.held(), 3)
    c.crypto_tx[QUIC_APP].write(b[].read_ptr(), 3)
    b[].consume(3)
    assert_equal(c.held(), 3)
    assert_equal(c.crypto_rx[QUIC_APP].insert(0, Int("xy".ptr()), 2, False, 64), 0)
    assert_equal(c.held(), 5)
    c.crypto_rx[QUIC_APP].consume(2)
    assert_equal(c.held(), 3)
    _ = config^


def test_recovery_items_across_packet_boundaries() raises:
    var config = TlsConfig(_read(_CERT), _read(_KEY), "\x04alpn")
    var id = List[UInt8](length=8, fill=1)
    var c = QuicConn(Int(Pointer(to=config)), id, id, id, List[UInt8](length=PEER_SIZE, fill=0), 0)
    var a = _open(c, 0)
    var b = _open(c, 4)
    var data: StringSpan = "abcdefghijkl"
    for i in range(2):
        c.stream_write(i, Int(data.unsafe_ptr()), 12)
        c.stream_finish(i)
        c.streams[i].send.sent(0, 12)
    var parts = List[Int]()
    for pn in range(8):
        parts.clear()
        if pn == 2:
            parts.append(_ITEM_MAX_DATA)
            parts.append(0)
            parts.append(0)
            parts.append(0)
        # A gap in the packets we acknowledge below leaves [4, 6)
        # unacknowledged in stream 0. A duplicate range follows the FIN.
        var stream = 0 if pn < 7 else 4
        var offset = 2 * pn if pn < 6 else 0
        parts.append(_ITEM_STREAM_FIN if pn == 5 or pn == 7 else _ITEM_STREAM)
        parts.append(stream)
        parts.append(offset)
        parts.append(2 if pn < 7 else 12)
        c.recovery.on_packet_sent(APP_SPACE, pn, pn + 1, 100, True, parts)
    var acked = List[SentPacket]()
    var lost = List[SentPacket]()
    for pn in range(8):
        if pn == 2:
            lost.append(c.recovery.spaces[APP_SPACE].sent[pn])
        else:
            acked.append(c.recovery.spaces[APP_SPACE].sent[pn])
    c.max_data_pending = False
    c._items(acked, True)
    assert_false(c.max_data_pending)
    assert_equal(c.streams[a].send.base, 4)
    assert_true(c.streams[a].send.acked.covers(6, 12))
    assert_true(c.streams[a].send.fin_acked)
    assert_false(c.streams[a].send.all_acked())
    assert_true(c.streams[b].send.all_acked())
    c._items(lost, False)
    assert_true(c.max_data_pending)
    assert_true(c.streams[a].send.lost.covers(4, 6))
    var off = 0
    var n = 0
    assert_true(c.streams[a].send.next_range(128, off, n))
    assert_equal(off, 4)
    assert_equal(n, 2)
    c.streams[a].send.sent(off, n)
    c._items(lost, True)
    assert_true(c.streams[a].send.all_acked())
    assert_equal(c.streams[a].send.base, 12)
    _ = config^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
