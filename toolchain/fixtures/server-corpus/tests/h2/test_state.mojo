from std.testing import assert_equal, assert_true, assert_false
from http.h2.codec import Codec, MAX_STREAMS, STREAM_WINDOW, WOULD_BLOCK
from http.h2.frame import (
    Frame,
    SETTINGS,
    HEADERS,
    DATA,
    PING,
    PRIORITY,
    u32,
    WINDOW_UPDATE,
    RST_STREAM,
    GOAWAY,
    CONTINUATION,
    END_HEADERS,
    END_STREAM,
    ACK,
    PADDED,
    PROTOCOL_ERROR,
    FLOW_CONTROL_ERROR,
    STREAM_CLOSED,
    REFUSED_STREAM,
    COMPRESSION_ERROR,
    FRAME_SIZE_ERROR,
    ENHANCE_YOUR_CALM,
    put32,
)
from http.h2.hpack import Field, encode
from net.packet import Packet
from net.buffer import ByteBuffer


def request(id: Int, end: Bool = True, length: Int = -1) -> Frame:
    var frame = Frame(HEADERS, END_HEADERS | (END_STREAM if end else 0), id)
    var fields: List[Field] = [
        Field(":method", "GET"),
        Field(":scheme", "http"),
        Field(":path", "/hello"),
        Field(":authority", "example.test"),
    ]
    if length >= 0:
        var text = String(length)
        fields.append(Field("content-length", text))
    _ = encode(fields, frame.payload)
    return frame^


def discard_output(mut codec: Codec):
    var limit = 0
    while codec.next_output():
        codec.written(codec.output.readable())
        limit += 1
        if limit > 256:
            break


def configured() -> Codec:
    var codec = Codec()
    codec.receive(Frame(SETTINGS))
    codec.receive(Frame(SETTINGS, ACK))
    discard_output(codec)
    return codec^


def next_frame(mut codec: Codec) raises -> Frame:
    assert_true(codec.next_output())
    var frame = Frame()
    # Decode a copy: output acknowledgement is a separate driver event.
    var bytes = Packet()
    bytes.append(codec.output.read_ptr(), codec.output.readable())
    assert_equal(frame.decode(bytes), 0)
    codec.written(codec.output.readable())
    return frame^


def lifecycle() raises:
    var codec = configured()
    codec.receive(request(1, False, 4))
    assert_equal(codec.active(), 1)
    var i = codec.find(1)
    var generation = codec.slots[i].generation
    var data = Frame(DATA, END_STREAM, 1)
    for b in "test".as_bytes():
        data.payload.append(b)
    codec.receive(data)
    assert_equal(codec.slots[i].input.readable(), 4)
    var bytes = ByteBuffer(16)
    assert_equal(codec.read(i, bytes._address(0), 16), 4)
    assert_equal(codec.read(i, bytes._address(0), 16), 0)
    assert_equal(codec.start(i, 200, 4, "text/plain"), 0)
    assert_equal(codec.write(i, bytes._address(0), 4), 4)
    assert_equal(codec.finish(i), 0)
    assert_equal(codec.queued, len(codec.slots[i].head) + 4)
    assert_equal(next_frame(codec).kind, WINDOW_UPDATE)
    assert_equal(next_frame(codec).kind, HEADERS)
    var result = next_frame(codec)
    assert_equal(result.kind, DATA)
    assert_equal(result.flags, END_STREAM)
    assert_equal(len(result.payload), 4)
    assert_equal(codec.queued, 0)
    assert_false(codec.release(i))
    codec.slots[i].joined = True
    assert_true(codec.release(i))
    codec.receive(request(3))
    assert_equal(codec.find(3), i)
    assert_false(codec.valid(i, generation))
    assert_equal(codec.slots[i].generation, generation + 1)
    _ = bytes^


def windows() raises:
    var codec = configured()
    codec.receive(request(1, False))
    var data = Frame(DATA, PADDED, 1)
    data.payload.append(3)
    for _ in range(7):
        data.payload.append(65)
    codec.receive(data)
    assert_equal(codec.slots[0].input.readable(), 4)
    assert_equal(codec.credit, 4)
    assert_equal(codec.slots[0].credit, 4)
    assert_equal(codec.recv_window, 65527)
    codec.reset(1, 8)
    assert_equal(codec.credit, 8)
    assert_equal(codec.slots[0].input.readable(), 0)
    discard_output(codec)
    assert_equal(codec.recv_window, 65535)
    var bad = Frame(WINDOW_UPDATE)
    put32(bad.payload, 0)
    codec.receive(bad)
    assert_equal(codec.error, PROTOCOL_ERROR)
    var limited = configured()
    limited.receive(request(1, False))
    var full = Frame(DATA, 0, 1)
    for _ in range(16384):
        full.payload.append(65)
    limited.receive(full)
    limited.receive(full)
    assert_equal(limited.slots[0].input.readable(), STREAM_WINDOW)
    full.payload.clear()
    full.payload.append(65)
    limited.receive(full)
    assert_true(limited.slots[0].reset)
    assert_false(limited.fatal)
    assert_equal(limited.credit, STREAM_WINDOW + 1)
    discard_output(limited)
    assert_equal(limited.recv_window, 65535)


