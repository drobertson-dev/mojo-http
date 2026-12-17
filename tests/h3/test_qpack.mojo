# QPACK without a dynamic table (`mojo_http/h3/qpack.mojo`): RFC 9204 B.1's
# field section, a Huffman-coded value (RFC 7541 C.4.1's), a response's
# fields encoded and decoded back, and what a table capacity of 0 refuses.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.h3.qpack import (
    QpackEncoder,
    qpack_static_field,
    STATIC_ENTRIES,
    QPACK_DECODER_STREAM_ERROR,
    QPACK_DECOMPRESSION_FAILED,
    QPACK_ENCODER_STREAM_ERROR,
    QPACK_OK,
    QPACK_TOO_LARGE,
    QpackTables,
    qpack_begin,
    qpack_decode,
    qpack_field,
    qpack_instructions,
    qpack_status,
)
from mojo_http.h2.hpack import append_prefixed_int
from mojo_http.http.buffer import ByteBuf


def unhex(text: StringSpan) -> List[UInt8]:
    var digits = List[Int]()
    for c in text.as_bytes():
        var v = Int(c)
        if v >= 48 and v <= 57:
            digits.append(v - 48)
        elif v >= 97 and v <= 102:
            digits.append(v - 87)
    var out = List[UInt8](capacity=len(digits) // 2)
    for i in range(len(digits) // 2):
        out.append(UInt8(digits[2 * i] * 16 + digits[2 * i + 1]))
    return out^


def text(b: ByteBuf, off: Int, n: Int) -> String:
    var s = String()
    for i in range(n):
        s += chr(Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b.ptr() + off + i)[]))
    return s^


def decoded(mut t: QpackTables, wire: List[UInt8], max_list: Int = 16384) -> String:
    """`name: value` lines, or "ERR <code>"."""
    var out = ByteBuf(256)
    var fields = List[Int]()
    var code = qpack_decode(t, Int(wire.unsafe_ptr()), len(wire), out, fields, max_list)
    if code != QPACK_OK:
        return String("ERR ", code)
    var s = String()
    for k in range(len(fields) // 4):
        s += text(out, fields[4 * k], fields[4 * k + 1]) + ": " + text(out, fields[4 * k + 2], fields[4 * k + 3]) + "\n"
    return s^


def as_list(b: ByteBuf) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(b.readable()):
        out.append(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b.read_ptr() + i)[])
    return out^


def field(mut out: ByteBuf, t: QpackTables, name: StringSpan, value: StringSpan):
    qpack_field(out, t, Int(name.unsafe_ptr()), name.byte_length(), Int(value.unsafe_ptr()), value.byte_length())


def test_rfc_examples() raises:
    var t = QpackTables()
    # RFC 9204 B.1: a literal with the static name :path.
    assert_equal(decoded(t, unhex("0000510b2f696e6465782e68746d6c")), ":path: /index.html\n")
    # A Huffman-coded value (RFC 7541 C.4.1's "www.example.com").
    assert_equal(decoded(t, unhex("0000508cf1e3c2e5f23a6ba0ab90f4ff")), ":authority: www.example.com\n")
    # Indexed static entries: GET (17), https (23), :status 200 (25).
    assert_equal(decoded(t, unhex("0000d1d7d9")), ":method: GET\n:scheme: https\n:status: 200\n")


def test_response_round_trip() raises:
    var t = QpackTables()
    var out = ByteBuf(256)
    qpack_begin(out)
    qpack_status(out, t, 200)
    field(out, t, "Content-Type", "text/html; charset=utf-8")  # an exact static entry
    field(out, t, "content-length", "1234")  # a static name
    field(out, t, "X-Custom-Header", "Hello, QPACK")  # all literal
    qpack_status(out, t, 418)  # not in the table
    var back = decoded(t, as_list(out))
    assert_equal(
        back,
        ":status: 200\ncontent-type: text/html; charset=utf-8\ncontent-length: 1234\n"
        + "x-custom-header: Hello, QPACK\n:status: 418\n",
    )
    assert_true(out.readable() < 60, String(out.readable(), " bytes"))


def test_a_value_sent_plain_reads_back_the_same() raises:
    # A response's date goes as it is (`plain`), not Huffman-coded: seven bytes
    # more, and no code for the client to undo on every response. The field is
    # the same literal otherwise: the static name `date` (index 6), no Huffman
    # flag, the length, the value's own bytes; and it decodes to the same.
    var t = QpackTables()
    var date = "Tue, 08 Dec 2026 21:30:00 GMT"
    var coded = ByteBuf(64)
    qpack_begin(coded)
    var prefix = coded.readable()
    field(coded, t, "date", date)
    var plain = ByteBuf(64)
    qpack_begin(plain)
    qpack_field(plain, t, Int("date".unsafe_ptr()), 4, Int(date.unsafe_ptr()), date.byte_length(), plain=True)
    assert_equal(decoded(t, as_list(coded)), "date: Tue, 08 Dec 2026 21:30:00 GMT\n")
    assert_equal(decoded(t, as_list(plain)), "date: Tue, 08 Dec 2026 21:30:00 GMT\n")
    assert_equal(coded.readable() - prefix, 2 + 22)
    assert_equal(plain.readable() - prefix, 2 + 29)
    var wire = as_list(plain)
    assert_equal(Int(wire[prefix]), 0x56)  # a literal, its name static entry 6
    assert_equal(Int(wire[prefix + 1]), 29)  # no Huffman flag, 29 bytes
    assert_equal(text(plain, prefix + 2, 29), date)
    # A value the code doesn't shorten is plain either way.
    var same = ByteBuf(64)
    qpack_begin(same)
    field(same, t, "content-length", "7")
    var also = ByteBuf(64)
    qpack_begin(also)
    qpack_field(also, t, Int("content-length".unsafe_ptr()), 14, Int("7".unsafe_ptr()), 1, plain=True)
    assert_equal(text(same, 0, same.readable()), text(also, 0, also.readable()))


def _instructions(text: StringSpan, encoder: Bool) -> Int:
    var b = unhex(text)
    var consumed = qpack_instructions(Int(b.unsafe_ptr()), len(b), encoder)
    _ = b^
    return consumed


def test_instruction_boundaries() raises:
    assert_equal(_instructions("20 20", True), 2)
    assert_equal(_instructions("3f", True), -QPACK_ENCODER_STREAM_ERROR)
    assert_equal(_instructions("20 00", True), -QPACK_ENCODER_STREAM_ERROR)  # duplicate
    assert_equal(_instructions("41 61 01 62", True), -QPACK_ENCODER_STREAM_ERROR)  # insert
    assert_equal(_instructions("40 7f 80", False), 1)  # partial cancellation
    assert_equal(_instructions("7f 80 80 80 80 80 80 80 80 3f", False), 10)
    assert_equal(_instructions("7f 80 80 80 80 80 80 80 80 40", False), -QPACK_DECODER_STREAM_ERROR)
    assert_equal(_instructions("7f 80 80 80 80 80 80 80 80 80", False), -QPACK_DECODER_STREAM_ERROR)
    assert_equal(_instructions("01", False), -QPACK_DECODER_STREAM_ERROR)
    assert_equal(_instructions("80", False), -QPACK_DECODER_STREAM_ERROR)


def test_refused() raises:
    var t = QpackTables()
    var failed = String("ERR ", QPACK_DECOMPRESSION_FAILED)
    assert_equal(decoded(t, unhex("0100d1")), failed)  # Required Insert Count 1
    assert_equal(decoded(t, unhex("000081")), failed)  # an indexed dynamic entry
    assert_equal(decoded(t, unhex("000010")), failed)  # post-base indexed
    assert_equal(decoded(t, unhex("0000410161")), failed)  # a dynamic name reference
    assert_equal(decoded(t, unhex("0000ff3f")), failed)  # static index 127: past the table
    # A static index whose continuation bytes sum past 2^63: it used to wrap
    # negative, pass the table's bound and index before it (found by
    # tests/fuzz/proto.mojo).
    assert_equal(decoded(t, unhex("0000ff80808080808080807f")), failed)
    assert_equal(decoded(t, unhex("0000ffffffffffffffffff7f")), failed)
    assert_equal(decoded(t, unhex("00005f80808080808080807f")), failed)  # a name reference
    assert_equal(decoded(t, unhex("0000510b2f696e")), failed)  # cut short
    assert_equal(decoded(t, unhex("00")), failed)  # no Base
    assert_equal(decoded(t, unhex("0000510b2f696e6465782e68746d6c"), 40), String("ERR ", QPACK_TOO_LARGE))