def ordering_and_limits() raises:
    var codec = configured()
    var first = request(1)
    first.flags &= ~END_HEADERS
    codec.receive(first)
    codec.receive(Frame(PING))
    assert_equal(codec.error, PROTOCOL_ERROR)
    var compressed = configured()
    var bad = Frame(HEADERS, END_HEADERS | END_STREAM, 1)
    bad.payload.append(128)
    compressed.receive(bad)
    assert_equal(compressed.error, COMPRESSION_ERROR)
    var slots = configured()
    for i in range(MAX_STREAMS + 1):
        slots.receive(request(i * 2 + 1))
    assert_equal(slots.active(), MAX_STREAMS)
    assert_equal(slots.last_stream, MAX_STREAMS * 2 + 1)
    assert_equal(slots.accepted_stream, MAX_STREAMS * 2 - 1)
    assert_equal(next_frame(slots).kind, RST_STREAM)
    var length = configured()
    length.receive(request(1, True, 1))
    assert_true(length.slots[0].reset)
    var settings = Codec()
    settings.receive(Frame(PING))
    assert_equal(settings.error, PROTOCOL_ERROR)
    var flood = configured()
    for _ in range(65):
        var ping = Frame(PING)
        for _ in range(8):
            ping.payload.append(0)
        flood.receive(ping)
    assert_equal(flood.error, ENHANCE_YOUR_CALM)
    assert_equal(len(flood.control), 1)


def flow_blocked_fairness() raises:
    var codec = configured()
    codec.receive(request(1))
    codec.receive(request(3))
    assert_equal(codec.start(0, 200, 4, ""), 0)
    assert_equal(codec.start(1, 200, 4, ""), 0)
    var text = String("test")
    assert_equal(codec.write(0, Int(text.unsafe_ptr()), 4), 4)
    assert_equal(codec.write(1, Int(text.unsafe_ptr()), 4), 4)
    assert_equal(codec.finish(0), 0)
    assert_equal(codec.finish(1), 0)
    codec.slots[0].send_window = 0
    assert_equal(next_frame(codec).stream, 1)
    assert_equal(next_frame(codec).stream, 3)
    var data = next_frame(codec)
    assert_equal(data.stream, 3)
    assert_equal(data.kind, DATA)
    assert_false(codec.next_output())
    var window = Frame(WINDOW_UPDATE, 0, 1)
    put32(window.payload, 4)
    codec.receive(window)
    assert_true(codec.next_output())
    # The stream cannot be recycled while the final frame is partly accepted.
    codec.slots[0].joined = True
    codec.written(1)
    assert_false(codec.release(0))
    codec.reset(1, 8)
    assert_false(codec.release(0))
    codec.written(codec.output.readable())
    assert_true(codec.release(0))
    _ = text^


def main() raises:
    goaway_ignores_later_streams()
    nonprogress_rate()
    reset_rate_and_history()
    monotonic_stream_ids()
    setting_window_delta()
    pre_ack_and_late_reset()
    lifecycle()
    windows()
    ordering_and_limits()
    flow_blocked_fairness()
    print("PASS HTTP/2 protocol state, flow windows, bounds and slot lifetimes")