def _linear_find(t: QpackTables, name: List[UInt8], value: List[UInt8], mut name_index: Int) -> Int:
    """The lookup `QpackTables.find` replaced: every entry in turn, the name lowercased."""
    name_index = -1
    for i in range(STATIC_ENTRIES):
        var np = 0
        var nn = 0
        var vp = 0
        var vn = 0
        t.entry(i, np, nn, vp, vn)
        if nn != len(name):
            continue
        var same = True
        for k in range(nn):
            var c = Int(name[k])
            if c >= 65 and c <= 90:
                c |= 32
            if Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=np + k)[]) != c:
                same = False
                break
        if not same:
            continue
        if name_index < 0:
            name_index = i
        if vn == len(value):
            var eq = True
            for k in range(vn):
                if Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=vp + k)[] != value[k]:
                    eq = False
                    break
            if eq:
                return i
    return -1


def _bytes_at(p: Int, n: Int, upper: Bool = False) -> List[UInt8]:
    var out = List[UInt8]()
    for k in range(n):
        var c = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p + k)[]
        if upper and c >= 97 and c <= 122:
            c -= 32
        out.append(c)
    return out^


def _check_find(t: QpackTables, name: List[UInt8], value: List[UInt8]) raises:
    var want_name = -1
    var want = _linear_find(t, name, value, want_name)
    var got_name = -1
    var got = t.find(Int(name.unsafe_ptr()), len(name), Int(value.unsafe_ptr()), len(value), got_name)
    assert_equal(got, want)
    assert_equal(got_name, want_name)


def test_find_agrees_with_every_entry_in_turn() raises:
    var t = QpackTables()
    var other = List[UInt8]()
    for b in "no-such-value".as_bytes():
        other.append(b)
    for i in range(STATIC_ENTRIES):
        var np = 0
        var nn = 0
        var vp = 0
        var vn = 0
        t.entry(i, np, nn, vp, vn)
        var name = _bytes_at(np, nn)
        var value = _bytes_at(vp, vn)
        _check_find(t, name, value)
        _check_find(t, name, other)
        _check_find(t, _bytes_at(np, nn, upper=True), value)
    for missing in ["x-missing", "content-typf", "", "a-name-longer-than-any-in-the-table"]:
        var name = List[UInt8]()
        for b in missing.as_bytes():
            name.append(b)
        _check_find(t, name, other)
    _ = other^


def test_literals_met_again_decode_the_same() raises:
    # A Huffman-coded literal is decoded once and copied after (`HuffmanMemo`):
    # what comes back must be what decoding gives, for literals that share a
    # slot, for more literals than there are slots, for one too long to be
    # kept, and for one that must not decode at all.
    var t = QpackTables()
    var values = List[String]()
    for i in range(40):
        values.append(String("h2load nghttp2/1.6", i, " localhost:8443 /baseline2?a=1&b=", i * 7))
    values.append(String("x") * 200)  # too long to be kept
    var wires = List[List[UInt8]]()
    for v in values:
        var out = ByteBuf(512)
        qpack_begin(out)
        field(out, t, "user-agent", v)
        wires.append(as_list(out))
    for _ in range(3):
        for i in range(len(values)):
            assert_equal(decoded(t, wires[i]), String("user-agent: ", values[i], "\n"))
    # "www.example.com" Huffman-coded, then the same with a padding byte of
    # zeros: malformed both times, the first decode or not.
    var bad = unhex("0000508cf1e3c2e5f23a6ba0ab90f400")
    assert_true(decoded(t, bad).startswith("ERR"))
    assert_true(decoded(t, bad).startswith("ERR"))
    assert_equal(decoded(t, unhex("0000508cf1e3c2e5f23a6ba0ab90f4ff")), ":authority: www.example.com\n")