def goaway_ignores_later_streams() raises:
    var codec = configured()
    codec.receive(request(1, False, 0))
    codec.goaway()
    var goodbye = next_frame(codec)
    assert_equal(goodbye.kind, GOAWAY)
    assert_equal(u32(goodbye.payload), 1)
    # Restore the decoder table's permitted capacity, then insert x-late: ok
    # on a stream above GOAWAY's bound. It is decoded without a stream/reset.
    var late = Frame(HEADERS, END_HEADERS, 3)
    var block: List[UInt8] = [
        0x3F,
        0xE1,
        0x1F,
        0x40,
        6,
        120,
        45,
        108,
        97,
        116,
        101,
        2,
        111,
        107,
    ]
    for b in block:
        late.payload.append(b)
    codec.receive(late)
    assert_false(codec.fatal)
    assert_equal(codec.find(3), -1)
    assert_equal(codec.accepted_stream, 1)
    assert_false(codec.next_output())
    var before = codec.recv_window
    var data = Frame(DATA, END_STREAM, 3)
    for _ in range(10):
        data.payload.append(65)
    codec.receive(data)
    assert_equal(codec.recv_window, before - 10)
    assert_equal(codec.credit, 10)
    # An admitted stream can refer to that ignored block's dynamic-table entry.
    var trailer = Frame(HEADERS, END_HEADERS | END_STREAM, 1)
    trailer.payload.append(0xBE)
    codec.receive(trailer)
    assert_false(codec.fatal)
    assert_true(codec.slots[0].remote_end)
    assert_false(codec.slots[0].reset)
    var credit = next_frame(codec)
    assert_equal(credit.kind, WINDOW_UPDATE)
    assert_equal(credit.stream, 0)
    assert_equal(u32(credit.payload), 10)
    assert_false(codec.next_output())


def pre_ack_and_late_reset() raises:
    var codec = Codec()
    codec.receive(Frame(SETTINGS))
    codec.receive(request(1, False))
    var data = Frame(DATA, 0, 1)
    for _ in range(15000):
        data.payload.append(65)
    for _ in range(4):
        codec.receive(data)
    assert_equal(codec.slots[0].input.readable(), 60000)
    assert_false(codec.slots[0].reset)
    codec.receive(Frame(SETTINGS, ACK))
    assert_equal(codec.slots[0].recv_window, STREAM_WINDOW - 60000)
    var bytes = ByteBuffer(60000)
    assert_equal(codec.read(0, bytes._address(0), 60000), 60000)
    discard_output(codec)
    assert_equal(codec.slots[0].recv_window, STREAM_WINDOW)
    codec.reset(1, 8)
    codec.slots[0].joined = True
    assert_true(codec.release(0))
    discard_output(codec)
    codec.receive(data)
    assert_equal(codec.credit, 15000)
    assert_equal(len(codec.control), 0)
    codec.receive(request(1))
    assert_equal(len(codec.control), 0)
    assert_equal(codec.active(), 0)
    assert_false(codec.fatal)
    _ = bytes^


def setting_window_delta() raises:
    var codec = configured()
    codec.receive(request(1, False))
    assert_equal(codec.start(0, 200, 20, " text/plain"), -2)
    assert_equal(codec.start(0, 200, 20, "text/plain "), -2)
    assert_equal(codec.start(0, 200, 20, "text/plain"), 0)
    var text = String("0123456789")
    assert_equal(codec.write(0, Int(text.unsafe_ptr()), 10), 10)
    discard_output(codec)
    assert_equal(codec.completed, 0)
    var settings = Frame(SETTINGS)
    settings.payload.append(0)
    settings.payload.append(4)
    put32(settings.payload, 0)
    codec.receive(settings)
    assert_equal(codec.slots[0].send_window, -10)
    assert_equal(codec.write(0, Int(text.unsafe_ptr()), 10), 10)
    assert_equal(codec.finish(0), 0)
    discard_output(codec)
    assert_equal(codec.slots[0].output.readable(), 10)
    var window = Frame(WINDOW_UPDATE, 0, 1)
    put32(window.payload, 10)
    codec.receive(window)
    assert_equal(codec.slots[0].send_window, 0)
    assert_false(codec.next_output())
    codec.receive(window)
    discard_output(codec)
    assert_equal(codec.completed, 1)
    assert_true(codec.slots[0].wire_end)
    window.payload.clear()
    put32(window.payload, 0x7FFFFFFF)
    codec.receive(window)
    assert_equal(codec.slots[0].send_window, 0)
    settings.payload.clear()
    settings.payload.append(0)
    settings.payload.append(4)
    put32(settings.payload, 0x7FFFFFFF)
    codec.receive(settings)
    assert_equal(codec.slots[0].send_window, 0)
    assert_false(codec.fatal)
    _ = text^


def monotonic_stream_ids() raises:
    var backwards = configured()
    backwards.receive(request(3, False))
    backwards.receive(request(1))
    assert_true(backwards.fatal)
    assert_equal(backwards.error, PROTOCOL_ERROR)
    var reused = configured()
    reused.receive(request(1))
    assert_equal(reused.start(0, 204, 0, ""), 0)
    assert_equal(reused.finish(0), 0)
    discard_output(reused)
    reused.slots[0].joined = True
    assert_true(reused.release(0))
    reused.receive(request(1))
    assert_true(reused.fatal)
    assert_equal(reused.error, PROTOCOL_ERROR)
    var retained = configured()
    retained.receive(request(1))
    assert_equal(retained.start(0, 204, 0, ""), 0)
    assert_equal(retained.finish(0), 0)
    discard_output(retained)
    retained.receive(request(1))
    assert_true(retained.fatal)
    assert_equal(retained.error, PROTOCOL_ERROR)


def reset_rate_and_history() raises:
    var codec = configured()
    codec.advance(0)
    codec.receive(request(1, False))
    codec.reset(1, 8)
    assert_true(codec.was_reset(1))
    assert_true(codec.slots[0].reset)
    # Active reset slots remain recognized even when the recent-ID ring wraps.
    for i in range(1000):
        codec.advance((i + 1) * 1_000_000_000)
        codec.reset(i * 2 + 3, 8, False)
        assert_false(codec.fatal)
    assert_equal(len(codec.reset_ids), 128)
    assert_true(codec.was_reset(1))
    assert_true(codec.was_reset(2001))
    assert_false(codec.was_reset(3))
    codec.slots[0].joined = True
    assert_true(codec.release(0))
    assert_false(codec.was_reset(1))
    var tokens = codec.reset_tokens
    codec.advance(0)  # A backwards clock cannot replenish credit.
    assert_equal(codec.reset_tokens, tokens)
    codec.advance(1_001_000_000_000)
    assert_equal(codec.reset_tokens, 128)
    for _ in range(128):
        codec.reset(2001, 8, False)
        assert_false(codec.fatal)
    codec.reset(2001, 8, False)
    assert_true(codec.fatal)
    assert_equal(codec.error, ENHANCE_YOUR_CALM)


def work_frame(kind: Int) -> Frame:
    var frame = Frame(kind, 0, 1 if kind in (PRIORITY, DATA) else 0)
    if kind == PING:
        for _ in range(8):
            frame.payload.append(0)
    elif kind == PRIORITY:
        put32(frame.payload, 0)
        frame.payload.append(0)
    return frame^


def nonprogress_rate() raises:
    # Empty the output each turn: the rate limit must work independently of
    # the bounded control queue, including ACK and padding-only input.
    for mode in range(7):
        var kind = (
            PING if mode
            < 2 else SETTINGS if mode
            < 4 else PRIORITY if mode
            == 4 else DATA
        )
        var codec = configured()
        codec.advance(0)
        codec.receive(request(1, False))
        var frame = work_frame(kind)
        if mode == 1 or mode == 3:
            frame.flags = ACK
        if mode == 6:
            frame.flags = PADDED
            frame.payload.append(3)
            for _ in range(3):
                frame.payload.append(0)
        var initial = codec.flood_tokens
        assert_equal(initial, 998)
        for _ in range(initial):
            codec.receive(frame)
            assert_false(codec.fatal)
            discard_output(codec)
        codec.receive(frame)
        assert_true(codec.fatal)
        assert_equal(codec.error, ENHANCE_YOUR_CALM)
        var ended = next_frame(codec)
        assert_equal(ended.kind, GOAWAY)
        assert_equal(u32(ended.payload, 4), ENHANCE_YOUR_CALM)
    var paced = configured()
    paced.advance(0)
    var ping = work_frame(PING)
    # Deliberately exhaust the burst, then sustain one frame per millisecond.
    for _ in range(998):
        paced.receive(ping)
        discard_output(paced)
    paced.advance(500_000)
    assert_equal(paced.flood_tokens, 0)
    paced.advance(-1)
    paced.advance(0)
    assert_equal(paced.flood_tokens, 0)
    for i in range(4000):
        paced.advance((i + 1) * 1_000_000)
        paced.receive(ping)
        discard_output(paced)
        assert_false(paced.fatal)
    paced.advance(6_000_000_000)
    assert_equal(paced.flood_tokens, 1000)
    # Body bytes and a terminal empty DATA frame make progress even when the
    # non-progress bucket is empty; they retain their normal flow checks.
    var body = configured()
    body.receive(request(1, False, 1))
    body.flood_tokens = 0
    var data = Frame(DATA, 0, 1)
    data.payload.append(65)
    body.receive(data)
    body.receive(Frame(DATA, END_STREAM, 1))
    assert_false(body.fatal)
    assert_true(body.slots[0].remote_end)
    assert_equal(body.slots[0].received, 1)