def test_a_static_name_writes_as_a_found_one() raises:
    # content-length (static 4, value "0") by its index, as qpack_field
    # finds it by name: the exact entry for "0", a name reference otherwise.
    var t = QpackTables()
    for v in ["0", "1", "42", "123456789", "00"]:
        var a = ByteBuf(64)
        var b = ByteBuf(64)
        var name = String("content-length")
        var value = String(v)
        qpack_field(a, t, Int(name.unsafe_ptr()), name.byte_length(), Int(value.unsafe_ptr()), value.byte_length())
        qpack_static_field(b, t, 4, Int(value.unsafe_ptr()), value.byte_length())
        assert_equal(a.readable(), b.readable(), v)
        for k in range(a.readable()):
            var x = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=a.read_ptr() + k)[]
            var y = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b.read_ptr() + k)[]
            assert_equal(x, y, v)
        _ = name^
        _ = value^


def _bytes(b: ByteBuf) -> List[Int]:
    var out = List[Int]()
    for k in range(b.readable()):
        out.append(Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b.read_ptr() + k)[]))
    return out^


def _feed(mut e: QpackEncoder, var instr: List[UInt8]) -> Int:
    var n = e.on_decoder(Int(instr.unsafe_ptr()), len(instr))
    _ = instr^
    return n


def test_the_date_table() raises:
    var date = String("Tue, 15 Dec 2026 23:59:01 GMT")
    var d = Int(date.unsafe_ptr())
    var e = QpackEncoder()
    var out = ByteBuf(64)
    # No table until the client allows one of two Dates or more.
    e.start(64)
    assert_equal(e.date_insert(out, d, 29, 1, 64), False)
    e.start(4096)
    assert_equal(e.max_entries, 128)
    assert_true(e.date_insert(out, d, 29, 1, 4096))
    # Set Dynamic Table Capacity 260 (001, 5-bit prefix), then an insertion
    # with the static name "date" (6) and the 29 bytes as they are.
    var got = _bytes(out)
    assert_equal(got[0], 0x3F)  # 31 and more
    assert_equal(got[1], 260 - 31 - 128 + 128)
    assert_equal(got[2], 1)
    assert_equal(got[3], 0xC6)
    assert_equal(got[4], 29)
    assert_equal(len(got), 5 + 29)
    # Not acknowledged yet: not to be referred to; once a second only.
    assert_equal(e.date_ready(1), False)
    assert_equal(e.date_insert(out, d, 29, 1, 4096), False)
    # Insert Count Increment 1: acknowledged.
    assert_equal(_feed(e, [UInt8(0x01)]), 1)
    assert_true(e.date_ready(1))
    assert_equal(e.date_ready(2), False)
    # A section that refers to it: Required Insert Count 1 encodes as 2,
    # Base equal to it, the entry at relative index 0.
    var sec = ByteBuf(16)
    e.begin_with_date(sec, 4)
    QpackEncoder.date_line(sec)
    assert_equal(_bytes(sec), [2, 0, 0x80])
    # Its Section Acknowledgment (stream 4); a second one is an error.
    assert_equal(_feed(e, [UInt8(0x84)]), 1)
    assert_true(_feed(e, [UInt8(0x84)]) < 0)
    # More increments than insertions: an error.
    assert_true(_feed(e, [UInt8(0x01)]) < 0)
    _ = date^


def test_the_oldest_date_goes_only_when_free() raises:
    var date = String("Tue, 15 Dec 2026 23:59:01 GMT")
    var d = Int(date.unsafe_ptr())
    var e = QpackEncoder()
    e.start(4096)
    var out = ByteBuf(256)
    for sec in range(4):
        assert_true(e.date_insert(out, d, 29, sec, 4096))
    # Four fill 260 bytes. A section on stream 8 refers to the fourth,
    # Section Acknowledgment by stream, Known Received Count from it.
    e.begin_with_date(out, 8)
    assert_equal(e.known, 0)
    # The fifth needs the first's room, which isn't acknowledged: refused.
    assert_equal(e.date_insert(out, d, 29, 4, 4096), False)
    assert_equal(_feed(e, [UInt8(0x88)]), 1)  # ack of stream 8: entries 0-3 received
    assert_equal(e.known, 4)
    assert_true(e.date_insert(out, d, 29, 5, 4096))
    assert_equal(e.dropped, 1)
    # A section still holding the oldest entry keeps it: a section on
    # stream 12 refers to entry 4; four more seconds, and entry 1, 2, 3 go,
    # then entry 4 is held.
    _ = _feed(e, [UInt8(0x01)])  # entry 4 acknowledged
    e.begin_with_date(out, 12)
    for sec in range(6, 9):
        _ = _feed(e, [UInt8(0x01)]) if e.known < e.inserted else 0
        assert_true(e.date_insert(out, d, 29, sec, 4096), String(sec))
    _ = _feed(e, [UInt8(0x01)])
    assert_equal(e.dropped, 4)
    assert_equal(e.date_insert(out, d, 29, 9, 4096), False)  # entry 4 is held by stream 12
    # Stream Cancellation (01, stream 12) lets it go.
    assert_equal(_feed(e, [UInt8(0x4C)]), 1)
    assert_true(e.date_insert(out, d, 29, 10, 4096))
    _ = date^


def test_a_split_decoder_instruction_waits() raises:
    var e = QpackEncoder()
    e.start(4096)
    # Section Acknowledgment of stream 200: 0xFF then 200 - 127 = 73, sent
    # in two pieces: the first piece is left for later.
    assert_equal(_feed(e, [UInt8(0xFF)]), 0)


def _ack(stream: Int) -> List[UInt8]:
    """Section Acknowledgment for `stream` (1, 7-bit prefix)."""
    var out = ByteBuf(16)
    append_prefixed_int(out, stream, 7, 0x80)
    var got = _bytes_at(out.read_ptr(), out.readable())
    _ = out^  # alive until read
    return got^


def _cancel(stream: Int) -> List[UInt8]:
    """Stream Cancellation for `stream` (01, 6-bit prefix)."""
    var out = ByteBuf(16)
    append_prefixed_int(out, stream, 6, 0x40)
    var got = _bytes_at(out.read_ptr(), out.readable())
    _ = out^  # alive until read
    return got^


def test_sections_acknowledged_against_a_model() raises:
    """Sections on many streams, acknowledged mostly in the order they went
    and sometimes not, some streams cancelled: what the encoder holds is a
    plain list's (the oldest section of a stream goes; an acknowledgment
    of a stream with none is an error), past many compactions."""
    var date = String("Tue, 15 Dec 2026 23:59:01 GMT")
    var d = Int(date.unsafe_ptr())
    var e = QpackEncoder()
    e.start(4096)
    var out = ByteBuf(256)
    assert_true(e.date_insert(out, d, 29, 0, 4096))
    _ = _feed(e, [UInt8(0x01)])
    var model = List[Int]()  # stream IDs with a section not yet acknowledged, oldest first
    var x: UInt64 = 99
    var next_stream = 0
    var moved = 0  # times the list was moved down (the head back to 0 with sections left)
    for step in range(8000):
        var head_before = e.unacked_head
        x = x * 6364136223846793005 + 1442695040888963407
        var r = Int((x >> 33) % 100)
        if r < 45 or len(model) == 0:
            # Now and then a second section on a stream that has one.
            var id = next_stream if r % 9 != 0 or len(model) == 0 else model[len(model) - 1]
            if id == next_stream:
                next_stream += 4
            e.begin_with_date(out, id)
            out.clear()
            model.append(id)
        elif r < 90:
            var k = 0 if r < 80 else Int((x >> 20) % UInt64(len(model)))
            var id = model[k]
            assert_equal(_feed(e, _ack(id)), len(_ack(id)), String("step ", step))
            for j in range(len(model)):
                if model[j] == id:
                    _ = model.pop(j)
                    break
        elif r < 95:
            var id = model[Int((x >> 20) % UInt64(len(model)))]
            assert_equal(_feed(e, _cancel(id)), len(_cancel(id)))
            var j = 0
            while j < len(model):
                if model[j] == id:
                    _ = model.pop(j)
                else:
                    j += 1
        else:
            # An acknowledgment for a stream with no section left: an error.
            assert_true(_feed(e, _ack(next_stream + 4)) < 0)
        # The same sections, in the same order.
        var live = List[Int]()
        for k in range(e.unacked_head, len(e.unacked), 2):
            if e.unacked[k] >= 0:
                live.append(e.unacked[k])
        assert_equal(len(live), len(model), String("step ", step))
        if head_before >= 64 and e.unacked_head == 0 and len(model) > 0:
            moved += 1
        for k in range(len(model)):
            assert_equal(live[k], model[k], String("step ", step, " at ", k))
    assert_true(moved > 0)
    _ = date^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
